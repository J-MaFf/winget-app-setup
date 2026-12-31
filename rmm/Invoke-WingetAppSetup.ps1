<#
.SYNOPSIS
    Runs winget-app-install.ps1 for the whole PC from an RMM agent: the machine phase of an
    Endpoint Central deployment (Computer Configuration, run as SYSTEM).
.DESCRIPTION
    Upload this script to ManageEngine Endpoint Central's Script Repository and deploy it as a
    Computer Configuration custom script that runs as the System user (frequency Once, with
    'Enable logging for troubleshooting', success exit codes 0,3010). It:

      1. Relaunches itself in 64-bit Windows PowerShell
         (%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe) when it was started by a
         32-bit PowerShell on 64-bit Windows: Endpoint Central's agent lives in Program Files (x86),
         and a 32-bit process sees the 32-bit System32, Program Files and registry.
      2. Logs everything it does to %ProgramData%\winget-app-setup\logs\install-<time>-rmm.log, next
         to the installer's own transcripts and last-run.json, including the installer's console
         output.
      3. Downloads winget-app-install.ps1 from the pinned commit below
         (https://raw.githubusercontent.com/J-MaFf/winget-app-setup/<commit>/winget-app-install.ps1),
         never from main, into a new folder under %SystemRoot%\Temp that only SYSTEM and
         Administrators can change, and checks its SHA256 against the pinned one before any of it
         runs.
      4. Runs it: powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File <copy>
         -NonInteractive. The installer finds or installs PowerShell 7 and relaunches under it.
         With -MaxRuntimeMinutes, it also passes the time budget and the deadline it counts from
         the wrapper's own start, so the download counts too. With -SystemInstallEngine, it sets
         WINGET_APP_SETUP_SYSTEM_ENGINE for the installer, and restores it afterwards.
      5. Exits with the installer's exit code, unchanged.

    TightVNC passwords: when a file named tightvnc-passwords.txt is beside this script (in Endpoint
    Central, a dependency file of the configuration), its Password= and ControlPassword= lines are
    set as WINGET_APP_SETUP_TIGHTVNC_PASSWORD and _CONTROL_PASSWORD for the installer only. The file
    is read as text, never run, and its values are never printed. See readme.md.

    No -Unattended switch is needed: as SYSTEM the installer is non-interactive by itself (no key
    press, --silent), it is elevated, and it installs for the whole PC only, reporting
    an app with no machine-wide installer as Deferred in last-run.json. -NonInteractive is passed
    anyway, for an RMM that runs the wrapper as an administrator account instead of SYSTEM.
    The deferred apps and the per-user Windows Terminal defaults are left to the user phase,
    rmm/Invoke-WingetAppSetupUserPhase.ps1 (a User Configuration script run at each sign-in).
.PARAMETER InstallerPath
    Run this local copy of winget-app-install.ps1 instead of downloading the pinned one (the e2e
    test runs the checkout this way). It is copied into the same protected folder and its SHA256 is
    still checked: against -InstallerSha256, or the pinned one.
.PARAMETER InstallerSha256
    The SHA256 the installer must have. Default: the pinned one.
.PARAMETER SkipSystemCheck
    Passed on to the installer (skips its OS, disk and network pre-flight checks).
.PARAMETER MaxRuntimeMinutes
    A time budget for the whole job, in minutes (1 to 1440), counted from the start of this
    wrapper, before its 64-bit relaunch: once it is used up the installer starts no further app
    install, retry or Winget-AutoUpdate setup, reports the rest as not attempted and exits 9, and
    the next run finishes the job. An install or Winget-AutoUpdate setup already running is not
    stopped and ends within its own time limits, so set it about 45 minutes below the script time
    limit of the RMM tool. 0 (the default): none passed on; the installer then reads
    WINGET_APP_SETUP_MAX_RUNTIME_MINUTES, if the job sets it. Needs an installer pin that has
    -MaxRuntimeMinutes.
.PARAMETER SystemInstallEngine
    Which engine the installer installs the apps with as SYSTEM: 'WinGetClient' (default) for the pinned
    Microsoft.WinGet.Client module, which Microsoft supports as SYSTEM (the installer downloads it
    from www.powershellgallery.com unless it is cached, checks it, and uses the machine-wide
    winget.exe when it is not ready), or 'Cli' for winget.exe. Not given: the installer's default,
    unless the job sets WINGET_APP_SETUP_SYSTEM_ENGINE itself (a pinned installer from before
    wgt-gq8.56 defaults to winget.exe). Passed on as that
    variable, so an installer pin without this feature ignores it.
.PARAMETER From32BitHost
    Set by the wrapper itself when it relaunches from a 32-bit PowerShell, so the log says so.
.PARAMETER RunDeadlineUtc
    Set by the wrapper itself when it relaunches from a 32-bit PowerShell: the time budget's
    deadline (yyyy-MM-ddTHH:mm:ssZ), taken before the relaunch so that its start-up counts too.
.NOTES
    Exit codes: the installer's own, unchanged (0 OK, 1 app failures, 2 winget unavailable, 3
    catalog validation failed, 4 elevation required, 5 aborted, 6 another run in progress, 7
    PowerShell 7 bootstrap failed, 8 apps OK but auto-updates not configured or unhealthy, 9 time
    budget used up: some apps or steps not attempted, run it again, 3010 OK, restart required;
    see readme.md). 9 is not a success code: leave it out of the success exit codes, so the job
    shows as failed and, where the configuration redeploys on failure, runs again and continues
    where this one stopped. Before the installer runs, the wrapper exits 5 when it cannot
    run it: the pins are not set, the download failed, the SHA256 does not match, or the 64-bit
    relaunch could not start.

    Runs under Windows PowerShell 5.1: ASCII only, no PowerShell-7-only syntax.
#>
[CmdletBinding()]
param (
    [Parameter(Mandatory = $false)]
    [string]$InstallerPath,

    [Parameter(Mandatory = $false)]
    [string]$InstallerSha256,

    [Parameter(Mandatory = $false)]
    [switch]$SkipSystemCheck,

    [Parameter(Mandatory = $false)]
    [ValidateRange(0, 1440)]
    [int]$MaxRuntimeMinutes = 0,

    [Parameter(Mandatory = $false)]
    [ValidateSet('Cli', 'WinGetClient')]
    [string]$SystemInstallEngine,

    [Parameter(Mandatory = $false)]
    [switch]$From32BitHost,

    [Parameter(Mandatory = $false)]
    [ValidatePattern('^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z')]
    [string]$RunDeadlineUtc
)

# ---- The pinned installer ------------------------------------------------------------------------
# Which winget-app-install.ps1 this wrapper runs: the file in commit PinnedInstallerCommit (its full
# 40-character id, a commit on main), whose SHA256 must be PinnedInstallerSha256. Set both together,
# here and in rmm/Invoke-WingetAppSetupUserPhase.ps1, with:
#     pwsh -File build/Set-RmmInstallerPin.ps1 -Commit <commit on main>
# It reads the file from that commit with git and writes both pins into both scripts. Then upload
# the changed scripts to the Script Repository again. Both empty: not set yet, and the wrapper
# refuses to run anything until they are.
$PinnedInstallerCommit = 'ede8f2d218b2604954226cee734e42461f594d93'
$PinnedInstallerSha256 = '198F4E7BB7D0F8ECD8A605A039F13BBFC75D502FEC6A41EE7BE49E84F74097BF'
# --------------------------------------------------------------------------------------------------

function Write-RmmLine {
    param (
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Message,

        [Parameter(Mandatory = $false)]
        [string]$Color = 'Gray'
    )

    Write-Host $Message -ForegroundColor $Color
}

<#
.SYNOPSIS
    Returns whether a pinned commit is a full 40-character commit id.
#>
function Test-RmmPinnedCommit {
    param (
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Commit
    )

    return ($Commit -cmatch '^[0-9a-f]{40}$')
}

<#
.SYNOPSIS
    Returns whether a text is a SHA256 in hex.
#>
function Test-RmmSha256 {
    param (
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Hash
    )

    return ($Hash -match '^[0-9A-Fa-f]{64}$')
}

<#
.SYNOPSIS
    Returns the raw.githubusercontent.com URL of winget-app-install.ps1 in a commit.
#>
function Get-RmmInstallerUrl {
    param (
        [Parameter(Mandatory = $true)]
        [string]$Commit
    )

    return ('https://raw.githubusercontent.com/J-MaFf/winget-app-setup/{0}/winget-app-install.ps1' -f $Commit)
}

<#
.SYNOPSIS
    Returns the SHA256 of a file as upper-case hex, or $null when it cannot be read.
#>
function Get-RmmFileSha256 {
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    try {
        return (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToUpperInvariant()
    }
    catch {
        return $null
    }
}

<#
.SYNOPSIS
    Downloads a file, with three tries.
.DESCRIPTION
    TLS 1.2 is turned on first: Windows PowerShell 5.1 on older Windows may not offer it by default,
    and GitHub requires it. The progress bar is off, which makes Invoke-WebRequest in Windows
    PowerShell many times faster.
.RETURNS
    [bool] True when the file was downloaded.
#>
function Save-RmmInstallerDownload {
    param (
        [Parameter(Mandatory = $true)]
        [string]$Url,

        [Parameter(Mandatory = $true)]
        [string]$Destination,

        [Parameter(Mandatory = $false)]
        [int]$Attempts = 3,

        [Parameter(Mandatory = $false)]
        [int]$RetryDelaySeconds = 10
    )

    try {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    }
    catch {
        # Not settable here (PowerShell 7 uses TLS 1.2 or later anyway).
    }
    $ProgressPreference = 'SilentlyContinue'
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        try {
            Invoke-WebRequest -Uri $Url -OutFile $Destination -UseBasicParsing -TimeoutSec 120 -ErrorAction Stop
            return $true
        }
        catch {
            Write-RmmLine ('Download attempt {0} of {1} failed: {2}' -f $attempt, $Attempts, $_.Exception.Message) 'Yellow'
            if ($attempt -lt $Attempts) {
                Start-Sleep -Seconds ($RetryDelaySeconds * $attempt)
            }
        }
    }
    return $false
}

<#
.SYNOPSIS
    Runs a program, its output shown (and transcribed), and returns its exit code, or $null when it
    could not be started.
#>
function Invoke-RmmProcess {
    param (
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $false)]
        [string[]]$ArgumentList = @()
    )

    $global:LASTEXITCODE = $null
    try {
        # Through Out-Host: the output then reaches the console (and the RMM's log) and this
        # wrapper's transcript, and never the caller's return value.
        & $FilePath @ArgumentList | Out-Host
    }
    catch {
        Write-RmmLine "Could not start ${FilePath}: $($_.Exception.Message)" 'Red'
        return $null
    }
    return $global:LASTEXITCODE
}

<#
.SYNOPSIS
    Returns whether this is a 32-bit PowerShell on 64-bit Windows.
#>
function Test-Rmm32BitHostOn64BitWindows {
    return ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess)
}

<#
.SYNOPSIS
    Returns the Windows directory, without a trailing backslash.
#>
function Get-RmmWindowsDirectory {
    $windowsDirectory = $env:SystemRoot
    if (-not $windowsDirectory) {
        $windowsDirectory = $env:windir
    }
    if (-not $windowsDirectory) {
        $windowsDirectory = 'C:\Windows'
    }
    return $windowsDirectory.TrimEnd('\')
}

<#
.SYNOPSIS
    Returns the 64-bit Windows PowerShell as a 32-bit process reaches it: through Sysnative, which
    exists only for 32-bit processes.
#>
function Get-RmmSysnativePowerShellPath {
    return (Get-RmmWindowsDirectory) + '\Sysnative\WindowsPowerShell\v1.0\powershell.exe'
}

<#
.SYNOPSIS
    Returns Windows PowerShell's path in this process's own System32.
#>
function Get-RmmWindowsPowerShellPath {
    return (Get-RmmWindowsDirectory) + '\System32\WindowsPowerShell\v1.0\powershell.exe'
}

<#
.SYNOPSIS
    Returns the account this process runs as, or 'unknown'.
#>
function Get-RmmAccountName {
    try {
        return [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    }
    catch {
        return 'unknown'
    }
}

<#
.SYNOPSIS
    Turns the wrapper's bound parameters back into arguments, for the 64-bit relaunch.
.PARAMETER BoundParameters
    The script's $PSBoundParameters.
.RETURNS
    [string[]]
#>
function ConvertTo-RmmForwardedArgument {
    param (
        [Parameter(Mandatory = $true)]
        [System.Collections.IDictionary]$BoundParameters
    )

    $arguments = @()
    foreach ($name in @($BoundParameters.Keys | Sort-Object)) {
        $value = $BoundParameters[$name]
        if ($value -is [System.Management.Automation.SwitchParameter]) {
            if ($value.IsPresent) {
                $arguments += "-$name"
            }
        }
        elseif ($null -ne $value -and "$value" -ne '') {
            $arguments += @("-$name", "$value")
        }
    }
    return $arguments
}

<#
.SYNOPSIS
    Returns the deadline of a time budget that starts now, in the form the installer's
    -RunDeadlineUtc reads (yyyy-MM-ddTHH:mm:ssZ, UTC, to the second).
.PARAMETER Minutes
    The budget.
.PARAMETER NowUtc
    The start. Default: now.
.RETURNS
    [string]
#>
function Get-RmmRunDeadline {
    param (
        [Parameter(Mandatory = $true)]
        [int]$Minutes,

        [Parameter(Mandatory = $false)]
        [DateTime]$NowUtc = [DateTime]::UtcNow
    )

    return $NowUtc.ToUniversalTime().AddMinutes($Minutes).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

<#
.SYNOPSIS
    Creates a folder whose access list is set when it is created: SYSTEM and Administrators full
    control, inherited by everything inside, no entries inherited from its parent.
.DESCRIPTION
    No other account can add or replace anything in it, or turn it into a junction, at any moment.
    Does nothing when the path exists; the caller checks what is there.
.PARAMETER Path
    The folder to create.
.PARAMETER ReadableByUsers
    Also let BUILTIN\Users read it and what is in it (the logs folder).
#>
function New-RmmSecuredFolder {
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        [switch]$ReadableByUsers
    )

    $security = New-Object System.Security.AccessControl.DirectorySecurity
    $security.SetAccessRuleProtection($true, $false)
    $grants = @(@('S-1-5-18', 'FullControl'), @('S-1-5-32-544', 'FullControl'))
    if ($ReadableByUsers) {
        $grants += , @('S-1-5-32-545', 'ReadAndExecute')
    }
    foreach ($grant in $grants) {
        $identity = New-Object System.Security.Principal.SecurityIdentifier($grant[0])
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($identity, $grant[1], 'ContainerInherit, ObjectInherit', 'None', 'Allow')
        $security.AddAccessRule($rule)
    }
    if ($PSVersionTable.PSEdition -eq 'Core') {
        [System.IO.FileSystemAclExtensions]::Create((New-Object System.IO.DirectoryInfo($Path)), $security)
    }
    else {
        [void][System.IO.Directory]::CreateDirectory($Path, $security)
    }
}

<#
.SYNOPSIS
    Creates a new folder that only SYSTEM and Administrators can change, for the installer's copy.
.DESCRIPTION
    Named winget-app-setup-<32 hex digits>, the name the installer's housekeeping removes once it is
    a day old, should a run be killed before it removes the folder itself. The access list is set
    when the folder is created (New-RmmSecuredFolder), so no other account can add or replace a
    file in it in between.
.PARAMETER Root
    The folder to create it in (%SystemRoot%\Temp).
.RETURNS
    [string] The folder's path.
#>
function New-RmmRestrictedDirectory {
    param (
        [Parameter(Mandatory = $true)]
        [string]$Root
    )

    $path = Join-Path $Root ('winget-app-setup-' + [Guid]::NewGuid().ToString('N'))
    New-RmmSecuredFolder -Path $path
    return $path
}

<#
.SYNOPSIS
    Returns the attributes of a file system entry itself, never of what a link points to.
.RETURNS
    [System.IO.FileAttributes], or $null when nothing is at the path.
#>
function Get-RmmEntryAttribute {
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    try {
        return [System.IO.File]::GetAttributes($Path)
    }
    catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] {
        return $null
    }
}

<#
.SYNOPSIS
    Says why a folder could be changed by an account other than SYSTEM and Administrators, or
    returns $null when it cannot be.
.DESCRIPTION
    Its owner must be SYSTEM or Administrators, and no access entry that applies to the folder may
    let another account add, remove or rename what is in it, delete it, set its attributes (which
    turns an empty folder into a junction), change its access list or take ownership of it. Such a
    folder stays as it is: only an administrator could change it.
.RETURNS
    [string] What is wrong, or $null.
#>
function Get-RmmFolderTrustProblem {
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $trustedSids = @('S-1-5-18', 'S-1-5-32-544')
    # WriteData, AppendData, WriteExtendedAttributes, DeleteChild, WriteAttributes, Delete,
    # ChangePermissions, TakeOwnership, GENERIC_ALL, GENERIC_WRITE.
    $changeRights = 0x2 -bor 0x4 -bor 0x10 -bor 0x40 -bor 0x100 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x10000000 -bor 0x40000000
    $sidType = [System.Security.Principal.SecurityIdentifier]
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        $owner = $acl.GetOwner($sidType)
        $rules = @($acl.GetAccessRules($true, $true, $sidType))
    }
    catch {
        return "its owner and access list could not be read ($($_.Exception.Message))"
    }

    $problems = @()
    $ownerSid = ''
    if ($owner) {
        $ownerSid = [string]$owner.Value
    }
    if ($trustedSids -notcontains $ownerSid) {
        $problems += "it is owned by $ownerSid, not by SYSTEM or Administrators"
    }
    foreach ($rule in $rules) {
        $sid = [string]$rule.IdentityReference.Value
        $inheritOnly = (([int]$rule.PropagationFlags) -band 2) -ne 0
        if ([string]$rule.AccessControlType -ne 'Allow' -or $inheritOnly -or $trustedSids -contains $sid) {
            continue
        }
        if (([long]$rule.FileSystemRights -band $changeRights) -ne 0) {
            $problems += "$sid can change it"
        }
    }
    if ($problems.Count -eq 0) {
        return $null
    }
    return ($problems -join '; ')
}

<#
.SYNOPSIS
    Makes sure the transcript's folder and the folder above it are real folders that only SYSTEM and
    Administrators can change, and returns the transcript's folder.
.DESCRIPTION
    The wrapper writes its transcript as SYSTEM, before the installer has locked these folders, and
    any user can create %ProgramData%\winget-app-setup, or turn an empty folder there into a
    junction (wgt-gq8.46). For the folder above, then the transcript's folder:
      1. A link (junction, symbolic link or mount point) is removed, never followed.
      2. A missing folder is created with its access list set at creation (New-RmmSecuredFolder;
         the transcript's folder also lets BUILTIN\Users read, as the installer leaves it).
      3. An existing folder is used only when no account other than SYSTEM and Administrators can
         change it (Get-RmmFolderTrustProblem), and only while it is still not a link. The
         installer locks a folder that fails this, so a later run logs there.
.PARAMETER LogDirectory
    The transcript's folder, %ProgramData%\winget-app-setup\logs.
.PARAMETER LinkMessage
    A list each message about a removed link is also added to, so the transcript, which starts only
    afterwards, can repeat it (wgt-gq8.59).
.RETURNS
    [string] LogDirectory. Throws when it cannot be used; the wrapper then keeps no log.
#>
function Initialize-RmmLogDirectory {
    param (
        [Parameter(Mandatory = $true)]
        [string]$LogDirectory,

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [System.Collections.Generic.List[string]]$LinkMessage
    )

    $reparsePoint = [System.IO.FileAttributes]::ReparsePoint
    foreach ($folder in @((Split-Path -Parent $LogDirectory), $LogDirectory)) {
        $attributes = Get-RmmEntryAttribute -Path $folder
        if ($null -ne $attributes -and ($attributes -band $reparsePoint)) {
            if ($attributes -band [System.IO.FileAttributes]::Directory) {
                [System.IO.Directory]::Delete($folder, $false)
            }
            else {
                [System.IO.File]::Delete($folder)
            }
            if ($null -ne (Get-RmmEntryAttribute -Path $folder)) {
                throw "'$folder' is a link (a junction or symbolic link), and it could not be removed"
            }
            $message = "'{0}' was a link (a junction or symbolic link), not a folder. The link was removed without changing what it pointed to." -f $folder
            Write-RmmLine $message 'Yellow'
            if ($null -ne $LinkMessage) {
                $LinkMessage.Add($message)
            }
            $attributes = $null
        }
        if ($null -eq $attributes) {
            New-RmmSecuredFolder -Path $folder -ReadableByUsers:($folder -eq $LogDirectory)
        }
        elseif (($attributes -band [System.IO.FileAttributes]::Directory) -eq 0) {
            throw "'$folder' is a file, not a folder"
        }
        $problem = Get-RmmFolderTrustProblem -Path $folder
        if ($problem) {
            throw "'$folder' could be changed by an account other than SYSTEM and Administrators ($problem). The installer limits it, and the next run logs there"
        }
        $attributes = Get-RmmEntryAttribute -Path $folder
        if ($null -eq $attributes -or ($attributes -band $reparsePoint)) {
            throw "'$folder' was replaced while it was checked"
        }
    }
    return $LogDirectory
}

<#
.SYNOPSIS
    Creates a new, empty log file in a folder and returns its path, never opening an entry that is
    already there (wgt-gq8.58).
.DESCRIPTION
    A logs folder a standard user created before the installer locked it keeps what that user left
    in it. Each name is created with CreateNew, which fails on any existing entry, and then the next
    is tried: <Stem><Tail>, <Stem>-2<Tail>, <Stem>-3<Tail> and so on, up to 100 names.
.RETURNS
    [string] The new file's path. Throws when no name could be created.
#>
function New-RmmExclusiveLogFile {
    param (
        [Parameter(Mandatory = $true)]
        [string]$Directory,

        [Parameter(Mandatory = $true)]
        [string]$Stem,

        [Parameter(Mandatory = $true)]
        [string]$Tail
    )

    for ($number = 1; $number -le 100; $number++) {
        $name = $Stem + $Tail
        if ($number -gt 1) {
            $name = '{0}-{1}{2}' -f $Stem, $number, $Tail
        }
        $path = Join-Path $Directory $name
        # Windows' CreateNew follows a link whose target is missing and creates that target, so an
        # entry of any kind at the name (read without following it) takes the next name.
        if ($null -ne (Get-RmmEntryAttribute -Path $path)) {
            continue
        }
        try {
            $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            $stream.Dispose()
            return $path
        }
        catch {
            # Only an entry already at the name moves on to the next name; any other failure stops.
            if ($null -eq (Get-RmmEntryAttribute -Path $path)) {
                throw
            }
        }
    }
    throw ("No new log file could be created in '{0}': {1}{2} and the next 99 names are taken" -f $Directory, $Stem, $Tail)
}

<#
.SYNOPSIS
    Starts the wrapper's transcript: <LogDirectory>\install-<time>[-<n>]-rmm.log, created new
    (New-RmmExclusiveLogFile) in a folder Initialize-RmmLogDirectory has checked. A message about a
    link that folder check removed is repeated once the transcript runs.
.RETURNS
    [string] The transcript's path, or $null when it could not be started (the run goes on).
#>
function Start-RmmTranscript {
    param (
        [Parameter(Mandatory = $true)]
        [string]$LogDirectory
    )

    $linkMessages = New-Object System.Collections.Generic.List[string]
    $path = $null
    $started = $false
    try {
        $directory = Initialize-RmmLogDirectory -LogDirectory $LogDirectory -LinkMessage $linkMessages
        $path = New-RmmExclusiveLogFile -Directory $directory -Stem ('install-{0:yyyyMMdd-HHmmss}' -f (Get-Date)) -Tail '-rmm.log'
        [void](Start-Transcript -Path $path -ErrorAction Stop)
        $started = $true
        # Printed before the transcript started: repeated so the log has it too (wgt-gq8.59).
        foreach ($linkMessage in $linkMessages) {
            Write-RmmLine ('Before this log started: {0}' -f $linkMessage) 'Yellow'
        }
        return $path
    }
    catch {
        if ($path -and -not $started) {
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
        Write-RmmLine "Could not start the wrapper's log: $($_.Exception.Message). Continuing without it." 'Yellow'
        return $null
    }
}

<#
.SYNOPSIS
    Reads the TightVNC passwords from a text file of Password= and ControlPassword= lines.
.DESCRIPTION
    Everything after the first '=' is the password, unchanged. Other lines are ignored. Nothing is
    run, and no value is printed, so the file's content reaches neither the console nor the log.
.PARAMETER Path
    The file. Nothing is read when it is empty or does not exist.
.RETURNS
    [hashtable] The environment variables to set for the installer; empty when there are none.
#>
function Read-RmmTightVncPasswordFile {
    param (
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$Path
    )

    $variables = @{}
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $variables
    }
    try {
        $fileLines = [System.IO.File]::ReadAllLines($Path)
    }
    catch {
        Write-RmmLine "The TightVNC password file $Path could not be read, so no password is passed on." 'Yellow'
        return $variables
    }
    $names = @{
        'Password'        = 'WINGET_APP_SETUP_TIGHTVNC_PASSWORD'
        'ControlPassword' = 'WINGET_APP_SETUP_TIGHTVNC_CONTROL_PASSWORD'
    }
    foreach ($fileLine in $fileLines) {
        $name, $value = $fileLine -split '=', 2
        $name = ([string]$name).Trim()
        if ($names.ContainsKey($name) -and -not [string]::IsNullOrEmpty($value)) {
            $variables[$names[$name]] = $value
        }
    }
    if ($variables.Count -eq 0) {
        Write-RmmLine "The TightVNC password file $Path has no Password= or ControlPassword= line, so no password is passed on." 'Yellow'
    }
    return $variables
}

<#
.SYNOPSIS
    The machine phase: gets the pinned installer, checks it and runs it, and returns its exit code.
.DESCRIPTION
    See the script's description. Returns 5, without running anything, when it cannot run the
    installer it was asked for.
.PARAMETER ScriptPath
    This script's path, for the 64-bit relaunch.
.PARAMETER ForwardedArguments
    The arguments the relaunch passes on (ConvertTo-RmmForwardedArgument).
.PARAMETER PinnedCommit
    The pinned commit.
.PARAMETER PinnedSha256
    The pinned SHA256.
.PARAMETER MaxRuntimeMinutes
    The time budget to pass on with its deadline, counted from here; 0: none.
.PARAMETER RunDeadlineUtc
    The deadline the 32-bit stage set, which the 64-bit stage keeps; empty: counted from here.
.PARAMETER SystemInstallEngine
    'Cli' or 'WinGetClient', set as WINGET_APP_SETUP_SYSTEM_ENGINE while the installer runs; empty:
    the variable is left as it is.
.PARAMETER TightVncPasswordPath
    The TightVNC password file (Read-RmmTightVncPasswordFile); its passwords are set in the
    environment while the installer runs. Empty: none.
.PARAMETER LogDirectory
    Where the transcript goes. Default: %ProgramData%\winget-app-setup\logs.
.PARAMETER CopyRoot
    Where the installer's copy goes. Default: %SystemRoot%\Temp.
.RETURNS
    [int]
#>
function Invoke-RmmMachinePhase {
    param (
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ScriptPath,

        [Parameter(Mandatory = $false)]
        [string[]]$ForwardedArguments = @(),

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$InstallerPath,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$InstallerSha256,

        [Parameter(Mandatory = $false)]
        [switch]$SkipSystemCheck,

        [Parameter(Mandatory = $false)]
        [switch]$From32BitHost,

        [Parameter(Mandatory = $false)]
        [int]$MaxRuntimeMinutes = 0,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$RunDeadlineUtc,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$SystemInstallEngine,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$PinnedCommit,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$PinnedSha256,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$TightVncPasswordPath,

        [Parameter(Mandatory = $false)]
        [string]$LogDirectory = (Join-Path $env:ProgramData 'winget-app-setup\logs'),

        [Parameter(Mandatory = $false)]
        [string]$CopyRoot = ((Get-RmmWindowsDirectory) + '\Temp')
    )

    if (Test-Rmm32BitHostOn64BitWindows) {
        if ([string]::IsNullOrWhiteSpace($ScriptPath)) {
            Write-RmmLine 'This is a 32-bit PowerShell on 64-bit Windows, and the wrapper cannot relaunch itself in 64-bit Windows PowerShell because it was not started from a file. Run it as a script file (-File). Nothing was installed.' 'Red'
            return 5
        }
        $nativePowerShell = Get-RmmSysnativePowerShellPath
        Write-RmmLine "This is a 32-bit PowerShell on 64-bit Windows (as Endpoint Central's 32-bit agent starts scripts): relaunching in 64-bit Windows PowerShell ($nativePowerShell)."
        # A wrapper started without parameters forwards none: ConvertTo-RmmForwardedArgument's empty
        # array reaches here as $null, and @($null) would add one empty argument. Windows PowerShell
        # drops an empty argument to a program; a 32-bit PowerShell 7.3 or later passes it on as "",
        # which the relaunched wrapper binds to its first positional parameter, -InstallerPath (the
        # same flaw rmm/Get-WingetFleetHealth.ps1 and rmm/Repair-WauLogonTrigger.ps1 had).
        $forwarded = @($ForwardedArguments | Where-Object { -not [string]::IsNullOrEmpty($_) })
        # The time budget's clock starts here, so the relaunch's start-up counts too.
        if ($MaxRuntimeMinutes -gt 0 -and [string]::IsNullOrWhiteSpace($RunDeadlineUtc)) {
            $forwarded += @('-RunDeadlineUtc', (Get-RmmRunDeadline -Minutes $MaxRuntimeMinutes))
        }
        $relaunchArguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath) + $forwarded + @('-From32BitHost')
        $relaunchExitCode = Invoke-RmmProcess -FilePath $nativePowerShell -ArgumentList $relaunchArguments
        if ($null -eq $relaunchExitCode) {
            Write-RmmLine 'The 64-bit relaunch could not be started. Nothing was installed.' 'Red'
            return 5
        }
        return [int]$relaunchExitCode
    }

    # The time budget counts from the wrapper's start: the 32-bit stage's deadline, or from here,
    # before the download.
    $budgetDeadlineUtc = $null
    if ($MaxRuntimeMinutes -gt 0) {
        $budgetDeadlineUtc = $RunDeadlineUtc
        if ([string]::IsNullOrWhiteSpace($budgetDeadlineUtc)) {
            $budgetDeadlineUtc = Get-RmmRunDeadline -Minutes $MaxRuntimeMinutes
        }
    }
    $transcriptPath = Start-RmmTranscript -LogDirectory $LogDirectory
    $copyDirectory = $null
    $engineVariableSet = $false
    $savedEngineVariable = $null
    $savedPasswordVariables = @{}
    try {
        Write-RmmLine ('winget-app-setup RMM wrapper (machine phase): running as {0}, 64-bit process: {1}, PowerShell {2}.' -f (Get-RmmAccountName), [Environment]::Is64BitProcess, $PSVersionTable.PSVersion)
        if ($From32BitHost) {
            Write-RmmLine 'Started by a 32-bit PowerShell on 64-bit Windows, and relaunched in 64-bit Windows PowerShell through Sysnative.'
        }
        if ($budgetDeadlineUtc) {
            Write-RmmLine ('Time budget: {0} minutes, until {1}: the installer starts no app install after that and exits 9 for the next run to finish.' -f $MaxRuntimeMinutes, $budgetDeadlineUtc)
        }

        $expectedSha256 = $InstallerSha256
        if ([string]::IsNullOrWhiteSpace($expectedSha256)) {
            $expectedSha256 = $PinnedSha256
        }
        $url = $null
        if (-not [string]::IsNullOrWhiteSpace($InstallerPath)) {
            if (-not (Test-RmmSha256 -Hash $expectedSha256)) {
                Write-RmmLine "There is no SHA256 to check $InstallerPath against: pass -InstallerSha256, or set the pins at the top of this script. Nothing was installed." 'Red'
                return 5
            }
            Write-RmmLine "Installer: the local file $InstallerPath, expected SHA256 $expectedSha256."
        }
        else {
            if (-not (Test-RmmPinnedCommit -Commit $PinnedCommit) -or -not (Test-RmmSha256 -Hash $PinnedSha256)) {
                Write-RmmLine 'This wrapper has no pinned installer yet: set PinnedInstallerCommit and PinnedInstallerSha256 at the top of the script (pwsh -File build/Set-RmmInstallerPin.ps1 -Commit <commit on main>), then upload it again. Nothing was installed.' 'Red'
                return 5
            }
            $url = Get-RmmInstallerUrl -Commit $PinnedCommit
            Write-RmmLine "Installer: $url, expected SHA256 $expectedSha256."
        }

        $copyDirectory = New-RmmRestrictedDirectory -Root $CopyRoot
        $copyPath = Join-Path $copyDirectory 'winget-app-install.ps1'
        if ($url) {
            if (-not (Save-RmmInstallerDownload -Url $url -Destination $copyPath)) {
                Write-RmmLine "Could not download $url. Nothing was installed." 'Red'
                return 5
            }
        }
        else {
            Copy-Item -LiteralPath $InstallerPath -Destination $copyPath -ErrorAction Stop
        }
        $actualSha256 = Get-RmmFileSha256 -Path $copyPath
        if ($actualSha256 -ne $expectedSha256.ToUpperInvariant()) {
            Write-RmmLine "The installer's SHA256 is $actualSha256, not the expected $expectedSha256, so it was not run. Nothing was installed." 'Red'
            return 5
        }
        Write-RmmLine "Installer checked (SHA256 $actualSha256)."

        $installerArguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $copyPath, '-NonInteractive')
        if ($SkipSystemCheck) {
            $installerArguments += '-SkipSystemCheck'
        }
        if ($budgetDeadlineUtc) {
            $installerArguments += @('-MaxRuntimeMinutes', [string]$MaxRuntimeMinutes, '-RunDeadlineUtc', $budgetDeadlineUtc)
        }
        # An environment variable, not an argument: it reaches the installer's PowerShell 7 relaunch
        # by inheritance, and an older pinned installer ignores it.
        if (-not [string]::IsNullOrWhiteSpace($SystemInstallEngine)) {
            $savedEngineVariable = [Environment]::GetEnvironmentVariable('WINGET_APP_SETUP_SYSTEM_ENGINE')
            $engineVariableSet = $true
            [Environment]::SetEnvironmentVariable('WINGET_APP_SETUP_SYSTEM_ENGINE', $SystemInstallEngine)
            Write-RmmLine ('Install engine requested: {0} (WINGET_APP_SETUP_SYSTEM_ENGINE, read by installer builds that support it).' -f $SystemInstallEngine)
        }
        # Environment variables, as above: never arguments, which process auditing records.
        $passwordVariables = Read-RmmTightVncPasswordFile -Path $TightVncPasswordPath
        foreach ($name in @($passwordVariables.Keys | Sort-Object)) {
            $savedPasswordVariables[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $passwordVariables[$name])
            Write-RmmLine "$name set from the TightVNC password file (value not shown)."
        }
        $windowsPowerShell = Get-RmmWindowsPowerShellPath
        Write-RmmLine ('Running: {0} {1}' -f $windowsPowerShell, ($installerArguments -join ' '))
        $installerExitCode = Invoke-RmmProcess -FilePath $windowsPowerShell -ArgumentList $installerArguments
        if ($null -eq $installerExitCode) {
            Write-RmmLine 'The installer could not be started. Nothing was installed.' 'Red'
            return 5
        }
        Write-RmmLine ('The installer exited with {0}. Its transcripts and last-run.json are in {1}.' -f $installerExitCode, $LogDirectory)
        return [int]$installerExitCode
    }
    catch {
        Write-RmmLine "The wrapper stopped on an unexpected error: $($_.Exception.Message)" 'Red'
        return 5
    }
    finally {
        if ($engineVariableSet) {
            [Environment]::SetEnvironmentVariable('WINGET_APP_SETUP_SYSTEM_ENGINE', $savedEngineVariable)
        }
        foreach ($name in @($savedPasswordVariables.Keys)) {
            [Environment]::SetEnvironmentVariable($name, $savedPasswordVariables[$name])
        }
        if ($copyDirectory) {
            Remove-Item -LiteralPath $copyDirectory -Recurse -Force -ErrorAction SilentlyContinue
        }
        if ($transcriptPath) {
            try {
                [void](Stop-Transcript)
            }
            catch {
            }
        }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $tightVncPasswordPath = ''
    if ($PSScriptRoot) {
        $tightVncPasswordPath = Join-Path $PSScriptRoot 'tightvnc-passwords.txt'
    }
    $machinePhaseExitCode = Invoke-RmmMachinePhase -ScriptPath $PSCommandPath -ForwardedArguments (ConvertTo-RmmForwardedArgument -BoundParameters $PSBoundParameters) -InstallerPath $InstallerPath -InstallerSha256 $InstallerSha256 -SkipSystemCheck:$SkipSystemCheck -From32BitHost:$From32BitHost -MaxRuntimeMinutes $MaxRuntimeMinutes -RunDeadlineUtc $RunDeadlineUtc -SystemInstallEngine $SystemInstallEngine -PinnedCommit $PinnedInstallerCommit -PinnedSha256 $PinnedInstallerSha256 -TightVncPasswordPath $tightVncPasswordPath
    exit ([int](@($machinePhaseExitCode)[-1]))
}
