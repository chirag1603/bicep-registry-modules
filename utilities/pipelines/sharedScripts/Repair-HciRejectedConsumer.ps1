. (Join-Path $PSScriptRoot 'Invoke-HciTestConsumer.ps1')

function Get-HciRejectedConsumerEvidence {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [ValidatePattern('^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')] [string] $Repository,
        [Parameter(Mandatory)] [ValidateRange(1, [long]::MaxValue)] [long] $RunId,
        [Parameter(Mandatory)] [ValidateRange(1, [long]::MaxValue)] [long] $JobId,
        [Parameter(Mandatory)] [ValidatePattern('^[0-9a-f]{40}$')] [string] $ExpectedCommit,
        [Parameter(Mandatory)] [string] $Branch,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $TestPath,
        [switch] $CleanedDeploymentFailure
    )

    $runJson = gh api "repos/$Repository/actions/runs/$RunId"
    if ($LASTEXITCODE -ne 0) { throw 'Cannot verify the original GitHub run.' }
    $run = $runJson | ConvertFrom-Json -AsHashtable
    $jobJson = gh api "repos/$Repository/actions/jobs/$JobId"
    if ($LASTEXITCODE -ne 0) { throw 'Cannot verify the original GitHub job.' }
    $job = $jobJson | ConvertFrom-Json -AsHashtable
    if ($run.id -ne $RunId -or $run.repository.full_name -cne $Repository -or
        $run.status -cne 'completed' -or $run.conclusion -cne 'failure' -or
        $run.event -cne 'workflow_dispatch' -or $run.path -cne '.github/workflows/pr-check.yml' -or
        $run.head_sha -cne $ExpectedCommit -or $run.head_branch -cne $Branch -or
        $job.id -ne $JobId -or $job.run_id -ne $RunId -or $job.run_attempt -ne $run.run_attempt -or
        $job.status -cne 'completed' -or $job.conclusion -cne 'failure') {
        throw 'Recovery requires the exact failed manual module-check run and its latest terminal job attempt.'
    }
    foreach ($entry in @{
            'Acquire Azure Local environment lock' = 'success'
            'Initialize Azure Local consumer' = 'success'
            'Validate (What-If) and deploy test to Azure' = 'failure'
            'Release Azure Local environment lock' = 'skipped'
        }.GetEnumerator()) {
        $steps = @($job.steps | Where-Object name -CEQ $entry.Key)
        if ($steps.Count -ne 1 -or $steps[0].status -cne 'completed' -or $steps[0].conclusion -cne $entry.Value) {
            throw 'The original job does not prove a rejected deployment with retained consumer ownership.'
        }
    }
    $logLines = gh run view $RunId --repo $Repository --job $JobId --log
    if ($LASTEXITCODE -ne 0) { throw 'Cannot verify the original job log.' }
    $log = [regex]::Replace(($logLines -join "`n"), '\x1b\[[0-9;]*m', '')
    $invocation = "Running avm test e2e --ecosystem bicep --example '$TestPath' --phase Deploy for '$ModulePath';"
    if ($CleanedDeploymentFailure) {
        $capacityFailure = $log -cmatch '(?m)^.*##\[error\].*error: code: ClusterPrecheckFailed;.*OutOfCapacity'
        $identityFailure = $log -cmatch '(?m)^.*##\[error\].*error: code: DeploymentScriptContainerInstancesServiceLoginFailure;.*MSI endpoint is not responding'
        if ($ModulePath -cne 'avm/res/hybrid-container-service/provisioned-cluster-instance' -or
            $capacityFailure -eq $identityFailure -or
            ($capacityFailure -and $TestPath -cnotmatch '^tests/e2e/(defaults|waf-aligned)/main\.test\.bicep$') -or
            ($identityFailure -and ($TestPath -cne 'tests/e2e/max/main.test.bicep' -or
                $log -cnotmatch '(?m)^.*##\[error\].*error: target: .*providers/Microsoft\.Resources/deploymentScripts/newSshKey-[A-Za-z0-9-]+' -or
                $log -cnotmatch '(?m)^.*##\[error\].*error: code: DeploymentScriptContainerInstancesServiceLoginFailure; message: Error detail: MSI: Failed to acquire tokens after 12 times')) -or
            -not $log.Contains($invocation) -or
            $log -cnotmatch '(?m)^.*\d{4}-\d{2}-\d{2}T[0-9:.]+Z avm test cleanup: pass\r?$') {
            throw 'Deployment recovery requires the exact supported AKS failure and successful cleanup log.'
        }
        foreach ($entry in @{
                'Complete Azure Local consumer' = 'skipped'
                'Retry deleting leftover test resources (only if an earlier step failed)' = 'success'
                'Upload clean-up state for later recovery' = 'success'
            }.GetEnumerator()) {
            $steps = @($job.steps | Where-Object name -CEQ $entry.Key)
            if ($steps.Count -ne 1 -or $steps[0].status -cne 'completed' -or $steps[0].conclusion -cne $entry.Value) {
                throw 'Deployment recovery requires successful cleanup and preserved state from the failed job.'
            }
        }
        return @{
            RunId = $RunId; JobId = $JobId; RunAttempt = $run.run_attempt; Commit = $run.head_sha
            AdmissionError = $capacityFailure ? 'ClusterPrecheckFailed/OutOfCapacity; cleanup completed' : 'DeploymentScriptContainerInstancesServiceLoginFailure/MSI endpoint; cleanup completed'
            Url = "https://github.com/$Repository/actions/runs/$RunId"
        }
    }
    $repositoryName = $Repository.Split('/')[1]
    $templatePath = "/home/runner/work/$repositoryName/$repositoryName/$ModulePath/$TestPath"
    $tokenRejection = "##[error]avm test e2e failed: Unresolved Bicep test tokens in '$templatePath': moduleVersion."
    $missingCleanupState = '##[warning]No files were found with the provided path: /home/runner/work/_temp/avm-bicep-state/*.json. No artifacts will be uploaded.'
    $rejections = @(
        "##[error]avm test e2e failed: Native Bicep e2e rejects reserved tag 'Azure Local': protected whole-lifecycle locking is not implemented. No registry fallback is invoked."
        '##[error]avm test e2e failed: Bicep e2e -ManagementGroupId must be a safe group name, not an ARM resource ID.'
        $tokenRejection
    )
    $matchedRejections = @($rejections | Where-Object { $log.Contains($_) })
    if (-not $log.Contains($invocation) -or $matchedRejections.Count -ne 1 -or
        ($matchedRejections -ccontains $tokenRejection -and -not $log.Contains($missingCleanupState)) -or
        $log.Contains('Saved clean-up state for') -or $log -match 'Starting New-Az\w+Deployment') {
        throw 'Recovery only supports a proven native rejection before deployment submission.'
    }
    return @{
        RunId = $RunId
        JobId = $JobId
        RunAttempt = $run.run_attempt
        Commit = $run.head_sha
        AdmissionError = $matchedRejections[0]
        Url = "https://github.com/$Repository/actions/runs/$RunId"
    }
}

function Assert-HciCleanedDeploymentState {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [hashtable] $State,
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [hashtable] $LockConfig,
        [Parameter(Mandatory)] [string] $RunIdentity,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $TestPath,
        [Parameter(Mandatory)] [string] $ExpectedGeneration
    )

    $consumer = $State.azureLocalConsumer
    if ($State.schemaVersion -ne 4 -or $State.status -cne 'Complete' -or
        $State.environment -cne 'AzureCloud' -or $State.subscriptionId -ine $Context.SubscriptionId -or
        $State.tenantId -ine $Context.TenantId -or $State.case.path -cne $TestPath -or
        $consumer.ownerHash -cne $Context.Owner -or $consumer.generation -cne $ExpectedGeneration -or
        $consumer.runIdentity -cne $RunIdentity -or $consumer.modulePath -cne $ModulePath -or
        $consumer.testPath -cne $TestPath -or $consumer.testResourceGroupId -ine $Context.TestResourceGroupId -or
        $consumer.subscriptionId -ine $Context.SubscriptionId -or $consumer.tenantId -ine $Context.TenantId) {
        throw 'Cleanup state does not identify this exact completed AKS consumer.'
    }
    foreach ($field in @('storageAccountResourceId', 'fixtureResourceGroupId', 'containerName', 'blobName')) {
        if ([string]::IsNullOrWhiteSpace($consumer[$field]) -or $consumer[$field] -cne $LockConfig[$field]) {
            throw 'Cleanup state does not identify the configured shared lock.'
        }
    }
    $resources = @($State.resources)
    if ($resources.Count -eq 0 -or @($State.ownedResourceGroups).Count -ne 0 -or
        @($resources | Where-Object { $_.id -ieq $Context.TestResourceGroupId }).Count -ne 1 -or
        @($State.deployments).Count -ne 1 -or $State.deployments[0].status -cne 'Failed') {
        throw 'Cleanup state does not prove a failed deployment with a fully removed disposable group.'
    }
    foreach ($resource in $resources) {
        if ($resource.removed -isnot [bool] -or -not $resource.removed -or
            $resource.postProcessed -isnot [bool] -or -not $resource.postProcessed -or
            @($resource.managedResourceGroupIds).Count -ne 0 -or
            ($resource.id -ine $Context.TestResourceGroupId -and
                -not ([string]$resource.id).StartsWith("$($Context.TestResourceGroupId)/", [StringComparison]::OrdinalIgnoreCase))) {
            throw 'Cleanup state contains unfinished work or resources outside the exact disposable group.'
        }
    }
}

function Get-HciConsumerRecoveryState {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [hashtable] $LeaseParameters,
        [Parameter(Mandatory)] [string] $ExpectedGeneration
    )

    $registry = Get-HciEnvironmentRegistry -Context $Context
    $owned = $registry.tags['avm-state'] -ceq 'InUse' -and $registry.tags['avm-active-owner'] -ceq $Context.Owner
    $idle = $registry.tags['avm-state'] -ceq 'Idle' -and [string]::IsNullOrEmpty($registry.tags['avm-active-owner'])
    if ((-not $owned -and -not $idle) -or $registry.tags['avm-generation'] -cne $ExpectedGeneration -or
        $registry.tags['avm-image-state'] -cne 'Ready' -or $registry.tags['avm-foundation-state'] -cne 'Ready') {
        throw 'Recovery requires the unchanged ready fixture owned by the rejected consumer, or its already-idle release continuation.'
    }
    if ($null -ne (Get-HciArmResource -ResourceId $Context.TestResourceGroupId -ApiVersion '2024-03-01' -AllowNotFound)) {
        throw 'The exact disposable test group still exists; recovery will not delete resources.'
    }
    $status = Invoke-AzureLocalEnvironmentLease @LeaseParameters -Operation status -Mode consumer `
        -OwnerHash $Context.Owner -ExpectedGeneration $ExpectedGeneration
    if (-not $status.FixtureExists -or $status.State -cne 'leased' -or
        $status.OwnerHash -cne $Context.Owner -or $status.Generation -cne $ExpectedGeneration -or
        $status.FixtureGeneration -cne $ExpectedGeneration) {
        throw 'The rejected consumer no longer owns the exact current-generation lease.'
    }
    $target = Get-AzureLocalLockTarget @LeaseParameters
    $snapshot = Get-AzureLocalLockSnapshot -Target $target -ProcessInvoker ${function:Invoke-AzureLocalProcess}
    if (-not $snapshot.Exists -or $snapshot.Record['state'] -cne 'leased' -or
        $snapshot.Record['ownerHash'] -cne $Context.Owner -or
        $snapshot.Record['generation'] -cne $ExpectedGeneration -or [string]::IsNullOrWhiteSpace($snapshot.ETag)) {
        throw 'The consumer lease changed during recovery verification.'
    }
    return @{ State = $registry.tags['avm-state']; ETag = $snapshot.ETag }
}

function Repair-HciRejectedConsumer {
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [hashtable] $LockConfig,
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [long] $RunId,
        [Parameter(Mandatory)] [long] $JobId,
        [Parameter(Mandatory)] [string] $ExpectedCommit,
        [Parameter(Mandatory)] [string] $Branch,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $TestPath,
        [Parameter(Mandatory)] [ValidatePattern('^[0-9a-f]{32}$')] [string] $ExpectedGeneration,
        [Parameter(Mandatory)] [string] $RecoveryRunIdentity,
        [Parameter(Mandatory)] [string] $AuditPath,
        [string] $CleanupStatePath
    )

    $ErrorActionPreference = 'Stop'
    $owner = Get-HciEnvironmentKey -Value "$Repository|$RunId|$ModulePath|$TestPath"
    if ($Context.Owner -cne $owner -or $LockConfig.fixtureResourceGroupId -ine $Context.GroupIds.control -or
        $RecoveryRunIdentity -cnotmatch ('^' + [regex]::Escape($Repository) + '\|[0-9]+$') -or
        $RecoveryRunIdentity -ceq "$Repository|$RunId") {
        throw 'Recovery must identify the exact original consumer and a distinct recovery run in the same repository.'
    }
    $Context = $Context.Clone()
    $Context.TestResourceGroupId = "/subscriptions/$($Context.SubscriptionId)/resourceGroups/dep-avm-hci-$($owner.Substring(0, 20))"
    $leaseParameters = @{
        StorageAccountResourceId = $LockConfig.storageAccountResourceId
        FixtureResourceGroupId = $LockConfig.fixtureResourceGroupId
        ContainerName = $LockConfig.containerName
        BlobName = $LockConfig.blobName
    }
    $evidenceParameters = @{
        Repository = $Repository; RunId = $RunId; JobId = $JobId; ExpectedCommit = $ExpectedCommit
        Branch = $Branch; ModulePath = $ModulePath; TestPath = $TestPath
    }
    $cleanupStateHash = $null
    if ($CleanupStatePath) {
        $file = Get-Item -LiteralPath $CleanupStatePath -ErrorAction Stop
        if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Cleanup evidence must be a regular file.'
        }
        $state = Get-Content -LiteralPath $CleanupStatePath -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable
        Assert-HciCleanedDeploymentState -State $state -Context $Context -LockConfig $LockConfig `
            -RunIdentity "$Repository|$RunId" -ModulePath $ModulePath -TestPath $TestPath -ExpectedGeneration $ExpectedGeneration
        $cleanupStateHash = (Get-FileHash -LiteralPath $CleanupStatePath -Algorithm SHA256).Hash
        $evidenceParameters.CleanedDeploymentFailure = $true
    }
    $evidence = Get-HciRejectedConsumerEvidence @evidenceParameters
    $before = Get-HciConsumerRecoveryState -Context $Context -LeaseParameters $leaseParameters -ExpectedGeneration $ExpectedGeneration
    if (-not $PSCmdlet.ShouldProcess($Context.GroupIds.control, "Recover only verified failed consumer $owner and its cooperative lease")) {
        return @{ Status = 'skipped' }
    }
    if (Test-Path -LiteralPath $AuditPath) { throw 'Recovery audit already exists and will not be overwritten.' }
    $confirmed = Get-HciRejectedConsumerEvidence @evidenceParameters
    $current = Get-HciConsumerRecoveryState -Context $Context -LeaseParameters $leaseParameters -ExpectedGeneration $ExpectedGeneration
    if ($confirmed.RunAttempt -ne $evidence.RunAttempt -or $current.ETag -cne $before.ETag -or $current.State -cne $before.State) {
        throw 'Original run or lease changed before recovery; no ownership was changed.'
    }
    $audit = @{
        SchemaVersion = 1; Status = 'verified'; OriginalRun = $evidence
        RecoveryRunIdentity = $RecoveryRunIdentity; Owner = $owner; Generation = $ExpectedGeneration
        PreviousLeaseETag = $before.ETag; PreviousState = $before.State
        DisposableResourceGroupId = $Context.TestResourceGroupId
        VerifiedAtUtc = [datetime]::UtcNow.ToString('o')
        CleanupStateSha256 = $cleanupStateHash
    }
    if ($CleanupStatePath -and (Get-FileHash -LiteralPath $CleanupStatePath -Algorithm SHA256).Hash -cne $cleanupStateHash) {
        throw 'Cleanup evidence changed before recovery; ownership is unchanged.'
    }
    Write-HciConsumerContext -Path $AuditPath -Context $audit
    if ($current.State -ceq 'InUse') {
        Exit-HciEnvironment -Context $Context -CleanupConfirmed $true
    }
    $after = Get-HciConsumerRecoveryState -Context $Context -LeaseParameters $leaseParameters -ExpectedGeneration $ExpectedGeneration
    if ($after.State -cne 'Idle' -or $after.ETag -cne $before.ETag) {
        throw 'Idle fixture and unchanged consumer lease were not confirmed; the lease is retained.'
    }
    $confirmed = Get-HciRejectedConsumerEvidence @evidenceParameters
    if ($confirmed.RunAttempt -ne $evidence.RunAttempt) { throw 'The original run attempt changed; the lease is retained.' }
    $audit.Status = 'fixture-idle'
    Write-HciConsumerContext -Path $AuditPath -Context $audit
    $failureKind = $CleanupStatePath ? 'cleaned deployment failure' : 'rejected'
    $reason = "Guarded consumer recovery $RecoveryRunIdentity; $failureKind run $RunId job $JobId; exact disposable group absent; prior ETag $($before.ETag)."
    $released = Invoke-AzureLocalEnvironmentLease @leaseParameters -Operation recover -Mode consumer `
        -ExpectedOwnerHash $owner -ExpectedGeneration $ExpectedGeneration -OwnerInactiveConfirmed $true -RecoveryReason $reason
    if ($released.State -cne 'released' -or $released.OwnerHash -cne $owner -or $released.Generation -cne $ExpectedGeneration) {
        throw 'The exact consumer lease release was not confirmed.'
    }
    $audit.Status = 'complete'
    $audit.CompletedAtUtc = [datetime]::UtcNow.ToString('o')
    Write-HciConsumerContext -Path $AuditPath -Context $audit
    return @{ Status = 'complete'; State = 'Idle'; Lease = 'released'; Generation = $ExpectedGeneration; Owner = $owner }
}
