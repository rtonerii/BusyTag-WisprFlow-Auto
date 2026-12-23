<#
=============================================
Name:           Set-BusyTagDictationState.ps1
Author:         Rick Toner (Rick@XferWorx.com)
Create date:    08/17/2026
Description:    Captures, applies, and restores BusyTag dictation state.
Version:        1.00.000
Published:      
Modified By:    Rick Toner
Modified Date:  08/17/2026
Notes:          Runtime controller for the public BusyTag-WisprFlow-Automation project.
Open Source:    This script is intended for public open-source distribution with the repository.
Restrictions:   See the repository README and license terms when published.
=============================================
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Start', 'Stop')]
    # 2026-09-18: Accept a request-version parameter used to reject stale work.
    # Prior 2026-09-18 logic:
    # [string]$Action
    [string]$Action,

    [string]$RequestId = ''
)

$ErrorActionPreference = 'Stop'
$script:ScriptVersion = '1.00.000'
$script:ScriptPublishedOn = ''
$script:ScriptDisplayName = [System.IO.Path]::GetFileName($PSCommandPath)
$script:ScriptPath = $PSCommandPath
$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$ConfigPath = Join-Path $ProjectRoot 'Config\BusyTag.config.json'
$LogDirectory = Join-Path $env:LOCALAPPDATA 'XferWorx\BusyTag-WisprFlow\Logs'
$StatePath = Join-Path $LogDirectory 'PreviousState.json'
$LogPath = Join-Path $LogDirectory 'BusyTagAutomation.log'
$RequestFlagPath = Join-Path $LogDirectory 'DictationRequested.flag'
$DesiredStatePath = Join-Path $LogDirectory 'DesiredState.json'
$DeviceOfflinePath = Join-Path $LogDirectory 'DeviceOffline.flag'
# 2026-08-17: Use the user-local provisioned CLI so the project does not depend
# on a manually maintained installation under the user's profile root.
# Prior 2026-08-17 logic:
# $CliPath = Join-Path $env:USERPROFILE 'busytag-cli\tools\net8.0\any\busytag-cli.dll'
$CliPath = Join-Path $env:LOCALAPPDATA 'XferWorx\BusyTag-WisprFlow\Runtime\BusyTag.CLI\tools\net8.0\any\busytag-cli.dll'

# 2026-08-17: Avoid a directory metadata write on every Start/Stop action.
# Prior 2026-08-17 logic:
# New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
if (-not (Test-Path -LiteralPath $LogDirectory -PathType Container)) {
    New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
}

function Write-AutomationLog {
    param([string]$Message)
    Add-Content -LiteralPath $LogPath -Value ('{0:yyyy-MM-dd HH:mm:ss.fff} [{1}] {2}' -f (Get-Date), $Action, $Message)
}

function Invoke-BusyTagCommand {
    param(
        [Parameter(Mandatory)] [System.IO.Ports.SerialPort]$SerialPort,
        [Parameter(Mandatory)] [string]$Command,
        [Parameter(Mandatory)] [string]$ExpectedPattern,
        [int]$TimeoutMilliseconds = 2500
    )

    $SerialPort.DiscardInBuffer()
    $SerialPort.Write("$Command`r`n")
    $response = ''
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

    while ($stopwatch.ElapsedMilliseconds -lt $TimeoutMilliseconds) {
        # 2026-08-17: Read before sleeping so fast device responses are handled
        # immediately instead of waiting through the polling interval.
        # Prior 2026-08-17 logic:
        # Start-Sleep -Milliseconds 40
        # $response += $SerialPort.ReadExisting()
        $response += $SerialPort.ReadExisting()

        if ($response -match 'ERROR:\d+') {
            throw "BusyTag rejected '$Command': $($response.Trim())"
        }
        if ($response -match $ExpectedPattern) {
            return $response.Trim()
        }

        Start-Sleep -Milliseconds 20
    }

    throw "Timed out waiting for BusyTag after '$Command'. Response: $($response.Trim())"
}

function Get-BusyTagState {
    param([System.IO.Ports.SerialPort]$SerialPort)

    $imageRaw = Invoke-BusyTagCommand -SerialPort $SerialPort -Command 'AT+SP?' -ExpectedPattern '\+SP:'
    $ledRaw = Invoke-BusyTagCommand -SerialPort $SerialPort -Command 'AT+SC?' -ExpectedPattern '\+SC:'

    if ($imageRaw -notmatch '\+SP:([^\r\n]+)') {
        throw "Could not parse the current BusyTag image: $imageRaw"
    }
    $imageName = $Matches[1].Trim()

    if ($ledRaw -notmatch '\+SC:(\d+),([0-9A-Fa-f]{6})') {
        throw "Could not parse the current BusyTag LED state: $ledRaw"
    }

    [pscustomobject]@{
        Timestamp = (Get-Date).ToString('o')
        Port = $SerialPort.PortName
        CurrentImage = $imageName
        LedPins = [int]$Matches[1]
        LedHex = $Matches[2].ToUpperInvariant()
    }
}

function Test-DictationRequested {
    <#
    .SYNOPSIS
        Checks whether the AutoHotkey listener still requests dictation mode.

    .DESCRIPTION
        Allows the slow upload fallback to cancel after a key release without
        continuing to change the device after the user has stopped dictating.
    #>
    return Test-Path -LiteralPath $RequestFlagPath -PathType Leaf
}

function Get-BusyTagDesiredState {
    <#
    .SYNOPSIS
        Reads the newest desired BusyTag state published by AutoHotkey.

    .DESCRIPTION
        Returns the versioned request used to coalesce rapid hotkey transitions.
        A null result lets legacy or manual controller calls retain their prior
        request-flag behavior.
    #>
    if (-not (Test-Path -LiteralPath $DesiredStatePath -PathType Leaf)) {
        return $null
    }

    try {
        return Get-Content -LiteralPath $DesiredStatePath -Raw | ConvertFrom-Json
    } catch {
        Write-AutomationLog "WARNING: desired-state file could not be read: $($_.Exception.Message)"
        return $null
    }
}

function Test-BusyTagRequestCurrent {
    <#
    .SYNOPSIS
        Confirms that a serialized device action still matches the newest request.

    .DESCRIPTION
        Prevents an older Start or Stop process from changing the BusyTag after a
        newer hotkey transition has superseded it. Calls without a request ID use
        the legacy request flag so manual diagnostics remain compatible.

    .PARAMETER ExpectedRequested
        The desired dictation state associated with the current action.
    #>
    param([Parameter(Mandatory)] [bool]$ExpectedRequested)

    if ([string]::IsNullOrWhiteSpace($RequestId)) {
        return (Test-DictationRequested) -eq $ExpectedRequested
    }

    $desiredState = Get-BusyTagDesiredState
    if ($null -eq $desiredState) {
        return $false
    }

    return [string]$desiredState.RequestId -eq $RequestId -and
        [bool]$desiredState.IsRequested -eq $ExpectedRequested
}

function Test-BusyTagSerialPortAvailable {
    <#
    .SYNOPSIS
        Checks whether Windows currently exposes the configured serial port.

    .DESCRIPTION
        Distinguishes an intentionally unplugged BusyTag from a command failure
        before attempting to open the port or close desktop applications.

    .PARAMETER PortName
        The configured COM port name to locate.
    #>
    param([Parameter(Mandatory)] [string]$PortName)

    return [System.IO.Ports.SerialPort]::GetPortNames() -contains $PortName
}

function Set-BusyTagDeviceAvailability {
    <#
    .SYNOPSIS
        Records transitions between connected and disconnected device states.

    .DESCRIPTION
        Creates a lightweight offline marker that lets AutoHotkey suppress device
        work while the BusyTag is unplugged. Logging occurs only when availability
        changes, preventing repeated missing-port exceptions from flooding the log.

    .PARAMETER Available
        Indicates whether the configured serial port is currently available.

    .PARAMETER PortName
        The configured COM port represented by the availability marker.
    #>
    param(
        [Parameter(Mandatory)] [bool]$Available,
        [Parameter(Mandatory)] [string]$PortName
    )

    if ($Available) {
        if (Test-Path -LiteralPath $DeviceOfflinePath -PathType Leaf) {
            Remove-Item -LiteralPath $DeviceOfflinePath -Force
            Write-AutomationLog "DEVICE ONLINE: serial port '$PortName' is available; reconciling current state."
        }
        return
    }

    if (-not (Test-Path -LiteralPath $DeviceOfflinePath -PathType Leaf)) {
        # 2026-12-22: Write the port name without a trailing line break so the
        # AutoHotkey reconnect monitor reads an exact COM port name.
        # Prior 2026-12-22 logic:
        # Set-Content -LiteralPath $DeviceOfflinePath -Value $PortName -Encoding UTF8
        Set-Content -LiteralPath $DeviceOfflinePath -Value $PortName -Encoding UTF8 -NoNewline
        Write-AutomationLog "DEVICE OFFLINE: serial port '$PortName' is not registered; device actions are paused."
    }
}

function Invoke-BusyTagImageUpload {
    <#
    .SYNOPSIS
        Uploads the configured dictation image to the BusyTag device.

    .DESCRIPTION
        Repairs the device when an application reconciliation removed the
        unmanaged dictation image. The capped retries handle transient COM/CLI
        failures without repeatedly listing the device contents.
    #>
    param(
        [Parameter(Mandatory)] [string]$Port,
        [Parameter(Mandatory)] [string]$ImagePath,
        [int]$MaximumAttempts = 3
    )

    if (-not (Test-Path -LiteralPath $CliPath -PathType Leaf)) {
        throw "BusyTag CLI was not found: $CliPath"
    }

    for ($attempt = 1; $attempt -le $MaximumAttempts; $attempt++) {
        if (-not (Test-DictationRequested)) {
            Write-AutomationLog 'CANCELLED: dictation was released before image upload.'
            return $false
        }

        $uploadOutput = @(& dotnet $CliPath upload $Port $ImagePath 2>&1 | ForEach-Object { $_.ToString() })
        $uploadText = $uploadOutput -join ' '
        # 2026-08-14: Detect CLI-reported failures because this CLI can return
        # exit code 0 even when its output says "Upload failed".
        # Prior 2026-08-14 logic:
        # if ($LASTEXITCODE -eq 0) {
        if ($LASTEXITCODE -eq 0 -and $uploadText -notmatch '(?i)upload failed|access to the path|error') {
            Write-AutomationLog "Dictating image upload succeeded on attempt $attempt."
            return Test-DictationRequested
        }

        Write-AutomationLog "Dictating image upload attempt $attempt failed: $uploadText"
        if ($attempt -lt $MaximumAttempts) {
            Start-Sleep -Milliseconds 500
        }
    }

    throw 'The dictation image could not be uploaded after three attempts.'
}

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    throw "Configuration file not found: $ConfigPath"
}

$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$mutex = [System.Threading.Mutex]::new($false, 'Local\XferWorx.BusyTag.WisprFlow')
$hasMutex = $false
$serialPort = $null

try {
    $hasMutex = $mutex.WaitOne(10000)
    if (-not $hasMutex) {
        throw 'Another BusyTag action did not finish within 10 seconds.'
    }

    # 2026-09-18: Validate both Start and Stop against the newest versioned
    # request after acquiring the mutex so out-of-order waiters cannot act.
    # Prior 2026-09-18 logic:
    # if ($Action -eq 'Start') {
    #     if (-not (Test-DictationRequested)) {
    #         Write-AutomationLog 'CANCELLED: dictation was released before startup.'
    #         exit 0
    #     }
    $expectedRequested = $Action -eq 'Start'
    if (-not (Test-BusyTagRequestCurrent -ExpectedRequested $expectedRequested)) {
        Write-AutomationLog "COALESCED: superseded $Action request was skipped."
        exit 0
    }

    $configuredPort = [string]$config.Port
    if (-not (Test-BusyTagSerialPortAvailable -PortName $configuredPort)) {
        Set-BusyTagDeviceAvailability -Available $false -PortName $configuredPort
        exit 0
    }
    Set-BusyTagDeviceAvailability -Available $true -PortName $configuredPort

    if ($Action -eq 'Start') {

        # 2026-08-14: Expanded shutdown coverage to include Luxafor processes.
        # Prior 2026-08-14 logic:
        # $busyTagProcesses = Get-Process -Name 'BusyTag' -ErrorAction SilentlyContinue
        # if ($null -ne $busyTagProcesses) { $busyTagProcesses | Stop-Process -Force }
        $managedProcesses = @(
            @(Get-Process -Name 'BusyTag' -ErrorAction SilentlyContinue)
            @(Get-Process -Name 'Luxafor*' -ErrorAction SilentlyContinue)
        ) | Where-Object { $null -ne $_ }
        if ($managedProcesses.Count -gt 0) {
            $managedProcesses | Stop-Process -Force

            $processDeadline = (Get-Date).AddSeconds(5)
            while ((Get-Process -Name 'BusyTag' -ErrorAction SilentlyContinue) -and
                   (Get-Date) -lt $processDeadline) {
                Start-Sleep -Milliseconds 100
            }

            if ((Get-Process -Name 'BusyTag' -ErrorAction SilentlyContinue) -or
                (Get-Process -Name 'Luxafor*' -ErrorAction SilentlyContinue)) {
                throw 'BusyTag or Luxafor did not close within 5 seconds.'
            }

            Write-AutomationLog 'BusyTag/Luxafor desktop apps were closed and will remain closed.'
        }
    }

    $serialPort = [System.IO.Ports.SerialPort]::new([string]$config.Port, [int]$config.BaudRate)
    $serialPort.NewLine = "`r`n"
    $serialPort.ReadTimeout = 250
    $serialPort.WriteTimeout = 1000
    $serialPort.DtrEnable = $true
    $serialPort.RtsEnable = $true

    $openDeadline = (Get-Date).AddSeconds(5)
    while (-not $serialPort.IsOpen) {
        try {
            $serialPort.Open()
        } catch [System.UnauthorizedAccessException] {
            if ((Get-Date) -ge $openDeadline) {
                throw
            }
            Start-Sleep -Milliseconds 150
        }
    }
    Start-Sleep -Milliseconds 100

    if ($Action -eq 'Start') {
        # 2026-09-18: Preserve the first valid baseline until Stop restores it;
        # never replace it with the dictation image during overlapping Starts.
        # Prior 2026-09-18 logic:
        # $previousState = Get-BusyTagState -SerialPort $serialPort
        # $previousState | ConvertTo-Json | Set-Content -LiteralPath $StatePath -Encoding UTF8
        $previousState = $null
        if (Test-Path -LiteralPath $StatePath -PathType Leaf) {
            $previousState = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
        } else {
            $currentState = Get-BusyTagState -SerialPort $serialPort
            $currentStateIsDictating =
                $currentState.CurrentImage -eq [string]$config.DictatingImage -and
                $currentState.LedPins -eq [int]$config.DictatingLedPins -and
                $currentState.LedHex -eq ([string]$config.DictatingLedHex).ToUpperInvariant()

            if ($currentStateIsDictating) {
                Write-AutomationLog 'WARNING: baseline capture skipped because the device already showed the dictation state.'
            } else {
                $previousState = $currentState
                $previousState | ConvertTo-Json | Set-Content -LiteralPath $StatePath -Encoding UTF8
            }
        }

        # Prior 2026-09-18 logic:
        # if (-not (Test-DictationRequested)) {
        #     Write-AutomationLog 'CANCELLED: dictation was released before display.'
        if (-not (Test-BusyTagRequestCurrent -ExpectedRequested $true)) {
            Write-AutomationLog 'COALESCED: Start was superseded before display.'
            exit 0
        }

        try {
            Invoke-BusyTagCommand -SerialPort $serialPort -Command "AT+SP=$($config.DictatingImage)" -ExpectedPattern 'OK' | Out-Null
        } catch {
            if ($_.Exception.Message -notmatch 'ERROR:3') {
                throw
            }

            # 2026-08-14: Added upload fallback because managed desktop apps can
            # remove the locally uploaded image from the device file set.
            if ($serialPort.IsOpen) {
                $serialPort.Close()
            }
            $imagePath = Join-Path $ProjectRoot "Images\$($config.DictatingImage)"
            if (-not (Invoke-BusyTagImageUpload -Port $serialPort.PortName -ImagePath $imagePath)) {
                exit 0
            }

            if (-not (Test-BusyTagRequestCurrent -ExpectedRequested $true)) {
                Write-AutomationLog 'COALESCED: Start was superseded after image upload.'
                exit 0
            }
            $serialPort.Open()
            Start-Sleep -Milliseconds 100
            Invoke-BusyTagCommand -SerialPort $serialPort -Command "AT+SP=$($config.DictatingImage)" -ExpectedPattern 'OK' | Out-Null
        }

        # Prior 2026-09-18 logic:
        # if (-not (Test-DictationRequested)) {
        #     Write-AutomationLog 'CANCELLED: dictation was released before LED override.'
        if (-not (Test-BusyTagRequestCurrent -ExpectedRequested $true)) {
            Write-AutomationLog 'COALESCED: Start was superseded before LED override.'
            exit 0
        }

        Invoke-BusyTagCommand -SerialPort $serialPort -Command "AT+SC=$($config.DictatingLedPins),$($config.DictatingLedHex)" -ExpectedPattern 'OK' | Out-Null
        # 2026-09-18: Distinguish a reusable baseline from an already-stuck
        # dictation display that cannot safely be treated as the prior state.
        # Prior 2026-09-18 logic:
        # Write-AutomationLog "Dictating state enabled; saved image '$($previousState.CurrentImage)' and LED $($previousState.LedHex)."
        if ($null -ne $previousState) {
            Write-AutomationLog "Dictating state enabled; baseline image '$($previousState.CurrentImage)' and LED $($previousState.LedHex) retained."
        } else {
            Write-AutomationLog 'Dictating state enabled; no restorable baseline was captured.'
        }
    } else {
        if (-not (Test-Path -LiteralPath $StatePath)) {
            Write-AutomationLog 'No saved state was present; nothing was restored.'
            exit 0
        }

        $previousState = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
        Invoke-BusyTagCommand -SerialPort $serialPort -Command "AT+SP=$($previousState.CurrentImage)" -ExpectedPattern 'OK' | Out-Null
        Invoke-BusyTagCommand -SerialPort $serialPort -Command "AT+SC=$($previousState.LedPins),$($previousState.LedHex)" -ExpectedPattern 'OK' | Out-Null
        Remove-Item -LiteralPath $StatePath -Force
        Write-AutomationLog "Previous state restored: image '$($previousState.CurrentImage)' and LED $($previousState.LedHex)."
    }
} catch {
    # 2026-09-18: A port that disappears during an action enters the normal
    # offline state instead of producing an exception for every later toggle.
    # Prior 2026-09-18 logic:
    # Write-AutomationLog "ERROR: $($_.Exception.Message)"
    # Write-Error $_
    # exit 1
    if ($null -ne $config -and
        -not (Test-BusyTagSerialPortAvailable -PortName ([string]$config.Port))) {
        Set-BusyTagDeviceAvailability -Available $false -PortName ([string]$config.Port)
        exit 0
    }

    Write-AutomationLog "ERROR: $($_.Exception.Message)"
    Write-Error $_
    exit 1
} finally {
    if ($null -ne $serialPort) {
        if ($serialPort.IsOpen) {
            $serialPort.Close()
        }
        $serialPort.Dispose()
    }
    if ($hasMutex) {
        $mutex.ReleaseMutex()
    }
    $mutex.Dispose()
}
