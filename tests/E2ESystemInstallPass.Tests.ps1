# E2ESystemInstallPass.Tests.ps1
# Tests for e2e/Invoke-SystemInstallPass.ps1, the e2e-install-system job of
# .github/workflows/e2e-install.yml (work-order item 34): the run as SYSTEM, started through the RMM
# wrapper by a 32-bit Windows PowerShell from a scheduled task, as Endpoint Central would. The task
# handling needs Windows; the checks it applies afterwards read only what they are given and are
# tested here.

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    . (Join-Path $script:RepoRoot 'e2e/Invoke-SystemInstallPass.ps1')

    $script:Sha256 = 'AB' * 32
    $script:GoodWrapperLog = @(
        'winget-app-setup RMM wrapper (machine phase): running as NT AUTHORITY\SYSTEM, 64-bit process: True, PowerShell 5.1.26100.1.',
        'Started by a 32-bit PowerShell on 64-bit Windows, and relaunched in 64-bit Windows PowerShell through Sysnative.',
        "Installer checked (SHA256 $($script:Sha256)).",
        'The installer exited with 0. Its transcripts and last-run.json are in C:\ProgramData\winget-app-setup\logs.'
    ) -join "`r`n"

    # What windows-latest prints since work-order item 31: the framework is missing, the SYSTEM run
    # installs the pinned one, then Winget-AutoUpdate, and exits 0.
    $script:RuntimeInstalledLines = @(
        'Microsoft.WindowsAppRuntime.1.8 is missing; installing the pinned Windows App Runtime 1.8.12 (framework 8000.994.2142.0, X64) for all users first...',
        'Windows App Runtime: installed Microsoft.WindowsAppRuntime.1.8 8000.994.2142.0 (X64) for all users.'
    )
    $script:FrameworkMissing = 'NOT CONFIGURED - Microsoft.WindowsAppRuntime.1.8 is missing, and Winget-AutoUpdate would leave winget unusable without it.'

    function New-TestTranscript {
        param (
            [switch]$NotSystem,
            [string]$AutoUpdates = 'Configured (Winget-AutoUpdate v2.12.0).',
            [AllowEmptyCollection()][string[]]$RuntimeLines = $script:RuntimeInstalledLines,
            [AllowEmptyCollection()][string[]]$Deferred = @('Microsoft.WindowsTerminal')
        )
        $lines = @('Installer build: 1.0.0+5ea1f00d')
        if (-not $NotSystem) {
            $lines += 'Running as SYSTEM (for example from an RMM agent): installing for the whole PC only.'
        }
        $lines += $RuntimeLines
        $lines += @('Summary:', '', 'Status    Apps', '------    ----', 'Installed 7zip.7zip')
        if ($Deferred.Count -gt 0) {
            $lines += ('Deferred  {0}' -f ($Deferred -join ', '))
        }
        $lines += "Auto-updates: $AutoUpdates"
        [pscustomobject]@{ Name = 'install-20261005-060010.log'; Parsed = (ConvertFrom-InstallTranscript -Content ($lines -join "`n")) }
    }

    function New-TestRunRecord {
        param ($ExitCode = 0, $SummaryReached = $true, [object[]]$Deferred = @([pscustomobject]@{ id = 'Microsoft.WindowsTerminal'; status = 'Deferred'; reason = 'winget found no machine-wide installer for it' }))
        [pscustomobject]@{
            exitCode       = $ExitCode
            summaryReached = $SummaryReached
            apps           = @([pscustomobject]@{ id = '7zip.7zip'; status = 'Installed'; reason = $null }) + @($Deferred)
        }
    }

    function Get-TestResult {
        param ($TaskExitCode = 0, $Transcript = (New-TestTranscript), $WrapperLog = $script:GoodWrapperLog, $RunRecord = (New-TestRunRecord), [string[]]$NewEntries = @())
        Get-SystemInstallPassResult -TaskExitCode $TaskExitCode -Transcript $Transcript -WrapperLog $WrapperLog -RunRecord $RunRecord -NewSystemProfileEntries $NewEntries
    }

    function Get-Row {
        param ($Result, [string]$Assertion)
        $Result.Results | Where-Object Assertion -EQ $Assertion
    }
}

Describe 'Get-SystemInstallPassResult' {
    It 'Passes a SYSTEM run that relaunched in 64-bit, ran the checked installer as SYSTEM, installed the framework and Winget-AutoUpdate, and exited 0' {
        $result = Get-TestResult

        $result.StepExitCode | Should -Be 0
        @($result.Results | Where-Object Result -EQ 'FAIL') | Should -BeNullOrEmpty
        @($result.Results).Count | Should -Be 10
        (Get-Row $result 'last-run.json records the run').Detail | Should -Be 'exitCode 0, summaryReached True, deferred: Microsoft.WindowsTerminal'
        (Get-Row $result 'Auto-updates configured by the SYSTEM run').Detail | Should -Be 'install-20261005-060010.log: Auto-updates: Configured (Winget-AutoUpdate v2.12.0).'
        (Get-Row $result 'Windows App Runtime installed once, or already there').Detail | Should -Be 'install-20261005-060010.log: Windows App Runtime: installed Microsoft.WindowsAppRuntime.1.8 8000.994.2142.0 (X64) for all users.'
        (Get-Row $result 'Deferred apps recorded for the user phase').Detail | Should -Be 'deferred, each with its reason: Microsoft.WindowsTerminal (winget found no machine-wide installer for it)'
    }

    # Work-order item 31: the runner gets the framework now, so the leg checks what the other legs'
    # Assert-Install.ps1 checks: WAU set up, and the framework installed once.
    It 'Still accepts exit 8 for the missing framework when the installer could not try to install it' {
        $wrapper = $script:GoodWrapperLog -replace 'exited with 0', 'exited with 8'

        $result = Get-TestResult -TaskExitCode 8 -WrapperLog $wrapper -Transcript (New-TestTranscript -AutoUpdates $script:FrameworkMissing -RuntimeLines @('Windows App Runtime: NOT INSTALLED - installing it for all users needs administrator rights.')) -RunRecord (New-TestRunRecord -ExitCode 8)

        $result.StepExitCode | Should -Be 0
        (Get-Row $result 'Auto-updates configured by the SYSTEM run').Result | Should -Be 'PASS'
        (Get-Row $result 'Auto-updates configured by the SYSTEM run').Detail | Should -Match 'accepted: the framework is missing and the installer could not try to install it'
        (Get-Row $result 'Windows App Runtime installed once, or already there').Result | Should -Be 'PASS'
    }

    It 'Fails exit 8 when the framework install started and failed' {
        $wrapper = $script:GoodWrapperLog -replace 'exited with 0', 'exited with 8'
        $runtime = @($script:RuntimeInstalledLines[0], 'Windows App Runtime: NOT INSTALLED - Add-AppxProvisionedPackage failed (its error is above).')

        $result = Get-TestResult -TaskExitCode 8 -WrapperLog $wrapper -Transcript (New-TestTranscript -AutoUpdates $script:FrameworkMissing -RuntimeLines $runtime) -RunRecord (New-TestRunRecord -ExitCode 8)

        $result.StepExitCode | Should -Be 8
        (Get-Row $result 'Auto-updates configured by the SYSTEM run').Result | Should -Be 'FAIL'
        (Get-Row $result 'Windows App Runtime installed once, or already there').Result | Should -Be 'FAIL'
    }

    It 'Fails a run that reports no auto-updates set up, whatever its exit code' {
        $result = Get-TestResult -Transcript (New-TestTranscript -AutoUpdates 'UNHEALTHY - Winget-AutoUpdate is installed, but its scheduled task \WAU\Winget-AutoUpdate is disabled; apps will not update automatically (see above).')

        $result.StepExitCode | Should -Be 1
        (Get-Row $result 'Auto-updates configured by the SYSTEM run').Result | Should -Be 'FAIL'
    }

    It 'Fails a run that installed the framework twice, and passes one that found it there' {
        $twice = Get-TestResult -Transcript (New-TestTranscript -RuntimeLines @($script:RuntimeInstalledLines + $script:RuntimeInstalledLines))
        (Get-Row $twice 'Windows App Runtime installed once, or already there').Result | Should -Be 'FAIL'
        (Get-Row $twice 'Windows App Runtime installed once, or already there').Detail | Should -Be 'install-20261005-060010.log installed it 2 times in one run'
        $twice.StepExitCode | Should -Be 1

        $present = Get-TestResult -Transcript (New-TestTranscript -AutoUpdates 'Already present (v2.12.0).' -RuntimeLines @())
        (Get-Row $present 'Windows App Runtime installed once, or already there').Result | Should -Be 'PASS'
        $present.StepExitCode | Should -Be 0
    }

    # Work-order items 34 and 38: the user phase installs the Deferred entries of last-run.json by id.
    It 'Passes the per-user deferrals item 38 records, each with its own reason' {
        $deferred = @(
            [pscustomobject]@{ id = 'Contoso.UserSetting'; status = 'Deferred'; reason = (Get-AppDeferReasonText -DeferReason 'UserPhase') }
            [pscustomobject]@{ id = 'Contoso.UserApp'; status = 'Deferred'; reason = (Get-AppDeferReasonText -DeferReason 'UserScope') }
        )

        $result = Get-TestResult -Transcript (New-TestTranscript -Deferred @('Contoso.UserSetting', 'Contoso.UserApp')) -RunRecord (New-TestRunRecord -Deferred $deferred)

        (Get-Row $result 'Deferred apps recorded for the user phase').Result | Should -Be 'PASS'
        $result.StepExitCode | Should -Be 0
    }

    It 'Fails when a Deferred entry <Case>' -ForEach @(
        @{ Case = 'has no reason'; Entry = [pscustomobject]@{ id = 'Microsoft.WindowsTerminal'; status = 'Deferred'; reason = $null }; Detail = 'Microsoft.WindowsTerminal has no reason' }
        @{ Case = 'has no winget package id'; Entry = [pscustomobject]@{ id = 'not an id'; status = 'Deferred'; reason = 'x' }; Detail = "'not an id' is not a winget package id" }
    ) {
        $result = Get-TestResult -Transcript (New-TestTranscript -Deferred @($Entry.id)) -RunRecord (New-TestRunRecord -Deferred @($Entry))

        (Get-Row $result 'Deferred apps recorded for the user phase').Result | Should -Be 'FAIL'
        (Get-Row $result 'Deferred apps recorded for the user phase').Detail | Should -Match ([regex]::Escape($Detail))
        $result.StepExitCode | Should -Be 1
    }

    It 'Fails when the summary''s Deferred row and last-run.json disagree, and passes with nothing deferred' {
        $mismatch = Get-TestResult -Transcript (New-TestTranscript -Deferred @())
        (Get-Row $mismatch 'Deferred apps recorded for the user phase').Result | Should -Be 'FAIL'

        $none = Get-TestResult -Transcript (New-TestTranscript -Deferred @()) -RunRecord (New-TestRunRecord -Deferred @())
        (Get-Row $none 'Deferred apps recorded for the user phase').Detail | Should -Be 'nothing deferred'
        $none.StepExitCode | Should -Be 0
    }

    It 'Passes exit <Code>' -ForEach @(@{ Code = 0 }, @{ Code = 3010 }) {
        $wrapper = $script:GoodWrapperLog -replace 'exited with 0', "exited with $Code"

        (Get-TestResult -TaskExitCode $Code -WrapperLog $wrapper -RunRecord (New-TestRunRecord -ExitCode $Code)).StepExitCode | Should -Be 0
    }

    It 'Fails with the run''s own code when the exit code fails the pass policy (<Case>)' -ForEach @(
        @{ Case = 'winget unavailable'; Code = 2; AutoUpdates = 'NOT CONFIGURED - Microsoft.WindowsAppRuntime.1.8 is missing.' }
        @{ Case = '8 for another reason'; Code = 8; AutoUpdates = 'FAILED - Winget-AutoUpdate could not be installed.' }
    ) {
        $wrapper = $script:GoodWrapperLog -replace 'exited with 0', "exited with $Code"

        $result = Get-TestResult -TaskExitCode $Code -WrapperLog $wrapper -Transcript (New-TestTranscript -AutoUpdates $AutoUpdates) -RunRecord (New-TestRunRecord -ExitCode $Code)

        $result.StepExitCode | Should -Be $Code
        (Get-Row $result 'SYSTEM run exit code').Result | Should -Be 'FAIL'
    }

    It 'Tolerates exit 1 only while KNOWN_PLATFORM_INCOMPATIBLE lists apps, and only when every app the run left failed is on it' {
        # Two apps failed for good (Google.GoogleDrive, Klocman.BulkCrapUninstaller) in a run as SYSTEM.
        $content = "Running as SYSTEM (for example from an RMM agent): installing for the whole PC only.`n" + [string](Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'tests/fixtures/e2e/timeouts.txt'))
        $transcript = [pscustomobject]@{ Name = 'install-20261005-060010.log'; Parsed = (ConvertFrom-InstallTranscript -Content $content) }
        $wrapper = $script:GoodWrapperLog -replace 'exited with 0', 'exited with 1'
        # The fixture's summary defers nothing.
        $arguments = @{ TaskExitCode = 1; Transcript = $transcript; WrapperLog = $wrapper; RunRecord = (New-TestRunRecord -ExitCode 1 -Deferred @()) }

        $strict = Get-SystemInstallPassResult @arguments
        (Get-Row $strict 'SYSTEM run exit code').Result | Should -Be 'FAIL'
        $strict.StepExitCode | Should -Be 1

        $contained = Get-SystemInstallPassResult @arguments -KnownPlatformIncompatible 'Google.GoogleDrive, Klocman.BulkCrapUninstaller'
        (Get-Row $contained 'SYSTEM run exit code').Result | Should -Be 'PASS'
        $row = Get-Row $contained 'Failures are all known platform-incompatible apps'
        $row.Result | Should -Be 'PASS'
        $row.Detail | Should -BeLike 'install-20261005-060010.log: failed apps all skip-listed: Google.GoogleDrive, Klocman.BulkCrapUninstaller*'
        $contained.StepExitCode | Should -Be 0

        $leaked = Get-SystemInstallPassResult @arguments -KnownPlatformIncompatible 'Google.GoogleDrive'
        $row = Get-Row $leaked 'Failures are all known platform-incompatible apps'
        $row.Result | Should -Be 'FAIL'
        $row.Detail | Should -Be 'install-20261005-060010.log: apps outside -SkipApps failed: Klocman.BulkCrapUninstaller'
        $leaked.StepExitCode | Should -Be 1

        $noTranscript = Get-SystemInstallPassResult -TaskExitCode 1 -Transcript $null -WrapperLog $wrapper -RunRecord (New-TestRunRecord -ExitCode 1 -Deferred @()) -KnownPlatformIncompatible 'Google.GoogleDrive'
        (Get-Row $noTranscript 'Failures are all known platform-incompatible apps').Detail | Should -Be 'no transcript of the run, so its failures cannot be checked'
        $noTranscript.StepExitCode | Should -Be 1
    }

    It 'Fails, naming what landed there, when something was installed per-user into SYSTEM''s profile' {
        $entry = 'HKEY_USERS\S-1-5-18\Software\Microsoft\Windows\CurrentVersion\Uninstall\Contoso.UserOnly [Contoso User Only]'

        $result = Get-TestResult -NewEntries @($entry)

        $result.StepExitCode | Should -Be 1
        $row = Get-Row $result 'Nothing installed per-user into SYSTEM''s profile'
        $row.Result | Should -Be 'FAIL'
        $row.Detail | Should -Be "installed per-user for SYSTEM: $entry"
    }

    It 'Fails when <Case>' -ForEach @(
        @{ Case = 'the wrapper was not relaunched from a 32-bit PowerShell'; Remove = 'Started by a 32-bit'; Assertion = 'Wrapper relaunched in 64-bit Windows PowerShell' }
        @{ Case = 'the wrapper did not check the installer'; Remove = 'Installer checked'; Assertion = 'Wrapper checked the installer''s SHA256' }
        @{ Case = 'the wrapper did not report the installer''s exit code'; Remove = 'The installer exited with'; Assertion = 'Wrapper passed the exit code back unchanged' }
    ) {
        $wrapper = (@($script:GoodWrapperLog -split "`r`n") | Where-Object { -not $_.StartsWith($Remove) }) -join "`r`n"

        $result = Get-TestResult -WrapperLog $wrapper

        $result.StepExitCode | Should -Be 1
        (Get-Row $result $Assertion).Result | Should -Be 'FAIL'
    }

    It 'Fails when the task''s exit code is not the installer''s' {
        $wrapper = $script:GoodWrapperLog -replace 'exited with 0', 'exited with 8'
        $result = Get-TestResult -TaskExitCode 0 -WrapperLog $wrapper -RunRecord (New-TestRunRecord -ExitCode 0)

        (Get-Row $result 'Wrapper passed the exit code back unchanged').Detail | Should -Be 'the installer exited with 8, the task with 0'
        $result.StepExitCode | Should -Be 1
    }

    It 'Fails when the run did not run as SYSTEM, when last-run.json disagrees, and when there is no wrapper log or transcript' {
        (Get-Row (Get-TestResult -Transcript (New-TestTranscript -NotSystem)) 'Installer ran as SYSTEM').Result | Should -Be 'FAIL'
        (Get-Row (Get-TestResult -RunRecord (New-TestRunRecord -ExitCode 1)) 'last-run.json records the run').Result | Should -Be 'FAIL'
        (Get-Row (Get-TestResult -RunRecord (New-TestRunRecord -SummaryReached $false)) 'last-run.json records the run').Result | Should -Be 'FAIL'
        (Get-Row (Get-TestResult -RunRecord $null) 'last-run.json records the run').Detail | Should -Be 'no last-run.json'

        $nothing = Get-TestResult -TaskExitCode 0 -Transcript $null -WrapperLog $null -RunRecord $null
        (Get-Row $nothing 'Wrapper relaunched in 64-bit Windows PowerShell').Detail | Should -Be 'no wrapper log (install-<time>-rmm.log) from this run'
        (Get-Row $nothing 'Installer ran as SYSTEM').Detail | Should -Be 'no transcript of the run'
        $nothing.StepExitCode | Should -Be 1
    }

    It 'Fails when the task never finished' {
        $result = Get-TestResult -TaskExitCode $null

        (Get-Row $result 'SYSTEM run exit code').Detail | Should -Be 'the scheduled task did not finish'
        $result.StepExitCode | Should -Be 1
    }
}

Describe 'The SYSTEM pass helpers' {
    It 'Reads LastTaskResult <Result> as exit code <ExitCode>' -ForEach @(
        @{ Result = 0; ExitCode = 0 }
        @{ Result = 8; ExitCode = 8 }
        @{ Result = 3010; ExitCode = 3010 }
        @{ Result = 4294967295; ExitCode = -1 }
        @{ Result = 2316632080; ExitCode = -1978335216 }
    ) {
        ConvertTo-TaskExitCode -LastTaskResult $Result | Should -Be $ExitCode
    }

    It 'Builds the task''s arguments: the wrapper with the checkout''s installer and its SHA256' {
        Get-SystemPassTaskArgument -WrapperPath 'D:\a\repo\rmm\Invoke-WingetAppSetup.ps1' -InstallerPath 'D:\a\repo\winget-app-install.ps1' -InstallerSha256 $script:Sha256 |
            Should -Be "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ""D:\a\repo\rmm\Invoke-WingetAppSetup.ps1"" -InstallerPath ""D:\a\repo\winget-app-install.ps1"" -InstallerSha256 $($script:Sha256)"
    }

    It 'Lists what is in SYSTEM''s Programs folders, and reports only what appeared' {
        $programs = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path (Join-Path $programs 'Existing') -Force
        $before = Get-SystemProfileInstallEntry -RegistryPath @('Registry::HKEY_USERS\S-1-5-18\Software\Contoso\NoSuchKey') -FolderPath @($programs, (Join-Path $TestDrive 'missing'))
        $null = New-Item -ItemType Directory -Path (Join-Path $programs 'Contoso.UserOnly')

        $after = Get-SystemProfileInstallEntry -RegistryPath @() -FolderPath @($programs)

        @($before) | Should -Be @((Join-Path $programs 'Existing'))
        Compare-SystemProfileInstallEntry -Before $before -After $after | Should -Be @((Join-Path $programs 'Contoso.UserOnly'))
        Compare-SystemProfileInstallEntry -Before $after -After $after | Should -BeNullOrEmpty
    }
}

Describe 'e2e/Invoke-SystemInstallPass.ps1 wiring' {
    It 'Keeps its own parameters apart from the ones dot-sourcing e2e/Invoke-InstallPass.ps1 sets' {
        # Dot-sourcing a script binds its param block in the caller's scope: a shared name would be
        # reset to Invoke-InstallPass.ps1's default before this script used it.
        $own = @([System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'e2e/Invoke-SystemInstallPass.ps1'), [ref]$null, [ref]$null).ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $dotSourced = @([System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'e2e/Invoke-InstallPass.ps1'), [ref]$null, [ref]$null).ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })

        $own | Should -Contain 'CheckoutInstallerPath'
        @($own | Where-Object { $dotSourced -contains $_ }) | Should -BeNullOrEmpty
    }

    It 'Applies the workflow''s KNOWN_PLATFORM_INCOMPATIBLE, as the other legs do' {
        $script = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'e2e/Invoke-SystemInstallPass.ps1')

        $script | Should -Match 'Get-SystemInstallPassResult [^\r\n]*-KnownPlatformIncompatible "\$env:KNOWN_PLATFORM_INCOMPATIBLE"'
    }

    It 'Is run by the e2e-install-system job, which also watches rmm/ for pull requests' {
        $workflow = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot '.github/workflows/e2e-install.yml')

        $workflow | Should -Match '(?m)^  e2e-install-system:'
        $workflow | Should -Match 'Invoke-SystemInstallPass\.ps1'
        $workflow | Should -Match "pattern='\^\(WingetAppSetup/\|build/\|e2e/\|rmm/\)"
        $workflow | Should -Match 'needs: \[e2e-install, e2e-install-windows-powershell, e2e-install-arm64, e2e-install-system, e2e-install-system-winget-client, e2e-install-system-arm64\]'
    }
}

# wgt-gq8.45: the other legs check each catalog app with winget list; the SYSTEM leg checks each
# one's entry in last-run.json. tests/fixtures/e2e/system-last-run.json is a sample record of that
# run on windows-latest, built with New-AppRunRecord and New-InstallerRunRecord and written as
# Save-InstallerRunRecord writes it.
Describe 'What the catalog expects of a run as SYSTEM' {
    BeforeAll {
        $script:RemovalScriptPath = Join-Path $script:RepoRoot 'e2e/Remove-PreinstalledApps.ps1'

        function Get-ExpectationById {
            param ([hashtable[]]$Catalog = @(Get-DefaultAppCatalog))
            $verdicts = Get-SystemRunApplicability -Catalog $Catalog
            $byId = @{}
            foreach ($expectation in (Get-SystemPassAppExpectation -Catalog $Catalog -Applicability $verdicts -RemovedApps (Get-PreinstalledAppRemovalList -ScriptPath $script:RemovalScriptPath))) {
                $byId[$expectation.Id] = $expectation
            }
            return $byId
        }
    }

    BeforeEach {
        # windows-latest: x64, not Dell. Windows Terminal hosting this session would make its entry
        # not apply for an interactive run; a run as SYSTEM has no Terminal session.
        Mock Get-OSArchitecture { 'X64' }
        Mock Get-ComputerManufacturer { 'Microsoft Corporation' }
        Mock Test-WindowsTerminalHostsCurrentSession { $true }
    }

    It 'Reads the apps the job uninstalls first from e2e/Remove-PreinstalledApps.ps1''s defaults' {
        Get-PreinstalledAppRemovalList -ScriptPath $script:RemovalScriptPath | Should -Be @('Google.Chrome.EXE', '7zip.7zip', 'Git.Git')
    }

    It 'Throws when the removal script has no -PackageId default' {
        $path = Join-Path $TestDrive 'NoDefault.ps1'
        Set-Content -LiteralPath $path -Value 'param ([string[]]$PackageId)'

        { Get-PreinstalledAppRemovalList -ScriptPath $path } | Should -Throw '*has no default value for -PackageId*'
    }

    It 'Evaluates Windows Terminal''s condition as SYSTEM, where it applies even when Windows Terminal hosts this session' {
        $terminal = Get-DefaultAppCatalog | Where-Object { $_.name -eq 'Microsoft.WindowsTerminal' }
        # A local stand-in, not a Mock: Pester's mock would take precedence over the one
        # Get-SystemRunApplicability defines, which is the mechanism under test.
        function Test-IsSystemAccount { return $false }

        Test-AppApplicability -App $terminal | Should -BeFalse
        (Get-SystemRunApplicability -Catalog @($terminal))['Microsoft.WindowsTerminal'] | Should -BeTrue
        Test-AppApplicability -App $terminal | Should -BeFalse
    }

    It 'Evaluates the conditions in the imported module''s session state, where they are bound, without changing the module' {
        $probe = Join-Path $TestDrive 'Probe-SystemRunApplicability.ps1'
        $lines = @(
            '$ErrorActionPreference = ''Stop'''
            ('$module = Import-Module -Name ''{0}'' -Force -PassThru' -f (Join-Path $script:RepoRoot 'WingetAppSetup/WingetAppSetup.psd1').Replace("'", "''"))
            ('. ''{0}''' -f (Join-Path $script:RepoRoot 'e2e/Invoke-SystemInstallPass.ps1').Replace("'", "''"))
            '& $module { function script:Test-IsSystemAccount { $false }; function script:Test-WindowsTerminalHostsCurrentSession { $true }; function script:Get-OSArchitecture { ''X64'' }; function script:Get-ComputerManufacturer { ''Dell Inc.'' } }'
            '$catalog = @(Get-DefaultAppCatalog)'
            '$terminal = $catalog | Where-Object { $_.name -eq ''Microsoft.WindowsTerminal'' }'
            '$before = Test-AppApplicability -App $terminal'
            '$verdicts = Get-SystemRunApplicability -Catalog $catalog -Module $module'
            '$after = Test-AppApplicability -App $terminal'
            '[pscustomobject]@{ Before = $before; System = $verdicts[''Microsoft.WindowsTerminal'']; After = $after; Dell = $verdicts[''Dell.CommandUpdate.Universal'']; Reader32 = $verdicts[''Adobe.Acrobat.Reader.32-bit''] } | ConvertTo-Json -Compress'
        )
        Set-Content -LiteralPath $probe -Value $lines

        $output = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $probe 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($output | Out-String)
        $verdict = ConvertFrom-Json -InputObject ([string]($output | Select-Object -Last 1))

        $verdict.Before | Should -BeFalse
        $verdict.System | Should -BeTrue
        $verdict.After | Should -BeFalse
        $verdict.Dell | Should -BeTrue
        $verdict.Reader32 | Should -BeFalse
    }

    It 'Expects every app on windows-latest, as SYSTEM: Installed or already there, the removed apps Installed, the ARM64 Reader and Dell Command Update not applicable' {
        $byId = Get-ExpectationById

        @($byId.Keys).Count | Should -Be @(Get-DefaultAppCatalog).Count
        @($byId.Values | Where-Object { $_.Expected -eq 'Installed' } | ForEach-Object { $_.Id } | Sort-Object) | Should -Be @('7zip.7zip', 'Adobe.Acrobat.Reader.64-bit', 'Git.Git', 'GlavSoft.TightVNC', 'Google.Chrome.EXE', 'Google.GoogleDrive', 'Klocman.BulkCrapUninstaller', 'Microsoft.PowerShell', 'Microsoft.WindowsTerminal')
        @($byId.Values | Where-Object { $_.MustInstall } | ForEach-Object { $_.Id } | Sort-Object) | Should -Be @('7zip.7zip', 'Git.Git', 'Google.Chrome.EXE')
        $byId['Dell.CommandUpdate.Universal'].Expected | Should -Be 'NotApplicable'
        $byId['Dell.CommandUpdate.Universal'].Reason | Should -Be 'not applicable: Dell hardware with x64 Windows only; winget has no ARM64 installer for it'
        $byId['Adobe.Acrobat.Reader.32-bit'].Reason | Should -Be 'not applicable: ARM64 and 32-bit Windows only; x64 PCs get the 64-bit Reader'
        # A run as SYSTEM checks an MSIX app by its provisioning, not with winget list.
        $byId['Microsoft.WindowsTerminal'].AlreadyPresentReasons | Should -Be @('already provisioned for every user on this PC')
        $byId['Microsoft.PowerShell'].AlreadyPresentReasons | Should -Be @('already installed')
    }

    It 'Follows the catalog''s conditions on another PC: ARM64 Dell' {
        Mock Get-OSArchitecture { 'Arm64' }
        Mock Get-ComputerManufacturer { 'Dell Inc.' }

        $byId = Get-ExpectationById

        $byId['Adobe.Acrobat.Reader.64-bit'].Expected | Should -Be 'NotApplicable'
        $byId['Adobe.Acrobat.Reader.64-bit'].Reason | Should -Be 'not applicable: its only installer is x64, and Adobe supports only the 32-bit Reader on ARM64 Windows'
        $byId['Adobe.Acrobat.Reader.32-bit'].Expected | Should -Be 'Installed'
        # Dell Command Update is x64-only in winget (wgt-gq8.44), so even a Dell PC skips it on ARM64.
        $byId['Dell.CommandUpdate.Universal'].Expected | Should -Be 'NotApplicable'
        $byId['Dell.CommandUpdate.Universal'].Reason | Should -Be 'not applicable: Dell hardware with x64 Windows only; winget has no ARM64 installer for it'
    }

    It 'Expects per-user work Deferred with its reason, an app that does not apply Skipped first, and fails open without a verdict' {
        $catalog = @(
            @{ name = 'Contoso.UserApp'; scope = 'user' }
            @{ name = 'Contoso.UserSetting'; userPhase = $true }
            @{ name = 'Contoso.Elsewhere'; userPhase = $true; condition = { $false }; conditionDescription = 'never here' }
            @{ name = 'Contoso.NoVerdict' }
        )
        $verdicts = @{ 'Contoso.UserApp' = $true; 'Contoso.UserSetting' = $true; 'Contoso.Elsewhere' = $false }

        $expectations = @(Get-SystemPassAppExpectation -Catalog $catalog -Applicability $verdicts)

        $expectations[0].Expected | Should -Be 'Deferred'
        $expectations[0].Reason | Should -Be (Get-AppDeferReasonText -DeferReason 'UserScope')
        $expectations[1].Expected | Should -Be 'Deferred'
        $expectations[1].Reason | Should -Be (Get-AppDeferReasonText -DeferReason 'UserPhase')
        $expectations[2].Expected | Should -Be 'NotApplicable'
        $expectations[2].Reason | Should -Be 'not applicable: never here'
        $expectations[3].Expected | Should -Be 'Installed'
        $expectations[3].MustInstall | Should -BeFalse
    }

    It 'Matches the reasons the installer records: <Text>' -ForEach @(
        @{ Text = '$skipReason = ''already installed''' }
        @{ Text = '$skipReason = ''already provisioned for every user on this PC''' }
        @{ Text = 'New-AppRunRecord -Id $app.name -Status ''Skipped'' -Reason $skipReason' }
        @{ Text = '$skipReason = "not applicable: $conditionText"' }
        @{ Text = 'New-AppRunRecord -Id $app.name -Status ''Deferred'' -Reason $deferText' }
    ) {
        Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'WingetAppSetup/Public/Install.ps1') | Should -Match ([regex]::Escape($Text))
    }
}

Describe 'Get-SystemInstallPassResult: each catalog app in last-run.json' {
    BeforeAll {
        $script:SystemRecordPath = Join-Path $script:RepoRoot 'tests/fixtures/e2e/system-last-run.json'

        function Get-FixtureRecord {
            return (Read-SystemPassRunRecord -Path $script:SystemRecordPath).Record
        }

        function Get-WindowsLatestExpectation {
            $catalog = @(Get-DefaultAppCatalog)
            return @(Get-SystemPassAppExpectation -Catalog $catalog -Applicability (Get-SystemRunApplicability -Catalog $catalog) -RemovedApps (Get-PreinstalledAppRemovalList -ScriptPath (Join-Path $script:RepoRoot 'e2e/Remove-PreinstalledApps.ps1')))
        }

        function Get-AppCheckResult {
            param ($RunRecord, [string]$RunRecordProblem, [string]$KnownPlatformIncompatible = '', [switch]$NoExpectation, [string]$AppExpectationProblem)
            # The summary's Deferred row agrees with the record, as in a real run.
            $deferredIds = @()
            if ($null -ne $RunRecord -and $null -ne $RunRecord.PSObject.Properties['apps']) {
                $deferredIds = @($RunRecord.apps | Where-Object { $_.status -eq 'Deferred' } | ForEach-Object { $_.id })
            }
            $arguments = @{
                TaskExitCode              = 0
                Transcript                = (New-TestTranscript -Deferred $deferredIds)
                WrapperLog                = $script:GoodWrapperLog
                RunRecord                 = $RunRecord
                RunRecordProblem          = $RunRecordProblem
                KnownPlatformIncompatible = $KnownPlatformIncompatible
            }
            if ($AppExpectationProblem) {
                $arguments.AppExpectationProblem = $AppExpectationProblem
            }
            elseif (-not $NoExpectation) {
                $arguments.AppExpectation = Get-WindowsLatestExpectation
            }
            return (Get-SystemInstallPassResult @arguments)
        }

        function Get-FailedAssertion {
            param ($Result)
            return @($Result.Results | Where-Object Result -EQ 'FAIL' | ForEach-Object { $_.Assertion })
        }
    }

    BeforeEach {
        Mock Get-OSArchitecture { 'X64' }
        Mock Get-ComputerManufacturer { 'Microsoft Corporation' }
        Mock Test-WindowsTerminalHostsCurrentSession { $true }
    }

    It 'Has the shape New-InstallerRunRecord and New-AppRunRecord give last-run.json' {
        $record = Get-FixtureRecord
        $built = New-InstallerRunRecord -ExitCode 0 -Apps @(New-AppRunRecord -Id '7zip.7zip' -Status 'Installed')

        @($record.PSObject.Properties.Name) | Should -Be @($built.Keys)
        $record.schemaVersion | Should -Be $built.schemaVersion
        foreach ($entry in $record.apps) {
            @($entry.PSObject.Properties.Name) | Should -Be @($built.apps[0].Keys)
        }
        @($record.apps | ForEach-Object { $_.id }) | Should -Be @(Get-DefaultAppCatalog | ForEach-Object { $_.name })
    }

    It 'Passes the record of a SYSTEM run on windows-latest, with one row per catalog app' {
        $result = Get-AppCheckResult -RunRecord (Get-FixtureRecord)

        Get-FailedAssertion $result | Should -BeNullOrEmpty
        $result.StepExitCode | Should -Be 0
        @($result.Results).Count | Should -Be (10 + 1 + @(Get-DefaultAppCatalog).Count)
        (Get-Row $result 'last-run.json lists the catalog''s apps').Detail | Should -Be 'schemaVersion 1, 11 entries for the catalog''s 11 apps'
        (Get-Row $result 'App installed: Google.Chrome.EXE').Detail | Should -Be 'last-run.json: Installed'
        (Get-Row $result 'App installed: GlavSoft.TightVNC').Detail | Should -Be 'last-run.json: Installed, post-install NotConfigured'
        (Get-Row $result 'App installed: Microsoft.PowerShell').Detail | Should -Be 'last-run.json: Skipped (already installed)'
        (Get-Row $result 'App installed: Microsoft.WindowsTerminal').Detail | Should -Be 'last-run.json: Skipped (already provisioned for every user on this PC)'
        (Get-Row $result 'Not-applicable skip recorded: Dell.CommandUpdate.Universal').Detail | Should -Be 'last-run.json: Skipped (not applicable: Dell hardware with x64 Windows only; winget has no ARM64 installer for it)'
        (Get-Row $result 'Not-applicable skip recorded: Adobe.Acrobat.Reader.32-bit').Result | Should -Be 'PASS'
    }

    It 'Notes a restart and a non-zero install code on an installed app' {
        $record = Get-FixtureRecord
        $entry = $record.apps | Where-Object id -EQ 'Git.Git'
        $entry.code = 3010
        $entry.codeHex = '0x00000BC2'
        $entry.restartRequired = $true

        $result = Get-AppCheckResult -RunRecord $record

        (Get-Row $result 'App installed: Git.Git').Detail | Should -Be 'last-run.json: Installed, code 0x00000BC2, restart required'
        $result.StepExitCode | Should -Be 0
    }

    It 'Fails <Case>' -ForEach @(
        @{ Case = 'an app with no entry'; Change = { param ($r) $r.apps = @($r.apps | Where-Object id -NE 'Google.GoogleDrive') }; Assertion = 'App installed: Google.GoogleDrive'; Detail = 'no entry in last-run.json' }
        @{ Case = 'a Failed app'; Change = { param ($r) $e = $r.apps | Where-Object id -EQ 'Klocman.BulkCrapUninstaller'; $e.status = 'Failed'; $e.reason = 'winget install exited 0x8A15002B' }; Assertion = 'App installed: Klocman.BulkCrapUninstaller'; Detail = 'last-run.json: Failed (winget install exited 0x8A15002B)' }
        @{ Case = 'a Deferred machine-wide app'; Change = { param ($r) $e = $r.apps | Where-Object id -EQ 'Adobe.Acrobat.Reader.64-bit'; $e.status = 'Deferred'; $e.reason = 'winget found no machine-wide installer for it' }; Assertion = 'App installed: Adobe.Acrobat.Reader.64-bit'; Detail = 'last-run.json: Deferred (winget found no machine-wide installer for it); its catalog entry is not per-user, so the run as SYSTEM had to install it for the whole PC' }
        @{ Case = 'an app the job removed first that the run only skipped'; Change = { param ($r) $e = $r.apps | Where-Object id -EQ 'Google.Chrome.EXE'; $e.status = 'Skipped'; $e.reason = 'already installed' }; Assertion = 'App installed: Google.Chrome.EXE'; Detail = 'last-run.json: Skipped (already installed); the job uninstalled it before the run (e2e/Remove-PreinstalledApps.ps1), so the run had to install it: see that step''s warnings' }
        @{ Case = 'Windows Terminal skipped as not applicable, although it applies as SYSTEM'; Change = { param ($r) $e = $r.apps | Where-Object id -EQ 'Microsoft.WindowsTerminal'; $e.reason = 'not applicable: winget cannot self-update Windows Terminal from a session Windows Terminal itself is hosting (issue #271)' }; Assertion = 'App installed: Microsoft.WindowsTerminal'; Detail = '; it applies to this PC as SYSTEM, so expected Installed, or Skipped (already provisioned for every user on this PC)' }
        @{ Case = 'an MSIX app skipped by winget list, not by its provisioning'; Change = { param ($r) ($r.apps | Where-Object id -EQ 'Microsoft.WindowsTerminal').reason = 'already installed' }; Assertion = 'App installed: Microsoft.WindowsTerminal'; Detail = 'last-run.json: Skipped (already installed); it applies to this PC as SYSTEM' }
        @{ Case = 'an app that does not apply but was installed'; Change = { param ($r) $e = $r.apps | Where-Object id -EQ 'Dell.CommandUpdate.Universal'; $e.status = 'Installed'; $e.reason = $null }; Assertion = 'Not-applicable skip recorded: Dell.CommandUpdate.Universal'; Detail = 'last-run.json: Installed; expected Skipped (not applicable: Dell hardware with x64 Windows only; winget has no ARM64 installer for it)' }
        @{ Case = 'an app that does not apply, skipped for another reason'; Change = { param ($r) ($r.apps | Where-Object id -EQ 'Adobe.Acrobat.Reader.32-bit').reason = 'already installed' }; Assertion = 'Not-applicable skip recorded: Adobe.Acrobat.Reader.32-bit'; Detail = 'last-run.json: Skipped (already installed); expected Skipped (not applicable: ARM64 and 32-bit Windows only; x64 PCs get the 64-bit Reader)' }
        @{ Case = 'an app recorded twice'; Change = { param ($r) $r.apps = @($r.apps) + @($r.apps | Where-Object id -EQ '7zip.7zip') }; Assertion = 'App installed: 7zip.7zip'; Detail = '2 entries in last-run.json: Installed; Installed' }
    ) {
        $record = Get-FixtureRecord
        & $Change $record

        $result = Get-AppCheckResult -RunRecord $record

        Get-FailedAssertion $result | Should -Be @($Assertion)
        (Get-Row $result $Assertion).Detail | Should -BeLike "*$Detail*"
        $result.StepExitCode | Should -Be 1
    }

    It 'Fails an entry for an app the catalog does not have, and checks every catalog app still' {
        $record = Get-FixtureRecord
        $record.apps = @($record.apps) + @([pscustomobject]@{ id = 'Contoso.Extra'; status = 'Installed'; reason = $null })

        $result = Get-AppCheckResult -RunRecord $record

        Get-FailedAssertion $result | Should -Be @('last-run.json lists the catalog''s apps')
        (Get-Row $result 'last-run.json lists the catalog''s apps').Detail | Should -Be 'entries for apps the catalog does not have: Contoso.Extra'
        $result.StepExitCode | Should -Be 1
    }

    It 'Fails with one row, and no per-app rows, when last-run.json <Case>' -ForEach @(
        @{ Case = 'is another schema version'; Change = { param ($r) $r.schemaVersion = 2 }; Detail = 'schemaVersion ''2'', not 1, the record New-InstallerRunRecord writes and this check reads' }
        @{ Case = 'has no apps list'; Change = { param ($r) $r.PSObject.Properties.Remove('apps') }; Detail = 'the record has no apps list' }
    ) {
        $record = Get-FixtureRecord
        & $Change $record

        $result = Get-AppCheckResult -RunRecord $record

        Get-FailedAssertion $result | Should -Be @('last-run.json lists the catalog''s apps')
        (Get-Row $result 'last-run.json lists the catalog''s apps').Detail | Should -Be $Detail
        @($result.Results | Where-Object { $_.Assertion -like 'App installed: *' -or $_.Assertion -like 'Not-applicable skip recorded: *' }) | Should -BeNullOrEmpty
        $result.StepExitCode | Should -Be 1
    }

    It 'Fails, saying why, when last-run.json <Case>' -ForEach @(
        @{ Case = 'is cut off'; Content = '{ "schemaVersion": 1, "apps": [ { "id": "7zip.7zip"'; Detail = 'could not read *' }
        @{ Case = 'is empty'; Content = ''; Detail = '* is empty' }
        @{ Case = 'is missing'; Content = $null; Detail = 'no last-run.json at *' }
    ) {
        $path = Join-Path $TestDrive ('last-run-{0}.json' -f [guid]::NewGuid().ToString('N'))
        if ($null -ne $Content) {
            [System.IO.File]::WriteAllText($path, $Content)
        }
        $read = Read-SystemPassRunRecord -Path $path

        $result = Get-AppCheckResult -RunRecord $read.Record -RunRecordProblem $read.Problem

        $read.Record | Should -BeNullOrEmpty
        $read.Problem | Should -BeLike $Detail
        (Get-Row $result 'last-run.json lists the catalog''s apps').Detail | Should -Be $read.Problem
        (Get-Row $result 'last-run.json records the run').Detail | Should -Be $read.Problem
        $result.StepExitCode | Should -Be 1
    }

    It 'Reads the sample record' {
        $read = Read-SystemPassRunRecord -Path $script:SystemRecordPath

        $read.Problem | Should -BeNullOrEmpty
        $read.Record.exitCode | Should -Be 0
    }

    It 'Fails when the catalog could not be read' {
        $result = Get-AppCheckResult -RunRecord (Get-FixtureRecord) -AppExpectationProblem 'could not work out what the catalog expects: boom'

        Get-FailedAssertion $result | Should -Be @('last-run.json lists the catalog''s apps')
        (Get-Row $result 'last-run.json lists the catalog''s apps').Detail | Should -Be 'could not work out what the catalog expects: boom'
        $result.StepExitCode | Should -Be 1
    }

    It 'Leaves out an app on KNOWN_PLATFORM_INCOMPATIBLE, and says so' {
        $record = Get-FixtureRecord
        ($record.apps | Where-Object id -EQ 'Google.GoogleDrive').status = 'Failed'

        $result = Get-AppCheckResult -RunRecord $record -KnownPlatformIncompatible 'Google.GoogleDrive'

        Get-FailedAssertion $result | Should -BeNullOrEmpty
        Get-Row $result 'App installed: Google.GoogleDrive' | Should -BeNullOrEmpty
        (Get-Row $result 'last-run.json lists the catalog''s apps').Detail | Should -Be 'schemaVersion 1, 11 entries for the catalog''s 11 apps; not checked (KNOWN_PLATFORM_INCOMPATIBLE): Google.GoogleDrive'
    }

    It 'Passes per-user work recorded as Deferred with its reason, and fails it installed' {
        $catalog = @(@{ name = 'Contoso.UserSetting'; userPhase = $true })
        $expectation = @(Get-SystemPassAppExpectation -Catalog $catalog -Applicability @{ 'Contoso.UserSetting' = $true })
        $deferred = [pscustomobject]@{ schemaVersion = 1; apps = @([pscustomobject]@{ id = 'Contoso.UserSetting'; status = 'Deferred'; reason = (Get-AppDeferReasonText -DeferReason 'UserPhase') }) }
        $installed = [pscustomobject]@{ schemaVersion = 1; apps = @([pscustomobject]@{ id = 'Contoso.UserSetting'; status = 'Installed'; reason = $null }) }

        $pass = @(Get-SystemPassAppResult -RunRecord $deferred -AppExpectation $expectation)
        $fail = @(Get-SystemPassAppResult -RunRecord $installed -AppExpectation $expectation)

        $pass[1].Assertion | Should -Be 'Deferred to the user phase: Contoso.UserSetting'
        $pass[1].Result | Should -Be 'PASS'
        $fail[1].Result | Should -Be 'FAIL'
        $fail[1].Detail | Should -Be ('last-run.json: Installed; expected Deferred ({0})' -f (Get-AppDeferReasonText -DeferReason 'UserPhase'))
    }

    It 'Adds no per-app rows when given no expectations (the other checks'' tests)' {
        @((Get-AppCheckResult -RunRecord (Get-FixtureRecord) -NoExpectation).Results).Count | Should -Be 10
    }
}

Describe 'e2e/Invoke-SystemInstallPass.ps1 per-app wiring' {
    It 'Works out the expectations from the checkout''s module before the run, as SYSTEM, and passes them and the record''s problem on' {
        $script = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'e2e/Invoke-SystemInstallPass.ps1')
        $main = $script.Substring($script.IndexOf('if ($MyInvocation.InvocationName -ne ''.'')'))

        $main | Should -Match 'Import-Module \(Join-Path \$repositoryRoot ''WingetAppSetup\\WingetAppSetup\.psd1''\)[^\r\n]*-PassThru'
        $main | Should -Match 'Get-SystemRunApplicability -Catalog \$catalog -Module \$wingetAppSetupModule'
        $main | Should -Match 'Get-PreinstalledAppRemovalList -ScriptPath \(Join-Path \$PSScriptRoot ''Remove-PreinstalledApps\.ps1''\)'
        $main | Should -Match 'Get-SystemInstallPassResult [^\r\n]*-RunRecordProblem \$runRecordRead\.Problem[^\r\n]*-AppExpectation \$appExpectation -AppExpectationProblem \$appExpectationProblem'
        $main.IndexOf('Invoke-SystemPassTask') | Should -BeGreaterThan 0
        $main.IndexOf('Get-SystemPassAppExpectation') | Should -BeLessThan $main.IndexOf('Invoke-SystemPassTask')
    }

    It 'Runs e2e/Remove-PreinstalledApps.ps1 in every SYSTEM job with its default apps, writing the record the install step reads (wgt-gq8.53)' {
        $workflow = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot '.github/workflows/e2e-install.yml')
        $start = $workflow.IndexOf("`n  e2e-install-system:")
        $jobs = $workflow.Substring($start, $workflow.IndexOf("`n  report-failure:") - $start)

        $removals = [regex]::Matches($jobs, '(?m)^\s+& \.\\e2e\\Remove-PreinstalledApps\.ps1(?<args>.*)$')
        $removals.Count | Should -Be 3
        foreach ($removal in $removals) {
            $removal.Groups['args'].Value | Should -Match "^ -ResultPath \(Join-Path \`$env:RUNNER_TEMP 'e2e-diagnostics\\preinstalled-apps\.json'\)\s*$"
        }
        $passes = [regex]::Matches($jobs, "(?m)^.*(Invoke-SystemInstallPass\.ps1|'-PreparationResultPath').*$")
        @($passes | Where-Object { $_.Value -match "-PreparationResultPath', \(Join-Path \`$diagnosticsDir 'preinstalled-apps\.json'\)|-PreparationResultPath \(Join-Path \`$diagnosticsDir 'preinstalled-apps\.json'\)" }).Count | Should -Be 3
    }
}

# wgt-gq8.42: the e2e-install-system-winget-client job runs the SYSTEM pass twice with
# -SystemInstallEngine WinGetClient, and fails unless the module did the installs.
Describe 'The SYSTEM pass with the Microsoft.WinGet.Client engine' {
    BeforeAll {
        $script:Pin = Get-WingetClientModulePin
        $script:EngineWrapperLog = $script:GoodWrapperLog + "`r`nInstall engine requested: WinGetClient (WINGET_APP_SETUP_SYSTEM_ENGINE, read by installer builds that support it)."

        function Get-EngineFixtureTranscript {
            param ([string]$Name = 'system-winget-client-transcript')
            $text = [string](Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot "tests/fixtures/e2e/$Name.txt"))
            [pscustomobject]@{ Name = 'install-20261006-061430.log'; Parsed = (ConvertFrom-InstallTranscript -Content $text) }
        }

        function Get-EngineFixtureRecord {
            (Read-SystemPassRunRecord -Path (Join-Path $script:RepoRoot 'tests/fixtures/e2e/system-winget-client-last-run.json')).Record
        }

        function Get-EngineExpectation {
            param ([switch]$AlreadyPresent)
            $catalog = @(Get-DefaultAppCatalog)
            @(Get-SystemPassAppExpectation -Catalog $catalog -Applicability (Get-SystemRunApplicability -Catalog $catalog) -RemovedApps (Get-PreinstalledAppRemovalList -ScriptPath (Join-Path $script:RepoRoot 'e2e/Remove-PreinstalledApps.ps1')) -AlreadyPresent:$AlreadyPresent)
        }

        function Get-EngineRows {
            param ($WrapperLog = $script:EngineWrapperLog, $Transcript = (Get-EngineFixtureTranscript), $RunRecord = (Get-EngineFixtureRecord), [int]$PassNumber = 1, $Expectation = (Get-EngineExpectation))
            @(Get-SystemPassEngineResult -WrapperLog $WrapperLog -Transcript $Transcript -RunRecord $RunRecord -Pin $script:Pin -AppExpectation $Expectation -PassNumber $PassNumber)
        }
    }

    BeforeEach {
        Mock Get-OSArchitecture { 'X64' }
        Mock Get-ComputerManufacturer { 'Microsoft Corporation' }
        Mock Test-WindowsTerminalHostsCurrentSession { $true }
    }

    It 'Builds the task''s arguments with the engine request, and without it as before' {
        Get-SystemPassTaskArgument -WrapperPath 'D:\a\rmm\Invoke-WingetAppSetup.ps1' -InstallerPath 'D:\a\winget-app-install.ps1' -InstallerSha256 $script:Sha256 -SystemInstallEngine 'WinGetClient' |
            Should -Be "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ""D:\a\rmm\Invoke-WingetAppSetup.ps1"" -InstallerPath ""D:\a\winget-app-install.ps1"" -InstallerSha256 $($script:Sha256) -SystemInstallEngine WinGetClient"
        Get-SystemPassTaskArgument -WrapperPath 'D:\a\rmm\Invoke-WingetAppSetup.ps1' -InstallerPath 'D:\a\winget-app-install.ps1' -InstallerSha256 $script:Sha256 -SystemInstallEngine '' |
            Should -Not -Match 'SystemInstallEngine'
    }

    It 'Passes a run that installed with the pinned module, as the fixtures show it' {
        $rows = Get-EngineRows

        @($rows | ForEach-Object { $_.Assertion }) | Should -Be @('Wrapper passed the engine request', 'WinGet client module verified as SYSTEM', 'Installs ran through Microsoft.WinGet.Client')
        @($rows | Where-Object Result -EQ 'FAIL') | Should -BeNullOrEmpty
        $rows[2].Detail | Should -BeLike 'Install engine: Microsoft.WinGet.Client 1.30.320 (*; Install-WinGetPackage for: 7zip.7zip, *; last-run.json installEngine.used WinGetClient'
    }

    It 'Fails a run that fell back to winget.exe, saying why' {
        $record = Get-EngineFixtureRecord
        $record.installEngine.used = 'Cli'
        $record.installEngine.module = $null
        $record.installEngine.fallbackReason = 'the module is not ready: downloading failed'

        $rows = Get-EngineRows -Transcript (Get-EngineFixtureTranscript -Name 'system-winget-client-fallback-transcript') -RunRecord $record

        ($rows | Where-Object Assertion -EQ 'WinGet client module verified as SYSTEM').Result | Should -Be 'FAIL'
        $engine = $rows | Where-Object Assertion -EQ 'Installs ran through Microsoft.WinGet.Client'
        $engine.Result | Should -Be 'FAIL'
        $engine.Detail | Should -Match "the run's 'Install engine:' line is 'winget\.exe \("
        $engine.Detail | Should -Match 'WinGet client module: NOT READY - downloading'
        $engine.Detail | Should -Match "7 '> winget install' line\(s\): winget\.exe installed apps"
        $engine.Detail | Should -Match "no '> Install-WinGetPackage -Id <id>' line for 7zip\.7zip, Google\.Chrome\.EXE, Git\.Git"
        $engine.Detail | Should -Match "last-run\.json says installEngine\.used 'Cli' \(the module is not ready: downloading failed\)"
    }

    It 'Fails <Case>' -ForEach @(
        @{ Case = 'a run where one app still went through winget.exe'; Edit = 'wingetexe'; Expected = "1 '> winget install' line(s)*" }
        @{ Case = 'a last-run.json that says winget.exe installed'; Edit = 'record'; Expected = "*last-run.json says installEngine.used 'Cli'*" }
        @{ Case = 'a last-run.json from an installer without the engine'; Edit = 'norecord'; Expected = '*last-run.json has no installEngine*' }
        @{ Case = 'a module at another version'; Edit = 'version'; Expected = '*not the pinned 1.30.320*' }
        @{ Case = 'a removed app the module did not install'; Edit = 'missing'; Expected = "*no '> Install-WinGetPackage -Id <id>' line for Git.Git*" }
    ) {
        $transcriptText = [string](Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'tests/fixtures/e2e/system-winget-client-transcript.txt'))
        $record = Get-EngineFixtureRecord
        switch ($Edit) {
            'wingetexe' { $transcriptText = $transcriptText.Replace('  > Install-WinGetPackage -Id Git.Git -Source', '  > winget install -e --id Git.Git --scope machine -Source') }
            'record' { $record.installEngine.used = 'Cli' }
            'norecord' { $record.PSObject.Properties.Remove('installEngine') }
            'version' { $transcriptText = $transcriptText.Replace('Install engine: Microsoft.WinGet.Client 1.30.320 (', 'Install engine: Microsoft.WinGet.Client 1.28.240 (') }
            'missing' { $transcriptText = $transcriptText.Replace('  > Install-WinGetPackage -Id Git.Git -Source', '  installed Git.Git -Source') }
        }
        $transcript = [pscustomobject]@{ Name = 'install-20261006-061430.log'; Parsed = (ConvertFrom-InstallTranscript -Content $transcriptText) }

        $engine = (Get-EngineRows -Transcript $transcript -RunRecord $record) | Where-Object Assertion -EQ 'Installs ran through Microsoft.WinGet.Client'

        $engine.Result | Should -Be 'FAIL'
        $engine.Detail | Should -BeLike $Expected
    }

    It 'Fails a wrapper that did not pass the request on' {
        $row = (Get-EngineRows -WrapperLog $script:GoodWrapperLog) | Where-Object Assertion -EQ 'Wrapper passed the engine request'

        $row.Result | Should -Be 'FAIL'
        $row.Detail | Should -Be 'the wrapper log has no ''Install engine requested: WinGetClient'' line'
    }

    It 'Fails a module whose SHA256 is not the pin''s' {
        $transcriptText = ([string](Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'tests/fixtures/e2e/system-winget-client-transcript.txt'))).Replace($script:Pin.Sha256, ('0' * 64))
        $transcript = [pscustomobject]@{ Name = 'x.log'; Parsed = (ConvertFrom-InstallTranscript -Content $transcriptText) }

        $row = (Get-EngineRows -Transcript $transcript) | Where-Object Assertion -EQ 'WinGet client module verified as SYSTEM'

        $row.Result | Should -Be 'FAIL'
        $row.Detail | Should -BeLike "*(expected Microsoft.WinGet.Client 1.30.320, SHA256 $($script:Pin.Sha256))"
    }

    It 'Passes a second run that took the module from the cache, and fails one that downloaded it again' {
        $second = Get-EngineRows -Transcript (Get-EngineFixtureTranscript -Name 'system-winget-client-second-pass') -PassNumber 2 -Expectation (Get-EngineExpectation -AlreadyPresent)
        $redownloaded = Get-EngineRows -Transcript (Get-EngineFixtureTranscript) -PassNumber 2 -Expectation (Get-EngineExpectation -AlreadyPresent)

        @($second | Where-Object Result -EQ 'FAIL') | Should -BeNullOrEmpty
        ($redownloaded | Where-Object Assertion -EQ 'WinGet client module verified as SYSTEM').Result | Should -Be 'FAIL'
        ($redownloaded | Where-Object Assertion -EQ 'WinGet client module verified as SYSTEM').Detail | Should -BeLike '*(the second run must take it from the cache)'
    }

    It 'Expects every app that applies already there on the second run, and nothing the job must install' {
        $byId = @{}
        foreach ($expectation in Get-EngineExpectation -AlreadyPresent) {
            $byId[$expectation.Id] = $expectation
        }

        $byId['Google.Chrome.EXE'].Expected | Should -Be 'AlreadyPresent'
        $byId['Google.Chrome.EXE'].MustInstall | Should -BeFalse
        $byId['Google.Chrome.EXE'].AlreadyPresentReasons | Should -Be @('already installed', 'already installed as Google.Chrome')
        $byId['Microsoft.WindowsTerminal'].AlreadyPresentReasons | Should -Be @('already provisioned for every user on this PC')
        $byId['Dell.CommandUpdate.Universal'].Expected | Should -Be 'NotApplicable'
        @($byId.Values | Where-Object { $_.MustInstall }) | Should -BeNullOrEmpty
    }

    It 'Passes a second run that skipped every app as already there, and fails one that installed one' {
        $skippedRecord = Get-EngineFixtureRecord
        foreach ($entry in $skippedRecord.apps) {
            if ($entry.status -eq 'Installed') {
                $entry.status = 'Skipped'
                $entry.reason = 'already installed'
            }
        }
        $installedAgain = Get-EngineFixtureRecord

        $pass = @(Get-SystemPassAppResult -RunRecord $skippedRecord -AppExpectation (Get-EngineExpectation -AlreadyPresent))
        $fail = @(Get-SystemPassAppResult -RunRecord $installedAgain -AppExpectation (Get-EngineExpectation -AlreadyPresent))

        @($pass | Where-Object Result -EQ 'FAIL') | Should -BeNullOrEmpty
        ($pass | Where-Object Assertion -EQ 'App already present on the second run: Google.Chrome.EXE').Detail | Should -Be 'last-run.json: Skipped (already installed)'
        $chrome = $fail | Where-Object Assertion -EQ 'App already present on the second run: Google.Chrome.EXE'
        $chrome.Result | Should -Be 'FAIL'
        $chrome.Detail | Should -Be 'last-run.json: Installed; the first run installed or found it, so the second run had to find it: expected Skipped (already installed or already installed as Google.Chrome)'
    }

    It 'Checks the second run without accepting the framework installed again' {
        $transcript = New-TestTranscript -RuntimeLines @()
        $again = New-TestTranscript

        $pass = Get-SystemInstallPassResult -TaskExitCode 0 -Transcript $transcript -WrapperLog $script:GoodWrapperLog -RunRecord (New-TestRunRecord) -SecondPass
        $fail = Get-SystemInstallPassResult -TaskExitCode 0 -Transcript $again -WrapperLog $script:GoodWrapperLog -RunRecord (New-TestRunRecord) -SecondPass

        ($pass.Results | Where-Object Assertion -EQ 'Windows App Runtime not installed again').Result | Should -Be 'PASS'
        $row = $fail.Results | Where-Object Assertion -EQ 'Windows App Runtime not installed again'
        $row.Result | Should -Be 'FAIL'
        $row.Detail | Should -BeLike '*installed it again: Windows App Runtime: installed*'
        $fail.StepExitCode | Should -Be 1
    }

    It 'Looks the removed apps up with winget list as the runner account, retrying before it fails' {
        Mock Start-Sleep { }
        $script:answers = @{ '7zip.7zip' = 0; 'Google.Chrome.EXE' = 0; 'Git.Git' = 0 }
        $check = {
            param ($Id)
            $script:answers[$Id]++
            if ($Id -eq 'Git.Git') {
                return @{ Installed = $false; TimedOut = $false; LaunchFailed = $false; LaunchError = $null; CheckFailed = $false; ExitCode = -1978335212 }
            }
            if ($Id -eq 'Google.Chrome.EXE' -and $script:answers[$Id] -lt 2) {
                return @{ Installed = $false; TimedOut = $true; LaunchFailed = $false; LaunchError = $null; CheckFailed = $false; ExitCode = $null }
            }
            @{ Installed = $true; TimedOut = $false; LaunchFailed = $false; LaunchError = $null; CheckFailed = $false; ExitCode = 0 }
        }

        $rows = @(Get-SystemPassIndependentInstallResult -AppExpectation (Get-EngineExpectation) -TestInstalled $check -RetryDelaySeconds 20)

        @($rows | ForEach-Object { $_.Assertion }) | Should -Be @('Installed per winget list as the runner account: 7zip.7zip', 'Installed per winget list as the runner account: Google.Chrome.EXE', 'Installed per winget list as the runner account: Git.Git')
        @($rows | ForEach-Object { $_.Result }) | Should -Be @('PASS', 'PASS', 'FAIL')
        $rows[2].Detail | Should -Be 'winget list does not list it (3 checks)'
        $script:answers['Git.Git'] | Should -Be 3
        $script:answers['Google.Chrome.EXE'] | Should -Be 2
        Should -Invoke Start-Sleep -Times 3 -Exactly -ParameterFilter { $Seconds -eq 20 }
    }

    It 'Leaves out a removed app on KNOWN_PLATFORM_INCOMPATIBLE from the independent check' {
        $rows = @(Get-SystemPassIndependentInstallResult -AppExpectation (Get-EngineExpectation) -TestInstalled { @{ Installed = $true } } -SkipApps @('Git.Git'))

        @($rows | ForEach-Object { $_.Assertion }) | Should -Not -Contain 'Installed per winget list as the runner account: Git.Git'
        $rows.Count | Should -Be 2
    }

    It 'Prefixes every row with its pass when the job runs two' {
        $rows = Add-SystemPassPrefix -Rows @([pscustomobject]@{ Assertion = 'SYSTEM run exit code'; Result = 'PASS'; Detail = 'x' }) -PassNumber 2

        $rows[0].Assertion | Should -Be 'Pass 2: SYSTEM run exit code'
        $rows[0].Result | Should -Be 'PASS'
    }

    It 'Is run by its own job, which passes the engine and two passes, checks the pin, and reports to report-failure' {
        $workflow = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot '.github/workflows/e2e-install.yml')
        $start = $workflow.IndexOf("`n  e2e-install-system-winget-client:")
        # Up to the next job.
        $next = [regex]::Match($workflow.Substring($start + 1), '\n  [a-z0-9-]+:[ \t]*\r?\n')
        $job = $workflow.Substring($start, $next.Index + 1)

        $job | Should -Match 'Invoke-SystemInstallPass\.ps1 -SystemInstallEngine WinGetClient -PassCount 2'
        $job | Should -Match 'Set-WingetClientModulePin\.ps1 -Check'
        # The job's backstop covers its steps' own limits, plus a few minutes for checkout and uploads.
        $jobLimit = [int][regex]::Match($job, '(?m)^    timeout-minutes: (\d+)').Groups[1].Value
        $stepLimits = @([regex]::Matches($job, '(?m)^        timeout-minutes: (\d+)') | ForEach-Object { [int]$_.Groups[1].Value })
        $stepLimits.Count | Should -Be 5
        $jobLimit | Should -BeGreaterOrEqual ((($stepLimits | Measure-Object -Sum).Sum) + 5)
        $job | Should -Match 'name: e2e-install-transcripts-system-winget-client'
        $job | Should -Match 'name: e2e-diagnostics-system-winget-client'
        $workflow | Should -Match "needs\.e2e-install-system-winget-client\.result != 'success'"
        $workflow | Should -Match "leg_section e2e-install-system-winget-client 'run as SYSTEM with the Microsoft\.WinGet\.Client engine'"
    }

    It 'Behaves as before without the new parameters: no engine rows and one pass' {
        $script = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'e2e/Invoke-SystemInstallPass.ps1')
        $main = $script.Substring($script.IndexOf('if ($MyInvocation.InvocationName -ne ''.'')'))

        $main | Should -Match 'for \(\$passNumber = 1; \$passNumber -le \$PassCount; \$passNumber\+\+\)'
        $main | Should -Match "if \(\`$SystemInstallEngine -eq 'WinGetClient'\) \{"
        $main | Should -Match "& \`$wingetAppSetupModule \{ Get-WingetClientModulePin \}"
        $main | Should -Match 'Test-WingetPackageInstalled -PackageId \$PackageId -TimeoutSeconds 60'
        (Get-Command -Name (Join-Path $script:RepoRoot 'e2e/Invoke-SystemInstallPass.ps1')).Parameters['PassCount'].Attributes.Where({ $_ -is [System.Management.Automation.ValidateRangeAttribute] }).MaxRange | Should -Be 2
    }
}

# wgt-gq8.53: the apps the run must install are the ones the preparation step recorded as removed
# (or absent), not its default list, so an app it could not remove does not fail the leg.
Describe 'Get-PreparationRemovedList' {
    BeforeAll {
        function Write-PreparationFixture {
            param ([string]$Text)
            $path = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
            [System.IO.File]::WriteAllText($path, $Text)
            return $path
        }
    }

    It 'Reads the removed and absent ids, which the run must install, and leaves out the ones still installed' {
        $path = Write-PreparationFixture -Text '{ "schemaVersion": 1, "complete": true, "removed": ["Google.Chrome.EXE", "Git.Git"], "absent": ["7zip.7zip"], "leftInstalled": ["Contoso.Stuck"], "unknown": [] }'

        $read = Get-PreparationRemovedList -Path $path

        $read.Problem | Should -BeNullOrEmpty
        $read.Ids | Should -Be @('Google.Chrome.EXE', 'Git.Git', '7zip.7zip')
        $read.Detail | Should -Be 'removed: Google.Chrome.EXE, Git.Git; absent: 7zip.7zip; left installed: Contoso.Stuck; unknown: ; complete: True'
    }

    It 'Reads a record that lists nothing as no app to require' {
        $path = Write-PreparationFixture -Text '{ "schemaVersion": 1, "complete": false, "removed": [], "absent": [], "leftInstalled": [], "unknown": ["Google.Chrome.EXE"] }'

        $read = Get-PreparationRemovedList -Path $path

        $read.Problem | Should -BeNullOrEmpty
        $null -eq $read.Ids | Should -BeFalse
        @($read.Ids).Count | Should -Be 0
    }

    It 'Reports a missing, unreadable or foreign record instead of guessing: <Case>' -ForEach @(
        @{ Case = 'missing'; Text = $null; Problem = 'no record at *' }
        @{ Case = 'not JSON'; Text = 'not json'; Problem = 'could not read *' }
        @{ Case = 'another schema'; Text = '{ "schemaVersion": 2, "removed": [], "absent": [] }'; Problem = '*is not a schema 1 record with removed and absent lists' }
        @{ Case = 'no absent list'; Text = '{ "schemaVersion": 1, "removed": [] }'; Problem = '*is not a schema 1 record with removed and absent lists' }
    ) {
        $path = Join-Path $TestDrive 'no-such-record.json'
        if ($null -ne $Text) {
            $path = Write-PreparationFixture -Text $Text
        }

        $read = Get-PreparationRemovedList -Path $path

        $read.Ids | Should -BeNullOrEmpty
        $read.Problem | Should -BeLike $Problem
    }

    It 'Reads the record e2e/Remove-PreinstalledApps.ps1 writes' {
        $path = Join-Path $TestDrive 'written-by-the-step.json'
        & {
            . (Join-Path $script:RepoRoot 'e2e/Remove-PreinstalledApps.ps1')
            Save-PreparationRecord -Path $path -Results @(
                [pscustomobject]@{ App = 'Google.Chrome.EXE'; Result = 'removed' }
                [pscustomobject]@{ App = '7zip.7zip'; Result = 'still present' }
                [pscustomobject]@{ App = 'Git.Git'; Result = 'absent' }
            ) -Complete
        }

        (Get-PreparationRemovedList -Path $path).Ids | Should -Be @('Google.Chrome.EXE', 'Git.Git')
    }

    It 'Requires Installed only for the apps the record lists, and accepts one left installed as already there' {
        Mock Get-OSArchitecture { 'X64' }
        Mock Get-ComputerManufacturer { 'Microsoft Corporation' }
        Mock Test-WindowsTerminalHostsCurrentSession { $true }
        $catalog = @(Get-DefaultAppCatalog)

        $expectations = @(Get-SystemPassAppExpectation -Catalog $catalog -Applicability (Get-SystemRunApplicability -Catalog $catalog) -RemovedApps @('Google.Chrome.EXE', 'Git.Git'))
        $sevenZip = $expectations | Where-Object { $_.Id -eq '7zip.7zip' }
        $rows = @(Get-SystemPassAppResult -RunRecord ([pscustomobject]@{ schemaVersion = 1; apps = @([pscustomobject]@{ id = '7zip.7zip'; status = 'Skipped'; reason = 'already installed' }) }) -AppExpectation @($sevenZip))

        @($expectations | Where-Object { $_.MustInstall } | ForEach-Object { $_.Id } | Sort-Object) | Should -Be @('Git.Git', 'Google.Chrome.EXE')
        ($rows | Where-Object { $_.Assertion -eq 'App installed: 7zip.7zip' }).Result | Should -Be 'PASS'
    }
}

Describe 'e2e/Invoke-SystemInstallPass.ps1 reads the preparation record (wiring, wgt-gq8.53)' {
    It 'Takes the ids from -PreparationResultPath, and falls back to the default list only when the record cannot be read' {
        $script = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'e2e/Invoke-SystemInstallPass.ps1')
        $main = $script.Substring($script.IndexOf('if ($MyInvocation.InvocationName -ne ''.'')'))

        $main | Should -Match '\$preparation = Get-PreparationRemovedList -Path \$PreparationResultPath'
        $main | Should -Match '\$removedApps = \$preparation\.Ids'
        $main.IndexOf('$removedApps = $preparation.Ids') | Should -BeLessThan $main.IndexOf('Get-PreinstalledAppRemovalList')
        $main | Should -Match 'if \(\$null -eq \$removedApps\) \{\s+\$removedApps = Get-PreinstalledAppRemovalList'
    }
}

# wgt-gq8.49: the SYSTEM leg's optional first pass with a time budget already used up.
Describe 'The SYSTEM budget pass' {
    BeforeAll {
        $script:BudgetRecordPath = Join-Path $script:RepoRoot 'tests/fixtures/e2e/system-budget-last-run.json'
        $script:BudgetWrapperLog = @(
            'winget-app-setup RMM wrapper (machine phase): running as NT AUTHORITY\SYSTEM, 64-bit process: True, PowerShell 5.1.26100.1.',
            'Started by a 32-bit PowerShell on 64-bit Windows, and relaunched in 64-bit Windows PowerShell through Sysnative.',
            'Time budget: 1 minutes, until 2026-10-05T05:29:12Z: the installer starts no app install after that and exits 9 for the next run to finish.',
            "Installer checked (SHA256 $($script:Sha256)).",
            'The installer exited with 9. Its transcripts and last-run.json are in C:\ProgramData\winget-app-setup\logs.'
        ) -join "`r`n"

        function Get-BudgetRecord {
            return (Read-SystemPassRunRecord -Path $script:BudgetRecordPath).Record
        }

        function Get-WindowsLatestFirstRunExpectation {
            $catalog = @(Get-DefaultAppCatalog)
            return @(Get-SystemPassAppExpectation -Catalog $catalog -Applicability (Get-SystemRunApplicability -Catalog $catalog) -RemovedApps @('Google.Chrome.EXE', '7zip.7zip', 'Git.Git'))
        }

        function Get-BudgetRow {
            param ($Rows, [string]$Assertion)
            $Rows | Where-Object Assertion -EQ $Assertion
        }
    }

    BeforeEach {
        Mock Get-OSArchitecture { 'X64' }
        Mock Get-ComputerManufacturer { 'Microsoft Corporation' }
        Mock Test-WindowsTerminalHostsCurrentSession { $true }
    }

    It 'Builds the budget task''s arguments: a 1-minute budget and the deadline' {
        Get-SystemPassTaskArgument -WrapperPath 'D:\a\repo\rmm\Invoke-WingetAppSetup.ps1' -InstallerPath 'D:\a\repo\winget-app-install.ps1' -InstallerSha256 $script:Sha256 -MaxRuntimeMinutes 1 -RunDeadlineUtc '2026-10-05T05:29:12Z' |
            Should -Be "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ""D:\a\repo\rmm\Invoke-WingetAppSetup.ps1"" -InstallerPath ""D:\a\repo\winget-app-install.ps1"" -InstallerSha256 $($script:Sha256) -MaxRuntimeMinutes 1 -RunDeadlineUtc 2026-10-05T05:29:12Z"
    }

    It 'Sets the deadline a minute in the past, in the form the wrapper''s -RunDeadlineUtc accepts' {
        $deadline = Get-SystemPassBudgetDeadline -Now ([DateTime]::new(2026, 10, 5, 5, 30, 12, [DateTimeKind]::Utc))

        $deadline | Should -Be '2026-10-05T05:29:12Z'
        $wrapperAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'rmm/Invoke-WingetAppSetup.ps1'), [ref]$null, [ref]$null)
        $parameter = @($wrapperAst.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'RunDeadlineUtc' })[0]
        $pattern = @($parameter.Attributes | Where-Object { $_.TypeName.Name -eq 'ValidatePattern' })[0].PositionalArguments[0].Value
        $deadline | Should -Match $pattern
    }

    It 'Passes a run that exits 9 with every app that applies not attempted (the fixture of such a run)' {
        $rows = @(Get-SystemPassBudgetResult -TaskExitCode 9 -WrapperLog $script:BudgetWrapperLog -RunRecord (Get-BudgetRecord) -AppExpectation (Get-WindowsLatestFirstRunExpectation))

        @($rows | Where-Object { $_.Result -ne 'PASS' } | ForEach-Object { "$($_.Assertion): $($_.Detail)" }) | Should -BeNullOrEmpty
        @($rows | ForEach-Object { $_.Assertion }) | Should -Contain 'Budget pass: not attempted: Google.Chrome.EXE'
        @($rows | ForEach-Object { $_.Assertion }) | Should -Contain 'Budget pass: not-applicable skip recorded: Dell.CommandUpdate.Universal'
        @($rows | Where-Object { $_.Assertion -like 'Budget pass: not attempted: *' }).Count | Should -Be 9
        (Get-BudgetRow -Rows $rows -Assertion 'Budget pass: wrapper passed the time budget on').Detail | Should -Be 'Time budget: 1 minutes, until 2026-10-05T05:29:12Z; the installer exited with 9'
        (Get-BudgetRow -Rows $rows -Assertion 'Budget pass: nothing installed or failed').Detail | Should -Be '9 app(s) not attempted'
    }

    It 'Fails a run that the budget did not stop: exit 0, apps installed, WAU configured (the normal SYSTEM fixture)' {
        $normal = (Read-SystemPassRunRecord -Path (Join-Path $script:RepoRoot 'tests/fixtures/e2e/system-last-run.json')).Record

        $rows = @(Get-SystemPassBudgetResult -TaskExitCode 0 -WrapperLog $script:GoodWrapperLog -RunRecord $normal -AppExpectation (Get-WindowsLatestFirstRunExpectation))

        (Get-BudgetRow -Rows $rows -Assertion 'Budget pass: exit code 9').Result | Should -Be 'FAIL'
        (Get-BudgetRow -Rows $rows -Assertion 'Budget pass: exit code 9').Detail | Should -Be 'exit 0, expected 9 (time budget used up)'
        (Get-BudgetRow -Rows $rows -Assertion 'Budget pass: wrapper passed the time budget on').Detail | Should -Be 'no ''Time budget: <n> minutes'' line; no ''The installer exited with 9.'' line'
        (Get-BudgetRow -Rows $rows -Assertion 'Budget pass: last-run.json records the run').Result | Should -Be 'FAIL'
        (Get-BudgetRow -Rows $rows -Assertion 'Budget pass: auto-updates not attempted').Detail | Should -Be 'autoUpdates.status: Configured'
        (Get-BudgetRow -Rows $rows -Assertion 'Budget pass: nothing installed or failed').Detail | Should -Match '^with the budget used up, the run still did: 7zip\.7zip Installed; '
        (Get-BudgetRow -Rows $rows -Assertion 'Budget pass: not attempted: Google.Chrome.EXE').Detail | Should -Be 'last-run.json: Installed; expected NotAttempted (the run''s <n>-minute time budget was used up)'
        # Not-applicable apps are decided before the budget is looked at, so they pass either way.
        (Get-BudgetRow -Rows $rows -Assertion 'Budget pass: not-applicable skip recorded: Adobe.Acrobat.Reader.32-bit').Result | Should -Be 'PASS'
    }

    It 'Fails every record row when there is no last-run.json, and when the task did not finish' {
        $rows = @(Get-SystemPassBudgetResult -TaskExitCode $null -WrapperLog $null -RunRecord $null -RunRecordProblem 'no last-run.json at C:\x' -AppExpectation (Get-WindowsLatestFirstRunExpectation))

        @($rows).Count | Should -Be 5
        @($rows | Where-Object { $_.Result -eq 'PASS' }) | Should -BeNullOrEmpty
        (Get-BudgetRow -Rows $rows -Assertion 'Budget pass: exit code 9').Detail | Should -Be 'the scheduled task did not finish'
        (Get-BudgetRow -Rows $rows -Assertion 'Budget pass: auto-updates not attempted').Detail | Should -Be 'no last-run.json at C:\x'
    }

    It 'Requires the budget''s reason, and leaves KNOWN_PLATFORM_INCOMPATIBLE apps unchecked' {
        $record = Get-BudgetRecord
        ($record.apps | Where-Object { $_.id -eq 'Google.Chrome.EXE' }).reason = 'something else'

        $rows = @(Get-SystemPassBudgetResult -TaskExitCode 9 -WrapperLog $script:BudgetWrapperLog -RunRecord $record -AppExpectation (Get-WindowsLatestFirstRunExpectation) -SkipApps @('Git.Git'))

        (Get-BudgetRow -Rows $rows -Assertion 'Budget pass: not attempted: Google.Chrome.EXE').Result | Should -Be 'FAIL'
        Get-BudgetRow -Rows $rows -Assertion 'Budget pass: not attempted: Git.Git' | Should -BeNullOrEmpty
    }

    It 'Matches the reason and status the installer records for a spent budget' {
        $install = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'WingetAppSetup/Public/Install.ps1')

        $install | Should -Match ([regex]::Escape('$runBudgetReason = "the run''s $($runBudget.Minutes)-minute time budget was used up"'))
        $install | Should -Match ([regex]::Escape('New-AppRunRecord -Id $app.name -Status ''NotAttempted'' -Reason $runBudgetReason'))
        $install | Should -Match ([regex]::Escape("`$wauResult = [pscustomobject]@{ Status = 'NotAttempted'"))
        (Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'rmm/Invoke-WingetAppSetup.ps1')) | Should -Match ([regex]::Escape("Write-RmmLine ('Time budget: {0} minutes, until {1}:"))
    }

    It 'Runs the budget pass first, only with -BudgetPass, and the workflow passes it only when budget_pass is ticked' {
        $script = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'e2e/Invoke-SystemInstallPass.ps1')
        $main = $script.Substring($script.IndexOf('if ($MyInvocation.InvocationName -ne ''.'')'))
        $workflow = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot '.github/workflows/e2e-install.yml')
        $start = $workflow.IndexOf("`n  e2e-install-system:")
        $job = $workflow.Substring($start, $workflow.IndexOf("`n  e2e-install-system-winget-client:") - $start)

        $main | Should -Match 'if \(\$BudgetPass\) \{'
        $main | Should -Match '-MaxRuntimeMinutes 1 -RunDeadlineUtc \(Get-SystemPassBudgetDeadline\)'
        $main | Should -Match 'Get-SystemPassBudgetResult [^\r\n]*-AppExpectation \$catalogExpectation'
        $main.IndexOf('Get-SystemPassBudgetResult') | Should -BeLessThan $main.IndexOf('for ($passNumber = 1;')
        $workflow | Should -Match '(?m)^      budget_pass:\r?\n(.*\r?\n)*?        type: boolean\r?\n        default: false'
        $job | Should -Match 'BUDGET_PASS: \$\{\{ inputs\.budget_pass \}\}'
        $job | Should -Match "if \(\`$env:BUDGET_PASS -eq 'true'\) \{\s+\`$passArguments \+= '-BudgetPass'"
        $job | Should -Match 'timeout-minutes: \$\{\{ inputs\.budget_pass && 62 \|\| 45 \}\}'
        # The job's backstop covers its steps' longest limits, plus a few minutes for checkout and uploads.
        $jobLimit = [int][regex]::Match($job, '(?m)^    timeout-minutes: (\d+)').Groups[1].Value
        $jobLimit | Should -BeGreaterOrEqual (15 + 3 + 62 + 5 + 5)
    }
}

# wgt-gq8.50: the SYSTEM legs without the engine name their runner's architecture and the apps that
# must and must not apply there. That holds even if Get-OSArchitecture misread the architecture,
# which the per-app rows, made by the same module on the same PC, would not see.
Describe 'The architecture a SYSTEM leg names (wgt-gq8.50)' {
    BeforeAll {
        # The entries of last-run.json that matter here, from a run that decided as an ARM64 PC
        # does, or with -AsX64 as an x64 one.
        function New-ArchitectureRunRecord {
            param ([switch]$AsX64)
            $reader64 = [pscustomobject]@{ id = 'Adobe.Acrobat.Reader.64-bit'; status = 'Skipped'; reason = 'not applicable: its only installer is x64, and Adobe supports only the 32-bit Reader on ARM64 Windows' }
            $reader32 = [pscustomobject]@{ id = 'Adobe.Acrobat.Reader.32-bit'; status = 'Installed'; reason = $null }
            if ($AsX64) {
                $reader64 = [pscustomobject]@{ id = 'Adobe.Acrobat.Reader.64-bit'; status = 'Installed'; reason = $null }
                $reader32 = [pscustomobject]@{ id = 'Adobe.Acrobat.Reader.32-bit'; status = 'Skipped'; reason = 'not applicable: ARM64 and 32-bit Windows only; x64 PCs get the 64-bit Reader' }
            }
            return [pscustomobject]@{
                schemaVersion = 1
                apps          = @(
                    $reader64
                    $reader32
                    [pscustomobject]@{ id = 'Google.GoogleDrive'; status = 'Installed'; reason = $null }
                    [pscustomobject]@{ id = 'Dell.CommandUpdate.Universal'; status = 'Skipped'; reason = 'not applicable: Dell hardware with x64 Windows only; winget has no ARM64 installer for it' }
                )
            }
        }

        # The rows of the ARM64 leg, with the verdicts the (mocked) module gives.
        function Get-ArchitectureRow {
            param (
                [string]$Detected = 'Arm64',
                [string]$DetectionProblem,
                $RunRecord = (New-ArchitectureRunRecord),
                [string[]]$Applicable = @('Adobe.Acrobat.Reader.32-bit', 'Google.GoogleDrive'),
                [string[]]$NotApplicable = @('Adobe.Acrobat.Reader.64-bit', 'Dell.CommandUpdate.Universal'),
                [switch]$NoCatalog,
                $Transcript = (New-ArchitectureTranscript -Architecture $Detected)
            )
            $verdicts = $null
            if (-not $NoCatalog) {
                $verdicts = Get-SystemRunApplicability -Catalog @(Get-DefaultAppCatalog)
            }
            return @(Get-SystemPassArchitectureResult -ExpectedArchitecture 'Arm64' -DetectedArchitecture $Detected -DetectionProblem $DetectionProblem -RunnerArchitecture 'ARM64' -Transcript $Transcript -Applicability $verdicts -ExpectApplicable $Applicable -ExpectNotApplicable $NotApplicable -RunRecord $RunRecord)
        }

        # The run's transcript, with its 'OS architecture:' line after the build id (none when empty).
        function New-ArchitectureTranscript {
            param ([string]$Architecture)
            $lines = @('Installer build: 1.0.0+5ea1f00d')
            if ($Architecture) {
                $lines += "OS architecture: $Architecture"
            }
            $lines += 'Running as SYSTEM (for example from an RMM agent): installing for the whole PC only.'
            return [pscustomobject]@{ Name = 'install-20261021-080010.log'; Parsed = (ConvertFrom-InstallTranscript -Content ($lines -join "`n")) }
        }

        function Get-WorkflowJob {
            param ([string]$Name)
            $workflow = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot '.github/workflows/e2e-install.yml')
            $start = $workflow.IndexOf("`n  ${Name}:")
            $end = $workflow.IndexOf("`n  ", $start + 3)
            while ($end -ge 0 -and $workflow.Substring($end + 3, 1) -eq ' ') {
                $end = $workflow.IndexOf("`n  ", $end + 3)
            }
            return $workflow.Substring($start, $end - $start)
        }
    }

    BeforeEach {
        $script:MockedArchitecture = 'Arm64'
        Mock Get-OSArchitecture { $script:MockedArchitecture }
        Mock Get-ComputerManufacturer { 'Microsoft Corporation' }
        Mock Test-WindowsTerminalHostsCurrentSession { $true }
    }

    It 'Passes an ARM64 run: the architecture, Reader 32-bit and Google Drive applied, Reader 64-bit and Dell Command Update skipped as not applicable' {
        $rows = Get-ArchitectureRow

        @($rows | ForEach-Object { $_.Assertion }) | Should -Be @('OS architecture is Arm64', 'The run''s OS architecture is Arm64', 'Applies on Arm64: Adobe.Acrobat.Reader.32-bit', 'Applies on Arm64: Google.GoogleDrive', 'Not applicable on Arm64: Adobe.Acrobat.Reader.64-bit', 'Not applicable on Arm64: Dell.CommandUpdate.Universal')
        @($rows | Where-Object Result -NE 'PASS') | Should -BeNullOrEmpty
        $rows[0].Detail | Should -Be 'Get-OSArchitecture: Arm64; RUNNER_ARCH: ARM64'
        $rows[1].Detail | Should -Be 'install-20261021-080010.log: OS architecture: Arm64'
        $rows[2].Detail | Should -Be 'the catalog says it applies; last-run.json: Installed'
        $rows[4].Detail | Should -Be 'the catalog says it does not apply; last-run.json: Skipped (not applicable: its only installer is x64, and Adobe supports only the 32-bit Reader on ARM64 Windows)'
    }

    It 'Fails an architecture the module misread, which the per-app rows pass' {
        # The module and the run both took the ARM64 runner for an x64 PC.
        $script:MockedArchitecture = 'X64'
        $record = New-ArchitectureRunRecord -AsX64
        $catalog = @(Get-DefaultAppCatalog | Where-Object { @($record.apps | ForEach-Object { $_.id }) -contains $_.name })
        $perApp = Get-SystemPassAppResult -RunRecord $record -AppExpectation @(Get-SystemPassAppExpectation -Catalog $catalog -Applicability (Get-SystemRunApplicability -Catalog $catalog))
        @($perApp | Where-Object Result -EQ 'FAIL') | Should -BeNullOrEmpty

        $rows = Get-ArchitectureRow -Detected 'X64' -RunRecord $record

        @($rows | Where-Object Result -EQ 'FAIL' | ForEach-Object { $_.Assertion }) | Should -Be @('OS architecture is Arm64', 'The run''s OS architecture is Arm64', 'Applies on Arm64: Adobe.Acrobat.Reader.32-bit', 'Not applicable on Arm64: Adobe.Acrobat.Reader.64-bit')
        $rows[0].Detail | Should -Be "Get-OSArchitecture: X64; RUNNER_ARCH: ARM64; this leg's runner is Arm64"
        $rows[1].Detail | Should -Be 'install-20261021-080010.log: OS architecture: X64'
        $rows[2].Detail | Should -Be 'the catalog says it does not apply; last-run.json: Skipped (not applicable: ARM64 and 32-bit Windows only; x64 PCs get the 64-bit Reader); it must apply on Arm64; the run skipped it as not applicable'
        $rows[4].Detail | Should -Be 'the catalog says it applies; last-run.json: Installed; it must not apply on Arm64; the run had to skip it as not applicable'
    }

    It 'Fails the architecture row, saying why, when Get-OSArchitecture threw' {
        $rows = Get-ArchitectureRow -Detected '' -DetectionProblem 'The OS architecture could not be read.' -Transcript (New-ArchitectureTranscript -Architecture 'Arm64')

        $rows[0].Result | Should -Be 'FAIL'
        $rows[0].Detail | Should -Be "Get-OSArchitecture gave no answer: The OS architecture could not be read.; RUNNER_ARCH: ARM64; this leg's runner is Arm64"
        $rows[1].Result | Should -Be 'PASS'
    }

    It 'Fails the run''s architecture row when <Case>' -ForEach @(
        @{ Case = 'the run logged another architecture'; Transcript = 'X64'; Detail = 'install-20261021-080010.log: OS architecture: X64' }
        @{ Case = 'the run could not read it'; Transcript = 'unknown (The OS architecture could not be read.)'; Detail = 'install-20261021-080010.log: OS architecture: unknown (The OS architecture could not be read.)' }
        @{ Case = 'the transcript has no such line'; Transcript = ''; Detail = 'install-20261021-080010.log has no ''OS architecture:'' line' }
        @{ Case = 'there is no transcript'; Transcript = $null; Detail = 'no transcript of the run' }
    ) {
        $runTranscript = $null
        if ($null -ne $Transcript) {
            $runTranscript = New-ArchitectureTranscript -Architecture $Transcript
        }

        $rows = Get-ArchitectureRow -Transcript $runTranscript

        $rows[0].Result | Should -Be 'PASS'
        $rows[1].Result | Should -Be 'FAIL'
        $rows[1].Detail | Should -Be $Detail
        @($rows | Where-Object Result -EQ 'FAIL').Count | Should -Be 1
    }

    It 'Fails a run that recorded an app as the catalog does not decide it: <Case>' -ForEach @(
        @{ Case = 'Google Drive skipped as not applicable'; Id = 'Google.GoogleDrive'; Status = 'Skipped'; Reason = 'not applicable: for X64 Windows only; this PC is Arm64'; Assertion = 'Applies on Arm64: Google.GoogleDrive'; Problem = 'the run skipped it as not applicable' }
        @{ Case = 'Dell Command Update installed'; Id = 'Dell.CommandUpdate.Universal'; Status = 'Installed'; Reason = $null; Assertion = 'Not applicable on Arm64: Dell.CommandUpdate.Universal'; Problem = 'the run had to skip it as not applicable' }
        @{ Case = 'Reader 64-bit failed'; Id = 'Adobe.Acrobat.Reader.64-bit'; Status = 'Failed'; Reason = 'winget exit 0x8A150010'; Assertion = 'Not applicable on Arm64: Adobe.Acrobat.Reader.64-bit'; Problem = 'the run had to skip it as not applicable' }
    ) {
        $record = New-ArchitectureRunRecord
        $entry = $record.apps | Where-Object id -EQ $Id
        $entry.status = $Status
        $entry.reason = $Reason

        $row = Get-ArchitectureRow -RunRecord $record | Where-Object Assertion -EQ $Assertion

        $row.Result | Should -Be 'FAIL'
        $row.Detail | Should -BeLike "*; $Problem"
        @(Get-ArchitectureRow -RunRecord $record | Where-Object Result -EQ 'FAIL').Count | Should -Be 1
    }

    It 'Fails every app row when <Case>' -ForEach @(
        @{ Case = 'there is no last-run.json'; NoRecord = $true; NoCatalog = $false; Problem = 'no last-run.json' }
        @{ Case = 'the catalog could not be read'; NoRecord = $false; NoCatalog = $true; Problem = 'the checkout''s catalog could not be read' }
    ) {
        $arguments = @{ NoCatalog = $NoCatalog }
        if ($NoRecord) {
            $arguments.RunRecord = $null
        }

        $rows = Get-ArchitectureRow @arguments

        $rows[0].Result | Should -Be 'PASS'
        $rows[1].Result | Should -Be 'PASS'
        foreach ($row in @($rows | Select-Object -Skip 2)) {
            $row.Result | Should -Be 'FAIL'
            $row.Detail | Should -BeLike "*$Problem*"
        }
    }

    It 'Fails an id the catalog does not have, such as a typo in the workflow' {
        $rows = Get-ArchitectureRow -Applicable @('Adobe.Acrobat.Reader.32bit') -NotApplicable @()

        $rows.Count | Should -Be 3
        $rows[2].Result | Should -Be 'FAIL'
        $rows[2].Detail | Should -Be 'the checkout''s catalog has no such app; 0 entries in last-run.json'
    }

    It 'Splits the lists pwsh -File passes as one comma-separated string' {
        Split-SystemPassList -Value @('Adobe.Acrobat.Reader.64-bit, Dell.CommandUpdate.Universal', ' Google.GoogleDrive ', '') | Should -Be @('Adobe.Acrobat.Reader.64-bit', 'Dell.CommandUpdate.Universal', 'Google.GoogleDrive')
        @(Split-SystemPassList -Value @()).Count | Should -Be 0
        @(Split-SystemPassList -Value $null).Count | Should -Be 0
    }

    It 'Refuses the app lists without -ExpectOSArchitecture, before it starts anything (exit 64)' {
        $pwsh = (Get-Process -Id $PID).Path
        $output = & $pwsh -NoProfile -File (Join-Path $script:RepoRoot 'e2e/Invoke-SystemInstallPass.ps1') -RmmWrapperPath (Join-Path $script:RepoRoot 'rmm/Invoke-WingetAppSetup.ps1') -CheckoutInstallerPath (Join-Path $script:RepoRoot 'winget-app-install.ps1') -ExpectApplicable 'Google.GoogleDrive' 2>&1

        $LASTEXITCODE | Should -Be 64
        ($output -join "`n") | Should -Match '-ExpectApplicable and -ExpectNotApplicable need -ExpectOSArchitecture'
    }

    It 'Adds the architecture rows to every pass, and prints the executables before the results, only with -ExpectOSArchitecture' {
        $script = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'e2e/Invoke-SystemInstallPass.ps1')
        $main = $script.Substring($script.IndexOf('if ($MyInvocation.InvocationName -ne ''.'')'))

        $main | Should -Match '\$detectedArchitecture = \[string\]\(& \$wingetAppSetupModule \{ Get-OSArchitecture \}\)'
        $main | Should -Match 'Get-SystemPassArchitectureResult -ExpectedArchitecture \$ExpectOSArchitecture -DetectedArchitecture \$detectedArchitecture [^\r\n]*-Transcript \$taskRun\.Transcript -Applicability \$applicability -ExpectApplicable \$expectApplicableIds -ExpectNotApplicable \$expectNotApplicableIds -RunRecord \$runRecordRead\.Record'
        $loop = $main.IndexOf('for ($passNumber = 1;')
        $main.IndexOf('Get-SystemPassArchitectureResult') | Should -BeGreaterThan $loop
        $main.IndexOf('Get-SystemPassArchitectureResult') | Should -BeLessThan $main.IndexOf('Add-SystemPassPrefix -Rows')
        $main | Should -Match "(?s)if \(\`$ExpectOSArchitecture\) \{\s+# Evidence only[^\r\n]*\s+Write-Host ''\s+Write-Host '=== Installed executables: PE machine type ==='\s+Write-Host \(@\(Get-InstalledExecutableArchitecture\)"
        $main.IndexOf('=== Installed executables: PE machine type ===') | Should -BeLessThan $main.IndexOf('=== E2E assertion results ===')
    }

    It 'Runs the ARM64 leg on windows-11-arm, as the other legs are run, and reports it to report-failure' {
        $workflow = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot '.github/workflows/e2e-install.yml')
        $job = Get-WorkflowJob -Name 'e2e-install-system-arm64'
        $systemJob = Get-WorkflowJob -Name 'e2e-install-system'

        $job | Should -Match '(?m)^    runs-on: windows-11-arm\s*$'
        [regex]::Match($job, '(?m)^    if: .*$').Value | Should -Be ([regex]::Match($systemJob, '(?m)^    if: .*$').Value)
        $job | Should -Match "'-TimeoutMinutes', '60',"
        $job | Should -Match "'-ExpectOSArchitecture', 'Arm64',"
        $job | Should -Match 'Invoke-SystemInstallPass\.ps1 @passArguments 2>&1 \|'
        # The pass step covers the task's 60 minutes and the 2 the script waits past them; the job's
        # backstop covers every step's limit, plus a few minutes for checkout and uploads.
        $passLimit = [int][regex]::Match($job, '(?ms)- name: Install as SYSTEM on ARM64[^\n]*\n(?:(?!      - name:).)*?timeout-minutes: (\d+)').Groups[1].Value
        $passLimit | Should -BeGreaterOrEqual 63
        $jobLimit = [int][regex]::Match($job, '(?m)^    timeout-minutes: (\d+)').Groups[1].Value
        $stepLimits = @([regex]::Matches($job, '(?m)^        timeout-minutes: (\d+)') | ForEach-Object { [int]$_.Groups[1].Value })
        $stepLimits.Count | Should -Be 4
        $jobLimit | Should -BeGreaterOrEqual ((($stepLimits | Measure-Object -Sum).Sum) + 5)
        $job | Should -Match 'name: e2e-install-transcripts-system-arm64'
        $job | Should -Match 'name: e2e-diagnostics-system-arm64'
        $workflow | Should -Match "needs\.e2e-install-system-arm64\.result != 'success'"
        $workflow | Should -Match 'SYSTEM_ARM64_LEG_RESULT: \$\{\{ needs\.e2e-install-system-arm64\.result \}\}'
        $workflow | Should -Match "leg_section e2e-install-system-arm64 'run as SYSTEM through the RMM wrapper on ARM64 Windows 11' `"\`$SYSTEM_ARM64_LEG_RESULT`" \\\s+artifacts/e2e-install-transcripts-system-arm64 artifacts/e2e-diagnostics-system-arm64"
    }

    It 'Names, in <Job>, its architecture and only catalog apps, each as the catalog decides there' -ForEach @(
        @{ Job = 'e2e-install-system'; Architecture = 'X64'; Applicable = @('Adobe.Acrobat.Reader.64-bit'); NotApplicable = @('Adobe.Acrobat.Reader.32-bit', 'Dell.CommandUpdate.Universal') }
        @{ Job = 'e2e-install-system-arm64'; Architecture = 'Arm64'; Applicable = @('Adobe.Acrobat.Reader.32-bit', 'Google.GoogleDrive'); NotApplicable = @('Adobe.Acrobat.Reader.64-bit', 'Dell.CommandUpdate.Universal') }
        # The PowerShell 7 legs pass the same lists to e2e/Assert-Install.ps1.
        @{ Job = 'e2e-install'; Architecture = 'X64'; Applicable = @('Adobe.Acrobat.Reader.64-bit'); NotApplicable = @('Adobe.Acrobat.Reader.32-bit', 'Dell.CommandUpdate.Universal') }
        @{ Job = 'e2e-install-arm64'; Architecture = 'Arm64'; Applicable = @('Adobe.Acrobat.Reader.32-bit', 'Google.GoogleDrive'); NotApplicable = @('Adobe.Acrobat.Reader.64-bit', 'Dell.CommandUpdate.Universal') }
    ) {
        $job = Get-WorkflowJob -Name $Job
        $named = @{}
        foreach ($parameter in @('ExpectOSArchitecture', 'ExpectApplicable', 'ExpectNotApplicable')) {
            $match = [regex]::Match($job, "'-$parameter', '(?<value>[^']*)'")
            $match.Success | Should -BeTrue
            $named[$parameter] = $match.Groups['value'].Value
        }
        $named['ExpectOSArchitecture'] | Should -Be $Architecture
        @(Split-SystemPassList -Value $named['ExpectApplicable']) | Should -Be $Applicable
        @(Split-SystemPassList -Value $named['ExpectNotApplicable']) | Should -Be $NotApplicable

        # The catalog, on that architecture and as SYSTEM, agrees: a catalog change that moves one
        # of these apps fails here before it fails the leg.
        $script:MockedArchitecture = $Architecture
        $verdicts = Get-SystemRunApplicability -Catalog @(Get-DefaultAppCatalog)
        foreach ($id in $Applicable) {
            $verdicts.ContainsKey($id) | Should -BeTrue -Because "$id is a catalog app"
            $verdicts[$id] | Should -BeTrue -Because "$id applies on $Architecture"
        }
        foreach ($id in $NotApplicable) {
            $verdicts.ContainsKey($id) | Should -BeTrue -Because "$id is a catalog app"
            $verdicts[$id] | Should -BeFalse -Because "$id does not apply on $Architecture"
        }
    }
}

Describe 'Get-PeMachineType' {
    BeforeAll {
        # A minimal PE header: 'MZ', the PE header's offset (0x80) at 0x3C, 'PE\0\0' and the machine.
        function New-TestPeFile {
            param ([string]$Name, [int]$Machine = 0x8664, [switch]$NoMz, [switch]$NoPeSignature, [int]$Length = 0x200)
            $bytes = New-Object byte[] $Length
            if (-not $NoMz) {
                $bytes[0] = 0x4D
                $bytes[1] = 0x5A
            }
            if ($Length -ge 0x40) {
                [BitConverter]::GetBytes([int]0x80).CopyTo($bytes, 0x3C)
            }
            if ($Length -ge 0x86) {
                if (-not $NoPeSignature) {
                    $bytes[0x80] = 0x50
                    $bytes[0x81] = 0x45
                }
                [BitConverter]::GetBytes([uint16]$Machine).CopyTo($bytes, 0x84)
            }
            $path = Join-Path $TestDrive $Name
            [System.IO.File]::WriteAllBytes($path, $bytes)
            return $path
        }
    }

    It 'Reads machine <Machine> as <Expected>' -ForEach @(
        @{ Machine = 0x8664; Expected = 'X64' }
        @{ Machine = 0xAA64; Expected = 'Arm64' }
        @{ Machine = 0x014C; Expected = 'X86' }
        @{ Machine = 0x01C4; Expected = 'Arm' }
        @{ Machine = 0x0200; Expected = 'unknown (0x0200)' }
    ) {
        Get-PeMachineType -Path (New-TestPeFile -Name "machine-$Machine.exe" -Machine $Machine) | Should -Be $Expected
    }

    It 'Returns nothing for <Case>' -ForEach @(
        @{ Case = 'a file without MZ'; Arguments = @{ Name = 'no-mz.exe'; NoMz = $true } }
        @{ Case = 'a file without the PE signature'; Arguments = @{ Name = 'no-pe.exe'; NoPeSignature = $true } }
        @{ Case = 'a file too short for its header'; Arguments = @{ Name = 'short.exe'; Length = 0x60 } }
    ) {
        Get-PeMachineType -Path (New-TestPeFile @Arguments) | Should -BeNullOrEmpty
    }

    It 'Returns nothing for a file that is not there' {
        Get-PeMachineType -Path (Join-Path $TestDrive 'missing.exe') | Should -BeNullOrEmpty
    }
}

Describe 'Get-InstalledExecutableArchitecture' {
    It 'Finds each app''s executable under every Program Files folder, wildcards included, and reads its machine type' {
        $programFiles = Join-Path $TestDrive 'Program Files'
        $programFilesX86 = Join-Path $TestDrive 'Program Files (x86)'
        $drive = Join-Path $programFiles 'Google/Drive File Stream/121.0.1.0'
        $vnc = Join-Path $programFilesX86 'TightVNC'
        $contoso = Join-Path $programFiles 'Contoso'
        foreach ($folder in @($drive, $vnc, $contoso)) {
            $null = New-Item -ItemType Directory -Path $folder -Force
        }
        $arm64 = New-Object byte[] 0x200
        $arm64[0] = 0x4D; $arm64[1] = 0x5A; $arm64[0x80] = 0x50; $arm64[0x81] = 0x45
        [BitConverter]::GetBytes([int]0x80).CopyTo($arm64, 0x3C)
        [BitConverter]::GetBytes([uint16]0xAA64).CopyTo($arm64, 0x84)
        [System.IO.File]::WriteAllBytes((Join-Path $drive 'GoogleDriveFS.exe'), $arm64)
        [BitConverter]::GetBytes([uint16]0x8664).CopyTo($arm64, 0x84)
        [System.IO.File]::WriteAllBytes((Join-Path $vnc 'tvnserver.exe'), $arm64)
        Set-Content -LiteralPath (Join-Path $contoso 'text.exe') -Value 'not a program'
        $executables = [ordered]@{
            'Google.GoogleDrive' = @('Google/Drive File Stream/*/GoogleDriveFS.exe')
            'GlavSoft.TightVNC'  = @('TightVNC/tvnserver.exe')
            'Contoso.Text'       = @('Contoso/text.exe')
            'Contoso.Missing'    = @('Contoso/missing.exe', 'Fabrikam/missing.exe')
        }

        $found = @(Get-InstalledExecutableArchitecture -Executables $executables -ProgramFilesRoots @($programFiles, $programFilesX86))

        @($found | ForEach-Object { '{0}={1}' -f $_.App, $_.Machine }) | Should -Be @('Google.GoogleDrive=Arm64', 'GlavSoft.TightVNC=X64', 'Contoso.Text=not a PE image', 'Contoso.Missing=not found')
        $found[0].Path | Should -Be (Join-Path $drive 'GoogleDriveFS.exe')
        $found[3].Path | Should -BeNullOrEmpty
    }

    It 'Looks for the catalog apps whose build the ARM64 decisions rest on' {
        @($script:SystemPassExecutables.Keys) | Should -Contain 'Google.GoogleDrive'
        @($script:SystemPassExecutables.Keys) | Should -Contain 'GlavSoft.TightVNC'
        @($script:SystemPassExecutables.Keys) | Should -Contain 'Klocman.BulkCrapUninstaller'
        $catalogIds = @(Get-DefaultAppCatalog | ForEach-Object { $_.name })
        foreach ($app in @($script:SystemPassExecutables.Keys | Where-Object { $_ -ne 'Adobe.Acrobat.Reader' })) {
            $catalogIds | Should -Contain $app
        }
    }
}
