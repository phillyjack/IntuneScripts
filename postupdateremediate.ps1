# Intune Remediations remediation script
# Runs DISM /Online /Cleanup-Image /StartComponentCleanup /NoRestart
# Does NOT use /ResetBase.
#
# Exit 0 = completed, already processed, or cleanup deferred
# Exit 1 = remediation failed
#
# LastResetBaseBuild is retained for compatibility with detection.
# Here it records successful StartComponentCleanup, NOT ResetBase.

$ErrorActionPreference = 'Stop'

$StatePath = 'HKLM:\SOFTWARE\TLB\IntuneRemediation\ComponentCleanup'

# Must match the detection script.
$MinimumBuildAgeHours = 30 * 24

$LogDirectory = Join-Path $env:ProgramData `
    'Microsoft\IntuneManagementExtension\Logs'

$LogPath = Join-Path $LogDirectory 'PostUpdateRemediate.log'
$LogReady = $false

function Write-RemediationLog {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [System.Collections.IDictionary]$Values
    )

    if (-not $script:LogReady) {
        return
    }

    try {
        $details = if ($null -ne $Values) {
            ' ' + (ConvertTo-Json -InputObject $Values -Depth 4 -Compress)
        }
        else {
            ''
        }

        Add-Content -LiteralPath $script:LogPath -Encoding UTF8 `
            -ErrorAction Stop -Value (
                '{0} [PID:{1}] {2}{3}' -f
                [DateTime]::UtcNow.ToString('o'),
                $PID,
                $Message,
                $details
            )
    }
    catch {
        Write-Warning "Unable to write remediation log: $($_.Exception.Message)"
    }
}

function Write-RemediationResult {
    param(
        [string]$Message,
        [int]$ExitCode
    )

    Write-RemediationLog -Message $Message -Values @{
        ExitCode = $ExitCode
    }

    Write-Output $Message
}

function Get-CurrentBuildKey {
    $os = Get-ItemProperty -LiteralPath `
        'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'

    $build = if ($os.CurrentBuildNumber) {
        [string]$os.CurrentBuildNumber
    }
    else {
        [string]$os.CurrentBuild
    }

    if ([string]::IsNullOrWhiteSpace($build)) {
        throw 'Unable to determine the current Windows build.'
    }

    $ubr = if ($null -ne $os.UBR) {
        [string]$os.UBR
    }
    else {
        '0'
    }

    return "$build.$ubr"
}

function Test-PendingReboot {
    $rebootKeys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    )

    $pending = $false

    foreach ($key in $rebootKeys) {
        $exists = Test-Path -LiteralPath $key

        Write-RemediationLog -Message 'Checked reboot registry key.' -Values @{
            Key = $key
            Exists = $exists
        }

        if ($exists) {
            $pending = $true
        }
    }

    # Read the key without requiring the optional property to exist.
    $sessionManager = Get-ItemProperty -LiteralPath `
        'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'

    Write-RemediationLog `
        -Message 'Pending file rename operations are advisory only.' `
        -Values @{
            PendingFileRenameOperations = $sessionManager.PendingFileRenameOperations
        }

    return $pending
}

try {
    New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
    $LogReady = $true
}
catch {
    Write-Warning "Unable to create log directory: $($_.Exception.Message)"
}

Write-RemediationLog -Message 'Remediation started.' -Values @{
    StatePath = $StatePath
    MinimumBuildAgeHours = $MinimumBuildAgeHours
    PSVersion = $PSVersionTable.PSVersion.ToString()
    Is64BitProcess = [Environment]::Is64BitProcess
}

try {
    if ([Environment]::Is64BitOperatingSystem -and
        -not [Environment]::Is64BitProcess) {

        throw 'Configure this remediation to run in 64-bit PowerShell.'
    }

    $currentBuild = Get-CurrentBuildKey

    Write-RemediationLog -Message 'Read current build.' -Values @{
        CurrentBuild = $currentBuild
    }

    if (Test-PendingReboot) {
        Write-RemediationResult `
            -Message "Cleanup deferred: restart pending for build $currentBuild." `
            -ExitCode 0
        exit 0
    }

    if (-not (Test-Path -LiteralPath $StatePath)) {
        Write-RemediationResult `
            -Message 'Cleanup deferred: state missing; detection must run first.' `
            -ExitCode 0
        exit 0
    }

    $state = Get-ItemProperty -LiteralPath $StatePath

    Write-RemediationLog -Message 'Read cleanup state.' -Values @{
        LastResetBaseBuild = [string]$state.LastResetBaseBuild
        ObservedBuild = [string]$state.ObservedBuild
        ObservedBuildUtc = [string]$state.ObservedBuildUtc
    }

    if ([string]$state.LastResetBaseBuild -eq $currentBuild) {
        Write-RemediationResult `
            -Message "Build $currentBuild already processed or baselined." `
            -ExitCode 0
        exit 0
    }

    if ([string]$state.ObservedBuild -ne $currentBuild) {
        Write-RemediationResult `
            -Message 'Cleanup deferred: build differs from detection state.' `
            -ExitCode 0
        exit 0
    }

    $observedUtc = [DateTime]::MinValue

    $validTimestamp = [DateTime]::TryParse(
        [string]$state.ObservedBuildUtc,
        [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::RoundtripKind,
        [ref]$observedUtc
    )

    if (-not $validTimestamp) {
        Write-RemediationResult `
            -Message 'Cleanup deferred: invalid timestamp; rerun detection.' `
            -ExitCode 0
        exit 0
    }

    $ageHours = (
        [DateTime]::UtcNow - $observedUtc.ToUniversalTime()
    ).TotalHours

    Write-RemediationLog -Message 'Checked stabilization timer.' -Values @{
        AgeHours = $ageHours
        MinimumBuildAgeHours = $MinimumBuildAgeHours
    }

    if ($ageHours -lt $MinimumBuildAgeHours) {
        Write-RemediationResult -Message (
            'Cleanup deferred: build {0} observed for {1:N1} hours; requires {2}.' -f
            $currentBuild, $ageHours, $MinimumBuildAgeHours
        ) -ExitCode 0
        exit 0
    }

    $dismPath = Join-Path $env:SystemRoot 'System32\dism.exe'

    if (-not (Test-Path -LiteralPath $dismPath)) {
        throw "DISM executable not found: $dismPath"
    }

    # Capture the latest run's console output in the IME Logs directory.
    $stdoutPath = Join-Path $LogDirectory 'PostUpdateDISM.stdout.log'
    $stderrPath = Join-Path $LogDirectory 'PostUpdateDISM.stderr.log'

    $arguments = @(
        '/Online'
        '/Cleanup-Image'
        '/StartComponentCleanup'
        '/NoRestart'
    )

    Write-RemediationLog -Message 'Starting DISM.' -Values @{
        Executable = $dismPath
        Arguments = $arguments
        StdoutPath = $stdoutPath
        StderrPath = $stderrPath
    }

    $process = Start-Process -FilePath $dismPath `
        -ArgumentList $arguments `
        -RedirectStandardOutput $stdoutPath `
        -RedirectStandardError $stderrPath `
        -WindowStyle Hidden `
        -Wait `
        -PassThru

    $dismExitCode = $process.ExitCode

    Write-RemediationLog -Message 'DISM finished.' -Values @{
        DismExitCode = $dismExitCode
    }

    # 0 = success; 3010 = success, restart required.
    if ($dismExitCode -notin @(0, 3010)) {
        throw "DISM returned exit code $dismExitCode. Check the DISM output logs."
    }

    $buildAfterCleanup = Get-CurrentBuildKey

    if ($buildAfterCleanup -ne $currentBuild) {
        Write-RemediationResult `
            -Message 'DISM succeeded, but the build changed; completion not recorded.' `
            -ExitCode 0
        exit 0
    }

    # Write diagnostic values first, then the completion marker.
    New-ItemProperty -LiteralPath $StatePath `
        -Name 'LastComponentCleanupUtc' `
        -Value ([DateTime]::UtcNow.ToString('o')) `
        -PropertyType String -Force | Out-Null

    New-ItemProperty -LiteralPath $StatePath `
        -Name 'LastComponentCleanupExitCode' `
        -Value $dismExitCode `
        -PropertyType DWord -Force | Out-Null

    # Legacy name required by the existing detection script.
    New-ItemProperty -LiteralPath $StatePath `
        -Name 'LastResetBaseBuild' `
        -Value $currentBuild `
        -PropertyType String -Force | Out-Null

    $message = if ($dismExitCode -eq 3010) {
        "Component cleanup succeeded for build $currentBuild; restart required. No restart initiated."
    }
    else {
        "Component cleanup succeeded for build $currentBuild."
    }

    Write-RemediationResult -Message $message -ExitCode 0
    exit 0
}
catch {
    Write-RemediationLog -Message 'Remediation failed.' -Values @{
        Error = $_.ToString()
        Exception = $_.Exception.ToString()
        ScriptStackTrace = $_.ScriptStackTrace
        PositionMessage = $_.InvocationInfo.PositionMessage
    }

    Write-RemediationResult `
        -Message "Component cleanup failed: $($_.Exception.Message)" `
        -ExitCode 1
    exit 1
}