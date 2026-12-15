function Invoke-HciCatalogDeploymentProbe {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [string] $LeaseState,
        [Parameter(Mandatory)] [string] $LeaseOwner,
        [Parameter(Mandatory)] [string] $LeaseGeneration,
        [ValidateRange(1, 180)] [int] $MaxAttempts = 180,
        [ValidateRange(0, 60)] [int] $PollSeconds = 30
    )

    if ($env:GITHUB_REPOSITORY -cne 'chirag1603/bicep-registry-modules' -or
        $env:GITHUB_REF -cne 'refs/heads/users/chirag1603/hci-readonly-preflight') {
        throw 'Catalog deployment probes are restricted to the approved fork branch.'
    }
    $registry = Get-HciEnvironmentRegistry -Context $Context -RequireOwner
    $generation = [string] $registry.tags['avm-generation']
    if ($registry.tags['avm-state'] -cne 'Preparing' -or
        $registry.tags['avm-foundation-state'] -cne 'Provisioned' -or
        $generation -cnotmatch '^[a-f0-9]{32}$' -or
        $LeaseState -cne 'leased' -or $LeaseOwner -cne $Context.Owner -or $LeaseGeneration -cne $generation) {
        throw 'The probe requires the unchanged preparation owner, generation, and held lifecycle lease.'
    }
    $readiness = Get-HciEnvironmentReadiness -Context $Context -SkipKubernetes
    $catalog = & {
        . (Join-Path $Context.AssetRoot 'Initialize-KubernetesVersionReadiness.ps1') `
            -CustomLocationResourceId $readiness.Foundation.customLocationResourceId -InspectOnly
        $DeploymentScriptOutputs
    }
    if ($catalog.reportedReady -cne $true -or $catalog.reportedVersion -cnotmatch '^\d+\.\d+\.\d+$') {
        throw 'The probe requires a reported-ready stable Linux/CBLMariner version.'
    }

    $groupName = "rg-avm-ci-aks-catalog-$($generation.Substring(0, 12))"
    $groupId = "/subscriptions/$($Context.SubscriptionId)/resourceGroups/$groupName"
    $existingGroup = Get-HciArmResource -ResourceId $groupId -ApiVersion '2022-09-01' -AllowNotFound
    if ($existingGroup) {
        if ($existingGroup.location -cne $Context.Config.location -or
            $existingGroup.tags['avm-owner'] -cne 'chirag1603/bicep-registry-modules' -or
            $existingGroup.tags['avm-purpose'] -cne 'catalog-deployment-probe' -or
            $existingGroup.tags['avm-generation'] -cne $generation) {
            throw 'The existing probe group does not match the exact owner, purpose, location, and generation.'
        }
        if (@(Get-AzResource -ResourceGroupName $groupName -ErrorAction Stop).Count -gt 0 -or
            @(Get-AzResourceGroupDeployment -ResourceGroupName $groupName -ErrorAction Stop).Count -gt 0) {
            throw 'The probe group already contains resources or deployment records. Inspect the existing deployment; do not resubmit it.'
        }
    }
    $templatePath = Join-Path $Context.RepoRootPath 'avm' 'res' 'hybrid-container-service' 'provisioned-cluster-instance' 'main.bicep'
    $compiled = bicep build $templatePath --stdout
    if ($LASTEXITCODE -ne 0) { throw 'Cannot compile the existing AKS Arc AVM module.' }
    $template = $compiled | Out-String | ConvertFrom-Json -AsHashtable
    $keyDirectory = Join-Path ([IO.Path]::GetTempPath()) "avm-catalog-probe-$([guid]::NewGuid().ToString('N'))"
    $null = New-Item -ItemType Directory -Path $keyDirectory -ErrorAction Stop
    $keyPath = Join-Path $keyDirectory 'id_rsa'
    try {
        & ssh-keygen -q -t rsa -b 3072 -N '' -f $keyPath
        if ($LASTEXITCODE -ne 0) { throw 'Cannot generate the temporary probe SSH key.' }
        $publicKey = (Get-Content -LiteralPath "$keyPath.pub" -Raw -ErrorAction Stop).Trim()
        if ($publicKey -cnotmatch '^ssh-rsa [A-Za-z0-9+/=]+(?: .*)?$') {
            throw 'The generated probe public key is malformed.'
        }
        $parameters = @{
            name = "avm-catalog-$($generation.Substring(0, 12))"
            location = $Context.Config.location
            kubernetesVersion = $catalog.reportedVersion
            customLocationResourceId = $readiness.Foundation.customLocationResourceId
            linuxProfile = @{ ssh = @{ publicKeys = @(@{ keyData = $publicKey }) } }
            cloudProviderProfile = @{
                infraNetworkProfile = @{ vnetSubnetIds = @($readiness.Foundation.logicalNetworkResourceId) }
            }
            tags = @{ 'avm-purpose' = 'catalog-deployment-probe'; 'avm-generation' = $generation }
            connectClustersTags = @{ 'avm-purpose' = 'catalog-deployment-probe'; 'avm-generation' = $generation }
        }
        Register-HciLogMask -Value @($Context.SubscriptionId, $groupId, $groupName, $parameters.name, $publicKey,
            $readiness.Foundation.customLocationResourceId, $readiness.Foundation.logicalNetworkResourceId)
        if (-not $existingGroup) {
            $null = New-AzResourceGroup -Name $groupName -Location $Context.Config.location -Tag @{
                'avm-owner' = 'chirag1603/bicep-registry-modules'
                'avm-purpose' = 'catalog-deployment-probe'
                'avm-generation' = $generation
            } -ErrorAction Stop
        }
        $preview = Get-AzResourceGroupDeploymentWhatIfResult -ResourceGroupName $groupName `
            -TemplateObject $template -TemplateParameterObject $parameters -ErrorAction Stop
        if ($preview.Error -or @($preview.Changes).Count -eq 0) {
            throw 'The probe deployment preview failed or returned no changes.'
        }
        foreach ($change in $preview.Changes) {
            if (-not ([string] $change.FullyQualifiedResourceId).StartsWith("$groupId/", [StringComparison]::OrdinalIgnoreCase) -or
                [string] $change.ChangeType -cnotin @('Create', 'NoChange', 'Ignore')) {
                throw 'The probe preview would modify existing resources or leave the isolated probe group.'
            }
        }
        $armParameters = @{}
        foreach ($entry in $parameters.GetEnumerator()) { $armParameters[$entry.Key] = @{ value = $entry.Value } }
        $deploymentId = "$groupId/providers/Microsoft.Resources/deployments/catalog-probe"
        $payload = @{ properties = @{ mode = 'Incremental'; template = $template; parameters = $armParameters } } |
            ConvertTo-Json -Depth 100 -Compress
        $submitted = Invoke-AzRestMethod -Method PUT -Path "${deploymentId}?api-version=2022-09-01" -Payload $payload -ErrorAction Stop
        if ($submitted.StatusCode -notin @(200, 201, 202)) {
            $failure = ConvertFrom-Json -InputObject $submitted.Content -AsHashtable -ErrorAction Stop
            throw "Probe submission failed with HTTP [$($submitted.StatusCode)]: [$($failure.error.code)] $($failure.error.message). Inspect the isolated deployment before any retry."
        }
        $operation = ConvertFrom-Json -InputObject $submitted.Content -AsHashtable -ErrorAction Stop
        $correlationId = [string] $operation.properties.correlationId
        if ($operation.id -ine $deploymentId -or $correlationId -notmatch '^[0-9a-fA-F-]{36}$') {
            throw 'Probe submission returned no verifiable deployment identity; do not resubmit.'
        }
        for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
            $deployment = Get-HciArmResource -ResourceId $deploymentId -ApiVersion '2022-09-01'
            if ($deployment.properties.correlationId -ine $correlationId) {
                throw 'The probe deployment correlation changed; observation stopped.'
            }
            $state = [string] $deployment.properties.provisioningState
            Write-Information "Catalog deployment probe [$attempt/$MaxAttempts]: [$state]; catalog snapshot [$($catalog.catalogState)]." -InformationAction Continue
            if ($state -ceq 'Succeeded') {
                $clusterId = "$groupId/providers/Microsoft.Kubernetes/connectedClusters/$($parameters.name)"
                $instance = Get-HciArmResource -ResourceId "$clusterId/providers/Microsoft.HybridContainerService/provisionedClusterInstances/default" -ApiVersion '2024-01-01'
                $cluster = Get-HciArmResource -ResourceId $clusterId -ApiVersion '2026-05-01'
                if ($instance.properties.provisioningState -cne 'Succeeded' -or
                    $instance.properties.kubernetesVersion -cne $catalog.reportedVersion -or
                    $instance.extendedLocation.name -ine $readiness.Foundation.customLocationResourceId -or
                    $cluster.properties.provisioningState -cne 'Succeeded' -or
                    $cluster.properties.connectivityStatus -cne 'Connected') {
                    throw 'ARM deployment completed but the pinned AKS instance and connected cluster are not verified ready.'
                }
                return @{
                    ProbeDeploymentState = $state
                    KubernetesVersion = $catalog.reportedVersion
                    CatalogStateAtSubmission = $catalog.catalogState
                    NormalReadinessUnchanged = $true
                    Generation = $generation
                    ResourcesRetainedForInspection = $true
                }
            }
            if ($state -cin @('Failed', 'Canceled', 'Cancelled')) {
                throw "Probe deployment entered [$state]: $($deployment.properties.error | ConvertTo-Json -Depth 20 -Compress). Test resources retained for inspection."
            }
            if ($state -cnotin @('Accepted', 'Running', 'Creating', 'Updating')) {
                throw "Unknown probe deployment state [$state]; do not resubmit."
            }
            if ($attempt -lt $MaxAttempts) { Start-Sleep -Seconds $PollSeconds }
        }
        throw 'Probe observation timed out. The Azure operation may still be running; test resources and lease are retained. Do not resubmit.'
    } finally {
        foreach ($path in @($keyPath, "$keyPath.pub")) {
            if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force -ErrorAction Stop }
        }
        Remove-Item -LiteralPath $keyDirectory -ErrorAction Stop
    }
}
