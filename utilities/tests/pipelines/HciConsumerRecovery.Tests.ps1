param ([string] $RepoRootPath = (Get-Item -LiteralPath $PSScriptRoot).Parent.Parent.Parent.FullName)

BeforeAll {
    . (Join-Path $RepoRootPath 'utilities' 'pipelines' 'sharedScripts' 'Repair-HciRejectedConsumer.ps1')
    function Invoke-AzureLocalEnvironmentLease {
        param ($Operation, $Mode, $StorageAccountResourceId, $FixtureResourceGroupId, $ContainerName, $BlobName,
            $OwnerHash, $ExpectedGeneration, $ExpectedOwnerHash, $OwnerInactiveConfirmed, $RecoveryReason)
        throw 'Shared lease operations must be mocked.'
    }
    function Get-AzureLocalLockTarget {
        param ($StorageAccountResourceId, $FixtureResourceGroupId, $ContainerName, $BlobName)
        throw 'Shared target lookup must be mocked.'
    }
    function Get-AzureLocalLockSnapshot {
        param ($Target, $ProcessInvoker)
        throw 'Shared lease reads must be mocked.'
    }
    function Invoke-AzureLocalProcess { throw 'Unexpected Azure process.' }
    function gh {
        param ([Parameter(ValueFromRemainingArguments)] [object[]] $Arguments)
        throw 'GitHub reads must be mocked.'
    }
}

Describe 'Guarded rejected consumer recovery' {
    BeforeEach {
        $script:owner = Get-HciEnvironmentKey -Value 'test/fork|123|avm/res/azure-stack-hci/logical-network|tests/e2e/waf-aligned/main.test.bicep'
        $script:generation = 'a' * 32
        $control = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/control'
        $script:context = @{
            Owner = $script:owner
            SubscriptionId = '11111111-1111-1111-1111-111111111111'
            GroupIds = @{ control = $control }
        }
        $script:registry = @{ tags = @{
                'avm-state' = 'InUse'; 'avm-active-owner' = $script:owner
                'avm-generation' = $script:generation; 'avm-image-state' = 'Ready'; 'avm-foundation-state' = 'Ready'
            } }
        $script:groupExists = $false
        $script:leaseOwner = $script:owner
        $script:reads = 0
        $script:changeETagAt = 0
        $script:mutations = [Collections.Generic.List[string]]::new()
        $script:audit = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).json"
        $script:parameters = @{
            Context = $script:context
            LockConfig = @{ storageAccountResourceId = 'storage'; fixtureResourceGroupId = $control; containerName = 'locks'; blobName = 'lease' }
            Repository = 'test/fork'; RunId = 123; JobId = 456; ExpectedCommit = 'b' * 40; Branch = 'test'
            ModulePath = 'avm/res/azure-stack-hci/logical-network'; TestPath = 'tests/e2e/waf-aligned/main.test.bicep'
            ExpectedGeneration = $script:generation; RecoveryRunIdentity = 'test/fork|124'; AuditPath = $script:audit
            Confirm = $false
        }
        Mock Get-HciRejectedConsumerEvidence { @{ RunId = 123; JobId = 456; RunAttempt = 1; Commit = 'b' * 40 } }
        Mock Get-HciEnvironmentRegistry { $script:registry }
        Mock Get-HciArmResource {
            if ($script:groupExists) { return @{ id = $ResourceId } }
            return $null
        }
        Mock Get-AzureLocalLockTarget { [pscustomobject]@{ SubscriptionId = $script:context.SubscriptionId } }
        Mock Get-AzureLocalLockSnapshot {
            $script:reads++
            [pscustomobject]@{
                Exists = $true
                ETag = if ($script:reads -eq $script:changeETagAt) { '"0x2"' } else { '"0x1"' }
                Record = @{ state = 'leased'; ownerHash = $script:leaseOwner; generation = $script:generation }
            }
        }
        Mock Invoke-AzureLocalEnvironmentLease {
            if ($Operation -ceq 'recover') {
                $script:mutations.Add('release')
                return [pscustomobject]@{ State = 'released'; OwnerHash = $script:owner; Generation = $script:generation }
            }
            if ($Operation -cne 'status') { throw 'Unexpected lease operation.' }
            [pscustomobject]@{
                FixtureExists = $true; State = 'leased'; OwnerHash = $script:leaseOwner
                Generation = $script:generation; FixtureGeneration = $script:generation
            }
        }
        Mock Exit-HciEnvironment {
            $CleanupConfirmed | Should -BeTrue
            $script:mutations.Add('idle')
            $script:registry.tags['avm-state'] = 'Idle'
            $script:registry.tags['avm-active-owner'] = ''
        }
    }

    It 'records evidence and confirms idle ownership before conditionally releasing the exact lease' {
        (Repair-HciRejectedConsumer @script:parameters).Status | Should -BeExactly 'complete'
        @($script:mutations) | Should -Be @('idle', 'release')
        $audit = Get-Content -LiteralPath $script:audit -Raw | ConvertFrom-Json -AsHashtable
        $audit.Status | Should -BeExactly 'complete'
        $audit.PreviousLeaseETag | Should -BeExactly '"0x1"'
        Should -Invoke Invoke-AzureLocalEnvironmentLease -Exactly 1 -ParameterFilter {
            $Operation -ceq 'recover' -and $Mode -ceq 'consumer' -and $OwnerInactiveConfirmed -eq $true -and
            $ExpectedOwnerHash -ceq $script:owner -and $ExpectedGeneration -ceq $script:generation -and
            $RecoveryReason -like '*rejected run 123 job 456*'
        }
    }

    It 'does not mutate or create an audit file in preview mode' {
        (Repair-HciRejectedConsumer @script:parameters -WhatIf).Status | Should -BeExactly 'skipped'
        $script:mutations | Should -HaveCount 0
        Test-Path -LiteralPath $script:audit | Should -BeFalse
    }

    It 'refuses <Case> without changing ownership' -ForEach @(
        @{ Case = 'an active original run' }
        @{ Case = 'an existing disposable group' }
        @{ Case = 'another fixture owner' }
        @{ Case = 'a changed fixture generation' }
        @{ Case = 'another lease owner' }
        @{ Case = 'a changed lease ETag' }
    ) {
        switch ($Case) {
            'an active original run' { Mock Get-HciRejectedConsumerEvidence { throw 'Original run is active.' } }
            'an existing disposable group' { $script:groupExists = $true }
            'another fixture owner' { $script:registry.tags['avm-active-owner'] = 'c' * 64 }
            'a changed fixture generation' { $script:registry.tags['avm-generation'] = 'c' * 32 }
            'another lease owner' { $script:leaseOwner = 'c' * 64 }
            'a changed lease ETag' { $script:changeETagAt = 2 }
        }
        { Repair-HciRejectedConsumer @script:parameters } | Should -Throw
        $script:mutations | Should -HaveCount 0
        Test-Path -LiteralPath $script:audit | Should -BeFalse
    }

    It 'retains the lease if <Case> fails after starting recovery' -ForEach @(
        @{ Case = 'the fixture transition' }
        @{ Case = 'the final ETag check' }
        @{ Case = 'the post-transition absence check' }
    ) {
        switch ($Case) {
            'the fixture transition' { Mock Exit-HciEnvironment { throw 'Unconfirmed tag update.' } }
            'the final ETag check' { $script:changeETagAt = 3 }
            'the post-transition absence check' {
                Mock Exit-HciEnvironment {
                    $script:registry.tags['avm-state'] = 'Idle'
                    $script:registry.tags['avm-active-owner'] = ''
                    $script:groupExists = $true
                }
            }
        }
        { Repair-HciRejectedConsumer @script:parameters } | Should -Throw
        Should -Invoke Invoke-AzureLocalEnvironmentLease -Exactly 0 -ParameterFilter { $Operation -ceq 'recover' }
    }

    It 'can finish an interrupted idle transition only while the original exact lease remains held' {
        $script:registry.tags['avm-state'] = 'Idle'
        $script:registry.tags['avm-active-owner'] = ''
        (Repair-HciRejectedConsumer @script:parameters).Status | Should -BeExactly 'complete'
        @($script:mutations) | Should -Be @('release')
    }
}

Describe 'Rejected consumer GitHub evidence' {
    BeforeEach {
        $script:run = @{
            id = 123; repository = @{ full_name = 'test/fork' }; status = 'completed'; conclusion = 'failure'
            event = 'workflow_dispatch'; path = '.github/workflows/pr-check.yml'; head_sha = 'b' * 40
            head_branch = 'test'; run_attempt = 1
        }
        $script:job = @{ id = 456; run_id = 123; run_attempt = 1; status = 'completed'; conclusion = 'failure'; steps = @(
                @{ name = 'Acquire Azure Local environment lock'; status = 'completed'; conclusion = 'success' }
                @{ name = 'Initialize Azure Local consumer'; status = 'completed'; conclusion = 'success' }
                @{ name = 'Validate (What-If) and deploy test to Azure'; status = 'completed'; conclusion = 'failure' }
                @{ name = 'Release Azure Local environment lock'; status = 'completed'; conclusion = 'skipped' }
            ) }
        $script:logs = @(
            "Running avm test e2e --ecosystem bicep --example 'tests/e2e/waf-aligned/main.test.bicep' --phase Deploy for 'avm/res/azure-stack-hci/logical-network';"
            "##[error]avm test e2e failed: Native Bicep e2e rejects reserved tag 'Azure Local': protected whole-lifecycle locking is not implemented. No registry fallback is invoked."
        )
        $script:tokenRejection = "##[error]avm test e2e failed: Unresolved Bicep test tokens in '/home/runner/work/fork/fork/avm/res/azure-stack-hci/logical-network/tests/e2e/waf-aligned/main.test.bicep': moduleVersion."
        $script:missingCleanupState = '##[warning]No files were found with the provided path: /home/runner/work/_temp/avm-bicep-state/*.json. No artifacts will be uploaded.'
        $script:oldExitCode = $global:LASTEXITCODE
        Mock gh {
            $global:LASTEXITCODE = 0
            if ($Arguments[0] -ceq 'run') { return $script:logs }
            if ($Arguments[1] -like '*/runs/123') { return ($script:run | ConvertTo-Json -Depth 10) }
            if ($Arguments[1] -like '*/jobs/456') { return ($script:job | ConvertTo-Json -Depth 10) }
            throw 'Unexpected GitHub request.'
        }
        $script:evidenceParameters = @{
            Repository = 'test/fork'; RunId = 123; JobId = 456; ExpectedCommit = 'b' * 40; Branch = 'test'
            ModulePath = 'avm/res/azure-stack-hci/logical-network'; TestPath = 'tests/e2e/waf-aligned/main.test.bicep'
        }
    }
    AfterEach { $global:LASTEXITCODE = $script:oldExitCode }

    It 'accepts exact latest-attempt terminal evidence of <Rejection> rejection' -ForEach @(
        @{ Rejection = 'reserved tag'; RejectionMessage = "##[error]avm test e2e failed: Native Bicep e2e rejects reserved tag 'Azure Local': protected whole-lifecycle locking is not implemented. No registry fallback is invoked." }
        @{ Rejection = 'management-group input'; RejectionMessage = '##[error]avm test e2e failed: Bicep e2e -ManagementGroupId must be a safe group name, not an ARM resource ID.' }
    ) {
        $script:logs[1] = $RejectionMessage
        $evidence = Get-HciRejectedConsumerEvidence @script:evidenceParameters
        $evidence.RunAttempt | Should -Be 1
        $evidence.AdmissionError | Should -BeExactly $RejectionMessage
    }

    It 'rejects <Case>' -ForEach @(
        @{ Case = 'an active run' }
        @{ Case = 'an old job attempt' }
        @{ Case = 'a different commit' }
        @{ Case = 'a submitted deployment' }
        @{ Case = 'a cleanup receipt' }
        @{ Case = 'an unrelated failure' }
        @{ Case = 'ambiguous admission errors' }
    ) {
        switch ($Case) {
            'an active run' { $script:run.status = 'in_progress' }
            'an old job attempt' { $script:run.run_attempt = 2 }
            'a different commit' { $script:run.head_sha = 'c' * 40 }
            'a submitted deployment' { $script:logs += 'Starting New-AzSubscriptionDeployment' }
            'a cleanup receipt' { $script:logs += 'Saved clean-up state for test' }
            'an unrelated failure' { $script:logs = @('Unrelated failure') }
            'ambiguous admission errors' {
                $script:logs += '##[error]avm test e2e failed: Bicep e2e -ManagementGroupId must be a safe group name, not an ARM resource ID.'
            }
        }
        { Get-HciRejectedConsumerEvidence @script:evidenceParameters } | Should -Throw
    }

    It 'accepts the exact unresolved module-version rejection only with confirmed missing cleanup state' {
        $script:logs[1] = $script:tokenRejection
        $script:logs += $script:missingCleanupState
        $evidence = Get-HciRejectedConsumerEvidence @script:evidenceParameters
        $evidence.AdmissionError | Should -BeExactly $script:tokenRejection
    }

    It 'rejects module-version recovery with <Case>' -ForEach @(
        @{ Case = 'no cleanup-state absence evidence' }
        @{ Case = 'a different test path' }
        @{ Case = 'another unresolved token' }
        @{ Case = 'a submitted deployment' }
        @{ Case = 'a saved cleanup state' }
        @{ Case = 'ambiguous admission errors' }
    ) {
        $script:logs[1] = $script:tokenRejection
        if ($Case -ne 'no cleanup-state absence evidence') { $script:logs += $script:missingCleanupState }
        switch ($Case) {
            'a different test path' { $script:logs[1] = $script:tokenRejection.Replace('/waf-aligned/', '/defaults/') }
            'another unresolved token' { $script:logs[1] = $script:tokenRejection.Replace('moduleVersion.', 'moduleVersion, unknown.') }
            'a submitted deployment' { $script:logs += 'Starting New-AzSubscriptionDeployment' }
            'a saved cleanup state' { $script:logs += 'Saved clean-up state for test' }
            'ambiguous admission errors' {
                $script:logs += '##[error]avm test e2e failed: Bicep e2e -ManagementGroupId must be a safe group name, not an ARM resource ID.'
            }
        }
        { Get-HciRejectedConsumerEvidence @script:evidenceParameters } | Should -Throw
    }
}
