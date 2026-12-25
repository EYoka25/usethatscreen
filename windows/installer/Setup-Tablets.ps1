<#
.SYNOPSIS
    One-click setup of the MTT Virtual Display Driver (VDD) for your Android tablets.

.DESCRIPTION
    - Finds the tablets connected over USB (adb) and reads each panel size.
    - Adds those sizes (landscape and portrait) to the driver's mode list.
    - Makes sure there is one virtual screen (driver instance) per tablet.
    - Restarts the driver and switches Windows to "Extend".

    Safe to run again: it only changes what is missing, and does nothing when everything is in
    place. The settings file is backed up next to the original before any change.
    Use -DryRun first to see what would change (no administrator rights needed for that).

.PARAMETER Mode
    Extra modes to add by hand, for example 1920x1200@60 (the @rate part is optional).

.PARAMETER Screens
    Number of virtual screens wanted. 0 (default) means one per connected tablet.

.PARAMETER InfPath
    Optional path to MttVDD.inf from an extracted signed driver package, to upgrade an installed
    driver first. The package catalog signature must be valid.

.PARAMETER DryRun
    Only print what would change.

.PARAMETER NoRestart
    Change the settings but do not restart the driver (restart Windows later to apply).

.PARAMETER NoPause
    Do not wait for Enter at the end.

.PARAMETER Detected
    Internal. The tablet sizes found by the first (non-administrator) window, so the
    administrator window does not need to run adb itself.
#>
[CmdletBinding()]
param(
    [string[]]$Mode = @(),
    [int]$Screens = 0,
    [string]$InfPath = '',
    [switch]$DryRun,
    [switch]$NoRestart,
    [switch]$NoPause,
    [string]$Detected = ''
)

$ErrorActionPreference = 'Stop'
$SettingsPath = 'C:\VirtualDisplayDriver\vdd_settings.xml'
$DefaultHardwareId = 'Root\MttVDD'
# The driver fails to initialise with about 108 modes (VDD issue 254), so stay clearly below that.
$MaxModes = 96
$PendingFile = Join-Path $env:LOCALAPPDATA 'UseThatScreen\setup-pending-reload.txt'
# Plain copy, so the first window can add values for the administrator window.
$ScriptParams = @{}
foreach ($name in $PSBoundParameters.Keys) { $ScriptParams[$name] = $PSBoundParameters[$name] }

# ---------------------------------------------------------------- helpers

function Say([string]$Text, [string]$Color = 'Gray') { Write-Host $Text -ForegroundColor $Color }
function Step([string]$Text) { Write-Host ''; Write-Host "== $Text" -ForegroundColor Cyan }

# A click inside the console window normally pauses the script (QuickEdit) until Enter is pressed.
function Disable-QuickEdit {
    try {
        Add-Type -Namespace QE -Name K -ErrorAction Stop -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n);
[DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m);
[DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);
'@
    } catch { }
    try {
        $handle = [QE.K]::GetStdHandle(-10)
        [uint32]$current = 0
        if ([QE.K]::GetConsoleMode($handle, [ref]$current)) {
            $flags = [int64]$current
            if (($flags -band 0x40) -ne 0) { $flags -= 0x40 }
            $flags = $flags -bor 0x80
            [void][QE.K]::SetConsoleMode($handle, [uint32]$flags)
        }
    } catch { }
}

function Test-Admin {
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Restart-Elevated {
    $self = $PSCommandPath
    if (-not $self) { $self = $MyInvocation.MyCommand.Path }
    if (-not $self) { $self = $MyInvocation.MyCommand.Definition }
    if (-not $self -or -not (Test-Path -LiteralPath $self)) {
        throw 'Cannot find this script file. Move the folder to a path without square brackets [ ] and try again.'
    }
    $parts = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $self))
    foreach ($key in $ScriptParams.Keys) {
        $value = $ScriptParams[$key]
        if ($value -is [System.Management.Automation.SwitchParameter]) {
            if ($value.IsPresent) { $parts += "-$key" }
        } elseif ($value -is [array]) {
            $parts += "-$key"
            $parts += ('"{0}"' -f ($value -join ','))
        } else {
            $parts += "-$key"
            $parts += ('"{0}"' -f $value)
        }
    }
    Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList $parts -Verb RunAs
}

# Runs a program and returns its exit code and output lines. adb prints status text on stderr
# ("daemon started"), which would abort the script under $ErrorActionPreference = 'Stop'.
function Invoke-Native([string]$Exe, [string[]]$Arguments) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = @(& $Exe @Arguments 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    return [pscustomobject]@{ ExitCode = $code; Output = $lines }
}

# ---------------------------------------------------------------- tablets (adb)

function Find-Adb {
    $candidates = @()
    if ($env:USETHATSCREEN_ADB) { $candidates += $env:USETHATSCREEN_ADB }
    $onPath = Get-Command adb.exe -ErrorAction SilentlyContinue
    if ($onPath) { $candidates += $onPath.Source }
    $candidates += (Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe')
    $winget = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    if (Test-Path -LiteralPath $winget) {
        $candidates += @(Get-ChildItem -LiteralPath $winget -Filter adb.exe -Recurse -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty FullName)
    }
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) { return $candidate }
    }
    return $null
}

function Get-Tablets([string]$Adb) {
    $found = @()
    $listing = Invoke-Native $Adb @('devices')
    foreach ($line in $listing.Output) {
        if ($line -match '^(\S+)\s+device\b') {
            $serial = $Matches[1]
            # Wireless adb ("192.168.1.5:5555") and emulators are not USB tablets for this setup.
            if ($serial -match ':' -or $serial -like 'emulator-*') { continue }
            $size = Invoke-Native $Adb @('-s', $serial, 'shell', 'wm', 'size')
            if (($size.Output -join "`n") -match 'Physical size:\s*(\d+)x(\d+)') {
                $found += [pscustomobject]@{ Serial = $serial; Width = [int]$Matches[1]; Height = [int]$Matches[2] }
            }
        }
    }
    return $found
}

# Tablet list from adb, or from the text the first window passed on (for example 1920x1200,800x1280).
function Resolve-Tablets {
    if ($script:Detected) {
        $list = @()
        foreach ($item in @($script:Detected -split ',')) {
            if ($item -match '^\s*(\d{3,5})x(\d{3,5})\s*$') {
                $list += [pscustomobject]@{ Serial = "tablet $($list.Count + 1)"; Width = [int]$Matches[1]; Height = [int]$Matches[2] }
            }
        }
        return $list
    }
    $adb = Find-Adb
    if ($null -eq $adb) {
        Say 'adb was not found, so connected tablets cannot be detected. Use -Mode to add sizes by hand.' 'Yellow'
        return @()
    }
    return @(Get-Tablets $adb)
}

# ---------------------------------------------------------------- vdd_settings.xml

function Get-GlobalRates([xml]$Doc) {
    return @($Doc.SelectNodes('/vdd_settings/global/g_refresh_rate') | ForEach-Object { [int]$_.InnerText })
}

function Get-LocalRates($Node) {
    return @($Node.SelectNodes('refresh_rate') | ForEach-Object { [int]$_.InnerText })
}

function Find-Res([xml]$Doc, [int]$Width, [int]$Height) {
    $xpath = "/vdd_settings/resolutions/resolution[normalize-space(width)='$Width' and normalize-space(height)='$Height']"
    return $Doc.SelectSingleNode($xpath)
}

# The driver applies every global refresh rate to every size, in addition to local rates.
function Get-ModeCount([xml]$Doc) {
    $resNode = $Doc.SelectSingleNode('/vdd_settings/resolutions')
    $globalCount = @($Doc.SelectNodes('/vdd_settings/global/g_refresh_rate')).Count
    $sizes = @($resNode.SelectNodes('resolution')).Count
    $local = @($resNode.SelectNodes('resolution/refresh_rate')).Count
    return $local + $sizes * $globalCount
}

# Adds a size (and optionally a refresh rate). Returns what happened as text.
function Ensure-Mode([xml]$Doc, [int]$Width, [int]$Height, [int]$Rate) {
    $resNode = $Doc.SelectSingleNode('/vdd_settings/resolutions')
    $globals = Get-GlobalRates $Doc
    $node = Find-Res $Doc $Width $Height

    if ($null -eq $node) {
        $rates = @()
        if ($Rate -gt 0) {
            if ($globals -notcontains $Rate) { $rates = @($Rate) }
        } else {
            $twin = Find-Res $Doc $Height $Width
            if ($null -ne $twin) {
                # Same panel in the other orientation: use the same refresh rates.
                $rates = @(Get-LocalRates $twin)
            } elseif ([Math]::Max($Width, $Height) -le 1280) {
                # Small, slow panel: 30 Hz is enough and keeps the stream light.
                if ($globals -notcontains 30) { $rates = @(30) }
            } elseif ($globals -notcontains 60) {
                $rates = @(60)
            }
        }
        $element = $Doc.CreateElement('resolution')
        $widthNode = $Doc.CreateElement('width'); $widthNode.InnerText = "$Width"
        $heightNode = $Doc.CreateElement('height'); $heightNode.InnerText = "$Height"
        [void]$element.AppendChild($widthNode)
        [void]$element.AppendChild($heightNode)
        foreach ($r in $rates) {
            $rateNode = $Doc.CreateElement('refresh_rate'); $rateNode.InnerText = "$r"
            [void]$element.AppendChild($rateNode)
        }
        [void]$resNode.AppendChild($element)
        if ((Get-ModeCount $Doc) -gt $MaxModes) {
            [void]$resNode.RemoveChild($element)
            return 'skipped (driver mode limit reached)'
        }
        return 'added'
    }

    if ($Rate -gt 0 -and $globals -notcontains $Rate -and (@(Get-LocalRates $node) -notcontains $Rate)) {
        $rateNode = $Doc.CreateElement('refresh_rate'); $rateNode.InnerText = "$Rate"
        [void]$node.AppendChild($rateNode)
        if ((Get-ModeCount $Doc) -gt $MaxModes) {
            [void]$node.RemoveChild($rateNode)
            return 'skipped (driver mode limit reached)'
        }
        return 'refresh rate added'
    }
    return 'already there'
}

function ConvertFrom-ModeText([string]$Text) {
    if ($Text -notmatch '^\s*(\d{3,5})x(\d{3,5})(?:@(\d{2,3}))?\s*$') {
        throw "Bad mode '$Text'. Use WIDTHxHEIGHT or WIDTHxHEIGHT@HZ, for example 1920x1200@60."
    }
    $rate = 0
    if ($Matches[3]) { $rate = [int]$Matches[3] }
    return [pscustomobject]@{ Width = [int]$Matches[1]; Height = [int]$Matches[2]; Rate = $rate }
}

function Save-Settings([xml]$Doc) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backup = "$SettingsPath.bak-$stamp"
    Copy-Item -LiteralPath $SettingsPath -Destination $backup -Force
    Say "Backup of the old settings: $backup"
    $writerSettings = New-Object System.Xml.XmlWriterSettings
    $writerSettings.Indent = $true
    $writerSettings.IndentChars = '    '
    $writerSettings.Encoding = New-Object System.Text.UTF8Encoding($false)
    $tempPath = "$SettingsPath.$([Guid]::NewGuid()).tmp"
    try {
        $writer = [System.Xml.XmlWriter]::Create($tempPath, $writerSettings)
        try { $Doc.Save($writer) } finally { $writer.Dispose() }
        [System.IO.File]::Replace($tempPath, $SettingsPath, [NullString]::Value)
    } finally {
        if (Test-Path -LiteralPath $tempPath) { Remove-Item -LiteralPath $tempPath }
    }
}

# ---------------------------------------------------------------- driver instances

function Get-VddDevices {
    $all = @(Get-PnpDevice -Class Display -PresentOnly -ErrorAction SilentlyContinue)
    return @($all | Where-Object {
        $_.FriendlyName -like '*Virtual Display Driver*' -or (@($_.HardwareID) -contains $DefaultHardwareId)
    })
}

$InstanceInstallerSource = @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class MttVddInstanceInstaller {
    [StructLayout(LayoutKind.Sequential)]
    public struct DeviceInfoData {
        public int cbSize;
        public Guid ClassGuid;
        public int DevInst;
        public IntPtr Reserved;
    }

    [DllImport("setupapi.dll", SetLastError = true)]
    static extern IntPtr SetupDiCreateDeviceInfoList(ref Guid classGuid, IntPtr hwndParent);

    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool SetupDiCreateDeviceInfoW(IntPtr set, string name, ref Guid classGuid,
        string description, IntPtr hwndParent, int flags, ref DeviceInfoData deviceInfo);

    [DllImport("setupapi.dll", SetLastError = true)]
    static extern bool SetupDiSetDeviceRegistryPropertyW(IntPtr set, ref DeviceInfoData deviceInfo,
        int property, byte[] buffer, int bufferSize);

    [DllImport("setupapi.dll", SetLastError = true)]
    static extern bool SetupDiCallClassInstaller(int installerFunction, IntPtr set, ref DeviceInfoData deviceInfo);

    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool SetupDiGetDeviceInstanceIdW(IntPtr set, ref DeviceInfoData deviceInfo,
        StringBuilder instanceId, int size, out int requiredSize);

    [DllImport("setupapi.dll", SetLastError = true)]
    static extern bool SetupDiDestroyDeviceInfoList(IntPtr set);

    [DllImport("newdev.dll", SetLastError = true)]
    static extern bool DiInstallDevice(IntPtr hwndParent, IntPtr set, ref DeviceInfoData deviceInfo,
        IntPtr driverInfoData, int flags, out bool rebootRequired);

    const int GenerateId = 1;
    const int HardwareIdProperty = 1;
    const int RegisterDevice = 0x19;
    const int RemoveDevice = 5;

    static Exception LastError(string operation) {
        return new Exception(operation + " failed with Win32 error " + Marshal.GetLastWin32Error());
    }

    public static string Add(string hardwareId) {
        Guid displayClass = new Guid("4d36e968-e325-11ce-bfc1-08002be10318");
        IntPtr set = SetupDiCreateDeviceInfoList(ref displayClass, IntPtr.Zero);
        if (set == new IntPtr(-1)) throw LastError("Creating device list");

        DeviceInfoData device = new DeviceInfoData();
        device.cbSize = Marshal.SizeOf(typeof(DeviceInfoData));
        bool registered = false;
        try {
            if (!SetupDiCreateDeviceInfoW(set, "DISPLAY", ref displayClass, null,
                    IntPtr.Zero, GenerateId, ref device))
                throw LastError("Creating VDD device");

            byte[] ids = Encoding.Unicode.GetBytes(hardwareId + "\0\0");
            if (!SetupDiSetDeviceRegistryPropertyW(set, ref device, HardwareIdProperty, ids, ids.Length))
                throw LastError("Setting VDD hardware ID");
            if (!SetupDiCallClassInstaller(RegisterDevice, set, ref device))
                throw LastError("Registering VDD device");
            registered = true;

            StringBuilder id = new StringBuilder(512);
            int required;
            if (!SetupDiGetDeviceInstanceIdW(set, ref device, id, id.Capacity, out required))
                throw LastError("Reading VDD instance ID");

            bool reboot;
            if (!DiInstallDevice(IntPtr.Zero, set, ref device, IntPtr.Zero, 0, out reboot))
                throw LastError("Installing the existing signed VDD package");

            registered = false;
            return id.ToString() + (reboot ? " (Windows requests a restart)" : "");
        }
        finally {
            if (registered) SetupDiCallClassInstaller(RemoveDevice, set, ref device);
            SetupDiDestroyDeviceInfoList(set);
        }
    }
}
'@

function Add-VddInstance([string]$HardwareId) {
    if (-not ([System.Management.Automation.PSTypeName]'MttVddInstanceInstaller').Type) {
        Add-Type -TypeDefinition $InstanceInstallerSource
    }
    return [MttVddInstanceInstaller]::Add($HardwareId)
}

function Install-DriverPackage([string]$Inf) {
    if (-not (Test-Path -LiteralPath $Inf)) { throw "Driver file not found: $Inf" }
    $catalog = Join-Path (Split-Path -Parent $Inf) 'MttVDD.cat'
    $signature = Get-AuthenticodeSignature -LiteralPath $catalog
    if ($signature.Status -ne 'Valid') {
        throw "The driver catalog signature is not valid ($($signature.Status)). Nothing was installed."
    }
    Say "Driver package signed by: $($signature.SignerCertificate.Subject)"
    if ($DryRun) { Say 'Would install this driver package.' 'Yellow'; return }
    $result = Invoke-Native 'pnputil.exe' @('/add-driver', $Inf, '/install')
    $result.Output | ForEach-Object { Say "  $_" }
    if ($result.ExitCode -ne 0) { throw "pnputil could not install the driver (exit $($result.ExitCode))." }
}

# ---------------------------------------------------------------- main

Disable-QuickEdit

# Screens a single driver instance creates (<monitors><count> in the settings file).
function Get-ScreensPerInstance([xml]$Doc) {
    $node = $Doc.SelectSingleNode('/vdd_settings/monitors/count')
    $value = 0
    if ($null -ne $node -and [int]::TryParse($node.InnerText.Trim(), [ref]$value) -and $value -ge 1) { return $value }
    return 1
}

# A marker file says "settings or instances changed, driver not reloaded yet". It makes the next
# run finish the job instead of reporting "already set up". A Windows restart also finishes it.
function Test-PendingReload {
    if (-not (Test-Path -LiteralPath $PendingFile)) { return $false }
    try {
        $boot = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime
        if ($boot -gt (Get-Item -LiteralPath $PendingFile).LastWriteTime) {
            Remove-Item -LiteralPath $PendingFile -Force
            return $false
        }
    } catch { }
    return $true
}

if (-not $DryRun -and -not (Test-Admin)) {
    # Look for tablets here, as the normal user: this is the same adb server the app uses, and no
    # second adb server gets started with administrator rights.
    if (-not $ScriptParams.ContainsKey('Detected')) {
        Step 'Tablets'
        $first = @(Resolve-Tablets)
        if ($first.Count -eq 0) {
            Say 'No tablet found over USB. Connect it, unlock it, accept the USB debugging prompt, then run this again.' 'Yellow'
            $ScriptParams['Detected'] = 'none'
        } else {
            foreach ($tablet in $first) { Say "  $($tablet.Width)x$($tablet.Height)" }
            $ScriptParams['Detected'] = (@($first | ForEach-Object { "$($_.Width)x$($_.Height)" }) -join ',')
        }
    }
    Say 'Asking for administrator permission (the driver can only be changed as administrator)...' 'Yellow'
    try {
        Restart-Elevated
    } catch {
        Say "Could not start the elevated window: $($_.Exception.Message)" 'Red'
        if (-not $NoPause) { [void](Read-Host 'Press Enter to close') }
    }
    exit
}

$transcribing = $false
try {
    $logDir = Join-Path $env:LOCALAPPDATA 'UseThatScreen'
    New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    Start-Transcript -Path (Join-Path $logDir 'setup-tablets.log') -Append | Out-Null
    $transcribing = $true
} catch { }

$failed = $false
try {
    if ($DryRun) { Say 'DRY RUN: nothing will be changed.' 'Yellow' }

    if ($InfPath) {
        Step 'Driver package'
        Install-DriverPackage $InfPath
    }

    if (-not (Test-Path -LiteralPath $SettingsPath)) {
        throw "The Virtual Display Driver is not set up yet ($SettingsPath is missing). Install MTT VDD first (see the README), then run this script again."
    }

    # --- 1. which tablets
    Step 'Tablets'
    $tablets = @(Resolve-Tablets)
    if ($tablets.Count -eq 0) {
        if ($Detected -ne 'none') {
            Say 'No tablet found over USB. Connect it, unlock it, accept the USB debugging prompt, then run this again.' 'Yellow'
        } else {
            Say '  No tablet was found over USB.' 'Yellow'
        }
    }
    foreach ($tablet in $tablets) { Say "  $($tablet.Serial): $($tablet.Width)x$($tablet.Height)" }

    $wanted = @()
    foreach ($tablet in $tablets) {
        $long = [Math]::Max($tablet.Width, $tablet.Height)
        $short = [Math]::Min($tablet.Width, $tablet.Height)
        $wanted += [pscustomobject]@{ Width = $long; Height = $short; Rate = 0 }
        $wanted += [pscustomobject]@{ Width = $short; Height = $long; Rate = 0 }
    }
    $modeTexts = @($Mode | ForEach-Object { $_ -split ',' } | Where-Object { $_ -and $_.Trim() })
    foreach ($text in $modeTexts) { $wanted += (ConvertFrom-ModeText $text) }

    # --- 2. modes
    Step 'Display modes'
    [xml]$doc = Get-Content -LiteralPath $SettingsPath -Raw -Encoding UTF8
    if ($null -eq $doc.SelectSingleNode('/vdd_settings/resolutions')) {
        throw "The driver settings have no resolutions section: $SettingsPath"
    }
    $settingsChanged = $false
    $seen = @{}
    foreach ($item in $wanted) {
        $key = "$($item.Width)x$($item.Height)@$($item.Rate)"
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $outcome = Ensure-Mode $doc $item.Width $item.Height $item.Rate
        $label = "$($item.Width)x$($item.Height)"
        if ($item.Rate -gt 0) { $label += "@$($item.Rate)" }
        Say "  $label : $outcome"
        if ($outcome -eq 'added' -or $outcome -eq 'refresh rate added') { $settingsChanged = $true }
    }
    if ($wanted.Count -eq 0) { Say '  Nothing to add.' }
    Say "  Mode count: $(Get-ModeCount $doc) of $MaxModes allowed"

    # --- 3. screens
    Step 'Virtual screens'
    $devices = @(Get-VddDevices)
    if ($devices.Count -eq 0) {
        throw 'No Virtual Display Driver device was found. Install MTT VDD first (see the README).'
    }
    $perInstance = Get-ScreensPerInstance $doc
    if ($Screens -gt 0) {
        $wantScreens = $Screens
    } elseif ($tablets.Count -gt 0) {
        $wantScreens = $tablets.Count
    } else {
        $wantScreens = $devices.Count * $perInstance
    }
    $wantInstances = [int][Math]::Ceiling([double]$wantScreens / $perInstance)
    $toAdd = $wantInstances - $devices.Count
    Say "  Driver instances now: $($devices.Count), each makes $perInstance screen(s). Screens wanted: $wantScreens."
    if ($toAdd -gt 0) {
        Say "  Adding $toAdd driver instance(s)."
    }

    $pending = Test-PendingReload
    if ($pending) {
        Say '  An earlier run changed the driver but did not finish reloading it.' 'Yellow'
    }
    $needsRestart = $settingsChanged -or ($toAdd -gt 0) -or $pending
    if (-not $needsRestart -and -not $InfPath) {
        Step 'Result'
        Say 'Everything is already set up. Nothing to do.' 'Green'
    } elseif ($DryRun) {
        Step 'Result'
        Say 'Dry run finished. Run again without -DryRun to apply the changes above.' 'Yellow'
    } else {
        # Written before the first change and removed only after a clean reload.
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $PendingFile) | Out-Null
        Set-Content -LiteralPath $PendingFile -Value (Get-Date -Format 's') -Encoding ASCII
        if ($settingsChanged) { Save-Settings $doc }

        if ($toAdd -gt 0) {
            $hardwareId = $DefaultHardwareId
            $firstId = @($devices[0].HardwareID)[0]
            if ($firstId) { $hardwareId = $firstId }
            for ($i = 0; $i -lt $toAdd; $i++) {
                $added = Add-VddInstance $hardwareId
                Say "  Added driver instance: $added" 'Green'
            }
        }

        # --- 4. reload + extend
        if ($NoRestart) {
            Step 'Reload'
            Say 'Skipped (-NoRestart). Restart Windows to apply the changes, or run this script again.' 'Yellow'
        } else {
            Step 'Reloading the driver (tablet streams reconnect by themselves)'
            $restartWindows = $false
            foreach ($device in @(Get-VddDevices)) {
                $result = Invoke-Native 'pnputil.exe' @('/restart-device', $device.InstanceId)
                if ($result.ExitCode -eq 3010) {
                    # 3010 = done, but Windows wants a restart to finish.
                    $restartWindows = $true
                } elseif ($result.ExitCode -ne 0) {
                    throw "Windows could not restart $($device.InstanceId). Restart Windows, then run this script again."
                }
                Say "  Restarted $($device.InstanceId)"
            }
            Start-Sleep -Seconds 6
            & (Join-Path $env:WINDIR 'System32\DisplaySwitch.exe') /extend
            Start-Sleep -Seconds 2

            $running = @(Get-VddDevices | Where-Object { $_.Status -eq 'OK' })
            Step 'Result'
            if ($restartWindows) {
                Say 'Windows asks for a restart to finish the driver change. Restart Windows, then connect the tablets.' 'Yellow'
            } elseif (($running.Count * $perInstance) -ge $wantScreens) {
                Remove-Item -LiteralPath $PendingFile -Force -ErrorAction SilentlyContinue
                Say "Done: $($running.Count) driver instance(s) running, $($running.Count * $perInstance) virtual screen(s)." 'Green'
            } else {
                Say "Only $($running.Count) of $wantInstances driver instance(s) are running. Restart Windows and run this again." 'Yellow'
            }
            Say 'If the laptop is no longer the main display: Settings > System > Display > select the laptop screen > Make this my main display.'
        }
    }
} catch {
    $failed = $true
    Write-Host ''
    Say "Problem: $($_.Exception.Message)" 'Red'
    Say "Details are saved in $env:LOCALAPPDATA\UseThatScreen\setup-tablets.log"
} finally {
    if ($transcribing) { try { Stop-Transcript | Out-Null } catch { } }
    if (-not $NoPause) { Write-Host ''; [void](Read-Host 'Press Enter to close') }
}
if ($failed) { exit 1 }
