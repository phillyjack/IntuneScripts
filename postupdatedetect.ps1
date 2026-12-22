# Intune Remediations detection script
# Exit 1 = run remediation
# Exit 0 = compliant or cleanup currently deferred
# Logs script values and decisions to the IME Logs directory for diagnostics collection.
# Only CBS and Windows Update reboot flags block cleanup; file rename operations are advisory.

$ErrorActionPreference = 'Stop'

$StatePath = 'HKLM:\SOFTWARE\TLB\IntuneRemediation\ComponentCleanup'

# Give a newly installed build time to complete servicing and restart.
$MinimumBuildAgeHours = 30 * 24

# If $true, the first deployment records the current build without running DISM.
# After your initial deployment is established, you can change this to $false
# if you want newly enrolled devices cleaned after the stabilization period.
$InitializeWithoutCleanup = $false

$LogPath = Join-Path $env:ProgramData 'Microsoft\IntuneManagementExtension\Logs\PostUpdateDetect.log'
$LogReady = $false

function Write-DetectionLog {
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

        Add-Content -LiteralPath $script:LogPath -Encoding UTF8 -ErrorAction Stop -Value (
            '{0} [PID:{1}] {2}{3}' -f [DateTime]::UtcNow.ToString('o'), $PID, $Message, $details
        )
    }
    catch {
        Write-Warning "Unable to write detection log '$script:LogPath': $($_.Exception.Message)"
    }
}

function Write-DetectionResult {
    param(
        [string]$Message,
        [int]$ExitCode
    )

    Write-DetectionLog -Message $Message -Values @{ ExitCode = $ExitCode }
    Write-Output $Message
}

function Get-CurrentBuildKey {
    $os = Get-ItemProperty `
        -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'

    Write-DetectionLog -Message 'Read OS build values.' -Values @{
        CurrentBuildNumber = $os.CurrentBuildNumber
        CurrentBuild = $os.CurrentBuild
        UBR = $os.UBR
    }

    $build = if ($os.CurrentBuildNumber) {
        [string]$os.CurrentBuildNumber
    }
    else {
        [string]$os.CurrentBuild
    }

    $ubr = if ($null -ne $os.UBR) {
        [string]$os.UBR
    }
    else {
        '0'
    }

    Write-DetectionLog -Message 'Resolved build key.' -Values @{ build = $build; ubr = $ubr }
    return "$build.$ubr"
}

function Test-PendingReboot {
    $rebootKeys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    )
    Write-DetectionLog -Message 'Checking reboot registry keys.' -Values @{ rebootKeys = $rebootKeys }

    foreach ($key in $rebootKeys) {
        $keyExists = Test-Path -LiteralPath $key
        Write-DetectionLog -Message 'Checked reboot registry key.' -Values @{
            key = $key
            keyExists = $keyExists
        }
        if ($keyExists) {
            return $true
        }
    }

    $sessionManager = Get-ItemProperty `
        -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' `
        -Name 'PendingFileRenameOperations' `
        -ErrorAction SilentlyContinue

    Write-DetectionLog -Message 'Read pending file rename operations (advisory only; not a cleanup blocker).' -Values @{
        PendingFileRenameOperations = $sessionManager.PendingFileRenameOperations
    }
    return $false
}

try {
    New-Item -ItemType Directory -Path (Split-Path -Parent $LogPath) -Force | Out-Null
    $LogReady = $true
}
catch {
    Write-Warning "Unable to create detection log directory for '$LogPath': $($_.Exception.Message)"
}

Write-DetectionLog -Message 'Detection started.' -Values @{
    StatePath = $StatePath
    MinimumBuildAgeHours = $MinimumBuildAgeHours
    InitializeWithoutCleanup = $InitializeWithoutCleanup
    LogPath = $LogPath
    ErrorActionPreference = [string]$ErrorActionPreference
    PSVersion = $PSVersionTable.PSVersion.ToString()
    Is64BitProcess = [Environment]::Is64BitProcess
}

try {
    $currentBuild = Get-CurrentBuildKey
    Write-DetectionLog -Message 'Read current build.' -Values @{ currentBuild = $currentBuild }

    $pendingReboot = Test-PendingReboot
    Write-DetectionLog -Message 'Evaluated pending restart.' -Values @{ pendingReboot = $pendingReboot }
    if ($pendingReboot) {
        Write-DetectionResult -Message "Cleanup deferred: restart pending for build $currentBuild." -ExitCode 0
        exit 0
    }

    if (-not (Test-Path -LiteralPath $StatePath)) {
        Write-DetectionLog -Message 'Creating missing state registry key.' -Values @{ StatePath = $StatePath }
        New-Item -Path $StatePath -Force | Out-Null
    }

    $state = Get-ItemProperty `
        -LiteralPath $StatePath `
        -ErrorAction SilentlyContinue

    $lastCleanedBuild = [string]$state.LastResetBaseBuild
    $observedBuild    = [string]$state.ObservedBuild
    $observedUtcText  = [string]$state.ObservedBuildUtc
    Write-DetectionLog -Message 'Read cleanup state.' -Values @{
        lastCleanedBuild = $lastCleanedBuild
        observedBuild = $observedBuild
        observedUtcText = $observedUtcText
    }

    if ([string]::IsNullOrWhiteSpace($lastCleanedBuild) -and
        [string]::IsNullOrWhiteSpace($observedBuild) -and
        $InitializeWithoutCleanup) {

        New-ItemProperty `
            -LiteralPath $StatePath `
            -Name 'LastResetBaseBuild' `
            -Value $currentBuild `
            -PropertyType String `
            -Force | Out-Null

        New-ItemProperty `
            -LiteralPath $StatePath `
            -Name 'ObservedBuild' `
            -Value $currentBuild `
            -PropertyType String `
            -Force | Out-Null

        $observedUtcText = (Get-Date).ToUniversalTime().ToString('o')
        Write-DetectionLog -Message 'Initializing cleanup state.' -Values @{
            currentBuild = $currentBuild
            observedUtcText = $observedUtcText
        }
        New-ItemProperty `
            -LiteralPath $StatePath `
            -Name 'ObservedBuildUtc' `
            -Value $observedUtcText `
            -PropertyType String `
            -Force | Out-Null

        Write-DetectionResult -Message "Initialized at build $currentBuild; no cleanup requested." -ExitCode 0
        exit 0
    }

    if ($lastCleanedBuild -eq $currentBuild) {
        Write-DetectionResult -Message "Build $currentBuild already processed or baselined for component cleanup." -ExitCode 0
        exit 0
    }

    # Start the stabilization timer when a new build is first observed.
    if ($observedBuild -ne $currentBuild) {
        $observedUtcText = (Get-Date).ToUniversalTime().ToString('o')
        Write-DetectionLog -Message 'Starting stabilization timer.' -Values @{
            currentBuild = $currentBuild
            observedUtcText = $observedUtcText
        }
        New-ItemProperty `
            -LiteralPath $StatePath `
            -Name 'ObservedBuildUtc' `
            -Value $observedUtcText `
            -PropertyType String `
            -Force | Out-Null

        New-ItemProperty `
            -LiteralPath $StatePath `
            -Name 'ObservedBuild' `
            -Value $currentBuild `
            -PropertyType String `
            -Force | Out-Null

        Write-DetectionResult -Message "New build $currentBuild observed; stabilization timer started." -ExitCode 0
        exit 0
    }

    $observedUtc = [DateTime]::MinValue

    if (-not [DateTime]::TryParse(
        $observedUtcText,
        [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::RoundtripKind,
        [ref]$observedUtc
    )) {
        Write-DetectionLog -Message 'Invalid build timestamp; resetting timer.' -Values @{
            observedUtcText = $observedUtcText
            observedUtc = $observedUtc.ToString('o')
        }
        $observedUtcText = (Get-Date).ToUniversalTime().ToString('o')
        Write-DetectionLog -Message 'Writing replacement timestamp.' -Values @{ observedUtcText = $observedUtcText }
        New-ItemProperty `
            -LiteralPath $StatePath `
            -Name 'ObservedBuildUtc' `
            -Value $observedUtcText `
            -PropertyType String `
            -Force | Out-Null

        Write-DetectionResult -Message "Build timestamp initialized for $currentBuild." -ExitCode 0
        exit 0
    }

    $buildAge = (Get-Date).ToUniversalTime() - $observedUtc.ToUniversalTime()
    Write-DetectionLog -Message 'Calculated build age.' -Values @{
        observedUtc = $observedUtc.ToString('o')
        buildAge = $buildAge.ToString()
        buildAgeTotalHours = $buildAge.TotalHours
        MinimumBuildAgeHours = $MinimumBuildAgeHours
    }

    if ($buildAge.TotalHours -lt $MinimumBuildAgeHours) {
        Write-DetectionResult -Message (
            "Build {0} has been stable for {1:N1} hours; waiting for {2} hours." -f
            $currentBuild,
            $buildAge.TotalHours,
            $MinimumBuildAgeHours
        ) -ExitCode 0
        exit 0
    }

    Write-DetectionResult -Message "Component cleanup required for build $currentBuild." -ExitCode 1
    exit 1
}
catch {
    Write-DetectionLog -Message 'Detection failed.' -Values @{
        Error = $_.ToString()
        Exception = $_.Exception.ToString()
        ScriptStackTrace = $_.ScriptStackTrace
        PositionMessage = $_.InvocationInfo.PositionMessage
        ExitCode = 0
    }
    # Do not trigger an irreversible operation if detection is uncertain.
    Write-DetectionResult -Message "Detection error: $($_.Exception.Message)" -ExitCode 0
    exit 0
}
