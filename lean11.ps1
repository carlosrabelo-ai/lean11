<#
.SYNOPSIS
    Lean11 - Modular Windows 11 Image Optimizer and System Debloater

.DESCRIPTION
    PowerShell-based optimizer for Windows 11 with dual operation modes:
    
    1. Image Mode: Optimizes Windows 11 installation ISO images
    2. Debloat Mode: Removes bloat from live Windows 11 installations

    Key capabilities:
    - Dual-mode operation (Image/Debloat)
    - Hashtable-driven configuration
    - Multi-level structured logging
    - Selective package preservation via -KeepPackages
    - Hardware requirement bypass (Image mode)
    - Privacy and telemetry neutralization
    - OneDrive removal option
    - Registry optimizations
    - Scheduled task management

.PARAMETER Mode
    Operation mode: 'Image' (default) or 'Debloat'
    Image: Optimizes ISO installation media
    Debloat: Cleans live Windows 11 system

.PARAMETER ISO
    Drive letter of mounted Windows 11 ISO (e.g., E) or path to ISO file (Image mode only)
    If a file path is provided, the ISO will be mounted automatically

.PARAMETER SCRATCH
    Optional drive letter for temporary workspace (Image mode only)

.PARAMETER KeepPackages
    String array of package name patterns to preserve
    Example: "WindowsTerminal","Calculator"

.PARAMETER SkipOneDrive
    Skip OneDrive removal (Image and Debloat modes)

.PARAMETER KeepWorkDir
    Preserve working and mount directories after Image mode completes or fails (Image mode only)

.PARAMETER SkipRegistryOptimizations
    Skip registry optimizations (Debloat mode only)

.PARAMETER SkipScheduledTasks
    Skip telemetry task disablement (Debloat mode only)

.PARAMETER ProductKey
    Optional product key for Windows activation
    If provided, will be included in autounattend.xml via Microsoft-Windows-Shell-Setup
    WARNING: Use your own legitimate product key

.PARAMETER NonInteractive
    Skip interactive prompts (e.g. Press Enter to exit). Fail closed on ambiguous errors.

.PARAMETER ImageIndex
    Optional Windows edition index to select from install.esd or install.wim (Image mode only; enables fully unattended -NonInteractive runs on multi-edition ISOs)

.PARAMETER Compression
    Export compression for Image mode: 'Recovery' (default, outputs sources\install.esd with /Compress:recovery) or 'Max' (outputs sources\install.wim with /Compress:max)

.EXAMPLE
    # Image mode: Create optimized ISO with mounted drive
    .\lean11.ps1 -Mode Image -ISO E -SCRATCH D

.EXAMPLE
    # Image mode: Auto-mount ISO from file path
    .\lean11.ps1 -Mode Image -ISO "C:\ISOs\Win11.iso" -SCRATCH D

.EXAMPLE
    # Image mode: Unattended multi-edition ISO build
    .\lean11.ps1 -Mode Image -ISO "C:\ISOs\Win11.iso" -SCRATCH D -ImageIndex 6 -NonInteractive

.EXAMPLE
    # Image mode: Keep specific removal-list packages
    .\lean11.ps1 -ISO E -KeepPackages "Xbox","Teams"

.EXAMPLE
    # Debloat mode: Clean live system (supports -WhatIf for dry-run)
    .\lean11.ps1 -Mode Debloat
    .\lean11.ps1 -Mode Debloat -WhatIf

.EXAMPLE
    # Debloat mode: Keep Copilot and Office Hub, skip OneDrive removal
    .\lean11.ps1 -Mode Debloat -KeepPackages "Copilot","OfficeHub" -SkipOneDrive

.EXAMPLE
    # Image mode: With product key for automatic activation
    .\lean11.ps1 -Mode Image -ISO E -SCRATCH D -ProductKey "XXXXX-XXXXX-XXXXX-XXXXX-XXXXX"

.NOTES
    Project: Lean11
    Version: 1.1.0
    Date: 2026-12-16
    Runtime: PowerShell 5.1+
    Privileges: Administrator required

    Implementation: Modular architecture with declarative configuration
    Based on official Microsoft DISM and Windows ADK documentation
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param (
    [Parameter(Mandatory=$false)]
    [ValidateSet('Image', 'Debloat')]
    [string]$Mode = 'Image',

    [Parameter(Mandatory=$false)]
    [ValidateScript({
        if ($_ -match '^[c-zC-Z]:?\\?$') { return $true }
        if ($_ -match '\.iso$') { return $true }
        throw "ISO must be a drive letter (E or E:) or a path to an .iso file."
    })]
    [string]$ISO,

    [Parameter(Mandatory=$false)]
    [ValidatePattern('^[c-zC-Z]:?\\?$')]
    [string]$SCRATCH,

    [Parameter(Mandatory=$false)]
    [string[]]$KeepPackages = @(),

    [Parameter(Mandatory=$false)]
    [switch]$SkipOneDrive,

    [Parameter(Mandatory=$false)]
    [switch]$SkipRegistryOptimizations,

    [Parameter(Mandatory=$false)]
    [switch]$SkipScheduledTasks,

    [Parameter(Mandatory=$false)]
    [string]$ProductKey,

    [Parameter(Mandatory=$false)]
    [switch]$NonInteractive,

    [Parameter(Mandatory=$false)]
    [ValidateRange(1, 100)]
    [int]$ImageIndex,

    [Parameter(Mandatory=$false)]
    [ValidateSet('Recovery', 'Max')]
    [string]$Compression = 'Recovery',

    [Parameter(Mandatory=$false)]
    [switch]$KeepWorkDir
)

# Import required modules (only if running locally)
if ($PSScriptRoot) {
    Import-Module DISM -ErrorAction SilentlyContinue
}

$Script:Config = @{
    ProjectName = 'Lean11'
    Version = '1.1.0'
    LogPrefix = 'lean11'
    IsoName = 'lean11.iso'
    WorkDir = 'lean11_work'
    MountDir = 'lean11_mount'
    OscdimgUrl = 'https://msdl.microsoft.com/download/symbols/oscdimg.exe/3D44737265000/oscdimg.exe'
    # PE TimeDateStamp|SizeOfImage identity from the Microsoft symbol-server path above
    OscdimgSymbolId = '3D44737265000'
    # Used when re-elevating after irm/iex (no local -File path)
    RemoteScriptUrl = 'https://raw.githubusercontent.com/carlosrabelo-ai/lean11/master/lean11.ps1'
}

$Script:Paths = @{
    ScriptRoot = $PSScriptRoot
    WorkDir = $null
    MountDir = $null
    IsoOutput = $null
    AutoUnattend = $null
    Oscdimg = $null
    TranscriptPath = $null
}

# ISO mounting and registry tracking
$Script:IsoMountedByScript = $false
$Script:MountedIsoPath = $null
$Script:SourceDriveLetter = $null
$Script:OscdimgDownloaded = $false
$Script:EsdConverted = $false
$Script:IsElevating = $false
$Script:KeepPackages = @($KeepPackages)
$Script:SkipOneDrive = [bool]$SkipOneDrive
$Script:LoadedRegistryHives = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

# PACKAGE POLICY:
# -------------------------------------------------------------------------
# Entries in PackageCategories are REMOVAL targets.
# DefaultKeepPackages are never removed (merged with -KeepPackages).
# Also kept by omission (not listed): Microsoft.WindowsTerminal,
# Microsoft.MicrosoftStickyNotes, Microsoft.WindowsCamera, Calculator, etc.
# Use -KeepPackages to preserve removal-list packages (e.g. "Xbox", "Teams").

# Always preserved: Paint (classic + Store) and Snipping Tool (Screen Sketch)
$Script:DefaultKeepPackages = @(
    'Microsoft.Paint'
    'Microsoft.MSPaint'
    'Microsoft.ScreenSketch'
)

$Script:PackageCategories = @{
    Hardware = @(
        'AppUp.IntelManagementandSecurityStatus'
        'DolbyLaboratories.DolbyAccess'
        'DolbyLaboratories.DolbyDigitalPlusDecoderOEM'
    )

    MediaEntertainment = @(
        'Clipchamp.Clipchamp'
        'Microsoft.ZuneMusic'
        'Microsoft.ZuneVideo'
        'Microsoft.MixedReality.Portal'
        'Microsoft.Microsoft3DViewer'
    )

    NewsSearch = @(
        'Microsoft.BingNews'
        'Microsoft.BingSearch'
        'Microsoft.BingWeather'
    )

    Gaming = @(
        'Microsoft.GamingApp'
        'Microsoft.Xbox.TCUI'
        'Microsoft.XboxApp'
        'Microsoft.XboxGameOverlay'
        'Microsoft.XboxGamingOverlay'
        'Microsoft.XboxIdentityProvider'
        'Microsoft.XboxSpeechToTextOverlay'
        'Microsoft.MicrosoftSolitaireCollection'
    )

    Office = @(
        # Microsoft 365 Copilot app ships as MicrosoftOfficeHub (Store 9WZDNCRD29V9)
        'Microsoft.MicrosoftOfficeHub'
        'MicrosoftCorporationII.MicrosoftOfficeHub'
        'MicrosoftCorporationII.OfficeHub'
        'Microsoft.Office.OneNote'
        'Microsoft.OutlookForWindows'
        'Microsoft.OfficePushNotificationUtility'
    )

    Communication = @(
        'MicrosoftTeams'
        'MSTeams'
        'Microsoft.Windows.Teams'
        'Microsoft.LinkedIn'
        'MicrosoftCorporationII.LinkedInForWindows'
        'LinkedInForWindows'
        '7EE7776C.LinkedInforWindows'
        '5319275A.WhatsAppDesktop'
        'WhatsAppDesktop'
        'WhatsApp.WhatsApp'
        'Microsoft.YourPhone'
    )

    Utilities = @(
        'Microsoft.GetHelp'
        'Microsoft.Getstarted'
        'Microsoft.StartExperiencesApp'
        'Microsoft.WindowsFeedbackHub'
        'Microsoft.WindowsMaps'
        'Microsoft.WindowsAlarms'
        'Microsoft.WindowsSoundRecorder'
        'MicrosoftCorporationII.QuickAssist'
        'Microsoft.Todos'
        'Microsoft.PowerAutomateDesktop'
    )

    Other = @(
        'Microsoft.People'
        'Microsoft.Wallet'
        'Microsoft.Windows.DevHome'
        'Microsoft.Windows.CrossDevice'
        'MicrosoftWindows.CrossDevice'
        'MicrosoftWindows.Client.WebExperience'
        'Microsoft.WidgetsPlatformRuntime'
        'MicrosoftCorporationII.MicrosoftFamily'
        'Microsoft.549981C3F5F10'
        'Microsoft.Copilot'
        'Microsoft.Windows.Ai.Copilot.Provider'
    )
}

$Script:RegistryOptimizations = @{
    SystemRequirementsBypass = @(
        @{Hive='zDEFAULT'; Path='Control Panel\UnsupportedHardwareNotificationCache'; Name='SV1'; Type='REG_DWORD'; Value='0'}
        @{Hive='zDEFAULT'; Path='Control Panel\UnsupportedHardwareNotificationCache'; Name='SV2'; Type='REG_DWORD'; Value='0'}
        @{Hive='zNTUSER'; Path='Control Panel\UnsupportedHardwareNotificationCache'; Name='SV1'; Type='REG_DWORD'; Value='0'}
        @{Hive='zNTUSER'; Path='Control Panel\UnsupportedHardwareNotificationCache'; Name='SV2'; Type='REG_DWORD'; Value='0'}
        @{Hive='zSYSTEM'; Path='Setup\LabConfig'; Name='BypassCPUCheck'; Type='REG_DWORD'; Value='1'}
        @{Hive='zSYSTEM'; Path='Setup\LabConfig'; Name='BypassRAMCheck'; Type='REG_DWORD'; Value='1'}
        @{Hive='zSYSTEM'; Path='Setup\LabConfig'; Name='BypassSecureBootCheck'; Type='REG_DWORD'; Value='1'}
        @{Hive='zSYSTEM'; Path='Setup\LabConfig'; Name='BypassStorageCheck'; Type='REG_DWORD'; Value='1'}
        @{Hive='zSYSTEM'; Path='Setup\LabConfig'; Name='BypassTPMCheck'; Type='REG_DWORD'; Value='1'}
        @{Hive='zSYSTEM'; Path='Setup\MoSetup'; Name='AllowUpgradesWithUnsupportedTPMOrCPU'; Type='REG_DWORD'; Value='1'}
    )

    TelemetryDisable = @(
        @{Hive='zNTUSER'; Path='Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo'; Name='Enabled'; Type='REG_DWORD'; Value='0'}
        @{Hive='zNTUSER'; Path='Software\Microsoft\Windows\CurrentVersion\Privacy'; Name='TailoredExperiencesWithDiagnosticDataEnabled'; Type='REG_DWORD'; Value='0'}
        @{Hive='zNTUSER'; Path='Software\Microsoft\Speech_OneCore\Settings\OnlineSpeechPrivacy'; Name='HasAccepted'; Type='REG_DWORD'; Value='0'}
        @{Hive='zNTUSER'; Path='Software\Microsoft\Input\TIPC'; Name='Enabled'; Type='REG_DWORD'; Value='0'}
        @{Hive='zNTUSER'; Path='Software\Microsoft\InputPersonalization'; Name='RestrictImplicitInkCollection'; Type='REG_DWORD'; Value='1'}
        @{Hive='zNTUSER'; Path='Software\Microsoft\InputPersonalization'; Name='RestrictImplicitTextCollection'; Type='REG_DWORD'; Value='1'}
        @{Hive='zNTUSER'; Path='Software\Microsoft\InputPersonalization\TrainedDataStore'; Name='HarvestContacts'; Type='REG_DWORD'; Value='0'}
        @{Hive='zNTUSER'; Path='Software\Microsoft\Personalization\Settings'; Name='AcceptedPrivacyPolicy'; Type='REG_DWORD'; Value='0'}
        @{Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\DataCollection'; Name='AllowTelemetry'; Type='REG_DWORD'; Value='0'}
        @{Hive='zSYSTEM'; Path='ControlSet001\Services\dmwappushservice'; Name='Start'; Type='REG_DWORD'; Value='4'}
    )

    SponsoredAppsDisable = @(
        @{Hive='zNTUSER'; Path='SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='OemPreInstalledAppsEnabled'; Type='REG_DWORD'; Value='0'}
        @{Hive='zNTUSER'; Path='SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='PreInstalledAppsEnabled'; Type='REG_DWORD'; Value='0'}
        @{Hive='zNTUSER'; Path='SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='SilentInstalledAppsEnabled'; Type='REG_DWORD'; Value='0'}
        @{Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\CloudContent'; Name='DisableWindowsConsumerFeatures'; Type='REG_DWORD'; Value='1'}
        @{Hive='zNTUSER'; Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='ContentDeliveryAllowed'; Type='REG_DWORD'; Value='0'}
        @{Hive='zSOFTWARE'; Path='Microsoft\PolicyManager\current\device\Start'; Name='ConfigureStartPins'; Type='REG_SZ'; Value='{"pinnedList": []}'}
        @{Hive='zNTUSER'; Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='FeatureManagementEnabled'; Type='REG_DWORD'; Value='0'}
        @{Hive='zNTUSER'; Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='PreInstalledAppsEverEnabled'; Type='REG_DWORD'; Value='0'}
        @{Hive='zNTUSER'; Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='SoftLandingEnabled'; Type='REG_DWORD'; Value='0'}
        @{Hive='zNTUSER'; Path='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'; Name='SubscribedContentEnabled'; Type='REG_DWORD'; Value='0'}
        @{Hive='zSOFTWARE'; Path='Policies\Microsoft\PushToInstall'; Name='DisablePushToInstall'; Type='REG_DWORD'; Value='1'}
        @{Hive='zSOFTWARE'; Path='Policies\Microsoft\MRT'; Name='DontOfferThroughWUAU'; Type='REG_DWORD'; Value='1'}
        @{Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\CloudContent'; Name='DisableConsumerAccountStateContent'; Type='REG_DWORD'; Value='1'}
        @{Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\CloudContent'; Name='DisableCloudOptimizedContent'; Type='REG_DWORD'; Value='1'}
    )

    OOBELocalAccount = @(
        @{Hive='zSOFTWARE'; Path='Microsoft\Windows\CurrentVersion\OOBE'; Name='BypassNRO'; Type='REG_DWORD'; Value='1'}
    )

    MiscOptimizations = @(
        @{Hive='zSOFTWARE'; Path='Microsoft\Windows\CurrentVersion\ReserveManager'; Name='ShippedWithReserves'; Type='REG_DWORD'; Value='0'}
        @{Hive='zSYSTEM'; Path='ControlSet001\Control\BitLocker'; Name='PreventDeviceEncryption'; Type='REG_DWORD'; Value='1'}
        @{Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\Windows Chat'; Name='ChatIcon'; Type='REG_DWORD'; Value='3'}
        @{Hive='zNTUSER'; Path='SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced'; Name='TaskbarMn'; Type='REG_DWORD'; Value='0'}
        @{Hive='zNTUSER'; Path='SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced'; Name='ShowCopilotButton'; Type='REG_DWORD'; Value='0'}
        @{Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\WindowsCopilot'; Name='TurnOffWindowsCopilot'; Type='REG_DWORD'; Value='1'}
        @{Hive='zNTUSER'; Path='Software\Policies\Microsoft\Windows\WindowsCopilot'; Name='TurnOffWindowsCopilot'; Type='REG_DWORD'; Value='1'}
        @{Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\OneDrive'; Name='DisableFileSyncNGSC'; Type='REG_DWORD'; Value='1'}
        @{Hive='zSOFTWARE'; Path='Policies\Microsoft\Teams'; Name='DisableInstallation'; Type='REG_DWORD'; Value='1'}
        @{Hive='zSOFTWARE'; Path='Policies\Microsoft\Windows\Windows Mail'; Name='PreventRun'; Type='REG_DWORD'; Value='1'}
    )
}

$Script:DebloatRegistryCategories = @('TelemetryDisable', 'SponsoredAppsDisable', 'MiscOptimizations')

$Script:ScheduledTasksToRemove = @(
    'Microsoft\Windows\Application Experience\Microsoft Compatibility Appraiser'
    'Microsoft\Windows\Application Experience\ProgramDataUpdater'
    'Microsoft\Windows\Chkdsk\Proxy'
    'Microsoft\Windows\Windows Error Reporting\QueueReporting'
    'Microsoft\Windows\Customer Experience Improvement Program\Consolidator'
    'Microsoft\Windows\Customer Experience Improvement Program\UsbCeip'
)

$Script:StartMenuShortcutPatterns = @(
    'LinkedIn*'
    'Instagram*'
    'TikTok*'
    'Facebook*'
    'Prime*Video*'
    'Disney*'
    'WhatsApp*'
    'Messenger*'
    'Spotify*'
    'Netflix*'
    'Amazon*'
    'Hulu*'
    'Twitter*'
    'Pinterest*'
    'Microsoft 365 (Office)*'
    'Microsoft 365 Copilot*'
    'Copilot*'
    'Office Hub*'
    'Outlook (new)*'
    'Outlook for Windows*'
    'OneNote for Windows 10*'
)

$Script:ShortcutPatternPackages = @{
    'LinkedIn*' = @(
        'LinkedIn'
        '7EE7776C.LinkedInforWindows'
        'Microsoft.LinkedIn'
        'MicrosoftCorporationII.LinkedInForWindows'
        'LinkedInForWindows'
    )
    'WhatsApp*' = @(
        'WhatsApp'
        '5319275A.WhatsAppDesktop'
        'WhatsAppDesktop'
        'WhatsApp.WhatsApp'
    )
    'Microsoft 365 (Office)*' = @(
        'OfficeHub'
        'Microsoft.MicrosoftOfficeHub'
        'MicrosoftCorporationII.MicrosoftOfficeHub'
        'MicrosoftCorporationII.OfficeHub'
    )
    'Office Hub*' = @(
        'OfficeHub'
        'Microsoft.MicrosoftOfficeHub'
        'MicrosoftCorporationII.MicrosoftOfficeHub'
        'MicrosoftCorporationII.OfficeHub'
    )
    'Microsoft 365 Copilot*' = @(
        'Copilot'
        'OfficeHub'
        'Microsoft.Copilot'
        'Microsoft.MicrosoftOfficeHub'
    )
    'Copilot*' = @(
        'Copilot'
        'Microsoft.Copilot'
        'Microsoft.Windows.Ai.Copilot.Provider'
    )
    'Outlook (new)*' = @(
        'Outlook'
        'Microsoft.OutlookForWindows'
    )
    'Outlook for Windows*' = @(
        'Outlook'
        'Microsoft.OutlookForWindows'
    )
    'OneNote for Windows 10*' = @(
        'OneNote'
        'Microsoft.Office.OneNote'
    )
}

function Write-Log {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [string]$Message,

        [Parameter(Mandatory=$false)]
        [ValidateSet('Info', 'Success', 'Warning', 'Error')]
        [string]$Level = 'Info'
    )

    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $logMessage = "[$timestamp] [$Level] $Message"

    switch ($Level) {
        'Success' { Write-Host $logMessage -ForegroundColor Green }
        'Warning' { Write-Host $logMessage -ForegroundColor Yellow }
        'Error'   { Write-Host $logMessage -ForegroundColor Red }
        default   { Write-Host $logMessage }
    }

    # Don't use Write-Output as it pollutes the pipeline and can contaminate function returns
    # Write-Host is sufficient for logging to console
}

function Test-AdminPrivileges {
    $currentPrincipal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-AdministratorsGroup {
    try {
        $adminSID = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-544")
        $adminGroup = $adminSID.Translate([System.Security.Principal.NTAccount])
        return $adminGroup.Value
    } catch {
        # Fallback for systems where translation fails
        return "Administrators"
    }
}

function Format-Win32CommandLineArgument {
    param(
        [AllowEmptyString()]
        [string]$Value
    )

    if ([string]::IsNullOrEmpty($Value)) {
        return '""'
    }

    if ($Value -notmatch '[\s"]' -and -not $Value.EndsWith('\')) {
        return $Value
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append([char]'"')
    $backslashCount = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq '\') {
            $backslashCount++
        } elseif ($ch -eq '"') {
            if ($backslashCount -gt 0) {
                [void]$sb.Append([char]'\', ($backslashCount * 2))
                $backslashCount = 0
            }
            [void]$sb.Append('\"')
        } else {
            if ($backslashCount -gt 0) {
                [void]$sb.Append([char]'\', $backslashCount)
                $backslashCount = 0
            }
            [void]$sb.Append([char]$ch)
        }
    }
    if ($backslashCount -gt 0) {
        [void]$sb.Append([char]'\', ($backslashCount * 2))
    }
    [void]$sb.Append([char]'"')
    return $sb.ToString()
}

function Build-ElevationArgumentList {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptPath,
        [string]$Mode,
        [string]$ISO,
        [string]$SCRATCH,
        [string[]]$KeepPackages = @(),
        [switch]$SkipOneDrive,
        [switch]$SkipRegistryOptimizations,
        [switch]$SkipScheduledTasks,
        [string]$ProductKey,
        [switch]$NonInteractive,
        [int]$ImageIndex = 0,
        [string]$Compression,
        [switch]$KeepWorkDir,
        [switch]$WhatIf
    )

    $parts = @(
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        (Format-Win32CommandLineArgument -Value $ScriptPath)
    )

    if ($Mode) { $parts += @('-Mode', $Mode) }
    if ($ISO) {
        $normalizedIso = $ISO.Trim()
        if ($normalizedIso -match '^([c-zC-Z]):?\\?$') {
            $normalizedIso = "$($Matches[1]):"
        } elseif (Test-Path -LiteralPath $normalizedIso -ErrorAction SilentlyContinue) {
            try {
                $normalizedIso = (Resolve-Path -LiteralPath $normalizedIso -ErrorAction Stop).Path
            } catch {}
        }
        $parts += @('-ISO', (Format-Win32CommandLineArgument -Value $normalizedIso))
    }
    if ($SCRATCH) {
        $scratchLetter = $SCRATCH.Trim().TrimEnd('\').TrimEnd(':')
        $parts += @('-SCRATCH', $scratchLetter)
    }
    if ($KeepPackages -and $KeepPackages.Count -gt 0) {
        $joinedKeep = ($KeepPackages | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ','
        if ($joinedKeep) {
            $parts += @('-KeepPackages', (Format-Win32CommandLineArgument -Value $joinedKeep))
        }
    }
    if ($SkipOneDrive) { $parts += '-SkipOneDrive' }
    if ($SkipRegistryOptimizations) { $parts += '-SkipRegistryOptimizations' }
    if ($SkipScheduledTasks) { $parts += '-SkipScheduledTasks' }
    if ($ProductKey) {
        $parts += @('-ProductKey', (Format-Win32CommandLineArgument -Value $ProductKey))
    }
    if ($NonInteractive) { $parts += '-NonInteractive' }
    if ($ImageIndex -gt 0) { $parts += @('-ImageIndex', "$ImageIndex") }
    if ($Compression) { $parts += @('-Compression', $Compression) }
    if ($KeepWorkDir) { $parts += '-KeepWorkDir' }
    if ($WhatIf) { $parts += '-WhatIf' }

    return ($parts -join ' ')
}

function Get-DismImageArchitecture {
    param(
        [string[]]$DismOutput
    )

    if (-not $DismOutput) { return 'amd64' }
    $archMatch = $DismOutput | Select-String -Pattern 'Architecture : (.*)' | Select-Object -First 1
    if ($archMatch -and $archMatch.Matches.Count -gt 0) {
        $architecture = $archMatch.Matches[0].Groups[1].Value.Trim()
        if ($architecture -eq 'x64') { return 'amd64' }
        if (-not [string]::IsNullOrWhiteSpace($architecture)) { return $architecture }
    }
    return 'amd64'
}

function Get-DismImageLanguage {
    param(
        [string[]]$DismOutput
    )

    if (-not $DismOutput) { return 'en-US' }
    $langMatch = $DismOutput | Select-String -Pattern 'Default system UI language : ([a-zA-Z]{2,3}(?:-[a-zA-Z0-9]{2,8})+)' | Select-Object -First 1
    if ($langMatch -and $langMatch.Matches.Count -gt 0) {
        $language = $langMatch.Matches[0].Groups[1].Value.Trim()
        if (-not [string]::IsNullOrWhiteSpace($language)) { return $language }
    }
    return 'en-US'
}

function Get-RegistryValueKind {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RegType
    )

    switch ($RegType.ToUpperInvariant()) {
        'REG_DWORD'     { return [Microsoft.Win32.RegistryValueKind]::DWord }
        'REG_QWORD'     { return [Microsoft.Win32.RegistryValueKind]::QWord }
        'REG_BINARY'    { return [Microsoft.Win32.RegistryValueKind]::Binary }
        'REG_MULTI_SZ'  { return [Microsoft.Win32.RegistryValueKind]::MultiString }
        'REG_EXPAND_SZ' { return [Microsoft.Win32.RegistryValueKind]::ExpandString }
        default         { return [Microsoft.Win32.RegistryValueKind]::String }
    }
}

function Test-KeepAnyPackage {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$PackageNames
    )

    foreach ($name in $PackageNames) {
        if (-not [string]::IsNullOrWhiteSpace($name) -and (Should-KeepPackage -PackageName $name)) {
            return $true
        }
    }
    return $false
}

function Initialize-Environment {
    Write-Log "Initializing environment..." -Level Info

    if (-not (Test-AdminPrivileges)) {
        Write-Log "Administrator privileges required. Restarting with elevation..." -Level Warning
        $scriptPath = $PSCommandPath
        if (-not $scriptPath -or -not (Test-Path -LiteralPath $scriptPath)) {
            # irm|iex / scriptblock invoke — materialize so -File elevation works
            $scriptPath = Join-Path $env:TEMP "lean11_remote_$PID.ps1"
            try {
                Invoke-WebRequest -Uri $Script:Config.RemoteScriptUrl -OutFile $scriptPath -UseBasicParsing -ErrorAction Stop
            } catch {
                throw "Cannot elevate from remote invocation: failed to download script to TEMP. Run an elevated PowerShell first. $_"
            }
        }
        $arguments = Build-ElevationArgumentList `
            -ScriptPath $scriptPath `
            -Mode $Mode `
            -ISO $ISO `
            -SCRATCH $SCRATCH `
            -KeepPackages $Script:KeepPackages `
            -SkipOneDrive:$Script:SkipOneDrive `
            -SkipRegistryOptimizations:$SkipRegistryOptimizations `
            -SkipScheduledTasks:$SkipScheduledTasks `
            -ProductKey $ProductKey `
            -NonInteractive:$NonInteractive `
            -ImageIndex $ImageIndex `
            -Compression $Compression `
            -KeepWorkDir:$KeepWorkDir `
            -WhatIf:([bool]$WhatIfPreference)
        $psExe = try { (Get-Process -Id $PID -ErrorAction Stop).Path } catch { 'powershell.exe' }
        $Script:IsElevating = $true
        if ($NonInteractive) {
            $proc = Start-Process -FilePath $psExe -ArgumentList $arguments -Verb RunAs -Wait -PassThru
            exit $proc.ExitCode
        } else {
            Start-Process -FilePath $psExe -ArgumentList $arguments -Verb RunAs
            exit 0
        }
    }

    if ($PSVersionTable.PSVersion.Major -lt 5 -or ($PSVersionTable.PSVersion.Major -eq 5 -and $PSVersionTable.PSVersion.Minor -lt 1)) {
        throw "PowerShell 5.1 or later is required."
    }

    if ($Mode -eq 'Image') {
        if ((Get-ExecutionPolicy) -eq 'Restricted') {
            Write-Log "Execution policy is Restricted. Please run: Set-ExecutionPolicy Bypass -Scope Process" -Level Error
            exit 1
        }

        # Handle remote execution where $PSScriptRoot might be null
        $scriptRoot = if ($PSScriptRoot) { $PSScriptRoot } else { $pwd.Path }
        $Script:Paths.ScriptRoot = $scriptRoot

        if ($SCRATCH) {
            $scratchLetter = $SCRATCH.Trim().TrimEnd('\').TrimEnd(':')
            $Script:Paths.WorkDir = "${scratchLetter}:\$($Script:Config.WorkDir)"
            $Script:Paths.MountDir = "${scratchLetter}:\$($Script:Config.MountDir)"
        } else {
            $Script:Paths.WorkDir = Join-Path $scriptRoot $Script:Config.WorkDir
            $Script:Paths.MountDir = Join-Path $scriptRoot $Script:Config.MountDir
        }

        $Script:Paths.IsoOutput = Join-Path $scriptRoot $Script:Config.IsoName
        # Generated unattend lives in the work dir; never overwrite/delete the repo template
        $Script:Paths.AutoUnattend = Join-Path $Script:Paths.WorkDir 'autounattend.xml'
        $Script:Paths.Oscdimg = Join-Path $scriptRoot 'oscdimg.exe'

        New-Item -ItemType Directory -Force -Path $Script:Paths.WorkDir -ErrorAction Stop | Out-Null
        New-Item -ItemType Directory -Force -Path "$($Script:Paths.WorkDir)\sources" -ErrorAction Stop | Out-Null
        New-Item -ItemType Directory -Force -Path $Script:Paths.MountDir -ErrorAction Stop | Out-Null
    }

    # Ensure temp directory exists
    $tempPath = if ($env:TEMP) { $env:TEMP } else { Join-Path $(if ($PSScriptRoot) { $PSScriptRoot } else { $pwd.Path }) 'temp' }
    if (-not (Test-Path $tempPath)) {
        New-Item -ItemType Directory -Path $tempPath -Force | Out-Null
    }

    $Script:Paths.TranscriptPath = Join-Path $tempPath "$($Script:Config.LogPrefix)_$(Get-Date -Format 'yyyyMMdd_HHmmss').log"

    try {
        Start-Transcript -Path $Script:Paths.TranscriptPath -Append | Out-Null
    } catch {
        Write-Log "Failed to start transcript: $_" -Level Warning
    }

    $modeDescription = if ($Mode -eq 'Debloat') { "Debloat Mode" } else { "Image Optimizer Mode" }
    Write-Log "$($Script:Config.ProjectName) v$($Script:Config.Version) - Windows 11 $modeDescription" -Level Success

    if ($Mode -eq 'Image') {
        Write-Log "Working Directory: $($Script:Paths.WorkDir)" -Level Info
        Write-Log "Mount Directory: $($Script:Paths.MountDir)" -Level Info
        Write-Log "Transcript: $($Script:Paths.TranscriptPath)" -Level Info
    } else {
        Write-Log "Transcript: $($Script:Paths.TranscriptPath)" -Level Info
    }
}

function Get-SourceIso {
    Write-Log "Configuring source ISO..." -Level Info

    $cleanupMountedIso = {
        if ($Script:IsoMountedByScript -and $Script:MountedIsoPath) {
            Dismount-DiskImage -ImagePath $Script:MountedIsoPath -ErrorAction SilentlyContinue | Out-Null
        }
        $Script:IsoMountedByScript = $false
        $Script:MountedIsoPath = $null
    }

    do {
        if (-not $ISO) {
            if ($NonInteractive) {
                throw "ISO parameter is required in non-interactive mode."
            }
            $isoInput = Read-Host "Enter the drive letter of mounted Windows 11 ISO (e.g., E) or path to ISO file"
        } else {
            $isoInput = $ISO
        }
        $isoInput = ([string]$isoInput).Trim().Trim('"')

        # Check if input is a file path (ISO file)
        if ($isoInput -match '\.(iso|ISO)$' -or (Test-Path -LiteralPath $isoInput -PathType Leaf)) {
            Write-Log "Mounting ISO file: $isoInput" -Level Info
            try {
                $resolvedIsoPath = (Resolve-Path -LiteralPath $isoInput -ErrorAction Stop).Path
                $alreadyAttached = $false
                try {
                    $alreadyAttached = [bool](Get-DiskImage -ImagePath $resolvedIsoPath -ErrorAction Stop).Attached
                } catch {}
                $mountResult = Mount-DiskImage -ImagePath $resolvedIsoPath -PassThru -ErrorAction Stop
                $volDriveLetter = ($mountResult | Get-Volume | Where-Object { $_.DriveLetter } | Select-Object -First 1).DriveLetter
                $driveLetter = if ($volDriveLetter) { [string]$volDriveLetter } else { $null }
                if ([string]::IsNullOrWhiteSpace($driveLetter)) {
                    if (-not $alreadyAttached) {
                        Dismount-DiskImage -ImagePath $resolvedIsoPath -ErrorAction SilentlyContinue | Out-Null
                    }
                    $msg = "Failed to get drive letter after mounting ISO"
                    Write-Log $msg -Level Error
                    if ($NonInteractive) { throw $msg }
                    $ISO = $null
                    continue
                }
                Write-Log "ISO mounted successfully at drive $driveLetter" -Level Success
                $Script:IsoMountedByScript = (-not $alreadyAttached)
                $Script:MountedIsoPath = $resolvedIsoPath
            } catch {
                Write-Log "Failed to mount ISO: $_" -Level Error
                if ($NonInteractive) { throw }
                $ISO = $null
                continue
            }
        } else {
            # Accept "E", "E:", or "E:\" formats
            if ($isoInput -notmatch '^[c-zC-Z]:?\\?$') {
                $msg = "Invalid input. Enter a drive letter (C-Z) or path to ISO file"
                Write-Log $msg -Level Warning
                if ($NonInteractive) { throw $msg }
                $ISO = $null
                continue
            }
            $driveLetter = $isoInput
            $Script:IsoMountedByScript = $false
            $Script:MountedIsoPath = $null
        }

        # Normalize to drive letter with colon and backslash
        $driveLetterOnly = "$driveLetter".Trim().TrimEnd('\').TrimEnd(':')
        $driveLetter = "${driveLetterOnly}:"
        $driveRoot = "${driveLetterOnly}:\"
        $Script:SourceDriveLetter = $driveLetter

        Write-Log "Validating ISO at drive $driveLetter..." -Level Info

        # First check if drive exists
        if (-not (Test-Path $driveRoot)) {
            Write-Log "Drive $driveLetter does not exist or is not accessible" -Level Error
            Write-Log "Available drives:" -Level Info
            Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Name -match '^[A-Z]$' } | ForEach-Object {
                Write-Log "  $($_.Name): - $($_.Description)" -Level Info
            }
            & $cleanupMountedIso
            if ($NonInteractive) { throw "Drive $driveLetter does not exist or is not accessible" }
            $ISO = $null
            continue
        }

        # Check for sources directory
        $sourcesPath = Join-Path $driveRoot "sources"
        if (-not (Test-Path $sourcesPath)) {
            Write-Log "Sources directory not found at $sourcesPath" -Level Error
            Write-Log "This does not appear to be a valid Windows installation media" -Level Error
            Write-Log "Root directory contents:" -Level Info
            try {
                Get-ChildItem -Path $driveRoot -ErrorAction Stop | ForEach-Object {
                    Write-Log "  - $($_.Name)" -Level Info
                }
            } catch {
                Write-Log "Could not list directory contents: $_" -Level Warning
            }
            & $cleanupMountedIso
            if ($NonInteractive) { throw "Sources directory not found at $sourcesPath" }
            $ISO = $null
            continue
        }

        # Check for required WIM files
        $bootWimPath = Join-Path $sourcesPath "boot.wim"
        $installWimPath = Join-Path $sourcesPath "install.wim"
        $installEsdPath = Join-Path $sourcesPath "install.esd"

        $validationErrors = @()

        if (-not (Test-Path $bootWimPath)) {
            $validationErrors += "boot.wim not found"
        }

        if (-not (Test-Path $installWimPath) -and -not (Test-Path $installEsdPath)) {
            $validationErrors += "Neither install.wim nor install.esd found"
        }

        if ($validationErrors.Count -gt 0) {
            Write-Log "ISO validation failed:" -Level Error
            foreach ($validationError in $validationErrors) {
                Write-Log "  - $validationError" -Level Error
            }
            Write-Log "Contents of sources directory:" -Level Info
            try {
                Get-ChildItem -Path $sourcesPath -ErrorAction Stop | Select-Object -First 10 | ForEach-Object {
                    Write-Log "  - $($_.Name) ($([math]::Round($_.Length/1MB, 2)) MB)" -Level Info
                }
            } catch {
                Write-Log "Could not list sources directory: $_" -Level Warning
            }
            & $cleanupMountedIso
            if ($NonInteractive) { throw "ISO validation failed: $($validationErrors -join '; ')" }
            $ISO = $null
            continue
        }

        # Try to verify it's actually Windows 11
        try {
            $imageInfo = Get-WindowsImage -ImagePath $bootWimPath -Index 1 -ErrorAction Stop
            $osVersion = $imageInfo.Version
            Write-Log "Detected Windows version: $osVersion" -Level Info

            # Windows 11 has build 22000 or higher
            if ($imageInfo.Build -lt 22000) {
                Write-Log "Warning: This appears to be Windows 10 (Build $($imageInfo.Build))" -Level Warning
                Write-Log "Lean11 is designed for Windows 11 (Build 22000+)" -Level Warning
                if ($NonInteractive) {
                    & $cleanupMountedIso
                    throw "Windows 10 media detected (Build $($imageInfo.Build)); Lean11 requires Windows 11 in non-interactive mode."
                }
                $response = Read-Host "Continue anyway? (y/N)"
                if ($response -notmatch '^[Yy]') {
                    & $cleanupMountedIso
                    $ISO = $null
                    continue
                }
            } else {
                Write-Log "Windows 11 detected (Build $($imageInfo.Build))" -Level Success
            }
        } catch {
            if ($NonInteractive -and ("$_" -match 'Windows 10 media detected')) { throw }
            Write-Log "Could not verify Windows version from boot.wim: $_" -Level Warning
            Write-Log "Proceeding with validation..." -Level Info
        }

        Write-Log "Source ISO validated successfully: $driveLetter" -Level Success
        return $driveLetter

    } while ($true)
}

function Resolve-WindowsImageIndex {
    param(
        [Parameter(Mandatory = $true)]
        [array]$Images,

        [int]$RequestedIndex = 0,

        [switch]$WasConvertedFromEsd,

        [switch]$NonInteractiveMode,

        [string]$SourceLabel = 'install.wim'
    )

    if ($Images.Count -eq 0) {
        throw "No Windows images found in $SourceLabel"
    }

    $validIndexes = @($Images | ForEach-Object { [int]$_.ImageIndex })

    if ($Images.Count -eq 1) {
        $singleIndex = $validIndexes[0]
        if ($RequestedIndex -gt 0 -and -not $WasConvertedFromEsd -and $RequestedIndex -ne $singleIndex) {
            throw "Invalid -ImageIndex $RequestedIndex for $SourceLabel. Valid indexes: $($validIndexes -join ', ')"
        }
        return $singleIndex
    }

    if ($RequestedIndex -gt 0) {
        if ($validIndexes -notcontains $RequestedIndex) {
            throw "Invalid -ImageIndex $RequestedIndex for $SourceLabel. Valid indexes: $($validIndexes -join ', ')"
        }
        return $RequestedIndex
    }

    if ($NonInteractiveMode) {
        throw "$SourceLabel contains multiple editions; specify -ImageIndex or omit -NonInteractive."
    }

    return $null
}

function Copy-WindowsSource {
    param([string]$SourcePath)

    # Normalize source path - ensure it has : and \ for root access
    $SourcePath = $SourcePath.Trim().TrimEnd(':').TrimEnd('\')
    $driveRoot = "${SourcePath}:\"

    Write-Log "Copying Windows installation files from $driveRoot..." -Level Info
    # Give Windows a moment to settle if ISO was just mounted
    Start-Sleep -Milliseconds 500

    # Try multiple verification methods
    $pathExists = $false

    # Method 1: Test-Path
    if (Test-Path $driveRoot) {
        $pathExists = $true
    }

    # Method 2: Get-PSDrive
    if (-not $pathExists) {
        $drive = Get-PSDrive -Name $SourcePath -PSProvider FileSystem -ErrorAction SilentlyContinue
        if ($drive) {
            $pathExists = $true
        }
    }

    # Method 3: Get-Volume
    if (-not $pathExists) {
        $volume = Get-Volume -DriveLetter $SourcePath -ErrorAction SilentlyContinue
        if ($volume) {
            $pathExists = $true
        }
    }

    if (-not $pathExists) {
        Write-Log "Source path not accessible: $driveRoot" -Level Error
        Write-Log "Attempted path: '$driveRoot' (Length: $($driveRoot.Length))" -Level Error
        Write-Log "Verifying drives..." -Level Info
        try {
            Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Name -match '^[A-Z]$' } | ForEach-Object {
                Write-Log "  Available drive: $($_.Name): $($_.Root)" -Level Info
            }
        } catch {
            Write-Log "Could not enumerate drives: $_" -Level Warning
        }
        throw "Source path validation failed"
    }

    $SourcePath = $driveRoot

    # Check available disk space - more reasonable requirement
    try {
        Write-Log "Calculating source size, this may take a moment..." -Level Info
        $sourceSize = (Get-ChildItem -Path $SourcePath -Recurse -Force -ErrorAction Stop | Measure-Object -Property Length -Sum).Sum / 1GB
        Write-Log "Source size: $([math]::Round($sourceSize, 2))GB" -Level Info
        $workDrive = ($Script:Paths.WorkDir -split ':')[0]
        $availableSpace = (Get-PSDrive -Name $workDrive -ErrorAction Stop).Free / 1GB

        $hasEsdOnly = (Test-Path (Join-Path $SourcePath 'sources\install.esd')) -and -not (Test-Path (Join-Path $SourcePath 'sources\install.wim'))
        $minFloorGb = if ($hasEsdOnly) { 20 } else { 18 }
        $requiredSpace = [math]::Max($sourceSize * 2.5, $minFloorGb)
        if ($availableSpace -lt $requiredSpace) {
            Write-Log "Insufficient disk space on ${workDrive}:. Required: $([math]::Round($requiredSpace, 2))GB, Available: $([math]::Round($availableSpace, 2))GB" -Level Error
            throw "Insufficient disk space for operation"
        }
        Write-Log "Disk space check passed on ${workDrive}:. Required: $([math]::Round($requiredSpace, 2))GB, Available: $([math]::Round($availableSpace, 2))GB" -Level Info

        if ($Script:Paths.IsoOutput -match '^([a-zA-Z]):') {
            $outputDrive = $Matches[1]
            if ($outputDrive -ne $workDrive) {
                $outputAvailableSpace = (Get-PSDrive -Name $outputDrive -ErrorAction Stop).Free / 1GB
                $outputRequiredSpace = $sourceSize * 1.2
                if ($outputAvailableSpace -lt $outputRequiredSpace) {
                    Write-Log "Insufficient disk space for ISO output on ${outputDrive}:. Required: $([math]::Round($outputRequiredSpace, 2))GB, Available: $([math]::Round($outputAvailableSpace, 2))GB" -Level Error
                    throw "Insufficient disk space for ISO output"
                }
                Write-Log "ISO output space check passed on ${outputDrive}:. Required: $([math]::Round($outputRequiredSpace, 2))GB, Available: $([math]::Round($outputAvailableSpace, 2))GB" -Level Info
            }
        }
    } catch [System.Management.Automation.DriveNotFoundException] {
        Write-Log "Could not access target drive for space verification" -Level Error
        throw "Target drive not accessible. Please verify the SCRATCH parameter."
    } catch {
        if ("$_" -match 'Insufficient disk space') { throw }
        Write-Log "Disk space verification failed: $_" -Level Error
        Write-Log "This may indicate insufficient permissions or disk access issues" -Level Warning
        if ($NonInteractive) {
            throw "Disk space verification failed in non-interactive mode: $_"
        }
        $response = Read-Host "Continue anyway? (y/N)"
        if ($response -notmatch '^[Yy]') {
            throw "Operation cancelled by user"
        }
        Write-Log "User chose to continue despite disk space verification failure" -Level Warning
    }

    # Handle install.esd conversion
    $sourcesPath = Join-Path $SourcePath "sources"
    $esdPath = Join-Path $sourcesPath "install.esd"
    $wimPath = Join-Path $sourcesPath "install.wim"
    $esdConverted = $false
    $Script:EsdConverted = $false

    if ((Test-Path $esdPath) -and -not (Test-Path $wimPath)) {
        Write-Log "Found install.esd, conversion required" -Level Warning
        try {
            $images = @(Get-WindowsImage -ImagePath $esdPath -ErrorAction Stop)
            if ($images.Count -eq 0) {
                throw "No Windows images found in $esdPath"
            }

            Write-Log "Available editions:" -Level Info
            foreach ($img in $images) {
                Write-Host "  [$($img.ImageIndex)] $($img.ImageName)"
            }

            $index = Resolve-WindowsImageIndex -Images $images -RequestedIndex $ImageIndex -NonInteractiveMode:$NonInteractive -SourceLabel 'install.esd'
            if ($null -eq $index) {
                do {
                    $rawIndex = Read-Host "Enter the image index to convert"
                    $parsedIndex = 0
                    if (-not [int]::TryParse(([string]$rawIndex).Trim(), [ref]$parsedIndex) -or ($images.ImageIndex -notcontains $parsedIndex)) {
                        Write-Log "Invalid index. Please select from the list above." -Level Warning
                        continue
                    }
                    $index = $parsedIndex
                    break
                } while ($true)
            } else {
                $selectedEsdName = ($images | Where-Object { [int]$_.ImageIndex -eq $index } | Select-Object -First 1).ImageName
                Write-Log "Selected ESD edition [$index]: $selectedEsdName" -Level Info
            }

            Write-Log "Converting install.esd to install.wim (this may take 15-30 minutes)..." -Level Info
            Write-Log "Please be patient, do not interrupt this process..." -Level Warning

            $destWimPath = Join-Path $Script:Paths.WorkDir "sources\install.wim"
            Export-WindowsImage -SourceImagePath $esdPath `
                               -SourceIndex $index `
                               -DestinationImagePath $destWimPath `
                               -CompressionType Maximum `
                               -CheckIntegrity -ErrorAction Stop

            $esdConverted = $true
            $Script:EsdConverted = $true
            Write-Log "ESD to WIM conversion completed successfully" -Level Success
        } catch [System.IO.FileNotFoundException] {
            Write-Log "Source ESD file not found or became inaccessible" -Level Error
            throw "ESD conversion failed: Source file not accessible"
        } catch [System.UnauthorizedAccessException] {
            Write-Log "Access denied during ESD conversion" -Level Error
            throw "ESD conversion failed: Insufficient permissions"
        } catch {
            if ("$_" -match 'Invalid -ImageIndex|specify -ImageIndex|No Windows images found') { throw }
            Write-Log "Failed to convert install.esd: $_" -Level Error
            Write-Log "Possible causes:" -Level Warning
            Write-Log "  - Corrupted ESD file" -Level Warning
            Write-Log "  - Insufficient disk space (needs ~2x source size)" -Level Warning
            Write-Log "  - Source media disconnected during conversion" -Level Warning
            throw "ESD conversion failed"
        }
    }

    try {
        Write-Log "Copying files from $SourcePath to $($Script:Paths.WorkDir)" -Level Info
        Write-Log "This may take several minutes depending on your disk speed..." -Level Info
        if ($esdConverted) {
            Get-ChildItem -Path $SourcePath -Force -ErrorAction Stop | Where-Object { $_.Name -ne 'sources' } | ForEach-Object {
                Copy-Item -Path $_.FullName -Destination $Script:Paths.WorkDir -Recurse -Force -ErrorAction Stop
            }
            $destSourcesDir = Join-Path $Script:Paths.WorkDir 'sources'
            New-Item -ItemType Directory -Force -Path $destSourcesDir -ErrorAction Stop | Out-Null
            Get-ChildItem -Path $sourcesPath -Force -ErrorAction Stop | Where-Object { $_.Name -ne 'install.esd' } | ForEach-Object {
                Copy-Item -Path $_.FullName -Destination $destSourcesDir -Recurse -Force -ErrorAction Stop
            }
        } else {
            Copy-Item -Path (Join-Path $SourcePath '*') -Destination $Script:Paths.WorkDir -Recurse -Force -ErrorAction Stop
        }
        Write-Log "File copy completed successfully" -Level Success
    } catch [System.UnauthorizedAccessException] {
        Write-Log "Access denied while copying files. Ensure you have administrator privileges." -Level Error
        throw "File copy failed due to insufficient permissions"
    } catch [System.IO.IOException] {
        Write-Log "I/O error during file copy: $_" -Level Error
        Write-Log "This may indicate:" -Level Warning
        Write-Log "  - Insufficient disk space" -Level Warning
        Write-Log "  - Source media is damaged or disconnected" -Level Warning
        Write-Log "  - Target drive is having issues" -Level Warning
        throw "File copy failed due to I/O error"
    } catch {
        Write-Log "Failed to copy Windows source files: $_" -Level Error
        Write-Log "Source path: $SourcePath" -Level Info
        Write-Log "Destination: $($Script:Paths.WorkDir)" -Level Info
        throw
    }

    # Clean up install.esd if it exists in work directory
    $workEsdPath = Join-Path (Join-Path $Script:Paths.WorkDir "sources") "install.esd"
    if (Test-Path $workEsdPath) {
        Write-Log "Removing install.esd from work directory" -Level Info
        Remove-Item $workEsdPath -Force -ErrorAction SilentlyContinue
    }

    Write-Log "Windows source files copied successfully" -Level Success
}

function Select-WindowsImage {
    Write-Log "Detecting available Windows editions..." -Level Info

    $wimPath = "$($Script:Paths.WorkDir)\sources\install.wim"
    $images = @(Get-WindowsImage -ImagePath $wimPath -ErrorAction Stop)

    if ($images.Count -eq 0) {
        throw "No Windows images found in $wimPath"
    }

    Write-Log "Available editions:" -Level Info
    foreach ($img in $images) {
        Write-Host "  [$($img.ImageIndex)] $($img.ImageName)"
    }

    $resolved = Resolve-WindowsImageIndex -Images $images -RequestedIndex $ImageIndex -WasConvertedFromEsd:$Script:EsdConverted -NonInteractiveMode:$NonInteractive -SourceLabel 'install.wim'
    if ($null -ne $resolved) {
        $selectedName = ($images | Where-Object { [int]$_.ImageIndex -eq $resolved } | Select-Object -First 1).ImageName
        Write-Log "Selected: $selectedName (Index $resolved)" -Level Success
        return [int]$resolved
    }

    do {
        $rawIndex = Read-Host "Select image index"
        $parsedIndex = 0
        if ([int]::TryParse(([string]$rawIndex).Trim(), [ref]$parsedIndex) -and ($images.ImageIndex -contains $parsedIndex)) {
            $selectedName = ($images | Where-Object { [int]$_.ImageIndex -eq $parsedIndex } | Select-Object -First 1).ImageName
            Write-Log "Selected: $selectedName" -Level Success
            return $parsedIndex
        }
        Write-Log "Invalid index. Please try again." -Level Warning
    } while ($true)
}

function Mount-WindowsInstallImage {
    param([int]$Index)

    Write-Log "Mounting Windows image (Index: $Index)..." -Level Info

    $wimPath = "$($Script:Paths.WorkDir)\sources\install.wim"
    $adminGroup = Get-AdministratorsGroup

    # Check for existing mounts
    try {
        $existingMounts = Get-WindowsImage -Mounted -ErrorAction Stop
        if ($existingMounts) {
            $mountAtTargetPath = $existingMounts | Where-Object { $_.MountPath -eq $Script:Paths.MountDir }
            if ($mountAtTargetPath) {
                Write-Log "Dismounting existing mount at $($Script:Paths.MountDir)" -Level Warning
                try {
                    Dismount-WindowsImage -Path $Script:Paths.MountDir -Discard -ErrorAction Stop
                    Write-Log "Successfully dismounted previous image" -Level Success
                } catch {
                    Write-Log "Failed to dismount gracefully, attempting cleanup..." -Level Warning
                    & dism /Cleanup-Wim
                    Start-Sleep -Seconds 2
                }
            }
        }
    } catch {
        Write-Log "Could not check for existing mounts: $_" -Level Warning
        Write-Log "Attempting DISM cleanup to clear any orphaned mounts..." -Level Info
        & dism /Cleanup-Wim >$null 2>&1
    }

    # Take ownership and set permissions with proper error handling
    try {
        Write-Log "Setting permissions for WIM file..." -Level Info
        & takeown /F $wimPath >$null 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Log "Warning: takeown failed with exit code $LASTEXITCODE" -Level Warning
        }
        
        & icacls $wimPath /grant "$($adminGroup):(F)" >$null 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Log "Warning: icacls failed with exit code $LASTEXITCODE" -Level Warning
        }
        
        Set-ItemProperty -Path $wimPath -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
    } catch {
        Write-Log "Failed to set permissions on WIM file: $_" -Level Warning
    }

    try {
        Mount-WindowsImage -ImagePath $wimPath -Index $Index -Path $Script:Paths.MountDir -ErrorAction Stop
        Write-Log "Image mounted successfully" -Level Success
    } catch {
        Write-Log "Failed to mount Windows image: $_" -Level Error

        # Provide helpful troubleshooting information
        Write-Log "Troubleshooting steps:" -Level Info
        Write-Log "  1. Ensure no other applications are accessing the mount directory" -Level Info
        Write-Log "  2. Try running: dism /Cleanup-Wim" -Level Info
        Write-Log "  3. Check available disk space on mount drive" -Level Info
        Write-Log "  4. Verify WIM file is not corrupted: dism /Get-WimInfo /WimFile:`"$wimPath`"" -Level Info

        # Check if mount directory is accessible
        if (Test-Path $Script:Paths.MountDir) {
            $mountItems = Get-ChildItem -Path $Script:Paths.MountDir -ErrorAction SilentlyContinue
            if ($mountItems) {
                Write-Log "  Mount directory is not empty - may need manual cleanup" -Level Warning
            }
        }

        throw "Image mounting failed. Please review troubleshooting steps above."
    }

    try {
        # Detect architecture dynamically
        $imageInfo = & dism /English /Get-WimInfo /wimFile:$wimPath /index:$Index
        $architecture = Get-DismImageArchitecture -DismOutput $imageInfo

        # Detect language dynamically
        $imageIntl = & dism /English /Get-Intl /Image:$($Script:Paths.MountDir)
        $language = Get-DismImageLanguage -DismOutput $imageIntl

        Write-Log "Architecture: $architecture | Language: $language" -Level Info
    } catch {
        Write-Log "Failed to get image information: $_" -Level Warning
        $architecture = 'amd64'  # Default assumption
        $language = 'en-US'      # Default assumption
    }

    return @{
        Architecture = $architecture
        Language = $language
    }
}

function Test-PackageNameMatch {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageName,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Pattern
    )

    if ([string]::IsNullOrWhiteSpace($Pattern)) { return $false }

    # Prefer anchored / family-style matches over broad substring wildcards.
    # Use ${Pattern} so "_*" is not parsed as a variable name ($Pattern_).
    return (
        ($PackageName -eq $Pattern) -or
        ($PackageName -like "${Pattern}_*") -or
        ($PackageName -like "${Pattern}.*") -or
        ($PackageName.StartsWith($Pattern + '_', [System.StringComparison]::OrdinalIgnoreCase)) -or
        ($PackageName.StartsWith($Pattern + '.', [System.StringComparison]::OrdinalIgnoreCase))
    )
}

function Remove-BloatwarePackages {
    Write-Log "Analyzing installed provisioned packages..." -Level Info

    $installedPackages = @(& dism /English /image:$($Script:Paths.MountDir) /Get-ProvisionedAppxPackages |
        ForEach-Object { if ($_ -match 'PackageName : (.*)') { $matches[1].Trim() } } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($LASTEXITCODE -ne 0) {
        Write-Log "DISM Get-ProvisionedAppxPackages failed with exit code $LASTEXITCODE" -Level Warning
    }

    $removalList = @()
    foreach ($category in $Script:PackageCategories.Keys) {
        foreach ($packagePrefix in $Script:PackageCategories[$category]) {
            $matchingPackages = @($installedPackages | Where-Object { $_ -and (Test-PackageNameMatch -PackageName $_ -Pattern $packagePrefix) })
            if ($matchingPackages.Count -gt 0) {
                $removalList += $matchingPackages
            }
        }
    }

    $removalList = @($removalList | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)

    if ($Script:KeepPackages -and $Script:KeepPackages.Count -gt 0) {
        Write-Log "Keeping user-specified packages: $($Script:KeepPackages -join ', ')" -Level Info
    }
    $removalList = @($removalList | Where-Object { -not (Should-KeepPackage -PackageName $_) })

    Write-Log "Removing $($removalList.Count) bloatware packages..." -Level Info

    foreach ($package in $removalList) {
        Write-Log "  Removing: $package" -Level Info
        & dism /English /image:$($Script:Paths.MountDir) /Remove-ProvisionedAppxPackage /PackageName:$package >$null 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Log "  DISM failed removing $package (exit $LASTEXITCODE)" -Level Warning
        }
    }

    Write-Log "Bloatware removal completed" -Level Success
}

function Remove-OneDrive {
    Write-Log "Removing OneDrive..." -Level Info
    $adminGroup = Get-AdministratorsGroup

    $oneDrivePaths = @(
        "$($Script:Paths.MountDir)\Windows\System32\OneDriveSetup.exe"
        "$($Script:Paths.MountDir)\Windows\SysWOW64\OneDriveSetup.exe"
    )

    $found = $false
    foreach ($onedriveSetup in $oneDrivePaths) {
        if (Test-Path $onedriveSetup) {
            $found = $true
            try {
                & takeown /f $onedriveSetup >$null 2>&1
                & icacls $onedriveSetup /grant "$($adminGroup):(F)" /C >$null 2>&1
                Remove-Item -Path $onedriveSetup -Force -ErrorAction Stop
                Write-Log "OneDrive removed: $onedriveSetup" -Level Success
            } catch {
                Write-Log "Failed to remove OneDrive ($onedriveSetup): $_" -Level Warning
            }
        }
    }

    if (-not $found) {
        Write-Log "OneDrive not found in image" -Level Info
    }
}

function Mount-RegistryHives {
    Write-Log "Loading registry hives..." -Level Info

    $Script:LoadedRegistryHives.Clear()
    $hivesPath = "$($Script:Paths.MountDir)\Windows\System32\config"

    # Load hives with error handling
    $hives = @{
        'HKLM\zCOMPONENTS' = "$hivesPath\COMPONENTS"
        'HKLM\zDEFAULT' = "$hivesPath\default"
        'HKLM\zNTUSER' = "$($Script:Paths.MountDir)\Users\Default\ntuser.dat"
        'HKLM\zSOFTWARE' = "$hivesPath\SOFTWARE"
        'HKLM\zSYSTEM' = "$hivesPath\SYSTEM"
    }

    foreach ($hive in $hives.GetEnumerator()) {
        $shortHiveName = ($hive.Key -split '\\', 2)[1]
        if (Test-Path $hive.Value) {
            & reg load $hive.Key $hive.Value >$null 2>&1
            if ($LASTEXITCODE -eq 0) {
                [void]$Script:LoadedRegistryHives.Add($shortHiveName)
                Write-Log "  Loaded: $($hive.Key)" -Level Info
            } else {
                if ($shortHiveName -in @('zSOFTWARE', 'zSYSTEM')) {
                    if ($Script:LoadedRegistryHives.Count -gt 0) {
                        Dismount-RegistryHives
                    }
                    throw "Failed to load required registry hive $($hive.Key) from $($hive.Value) (exit $LASTEXITCODE)"
                }
                Write-Log "  Failed to load $($hive.Key) (exit $LASTEXITCODE)" -Level Warning
            }
        } else {
            Write-Log "  Hive file not found: $($hive.Value)" -Level Warning
        }
    }

    Write-Log "Registry hives loading completed" -Level Success
}

function Dismount-RegistryHives {
    Write-Log "Unloading registry hives..." -Level Info

    [gc]::Collect()
    [gc]::WaitForPendingFinalizers()

    foreach ($hiveName in @($Script:LoadedRegistryHives)) {
        $hiveKey = "HKLM\$hiveName"
        & reg unload $hiveKey >$null 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Log "  Failed to unload $hiveKey (exit $LASTEXITCODE)" -Level Warning
        }
    }

    $Script:LoadedRegistryHives.Clear()
    Write-Log "Registry hives unloaded" -Level Success
}

function Set-RegistryOptimization {
    param(
        [Parameter(Mandatory=$true)]
        [hashtable]$Optimization,

        [Parameter(Mandatory=$false)]
        [string]$Description = ''
    )

    if (-not $Script:LoadedRegistryHives.Contains($Optimization.Hive)) {
        Write-Log "  Skipping $($Optimization.Hive)\$($Optimization.Path)\$($Optimization.Name): hive not loaded" -Level Info
        return
    }

    $subKeyPath = "$($Optimization.Hive)\$($Optimization.Path)"
    $regKey = $null
    try {
        # Write via .NET RegistryKey API so JSON/quoted values (e.g. ConfigureStartPins)
        # are never mangled by native command-line quoting in Windows PowerShell 5.1.
        $regKey = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($subKeyPath)
        if ($null -eq $regKey) {
            throw "CreateSubKey returned null"
        }
        $value = Convert-RegistryValue -Definition $Optimization
        $valueKind = Get-RegistryValueKind -RegType $Optimization.Type
        $regKey.SetValue($Optimization.Name, $value, $valueKind)
    } catch {
        Write-Log "  Failed to set HKLM\$subKeyPath\$($Optimization.Name): $_" -Level Warning
    } finally {
        if ($null -ne $regKey) {
            $regKey.Dispose()
        }
    }
}

function Apply-RegistryOptimizations {
    Write-Log "Applying registry optimizations..." -Level Info

    Write-Log "  - System requirements bypass" -Level Info
    foreach ($opt in $Script:RegistryOptimizations.SystemRequirementsBypass) {
        Set-RegistryOptimization -Optimization $opt -Description "Hardware bypass"
    }

    Write-Log "  - Telemetry disable" -Level Info
    foreach ($opt in $Script:RegistryOptimizations.TelemetryDisable) {
        Set-RegistryOptimization -Optimization $opt -Description "Telemetry"
    }

    Write-Log "  - Sponsored apps disable" -Level Info
    foreach ($opt in $Script:RegistryOptimizations.SponsoredAppsDisable) {
        Set-RegistryOptimization -Optimization $opt -Description "Sponsored content"
    }

    Write-Log "  - OOBE local account enable" -Level Info
    foreach ($opt in $Script:RegistryOptimizations.OOBELocalAccount) {
        Set-RegistryOptimization -Optimization $opt -Description "Local account"
    }

    $keepCopilot = Test-KeepAnyPackage -PackageNames @('Microsoft.Copilot', 'Microsoft.Windows.Ai.Copilot.Provider')
    $keepTeams = Test-KeepAnyPackage -PackageNames @('MicrosoftTeams', 'MSTeams', 'Microsoft.Windows.Teams')
    $keepMail = Test-KeepAnyPackage -PackageNames @('Microsoft.OutlookForWindows', 'Microsoft.WindowsCommunicationsApps')
    $keepDevHome = Test-KeepAnyPackage -PackageNames @('Microsoft.Windows.DevHome')

    Write-Log "  - Miscellaneous optimizations" -Level Info
    foreach ($opt in $Script:RegistryOptimizations.MiscOptimizations) {
        if ($Script:SkipOneDrive -and $opt.Name -eq 'DisableFileSyncNGSC') {
            Write-Log "  Skipping $($opt.Name) (-SkipOneDrive)" -Level Info
            continue
        }
        if ($keepCopilot -and $opt.Name -in @('ShowCopilotButton', 'TurnOffWindowsCopilot')) {
            Write-Log "  Skipping $($opt.Name) (Copilot kept via -KeepPackages)" -Level Info
            continue
        }
        if ($keepTeams -and $opt.Path -like '*\Teams' -and $opt.Name -eq 'DisableInstallation') {
            Write-Log "  Skipping Teams DisableInstallation (Teams kept via -KeepPackages)" -Level Info
            continue
        }
        if ($keepMail -and $opt.Path -like '*\Windows Mail' -and $opt.Name -eq 'PreventRun') {
            Write-Log "  Skipping Windows Mail PreventRun (Outlook/Mail kept via -KeepPackages)" -Level Info
            continue
        }
        Set-RegistryOptimization -Optimization $opt -Description "Misc"
    }

    if (-not $Script:SkipOneDrive -and $Script:LoadedRegistryHives.Contains('zNTUSER')) {
        & reg delete 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Run' /v OneDriveSetup /f >$null 2>&1
    }

    $keysToRemove = @(
        'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager\Subscriptions'
        'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager\SuggestedApps'
    )
    if (-not $keepMail) {
        $keysToRemove += 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler_Oobe\OutlookUpdate'
    }
    if (-not $keepDevHome) {
        $keysToRemove += 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler_Oobe\DevHomeUpdate'
    }

    foreach ($key in $keysToRemove) {
        $parts = $key -split '\\', 3
        if ($parts.Count -ge 2 -and $Script:LoadedRegistryHives.Contains($parts[1])) {
            & reg delete $key /f >$null 2>&1
        }
    }

    Write-Log "Registry optimizations applied successfully" -Level Success
}

function Remove-TelemetryTasks {
    Write-Log "Removing telemetry scheduled tasks..." -Level Info

    $tasksPath = "$($Script:Paths.MountDir)\Windows\System32\Tasks"
    $adminGroup = Get-AdministratorsGroup

    foreach ($task in $Script:ScheduledTasksToRemove) {
        $taskPath = Join-Path $tasksPath $task
        if (Test-Path -LiteralPath $taskPath) {
            try {
                & takeown /F $taskPath >$null 2>&1
                & icacls $taskPath /grant "$($adminGroup):(F)" /C >$null 2>&1
                Remove-Item -LiteralPath $taskPath -Force -Recurse -ErrorAction Stop
                Write-Log "  Removed: $task" -Level Info
            } catch {
                Write-Log "  Failed to remove task '$task': $_" -Level Warning
            }
        }
    }

    $ceipPath = Join-Path $tasksPath 'Microsoft\Windows\Customer Experience Improvement Program'
    if (Test-Path -LiteralPath $ceipPath) {
        try {
            & takeown /F $ceipPath /R /D Y >$null 2>&1
            & icacls $ceipPath /grant "$($adminGroup):(F)" /T /C >$null 2>&1
            Remove-Item -LiteralPath $ceipPath -Recurse -Force -ErrorAction Stop
            Write-Log "  Removed: Customer Experience Improvement Program folder" -Level Info
        } catch {
            Write-Log "  Failed to remove Customer Experience Improvement Program folder: $_" -Level Warning
        }
    }

    Write-Log "Telemetry tasks removed" -Level Success
}

function Optimize-WindowsImage {
    Write-Log "Running DISM cleanup and optimization..." -Level Info
    & dism /English /Image:$($Script:Paths.MountDir) /Cleanup-Image /StartComponentCleanup /ResetBase
    if ($LASTEXITCODE -ne 0) {
        throw "DISM Cleanup-Image failed with exit code $LASTEXITCODE"
    }
    Write-Log "Image optimization completed" -Level Success
}

function Dismount-AndExport-Image {
    param(
        [int]$Index,
        [ValidateSet('Recovery', 'Max')]
        [string]$CompressionType = $Compression
    )

    if (-not $CompressionType) { $CompressionType = 'Recovery' }

    Write-Log "Saving and unmounting Windows image..." -Level Info
    Dismount-WindowsImage -Path $Script:Paths.MountDir -Save -ErrorAction Stop

    $sourcesDir = Join-Path $Script:Paths.WorkDir 'sources'
    $wimPath = Join-Path $sourcesDir 'install.wim'

    if ($CompressionType -eq 'Recovery') {
        Write-Log "Exporting optimized image as install.esd (recovery compression)..." -Level Info
        $tempExportPath = Join-Path $sourcesDir 'install_export.esd'
        $finalName = 'install.esd'
        $dismCompressArg = '/Compress:recovery'
    } else {
        Write-Log "Exporting optimized image as install.wim (maximum WIM compression)..." -Level Info
        $tempExportPath = Join-Path $sourcesDir 'install2.wim'
        $finalName = 'install.wim'
        $dismCompressArg = '/Compress:max'
    }

    $finalPath = Join-Path $sourcesDir $finalName
    if (Test-Path $tempExportPath) {
        Remove-Item -Path $tempExportPath -Force -ErrorAction SilentlyContinue
    }
    if ($finalPath -ne $wimPath -and (Test-Path $finalPath)) {
        Remove-Item -Path $finalPath -Force -ErrorAction SilentlyContinue
    }

    & dism /English /Export-Image /SourceImageFile:$wimPath /SourceIndex:$Index /DestinationImageFile:$tempExportPath $dismCompressArg
    if ($LASTEXITCODE -ne 0) {
        throw "DISM Export-Image failed with exit code $LASTEXITCODE. Original install.wim was preserved."
    }
    if (-not (Test-Path $tempExportPath) -or (Get-Item $tempExportPath).Length -eq 0) {
        throw "DISM Export-Image reported success but export file is missing or empty. Original install.wim was preserved."
    }

    Remove-Item -Path $wimPath -Force -ErrorAction Stop
    Rename-Item -Path $tempExportPath -NewName $finalName -ErrorAction Stop

    Write-Log "Image export completed ($finalName)" -Level Success
}

function Process-BootImage {
    Write-Log "Processing boot image..." -Level Info

    $bootWimPath = "$($Script:Paths.WorkDir)\sources\boot.wim"
    $adminGroup = Get-AdministratorsGroup

    $bootImages = @(Get-WindowsImage -ImagePath $bootWimPath -ErrorAction Stop)
    if ($bootImages.Count -eq 0) {
        throw "No images found in boot.wim: $bootWimPath"
    }
    $bootIndex = if ($bootImages.ImageIndex -contains 2) {
        2
    } elseif ($bootImages.Count -eq 1) {
        [int]$bootImages[0].ImageIndex
    } else {
        throw "Expected boot.wim index 2 (Windows Setup), found indexes: $($bootImages.ImageIndex -join ', ')"
    }

    & takeown /F $bootWimPath >$null 2>&1
    & icacls $bootWimPath /grant "$($adminGroup):(F)" >$null 2>&1
    Set-ItemProperty -Path $bootWimPath -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue

    $bootMounted = $false
    $bootSucceeded = $false
    try {
        Mount-WindowsImage -ImagePath $bootWimPath -Index $bootIndex -Path $Script:Paths.MountDir -ErrorAction Stop
        $bootMounted = $true

        Mount-RegistryHives

        Write-Log "Applying system requirement bypasses to boot image (index $bootIndex)..." -Level Info
        foreach ($opt in $Script:RegistryOptimizations.SystemRequirementsBypass) {
            Set-RegistryOptimization -Optimization $opt -Description "Boot image bypass"
        }

        $bootSucceeded = $true
    } finally {
        if ($Script:LoadedRegistryHives.Count -gt 0) {
            Dismount-RegistryHives
        }
        if ($bootMounted) {
            if ($bootSucceeded) {
                Write-Log "Saving and unmounting boot image..." -Level Info
                try {
                    Dismount-WindowsImage -Path $Script:Paths.MountDir -Save -ErrorAction Stop
                } catch {
                    Write-Log "Save dismount failed, discarding boot mount: $_" -Level Warning
                    Dismount-WindowsImage -Path $Script:Paths.MountDir -Discard -ErrorAction SilentlyContinue
                    throw
                }
            } else {
                Write-Log "Discarding boot image mount after failure..." -Level Warning
                Dismount-WindowsImage -Path $Script:Paths.MountDir -Discard -ErrorAction SilentlyContinue
            }
        }
    }

    Write-Log "Boot image processing completed" -Level Success
}

function Test-OscdimgIntegrity {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-Path $Path) -or (Get-Item $Path).Length -eq 0) {
        throw "oscdimg.exe is missing or empty: $Path"
    }

    # Verify PE TimeDateStamp + SizeOfImage match the Microsoft symbol-server identity
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 64 -or $bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) {
        throw "oscdimg.exe is not a valid PE executable"
    }
    $peOffset = [BitConverter]::ToInt32($bytes, 0x3C)
    if ($peOffset -lt 0 -or ($peOffset + 24 + 60) -gt $bytes.Length) {
        throw "oscdimg.exe PE headers are truncated"
    }
    $peSig = [System.Text.Encoding]::ASCII.GetString($bytes, $peOffset, 4)
    if ($peSig -ne "PE`0`0") {
        throw "oscdimg.exe is missing a PE signature"
    }
    $timeDateStamp = [BitConverter]::ToUInt32($bytes, $peOffset + 8)
    $sizeOfImage = [BitConverter]::ToUInt32($bytes, $peOffset + 24 + 56)
    $fullId = "{0:X8}{1:X}" -f $timeDateStamp, $sizeOfImage
    if ($fullId -ne $Script:Config.OscdimgSymbolId) {
        throw "oscdimg.exe PE identity '$fullId' does not match expected '$($Script:Config.OscdimgSymbolId)'"
    }

    $signature = Get-AuthenticodeSignature -FilePath $Path
    if ($signature.Status -ne 'Valid') {
        throw "oscdimg.exe Authenticode status is '$($signature.Status)' (expected Valid)"
    }
    $subject = $signature.SignerCertificate.Subject
    if ($subject -notmatch 'CN=Microsoft') {
        throw "oscdimg.exe is not signed by Microsoft (subject: $subject)"
    }

    Write-Log "oscdimg.exe integrity verified (PE id + Microsoft Authenticode)" -Level Success
}

function Get-OscdimgTool {
    Write-Log "Locating oscdimg.exe..." -Level Info

    # Prefer Windows ADK
    $hostArchitecture = $Env:PROCESSOR_ARCHITECTURE
    if ($hostArchitecture -eq 'AMD64') { $hostArchitecture = 'amd64' }

    $programFilesX86 = if (${env:ProgramFiles(x86)}) { ${env:ProgramFiles(x86)} } else { 'C:\Program Files (x86)' }
    $adkDepTools = Join-Path $programFilesX86 "Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\$hostArchitecture\Oscdimg"
    $adkPath = Join-Path $adkDepTools "oscdimg.exe"

    if (Test-Path $adkPath) {
        Write-Log "Using oscdimg.exe from system ADK" -Level Success
        return $adkPath
    }

    # Download from Microsoft symbol server only if not already present locally
    if (-not (Test-Path $Script:Paths.Oscdimg)) {
        try {
            Write-Log "ADK not found. Downloading oscdimg.exe from Microsoft symbol server..." -Level Info
            Invoke-WebRequest -Uri $Script:Config.OscdimgUrl -OutFile $Script:Paths.Oscdimg -UseBasicParsing -ErrorAction Stop
            $Script:OscdimgDownloaded = $true
        } catch {
            Write-Log "Failed to download oscdimg.exe: $_" -Level Error
            Write-Log "Please install Windows ADK or place a verified oscdimg.exe next to the script" -Level Error
            throw
        }
    } else {
        Write-Log "oscdimg.exe already exists locally" -Level Info
    }

    try {
        Test-OscdimgIntegrity -Path $Script:Paths.Oscdimg
    } catch {
        if ($Script:OscdimgDownloaded -and (Test-Path $Script:Paths.Oscdimg)) {
            Remove-Item -Path $Script:Paths.Oscdimg -Force -ErrorAction SilentlyContinue
            $Script:OscdimgDownloaded = $false
        }
        Write-Log "oscdimg.exe failed integrity checks: $_" -Level Error
        throw
    }

    Write-Log "Using verified local oscdimg.exe" -Level Success
    return $Script:Paths.Oscdimg
}

function Build-AutoUnattendContent {
    param(
        [string]$Architecture = 'amd64',
        [string]$Language = 'en-US',
        [string]$ProductKey
    )

    $archRaw = if ($Architecture) { $Architecture } else { 'amd64' }
    $langRaw = if ($Language) { $Language } else { 'en-US' }
    $arch = [System.Security.SecurityElement]::Escape($archRaw)
    $lang = [System.Security.SecurityElement]::Escape($langRaw)

    $productKeyComponent = ''
    if ($ProductKey) {
        $escapedKey = [System.Security.SecurityElement]::Escape($ProductKey)
        $productKeyComponent = @"

        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="$arch" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
            <ProductKey>$escapedKey</ProductKey>
        </component>
"@
    }

    return @"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend">
    <settings pass="oobeSystem">
        <component name="Microsoft-Windows-International-Core" processorArchitecture="$arch" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
            <InputLocale>$lang</InputLocale>
            <SystemLocale>$lang</SystemLocale>
            <UILanguage>$lang</UILanguage>
            <UserLocale>$lang</UserLocale>
        </component>
        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="$arch" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
            <OOBE>
                <HideEULAPage>true</HideEULAPage>
                <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
                <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
                <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
                <ProtectYourPC>3</ProtectYourPC>
            </OOBE>
        </component>
    </settings>
    <settings pass="specialize">$productKeyComponent
        <component name="Microsoft-Windows-Deployment" processorArchitecture="$arch" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
            <RunSynchronous>
                <RunSynchronousCommand wcm:action="add">
                    <Order>1</Order>
                    <Path>reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\OOBE" /v BypassNRO /t REG_DWORD /d 1 /f</Path>
                </RunSynchronousCommand>
            </RunSynchronous>
        </component>
    </settings>
</unattend>
"@
}

function New-AutoUnattendFile {
    param(
        [string]$Architecture = 'amd64',
        [string]$Language = 'en-US'
    )

    Write-Log "Generating autounattend.xml for OOBE bypass..." -Level Info

    if ($ProductKey) {
        Write-Log "Including product key in Microsoft-Windows-Shell-Setup" -Level Info
    }

    $autounattendContent = Build-AutoUnattendContent -Architecture $Architecture -Language $Language -ProductKey $ProductKey

    if (-not $Script:Paths.WorkDir) {
        throw "Work directory is not initialized; cannot write autounattend.xml"
    }

    $Script:Paths.AutoUnattend = Join-Path $Script:Paths.WorkDir 'autounattend.xml'
    if (Test-Path -LiteralPath $Script:Paths.AutoUnattend) {
        Set-ItemProperty -LiteralPath $Script:Paths.AutoUnattend -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Script:Paths.AutoUnattend, $autounattendContent, $utf8NoBom)
    Write-Log "AutoUnattend file created at $($Script:Paths.AutoUnattend)" -Level Success
}

function New-BootableIso {
    param(
        [string]$Architecture = 'amd64',
        [string]$Language = 'en-US'
    )

    Write-Log "Creating bootable ISO..." -Level Info

    # Always regenerate into the work directory so ProductKey/locale stay in sync
    New-AutoUnattendFile -Architecture $Architecture -Language $Language

    $oscdimg = Get-OscdimgTool

    # Verify boot files exist before creating ISO
    $etfsboot = "$($Script:Paths.WorkDir)\boot\etfsboot.com"
    $efisys = "$($Script:Paths.WorkDir)\efi\microsoft\boot\efisys.bin"

    if (-not (Test-Path -LiteralPath $etfsboot)) {
        throw "Required BIOS boot file not found: $etfsboot"
    }
    if (-not (Test-Path -LiteralPath $efisys)) {
        throw "Required UEFI boot file not found: $efisys"
    }

    if ($Script:Paths.WorkDir -match '\s') {
        Write-Log "Warning: WorkDir contains spaces ('$($Script:Paths.WorkDir)'); oscdimg.exe -bootdata: may fail. Consider passing -SCRATCH to a drive without spaces." -Level Warning
    }

    # Create bootdata string
    $bootData = "2#p0,e,b$($Script:Paths.WorkDir)\boot\etfsboot.com#pEF,e,b$($Script:Paths.WorkDir)\efi\microsoft\boot\efisys.bin"

    Write-Log "Creating ISO with boot data: $bootData" -Level Info

    try {
        & $oscdimg -m -o -u2 -udfver102 "-bootdata:$bootData" $Script:Paths.WorkDir $Script:Paths.IsoOutput
        if ($LASTEXITCODE -eq 0) {
            Write-Log "ISO created successfully: $($Script:Paths.IsoOutput)" -Level Success

            if (Test-Path $Script:Paths.IsoOutput) {
                $isoSize = (Get-Item $Script:Paths.IsoOutput).Length / 1GB
                Write-Log "ISO size: $([math]::Round($isoSize, 2))GB" -Level Info
            } else {
                throw "ISO file was not created"
            }
        } else {
            throw "oscdimg failed with exit code $LASTEXITCODE"
        }
    } catch {
        Write-Log "Failed to create ISO: $_" -Level Error
        throw
    }
}

function Clear-WorkingDirectories {
    Write-Log "Cleaning up working directories..." -Level Info

    # Only dismount if we mounted it
    if ($Script:IsoMountedByScript) {
        try {
            if ($Script:MountedIsoPath) {
                Write-Log "Dismounting ISO: $Script:MountedIsoPath..." -Level Info
                Dismount-DiskImage -ImagePath $Script:MountedIsoPath -ErrorAction Stop | Out-Null
                Write-Log "ISO dismounted successfully" -Level Success
            } else {
                Write-Log "ISO was marked as mounted by script, but image path is unavailable; skipping auto-dismount." -Level Warning
            }
        } catch {
            Write-Log "Could not dismount ISO: $_" -Level Warning
        } finally {
            $Script:IsoMountedByScript = $false
            $Script:MountedIsoPath = $null
        }
    }

    # Never delete the repo autounattend.xml template. Only remove scratch dirs
    # when -KeepWorkDir is not set, and oscdimg.exe when this run downloaded it.
    $itemsToRemove = @()
    if (-not $KeepWorkDir) {
        $itemsToRemove += @(
            @{Path=$Script:Paths.WorkDir; Desc="Working directory"}
            @{Path=$Script:Paths.MountDir; Desc="Mount directory"}
        )
    } else {
        Write-Log "Preserving working and mount directories (-KeepWorkDir)" -Level Info
    }
    if ($Script:OscdimgDownloaded -and $Script:Paths.Oscdimg) {
        $itemsToRemove += @{Path=$Script:Paths.Oscdimg; Desc="downloaded oscdimg.exe"}
    }

    foreach ($item in $itemsToRemove) {
        if ($item.Path -and (Test-Path $item.Path)) {
            try {
                Remove-Item -Path $item.Path -Recurse -Force -ErrorAction Stop
                Write-Log "  Removed: $($item.Desc)" -Level Info
            } catch {
                Write-Log "  Initial removal failed for $($item.Desc), attempting forced removal..." -Level Warning

                try {
                    if (-not $item.Path) { throw "Path is null" }
                    $adminGroup = Get-AdministratorsGroup
                    & takeown /F $item.Path /R /D Y >$null 2>&1
                    & icacls $item.Path /grant "$($adminGroup):(F)" /T /C >$null 2>&1
                    Remove-Item -Path $item.Path -Recurse -Force -ErrorAction Stop
                    Write-Log "  Removed: $($item.Desc) (forced)" -Level Info
                } catch {
                    Write-Log "  Failed to remove: $($item.Desc) - $_" -Level Warning
                    Write-Log "  You may need to manually delete: $($item.Path)" -Level Warning
                }
            }
        }
    }

    Write-Log "Cleanup completed" -Level Success
}

function Resolve-RegPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Hive,

        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $root = switch ($Hive.ToUpper()) {
        'HKCU' { 'HKCU:' }
        'HKLM' { 'HKLM:' }
        'HKU' { 'Registry::HKEY_USERS' }
        'HKU\.DEFAULT' { 'Registry::HKEY_USERS\.DEFAULT' }
        { $_ -match '^HKLM\\Z[A-Z]+' } { "Registry::$Hive" }  # Support for image mode hives
        default { throw "Unsupported hive: $Hive" }
    }

    return Join-Path -Path $root -ChildPath $Path
}

function Should-KeepPackage {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PackageName
    )

    $keepPatterns = @()
    if ($Script:DefaultKeepPackages) { $keepPatterns += $Script:DefaultKeepPackages }
    if ($Script:KeepPackages) {
        $keepPatterns += @($Script:KeepPackages | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }

    foreach ($keep in $keepPatterns) {
        if ([string]::IsNullOrWhiteSpace($keep)) { continue }
        # Anchored match first; also allow short user tokens (e.g. "Xbox", "Teams")
        if ((Test-PackageNameMatch -PackageName $PackageName -Pattern $keep) -or
            ($PackageName -like "*$keep*")) {
            return $true
        }
    }
    return $false
}

$Script:SupportsAppxPackageFamilyLookup = $null

function Supports-AppxPackageFamilyLookup {
    if ($null -ne $Script:SupportsAppxPackageFamilyLookup) {
        return $Script:SupportsAppxPackageFamilyLookup
    }

    try {
        $params = (Get-Command -Name Get-AppxPackage -ErrorAction Stop).Parameters
        $Script:SupportsAppxPackageFamilyLookup = $params.ContainsKey('PackageFamilyName')
    } catch {
        $Script:SupportsAppxPackageFamilyLookup = $false
    }

    return $Script:SupportsAppxPackageFamilyLookup
}

function Get-RemovalCandidates {
    [CmdletBinding()]
    param()

    Write-Log "Cataloging installed AppX packages..." -Level Info

    $provisioned = @()
    $installed = @()

    try {
        $provisioned = Get-AppxProvisionedPackage -Online -ErrorAction Stop
    } catch {
        Write-Log "Failed to query provisioned packages: $_" -Level Warning
    }

    try {
        $installed = Get-AppxPackage -AllUsers -ErrorAction Stop
    } catch {
        Write-Log "Failed to query installed AppX packages: $_" -Level Warning
    }

    $unique = [System.Collections.Generic.HashSet[string]]::new()
    $candidates = @()

    foreach ($category in $Script:PackageCategories.Keys) {
        foreach ($prefix in $Script:PackageCategories[$category]) {
            $provMatches = $provisioned | Where-Object {
                (Test-PackageNameMatch -PackageName $_.DisplayName -Pattern $prefix) -or
                (Test-PackageNameMatch -PackageName $_.PackageName -Pattern $prefix)
            }
            foreach ($pkg in $provMatches) {
                if ((Should-KeepPackage -PackageName $pkg.DisplayName) -or (Should-KeepPackage -PackageName $pkg.PackageName)) { continue }
                $key = "Provisioned|$($pkg.PackageName)"
                if ($unique.Add($key)) {
                    $candidates += [PSCustomObject]@{
                        Kind          = 'Provisioned'
                        Category      = $category
                        DisplayName   = $pkg.DisplayName
                        PackageName   = $pkg.PackageName
                        PackageFamily = $pkg.PackageFamilyName
                    }
                }
            }

            $appxMatches = $installed | Where-Object {
                (Test-PackageNameMatch -PackageName $_.Name -Pattern $prefix) -or
                (Test-PackageNameMatch -PackageName $_.PackageFullName -Pattern $prefix)
            }
            foreach ($pkg in $appxMatches) {
                if ((Should-KeepPackage -PackageName $pkg.Name) -or (Should-KeepPackage -PackageName $pkg.PackageFullName)) { continue }
                $key = "Installed|$($pkg.PackageFullName)"
                if ($unique.Add($key)) {
                    $candidates += [PSCustomObject]@{
                        Kind            = 'Installed'
                        Category        = $category
                        DisplayName     = $pkg.Name
                        PackageName     = $pkg.PackageFullName
                        PackageFamily   = $pkg.PackageFamilyName
                        InstallLocation = $pkg.InstallLocation
                    }
                }
            }
        }
    }

    $total = $candidates.Count
    $categories = ($candidates | Group-Object Category | Sort-Object Count -Descending | ForEach-Object { "$($_.Name):$($_.Count)" }) -join ', '
    if ([string]::IsNullOrWhiteSpace($categories)) { $categories = 'none' }
    Write-Log "Identified $total removable package entries. Breakdown: $categories" -Level Info

    # Unary comma prevents PowerShell from unrolling an empty array into $null
    return ,$candidates
}

function Remove-ProvisionedPackages {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [AllowEmptyCollection()]
        [array]$Candidates
    )

    if ($null -eq $Candidates) { $Candidates = @() }

    $targets = @($Candidates | Where-Object { $_.Kind -eq 'Provisioned' })
    if ($targets.Count -eq 0) {
        Write-Log "No provisioned packages to remove." -Level Info
        return
    }

    Write-Log "Removing provisioned packages..." -Level Info

    foreach ($entry in $targets) {
        if (-not $PSCmdlet.ShouldProcess($entry.DisplayName, 'Remove-AppxProvisionedPackage')) { continue }
        try {
            Remove-AppxProvisionedPackage -Online -PackageName $entry.PackageName -ErrorAction Stop | Out-Null
            Write-Log "  Removed provisioned: $($entry.DisplayName) [$($entry.Category)]" -Level Success
        } catch {
            Write-Log "  Failed to remove provisioned $($entry.DisplayName): $_" -Level Warning
        }
    }
}

function Remove-InstalledPackages {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [AllowEmptyCollection()]
        [array]$Candidates
    )

    if ($null -eq $Candidates) { $Candidates = @() }

    $targets = @($Candidates | Where-Object { $_.Kind -eq 'Installed' })
    if ($targets.Count -eq 0) {
        Write-Log "No installed AppX packages to remove." -Level Info
        return
    }

    Write-Log "Removing installed AppX packages for all users..." -Level Info

    $supportsPackageFamily = Supports-AppxPackageFamilyLookup
    if (-not $supportsPackageFamily) {
        Write-Log "Get-AppxPackage does not support PackageFamilyName parameter; using inventory fallback." -Level Info
    }

    $cachedInventory = $null
    $removedFullNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($entry in $targets) {
        if ($entry.PackageName -and $removedFullNames.Contains($entry.PackageName)) { continue }
        if (-not $PSCmdlet.ShouldProcess($entry.DisplayName, 'Remove-AppxPackage')) { continue }
        $instances = @()

        if ($supportsPackageFamily -and $entry.PackageFamily) {
            $instances = @(Get-AppxPackage -AllUsers -PackageFamilyName $entry.PackageFamily -ErrorAction SilentlyContinue)
        }

        if (-not $instances -and $entry.PackageName) {
            if ($null -eq $cachedInventory) {
                try {
                    $cachedInventory = @(Get-AppxPackage -AllUsers -ErrorAction Stop)
                } catch {
                    Write-Log ("  Failed to build installed AppX inventory: {0}" -f $_) -Level Warning
                    $cachedInventory = @()
                }
            }
            $instances = @($cachedInventory | Where-Object {
                $_.PackageFullName -eq $entry.PackageName -or $_.Name -eq $entry.DisplayName
            })
        }

        if (-not $instances -or $instances.Count -eq 0) {
            Write-Log "  Package not found: $($entry.DisplayName)" -Level Warning
            continue
        }

        foreach ($instance in $instances) {
            if ($removedFullNames.Contains($instance.PackageFullName)) { continue }
            try {
                Remove-AppxPackage -Package $instance.PackageFullName -AllUsers -ErrorAction Stop
                [void]$removedFullNames.Add($instance.PackageFullName)
                Write-Log "  Removed installed: $($instance.Name)" -Level Success
            } catch {
                Write-Log ("  Failed to remove {0}: {1}" -f $instance.Name, $_) -Level Warning
            }
        }
    }
}

function Remove-OneDriveDebloat {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()

    $oneDrivePaths = @(
        "$env:SystemRoot\System32\OneDriveSetup.exe",
        "$env:SystemRoot\SysWOW64\OneDriveSetup.exe"
    )

    $runningOneDrive = @(Get-Process -Name 'OneDrive' -ErrorAction SilentlyContinue)
    foreach ($odProc in $runningOneDrive) {
        if ($PSCmdlet.ShouldProcess("OneDrive (PID $($odProc.Id))", 'Stop process before uninstall')) {
            try {
                Stop-Process -Id $odProc.Id -Force -ErrorAction Stop
                Write-Log "  Stopped OneDrive process (PID $($odProc.Id))" -Level Info
            } catch {
                Write-Log ("  Failed to stop OneDrive process (PID {0}): {1}" -f $odProc.Id, $_) -Level Warning
            }
        }
    }

    $found = $false

    foreach ($path in $oneDrivePaths) {
        if (-not (Test-Path $path)) { continue }
        $found = $true
        if (-not $PSCmdlet.ShouldProcess($path, 'Uninstall OneDrive')) { continue }
        try {
            $proc = Start-Process -FilePath $path -ArgumentList '/uninstall' -Wait -PassThru -ErrorAction Stop
            if ($proc.ExitCode -eq 0) {
                Write-Log "  Invoked OneDrive uninstaller: $path" -Level Success
            } else {
                Write-Log ("  OneDrive uninstaller exited with code {0}: {1}" -f $proc.ExitCode, $path) -Level Warning
            }
        } catch {
            Write-Log ("  Failed to uninstall OneDrive via {0}: {1}" -f $path, $_) -Level Warning
        }
    }

    if (-not $found) {
        Write-Log "OneDrive installer not found; assuming already removed." -Level Info
    }

    # Only remove installer/cache leftovers — never the user OneDrive documents folder
    $leftovers = @(
        "$env:LocalAppData\Microsoft\OneDrive",
        "$env:ProgramData\Microsoft OneDrive"
    )

    foreach ($item in $leftovers) {
        if (-not (Test-Path $item)) { continue }
        if (-not $PSCmdlet.ShouldProcess($item, 'Remove OneDrive residual files')) { continue }
        try {
            Remove-Item -Path $item -Recurse -Force -ErrorAction Stop
            Write-Log "  Deleted leftover: $item" -Level Info
        } catch {
            Write-Log ("  Failed to delete leftover {0}: {1}" -f $item, $_) -Level Warning
        }
    }
}

function Remove-StartMenuShortcuts {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string[]]$Patterns = $Script:StartMenuShortcutPatterns,
        [string[]]$SearchPaths = @()
    )

    if (-not $Patterns -or $Patterns.Count -eq 0) {
        Write-Log "No Start menu shortcut patterns configured; skipping cleanup." -Level Info
        return
    }

    $candidatePaths = [System.Collections.Generic.HashSet[string]]::new()

    if ($SearchPaths -and $SearchPaths.Count -gt 0) {
        foreach ($sp in $SearchPaths) {
            if ($sp -and (Test-Path -LiteralPath $sp)) {
                [void]$candidatePaths.Add((Get-Item -LiteralPath $sp).FullName)
            }
        }
    } else {
        $systemDrive = $env:SystemDrive
        if (-not $systemDrive) { $systemDrive = 'C:' }

        $programDataPath = Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'
        if (Test-Path $programDataPath) {
            [void]$candidatePaths.Add((Get-Item -LiteralPath $programDataPath).FullName)
        }

        $defaultProfilePath = Join-Path $systemDrive 'Users\Default\AppData\Roaming\Microsoft\Windows\Start Menu\Programs'
        if (Test-Path $defaultProfilePath) {
            [void]$candidatePaths.Add((Get-Item -LiteralPath $defaultProfilePath).FullName)
        }

        try {
            $userProfiles = Get-ChildItem -Path (Join-Path $systemDrive 'Users') -Directory -ErrorAction Stop |
                Where-Object { $_.Name -notmatch '^(Default|Default User|All Users|Public)$' }

            foreach ($profile in $userProfiles) {
                $userStartMenu = Join-Path $profile.FullName 'AppData\Roaming\Microsoft\Windows\Start Menu\Programs'
                if (Test-Path $userStartMenu) {
                    [void]$candidatePaths.Add((Get-Item -LiteralPath $userStartMenu).FullName)
                }
            }
        } catch {
            Write-Log ("Failed to enumerate user profiles for Start menu cleanup: {0}" -f $_) -Level Warning
        }
    }

    if ($candidatePaths.Count -eq 0) {
        Write-Log "Start menu shortcut locations not found; skipping cleanup." -Level Info
        return
    }

    Write-Log "Removing promotional Start menu shortcuts..." -Level Info
    $removed = 0
    $visited = [System.Collections.Generic.HashSet[string]]::new()
    $keepShortcutTokens = @()
    if ($Script:KeepPackages) {
        $keepShortcutTokens = @($Script:KeepPackages | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }

    foreach ($path in $candidatePaths) {
        $shortcuts = Get-ChildItem -Path $path -Include *.lnk,*.url -File -Recurse -ErrorAction SilentlyContinue
        foreach ($shortcut in $shortcuts) {
            $shortcutKey = $shortcut.FullName.ToLowerInvariant()
            if (-not $visited.Add($shortcutKey)) { continue }

            $matchedPattern = $null
            foreach ($pattern in $Patterns) {
                if ($shortcut.BaseName -like $pattern -or $shortcut.Name -like "$pattern.*") {
                    $matchedPattern = $pattern
                    break
                }
            }

            if (-not $matchedPattern) { continue }

            $keptByUser = $false
            foreach ($keepToken in $keepShortcutTokens) {
                if ($shortcut.BaseName -like "*$keepToken*" -or $shortcut.Name -like "*$keepToken*") {
                    $keptByUser = $true
                    break
                }
            }
            if (-not $keptByUser -and $Script:ShortcutPatternPackages.ContainsKey($matchedPattern)) {
                if (Test-KeepAnyPackage -PackageNames $Script:ShortcutPatternPackages[$matchedPattern]) {
                    $keptByUser = $true
                }
            }
            if ($keptByUser) {
                Write-Log ("  Skipping shortcut due to -KeepPackages: {0}" -f $shortcut.FullName) -Level Info
                continue
            }

            if (-not $PSCmdlet.ShouldProcess($shortcut.FullName, 'Remove Start menu shortcut')) { continue }

            try {
                Remove-Item -Path $shortcut.FullName -Force -ErrorAction Stop
                Write-Log ("  Removed shortcut: {0} (pattern: {1})" -f $shortcut.FullName, $matchedPattern) -Level Success
                $removed++
            } catch {
                Write-Log ("  Failed to remove shortcut {0}: {1}" -f $shortcut.FullName, $_) -Level Warning
            }
        }
    }

    if ($removed -eq 0) {
        Write-Log "No promotional Start menu shortcuts found." -Level Info
    } else {
        Write-Log "Removed $removed Start menu shortcuts." -Level Success
    }
}

function Convert-RegistryValue {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Definition
    )

    switch ($Definition.Type.ToUpper()) {
        'REG_DWORD' { return [int]$Definition.Value }
        'REG_QWORD' { return [long]$Definition.Value }
        'REG_BINARY' {
            if ($Definition.Value -is [byte[]]) {
                return ,([byte[]]$Definition.Value)
            }
            $hex = ([string]$Definition.Value) -replace '[\s,\-]', ''
            if ([string]::IsNullOrEmpty($hex)) {
                return ,([byte[]]@())
            }
            if (($hex.Length % 2) -ne 0 -or ($hex -notmatch '^[0-9A-Fa-f]+$')) {
                throw "Invalid REG_BINARY hex string: '$($Definition.Value)'"
            }
            $bytes = New-Object byte[] ($hex.Length / 2)
            for ($i = 0; $i -lt $bytes.Length; $i++) {
                $bytes[$i] = [Convert]::ToByte($hex.Substring($i * 2, 2), 16)
            }
            return ,$bytes
        }
        'REG_MULTI_SZ' { return [string[]]$Definition.Value }
        default { return [string]$Definition.Value }
    }
}

function Set-RegistryValueDebloat {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Definition
    )

    $targetPath = Resolve-RegPath -Hive $Definition.Hive -Path $Definition.Path
    $propertyType = switch ($Definition.Type.ToUpper()) {
        'REG_DWORD'     { 'DWord' }
        'REG_QWORD'     { 'QWord' }
        'REG_BINARY'    { 'Binary' }
        'REG_MULTI_SZ'  { 'MultiString' }
        'REG_EXPAND_SZ' { 'ExpandString' }
        default         { 'String' }
    }

    if (-not (Test-Path $targetPath)) {
        try {
            New-Item -Path $targetPath -Force -ErrorAction Stop | Out-Null
        } catch {
            Write-Log ("  Failed to create registry path {0}: {1}" -f $targetPath, $_) -Level Warning
            return
        }
    }

    $value = Convert-RegistryValue -Definition $Definition

    $identifier = "$($Definition.Hive)\$($Definition.Path)\$($Definition.Name)"
    if (-not $PSCmdlet.ShouldProcess($identifier, 'Set registry value')) { return }

    try {
        New-ItemProperty -Path $targetPath -Name $Definition.Name -Value $value -PropertyType $propertyType -Force -ErrorAction Stop | Out-Null
        Write-Log "  Set registry: $identifier = $($Definition.Value)" -Level Success
    } catch {
        Write-Log ("  Failed to set {0}: {1}" -f $identifier, $_) -Level Warning
    }
}

function ConvertTo-LiveRegistryDefinition {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Definition
    )

    $hive = $Definition.Hive
    $path = $Definition.Path

    switch ($hive) {
        'zNTUSER' {
            $liveHive = 'HKCU'
            $livePath = $path
        }
        'zSOFTWARE' {
            $liveHive = 'HKLM'
            $livePath = "SOFTWARE\$path"
        }
        'zSYSTEM' {
            $liveHive = 'HKLM'
            if ($path -match '^ControlSet001\\(.*)$') {
                $livePath = "SYSTEM\CurrentControlSet\$($Matches[1])"
            } else {
                $livePath = "SYSTEM\$path"
            }
        }
        'zDEFAULT' {
            $liveHive = 'HKU\.DEFAULT'
            $livePath = $path
        }
        default {
            throw "Unsupported offline hive for live mapping: $hive"
        }
    }

    return @{
        Hive  = $liveHive
        Path  = $livePath
        Name  = $Definition.Name
        Type  = $Definition.Type
        Value = $Definition.Value
    }
}

function Apply-RegistryOptimizationsDebloat {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()

    Write-Log "Applying registry optimizations..." -Level Info

    $keepCopilot = Test-KeepAnyPackage -PackageNames @('Microsoft.Copilot', 'Microsoft.Windows.Ai.Copilot.Provider')
    $keepTeams = Test-KeepAnyPackage -PackageNames @('MicrosoftTeams', 'MSTeams', 'Microsoft.Windows.Teams')
    $keepMail = Test-KeepAnyPackage -PackageNames @('Microsoft.OutlookForWindows', 'Microsoft.WindowsCommunicationsApps')

    foreach ($category in $Script:DebloatRegistryCategories) {
        Write-Log "  - $category" -Level Info
        foreach ($offlineDefinition in $Script:RegistryOptimizations[$category]) {
            $definition = ConvertTo-LiveRegistryDefinition -Definition $offlineDefinition
            if ($Script:SkipOneDrive -and $definition.Name -eq 'DisableFileSyncNGSC') {
                Write-Log "  Skipping $($definition.Name) (-SkipOneDrive)" -Level Info
                continue
            }
            if ($keepCopilot -and $definition.Name -in @('ShowCopilotButton', 'TurnOffWindowsCopilot')) {
                Write-Log "  Skipping $($definition.Name) (Copilot kept via -KeepPackages)" -Level Info
                continue
            }
            if ($keepTeams -and $definition.Path -like '*\Teams' -and $definition.Name -eq 'DisableInstallation') {
                Write-Log "  Skipping Teams DisableInstallation (Teams kept via -KeepPackages)" -Level Info
                continue
            }
            if ($keepMail -and $definition.Path -like '*\Windows Mail' -and $definition.Name -eq 'PreventRun') {
                Write-Log "  Skipping Windows Mail PreventRun (Outlook/Mail kept via -KeepPackages)" -Level Info
                continue
            }
            Set-RegistryValueDebloat -Definition $definition
        }
    }
}

function Disable-TelemetryTasksDebloat {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param()

    Write-Log "Disabling telemetry-related scheduled tasks..." -Level Info

    foreach ($taskRelative in $Script:ScheduledTasksToRemove) {
        $task = "\$($taskRelative.TrimStart('\'))"
        if (-not $PSCmdlet.ShouldProcess($task, 'Disable scheduled task')) { continue }
        # Avoid piping native output — it can clear/misreport $LASTEXITCODE in Windows PowerShell
        & schtasks.exe /Change /TN $task /Disable >$null 2>&1
        $taskExit = $LASTEXITCODE
        if ($taskExit -eq 0) {
            Write-Log "  Disabled: $task" -Level Success
        } else {
            Write-Log ("  Skipped {0} (exit {1}; task may not exist on this build)" -f $task, $taskExit) -Level Warning
        }
    }
}

function Start-DebloatMode {
    Write-Log "Starting Debloat mode for live Windows 11 system..." -Level Info

    # @() guards against empty-array unrolling to $null (PowerShell pipeline quirk)
    $candidates = @(Get-RemovalCandidates)
    Remove-ProvisionedPackages -Candidates $candidates
    Remove-InstalledPackages -Candidates $candidates

    if (-not $Script:SkipOneDrive) {
        Remove-OneDriveDebloat
    } else {
        Write-Log "Skipping OneDrive removal as requested." -Level Info
    }

    Remove-StartMenuShortcuts

    if (-not $SkipRegistryOptimizations) {
        Apply-RegistryOptimizationsDebloat
    } else {
        Write-Log "Skipping registry optimizations as requested." -Level Info
    }

    if (-not $SkipScheduledTasks) {
        Disable-TelemetryTasksDebloat
    } else {
        Write-Log "Skipping scheduled task changes as requested." -Level Info
    }

    Write-Log "Debloat routine completed successfully." -Level Success
}

function Start-ImageMode {
    Write-Log "Starting Image mode for Windows 11 ISO optimization..." -Level Info

    if ($WhatIfPreference) {
        Write-Log "-WhatIf dry-run is supported in Debloat mode only. Image mode made no changes." -Level Warning
        return
    }

    $driveLetter = Get-SourceIso

    # Verify drive is still accessible before proceeding
    $driveRoot = $driveLetter.Trim().TrimEnd(':') + ':\'

    if (-not (Test-Path $driveRoot)) {
        Write-Log "Critical: Drive $driveLetter was dismounted after validation!" -Level Error
        Write-Log "The ISO may have been auto-dismounted by Windows." -Level Error
        Write-Log "Please mount the ISO programmatically or keep it mounted." -Level Error
        throw "Source drive was unexpectedly dismounted"
    }

    Copy-WindowsSource -SourcePath $driveLetter

    $selectedImageIndex = Select-WindowsImage
    $imageInfo = $null
    $imageMounted = $false

    try {
        $imageInfo = Mount-WindowsInstallImage -Index $selectedImageIndex
        $imageMounted = $true

        Remove-BloatwarePackages
        if (-not $Script:SkipOneDrive) {
            Remove-OneDrive
        } else {
            Write-Log "Skipping OneDrive removal as requested (-SkipOneDrive)." -Level Info
        }

        try {
            Mount-RegistryHives
            Apply-RegistryOptimizations
            Remove-TelemetryTasks
        } finally {
            if ($Script:LoadedRegistryHives.Count -gt 0) {
                Dismount-RegistryHives
            }
        }

        Optimize-WindowsImage
        Dismount-AndExport-Image -Index $selectedImageIndex -CompressionType $Compression
        $imageMounted = $false

        Process-BootImage
        New-BootableIso -Architecture $imageInfo.Architecture -Language $imageInfo.Language
    } catch {
        if ($Script:LoadedRegistryHives.Count -gt 0) {
            try { Dismount-RegistryHives } catch {}
        }
        if ($imageMounted) {
            Write-Log "Discarding mounted install image after failure..." -Level Warning
            try { Dismount-WindowsImage -Path $Script:Paths.MountDir -Discard -ErrorAction SilentlyContinue } catch {}
            $imageMounted = $false
        }
        throw
    }

    Write-Host ""
    Write-Log "========================================" -Level Success
    Write-Log "$($Script:Config.ProjectName) image creation completed!" -Level Success
    Write-Log "Output: $($Script:Paths.IsoOutput)" -Level Success
    Write-Log "========================================" -Level Success
}

# Skip auto-run when dot-sourced (e.g. Pester tests)
$script:Lean11IsDotSourced = ($MyInvocation.InvocationName -eq '.') -or ($MyInvocation.Line -match '^\s*\.\s+')

if (-not $script:Lean11IsDotSourced) {
    try {
        if (-not $NonInteractive) { Clear-Host }
        Initialize-Environment

        if ($Mode -eq 'Debloat') {
            Start-DebloatMode
        } else {
            Start-ImageMode
        }

    } catch {
        Write-Log "Critical error: $_" -Level Error
        if ($_.InvocationInfo -and $_.InvocationInfo.PositionMessage) {
            Write-Log $_.InvocationInfo.PositionMessage -Level Error
        }
        exit 1

    } finally {
        if ($Script:Paths.TranscriptPath -and (Test-Path $Script:Paths.TranscriptPath)) {
            try {
                Stop-Transcript | Out-Null
            } catch {}
        }

        if (($Mode -eq 'Image') -and (-not $Script:IsElevating)) {
            Clear-WorkingDirectories
        }

        if ((-not $Script:IsElevating) -and $PSCommandPath -and $env:TEMP) {
            $tempRoot = [System.IO.Path]::GetFullPath($env:TEMP).TrimEnd('\', '/')
            $resolvedSelf = [System.IO.Path]::GetFullPath($PSCommandPath)
            if ($resolvedSelf.StartsWith($tempRoot, [System.StringComparison]::OrdinalIgnoreCase) -and
                ($resolvedSelf -match '[\\/]lean11_remote_\d+\.ps1$')) {
                Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
            }
        }

        if ((-not $NonInteractive) -and (-not $Script:IsElevating)) {
            Write-Host "`nPress Enter to exit..."
            Read-Host
        }
    }
}
