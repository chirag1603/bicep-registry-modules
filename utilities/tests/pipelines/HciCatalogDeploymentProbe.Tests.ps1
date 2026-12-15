param ([string] $RepoRootPath = (Get-Item -LiteralPath $PSScriptRoot).Parent.Parent.Parent.FullName)

Describe 'Isolated fork catalog deployment probe' {
    BeforeAll {
        . (Join-Path $RepoRootPath 'utilities' 'pipelines' 'sharedScripts' 'HciTestEnvironment.ps1')
        . (Join-Path $RepoRootPath 'utilities' 'pipelines' 'sharedScripts' 'Invoke-HciCatalogDeploymentProbe.ps1')
        function Get-AzAccessToken { param ([switch] $AsSecureString) }
        function New-AzResourceGroup { param ($Name, $Location, $Tag) }
        function Get-AzResource { param ($ResourceGroupName) }
        function Get-AzResourceGroupDeployment { param ($ResourceGroupName) }
        function Get-AzResourceGroupDeploymentWhatIfResult { param ($ResourceGroupName, $TemplateObject, $TemplateParameterObject) }
        function Invoke-AzRestMethod { param ($Method, $Path, $Payload) }
        function bicep { $global:LASTEXITCODE = 0; '{"resources":[]}' }
        function ssh-keygen {
            $global:LASTEXITCODE = 0
            $script:keyPath = $args[([array]::IndexOf($args, '-f') + 1)]
            Set-Content -LiteralPath $script:keyPath -Value 'offline-test-private-placeholder'
            Set-Content -LiteralPath "$script:keyPath.pub" -Value 'ssh-rsa AAAA offline-test'
        }
        $originalRepository = $env:GITHUB_REPOSITORY
        $originalRef = $env:GITHUB_REF
    }
    AfterAll {
        $env:GITHUB_REPOSITORY = $originalRepository
        $env:GITHUB_REF = $originalRef
    }
    BeforeEach {
        $env:GITHUB_REPOSITORY = 'chirag1603/bicep-registry-modules'
        $env:GITHUB_REF = 'refs/heads/users/chirag1603/hci-readonly-preflight'
        $generation = 'a' * 32
        $owner = 'b' * 64
        $context = @{
            RepoRootPath = $RepoRootPath
            AssetRoot = Join-Path $RepoRootPath 'utilities' 'e2e-template-assets' 'module-specific' 'azure-stack-hci'
            SubscriptionId = '11111111-1111-1111-1111-111111111111'
            Owner = $owner
            Config = @{ location = 'australiaeast' }
        }
        $groupId = "/subscriptions/$($context.SubscriptionId)/resourceGroups/rg-avm-ci-aks-catalog-aaaaaaaaaaaa"
        $deploymentId = "$groupId/providers/Microsoft.Resources/deployments/catalog-probe"
        $customLocation = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/foundation/providers/Microsoft.ExtendedLocation/customLocations/test'
        $script:registry = @{ tags = @{
                'avm-generation' = $generation; 'avm-state' = 'Preparing'; 'avm-foundation-state' = 'Provisioned'
            } }
        $script:catalog = @{ properties = @{
                provisioningState = 'Failed'
                values = @(@{ version = '1.32'; isPreview = $false; patchVersions = @{
                            '1.32.9' = @{ readiness = @(@{ osType = 'Linux'; osSku = 'CBLMariner'; ready = $true }) }
                        } })
            } }
        $script:deploymentState = 'Succeeded'
        $script:instanceState = 'Succeeded'
        $script:groupExists = $false
        $script:groupTags = @{ 'avm-owner' = 'chirag1603/bicep-registry-modules'; 'avm-purpose' = 'catalog-deployment-probe'; 'avm-generation' = $generation }
        $script:preview = @{ Changes = @(@{ FullyQualifiedResourceId = "$groupId/providers/Microsoft.Kubernetes/connectedClusters/test"; ChangeType = 'Create' }) }
        $script:probeInput = @{ Context = $context; LeaseState = 'leased'; LeaseOwner = $owner; LeaseGeneration = $generation; MaxAttempts = 2; PollSeconds = 0 }
        Mock Get-HciEnvironmentRegistry { $script:registry }
        Mock Get-HciEnvironmentReadiness { @{ Foundation = @{ customLocationResourceId = $customLocation; logicalNetworkResourceId = '/offline-network' } } }
        Mock Get-AzAccessToken { @{ Token = ConvertTo-SecureString 'offline-placeholder' -AsPlainText -Force } }
        Mock Invoke-WebRequest { @{ StatusCode = 200; Content = $script:catalog | ConvertTo-Json -Depth 20; Headers = @{} } }
        Mock Register-HciLogMask {}
        Mock New-AzResourceGroup {}
        Mock Get-AzResource {}
        Mock Get-AzResourceGroupDeployment {}
        Mock Get-AzResourceGroupDeploymentWhatIfResult { $script:preview }
        Mock Invoke-AzRestMethod {
            @{ StatusCode = 201; Content = @{ id = $deploymentId; properties = @{ correlationId = '22222222-2222-2222-2222-222222222222' } } | ConvertTo-Json }
        }
        Mock Get-HciArmResource {
            if ($ResourceId -eq $groupId) {
                if ($script:groupExists) { return @{ id = $groupId; location = 'australiaeast'; tags = $script:groupTags } }
                return $null
            }
            if ($ResourceId -eq $deploymentId) {
                return @{ properties = @{ provisioningState = $script:deploymentState; correlationId = '22222222-2222-2222-2222-222222222222' } }
            }
            if ($ResourceId -like '*/provisionedClusterInstances/default') {
                return @{ extendedLocation = @{ name = $customLocation }; properties = @{ provisioningState = $script:instanceState; kubernetesVersion = '1.32.9' } }
            }
            return @{ properties = @{ provisioningState = 'Succeeded'; connectivityStatus = 'Connected' } }
        }
        Mock Start-Sleep {}
        Mock Set-HciEnvironmentState { throw 'Probe must not mark normal readiness.' }
    }

    It 'Tests reported readiness without refreshing, changing normal readiness, or retaining the private key' {
        $result = Invoke-HciCatalogDeploymentProbe @probeInput
        $result.ProbeDeploymentState | Should -Be 'Succeeded'
        $result.CatalogStateAtSubmission | Should -Be 'Failed'
        $result.NormalReadinessUnchanged | Should -BeTrue
        Should -Invoke Get-HciEnvironmentRegistry -Times 1 -ParameterFilter { $RequireOwner }
        Should -Invoke Get-HciEnvironmentReadiness -Times 1 -ParameterFilter { $SkipKubernetes -and -not $RefreshKubernetes }
        Should -Invoke Invoke-WebRequest -Times 1 -ParameterFilter { $Method -eq 'GET' }
        Should -Invoke Invoke-AzRestMethod -Times 1 -ParameterFilter {
            $Method -eq 'PUT' -and $Path -like '*/deployments/catalog-probe?*' -and
            ($Payload | ConvertFrom-Json).properties.parameters.kubernetesVersion.value -eq '1.32.9'
        }
        Should -Invoke Set-HciEnvironmentState -Times 0
        Test-Path -LiteralPath (Split-Path $script:keyPath) | Should -BeFalse
    }

    It 'Rejects a different repository before Azure writes' {
        $env:GITHUB_REPOSITORY = 'Azure/bicep-registry-modules'
        { Invoke-HciCatalogDeploymentProbe @probeInput } | Should -Throw '*restricted*'
        Should -Invoke New-AzResourceGroup -Times 0
    }

    It 'Rejects lease <field> mismatch before deployment' -ForEach @(
        @{ field = 'LeaseState'; value = 'released' }
        @{ field = 'LeaseOwner'; value = ('c' * 64) }
        @{ field = 'LeaseGeneration'; value = ('d' * 32) }
    ) {
        $probeInput[$field] = $value
        { Invoke-HciCatalogDeploymentProbe @probeInput } | Should -Throw '*held lifecycle lease*'
        Should -Invoke New-AzResourceGroup -Times 0
    }

    It 'Rejects unready images and pending catalog operations before deployment' {
        $script:catalog.properties.values[0].patchVersions['1.32.9'].readiness[0].ready = $false
        { Invoke-HciCatalogDeploymentProbe @probeInput } | Should -Throw '*reported-ready*'
        $script:catalog.properties.provisioningState = 'Pending'
        { Invoke-HciCatalogDeploymentProbe @probeInput } | Should -Throw '*terminal*'
        Should -Invoke New-AzResourceGroup -Times 0
    }

    It 'Reuses only the empty owned group left by a failed preview' {
        $script:groupExists = $true
        $result = Invoke-HciCatalogDeploymentProbe @probeInput
        $result.ProbeDeploymentState | Should -Be 'Succeeded'
        Should -Invoke New-AzResourceGroup -Times 0
        Should -Invoke Get-AzResource -Times 1
        Should -Invoke Get-AzResourceGroupDeployment -Times 1
    }

    It 'Refuses to resubmit when an existing group has <existing>' -ForEach @(
        @{ existing = 'resources' }
        @{ existing = 'deployments' }
    ) {
        $script:groupExists = $true
        if ($existing -eq 'resources') { Mock Get-AzResource { @{ ResourceType = 'Microsoft.Kubernetes/connectedClusters' } } }
        else { Mock Get-AzResourceGroupDeployment { @{ ProvisioningState = 'Failed' } } }
        { Invoke-HciCatalogDeploymentProbe @probeInput } | Should -Throw '*already contains*'
        Should -Invoke Invoke-AzRestMethod -Times 0
    }

    It 'Rejects an empty existing group with different ownership' {
        $script:groupExists = $true
        $script:groupTags['avm-owner'] = 'another-owner'
        { Invoke-HciCatalogDeploymentProbe @probeInput } | Should -Throw '*does not match*'
        Should -Invoke Invoke-AzRestMethod -Times 0
    }

    It 'Stops if existing-group inventory cannot be read' {
        $script:groupExists = $true
        Mock Get-AzResource { throw 'Inventory access failed.' }
        { Invoke-HciCatalogDeploymentProbe @probeInput } | Should -Throw '*Inventory access failed*'
        Should -Invoke Invoke-AzRestMethod -Times 0
    }

    It 'Rejects a preview outside the probe group' {
        $script:preview.Changes[0].FullyQualifiedResourceId = '/subscriptions/offline/resourceGroups/foundation/providers/Microsoft.Kubernetes/connectedClusters/test'
        { Invoke-HciCatalogDeploymentProbe @probeInput } | Should -Throw '*isolated probe group*'
        Should -Invoke Invoke-AzRestMethod -Times 0
        Test-Path -LiteralPath (Split-Path $script:keyPath) | Should -BeFalse
    }

    It 'Surfaces deployment failure without resubmitting' {
        $script:deploymentState = 'Failed'
        { Invoke-HciCatalogDeploymentProbe @probeInput } | Should -Throw '*entered *Failed*'
        Should -Invoke Invoke-AzRestMethod -Times 1
        Test-Path -LiteralPath (Split-Path $script:keyPath) | Should -BeFalse
    }

    It 'Reports ARM submission error details without retrying' {
        Mock Invoke-AzRestMethod { @{ StatusCode = 400; Content = '{"error":{"code":"InvalidTemplate","message":"Invalid conditional reference."}}' } }
        { Invoke-HciCatalogDeploymentProbe @probeInput } | Should -Throw '*InvalidTemplate*Invalid conditional reference*'
        Should -Invoke Invoke-AzRestMethod -Times 1
        Test-Path -LiteralPath (Split-Path $script:keyPath) | Should -BeFalse
    }

    It 'Requires actual instance readiness after ARM success' {
        $script:instanceState = 'Failed'
        { Invoke-HciCatalogDeploymentProbe @probeInput } | Should -Throw '*not verified ready*'
    }

    It 'Times out observation without resubmitting or declaring readiness' {
        $script:deploymentState = 'Running'
        { Invoke-HciCatalogDeploymentProbe @probeInput } | Should -Throw '*timed out*'
        Should -Invoke Invoke-AzRestMethod -Times 1
        Should -Invoke Set-HciEnvironmentState -Times 0
    }
}
