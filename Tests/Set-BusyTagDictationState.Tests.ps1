<#
=============================================
Name:           Set-BusyTagDictationState.Tests.ps1
Author:         Rick Toner
Create date:    12/22/2026
Description:    Pester 5 unit tests for the BusyTag dictation state controller functions.
Version:        1.00.000
Published:
Modified By:    Rick Toner
Modified Date:  12/22/2026
Notes:          Functions are extracted from the controller with the PowerShell parser; the
                controller is never dot-sourced or run, so no mutex or serial port is opened.
Open Source:    This script is intended for public open-source distribution with the repository.
Restrictions:   See the repository README and license terms when published.
=============================================
#>

#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

Describe 'Set-BusyTagDictationState functions' {
    BeforeAll {
        $ErrorActionPreference = 'Stop'

        $targetScriptPath = Join-Path $PSScriptRoot '..\Scripts\Runtime\Set-BusyTagDictationState.ps1'
        $parseTokens = $null
        $parseErrors = $null
        $scriptAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Resolve-Path -LiteralPath $targetScriptPath).Path, [ref]$parseTokens, [ref]$parseErrors)
        if ($parseErrors.Count -gt 0) {
            throw "Set-BusyTagDictationState.ps1 has parse errors: $($parseErrors[0].Message)"
        }

        $functionNames = @(
            'Get-BusyTagState'
            'Test-DictationRequested'
            'Get-BusyTagDesiredState'
            'Test-BusyTagRequestCurrent'
            'Test-BusyTagSerialPortAvailable'
            'Set-BusyTagDeviceAvailability'
            'Write-AutomationLog'
            'Invoke-BusyTagCommand'
        )
        $functionAsts = $scriptAst.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
            }, $true) | Where-Object { $functionNames -contains $_.Name }

        foreach ($functionName in $functionNames) {
            $functionAst = @($functionAsts | Where-Object { $_.Name -eq $functionName })
            if ($functionAst.Count -ne 1) {
                throw "Expected exactly one definition of '$functionName' in Set-BusyTagDictationState.ps1; found $($functionAst.Count)."
            }
            . ([scriptblock]::Create($functionAst[0].Extent.Text))
        }

        # Script-level variables the extracted functions resolve at call time.
        $LogPath = Join-Path $TestDrive 'BusyTagAutomation.log'
        $DesiredStatePath = Join-Path $TestDrive 'DesiredState.json'
        $RequestFlagPath = Join-Path $TestDrive 'DictationRequested.flag'
        $DeviceOfflinePath = Join-Path $TestDrive 'DeviceOffline.flag'
        $Action = 'Start'
        $RequestId = ''

        function Reset-TestFiles {
            foreach ($path in @($LogPath, $DesiredStatePath, $RequestFlagPath, $DeviceOfflinePath)) {
                if (Test-Path -LiteralPath $path) {
                    Remove-Item -LiteralPath $path -Force
                }
            }
        }

        function Get-LogText {
            if (-not (Test-Path -LiteralPath $LogPath -PathType Leaf)) {
                return ''
            }
            return [System.IO.File]::ReadAllText($LogPath)
        }
    }

    BeforeEach {
        Reset-TestFiles
    }

    Context 'Get-BusyTagState' {
        BeforeAll {
            # An unopened instance satisfies the mandatory SerialPort parameter of
            # the mocked Invoke-BusyTagCommand; the constructor never opens a port.
            $unopenedPort = [System.IO.Ports.SerialPort]::new('COM999')
        }

        AfterAll {
            $unopenedPort.Dispose()
        }

        It 'parses valid image and LED replies' {
            Mock Invoke-BusyTagCommand { '+SP:Writing_Do_7wswzwpf.png' } -ParameterFilter { $Command -eq 'AT+SP?' }
            Mock Invoke-BusyTagCommand { '+SC:127,7f6200' } -ParameterFilter { $Command -eq 'AT+SC?' }

            $state = Get-BusyTagState -SerialPort $unopenedPort

            $state.CurrentImage | Should -BeExactly 'Writing_Do_7wswzwpf.png'
            $state.LedPins | Should -Be 127
            $state.LedPins | Should -BeOfType [int]
            $state.LedHex | Should -BeExactly '7F6200'
            $unopenedPort.IsOpen | Should -BeFalse
        }

        It 'throws when the image reply cannot be parsed' {
            Mock Invoke-BusyTagCommand { 'OK' } -ParameterFilter { $Command -eq 'AT+SP?' }
            Mock Invoke-BusyTagCommand { '+SC:127,7f6200' } -ParameterFilter { $Command -eq 'AT+SC?' }

            { Get-BusyTagState -SerialPort $unopenedPort } |
                Should -Throw '*Could not parse the current BusyTag image*'
        }

        It 'throws when the LED reply cannot be parsed' {
            Mock Invoke-BusyTagCommand { '+SP:Writing_Do_7wswzwpf.png' } -ParameterFilter { $Command -eq 'AT+SP?' }
            Mock Invoke-BusyTagCommand { '+SC:127,zz' } -ParameterFilter { $Command -eq 'AT+SC?' }

            { Get-BusyTagState -SerialPort $unopenedPort } |
                Should -Throw '*Could not parse the current BusyTag LED state*'
        }
    }

    Context 'Test-BusyTagRequestCurrent' {
        It 'falls back to the request flag when RequestId is empty (flag present: <FlagPresent>, expected requested: <ExpectedRequested>)' -ForEach @(
            @{ FlagPresent = $true; ExpectedRequested = $true; Result = $true }
            @{ FlagPresent = $false; ExpectedRequested = $true; Result = $false }
            @{ FlagPresent = $true; ExpectedRequested = $false; Result = $false }
            @{ FlagPresent = $false; ExpectedRequested = $false; Result = $true }
        ) {
            $RequestId = ''
            if ($FlagPresent) {
                Set-Content -LiteralPath $RequestFlagPath -Value '1'
            }

            Test-BusyTagRequestCurrent -ExpectedRequested $ExpectedRequested | Should -Be $Result
        }

        It 'returns true when RequestId and IsRequested both match' {
            $RequestId = 'req-42'
            @{ RequestId = 'req-42'; IsRequested = $true } | ConvertTo-Json |
                Set-Content -LiteralPath $DesiredStatePath

            Test-BusyTagRequestCurrent -ExpectedRequested $true | Should -BeTrue
        }

        It 'returns false when RequestId does not match' {
            $RequestId = 'req-41'
            @{ RequestId = 'req-42'; IsRequested = $true } | ConvertTo-Json |
                Set-Content -LiteralPath $DesiredStatePath

            Test-BusyTagRequestCurrent -ExpectedRequested $true | Should -BeFalse
        }

        It 'returns false when IsRequested does not match' {
            $RequestId = 'req-42'
            @{ RequestId = 'req-42'; IsRequested = $false } | ConvertTo-Json |
                Set-Content -LiteralPath $DesiredStatePath

            Test-BusyTagRequestCurrent -ExpectedRequested $true | Should -BeFalse
        }

        It 'returns false when DesiredState.json is missing' {
            $RequestId = 'req-42'

            Test-BusyTagRequestCurrent -ExpectedRequested $true | Should -BeFalse
        }

        It 'returns false and logs a WARNING when DesiredState.json is corrupt' {
            $RequestId = 'req-42'
            Set-Content -LiteralPath $DesiredStatePath -Value '{ "RequestId": "req-42", "IsRequested": '

            Test-BusyTagRequestCurrent -ExpectedRequested $true | Should -BeFalse
            Get-LogText | Should -Match 'WARNING: desired-state file could not be read'
        }
    }

    Context 'Set-BusyTagDeviceAvailability' {
        It 'writes DeviceOffline.flag containing exactly the port name with no trailing line break' {
            # Regression 2026-12-22: a trailing CR/LF stopped the AutoHotkey
            # reconnect monitor from ever clearing the offline flag.
            Set-BusyTagDeviceAvailability -Available $false -PortName 'COM3'

            Test-Path -LiteralPath $DeviceOfflinePath -PathType Leaf | Should -BeTrue
            [System.IO.File]::ReadAllText($DeviceOfflinePath) | Should -BeExactly 'COM3'
            $bytes = [System.IO.File]::ReadAllBytes($DeviceOfflinePath)
            $bytes[-1] | Should -Not -Be 10
            $bytes[-1] | Should -Not -Be 13
        }

        It 'logs DEVICE OFFLINE only once for repeated offline calls' {
            Set-BusyTagDeviceAvailability -Available $false -PortName 'COM3'
            Set-BusyTagDeviceAvailability -Available $false -PortName 'COM3'

            ([regex]::Matches((Get-LogText), 'DEVICE OFFLINE')).Count | Should -Be 1
        }

        It 'removes the flag and logs DEVICE ONLINE when the device becomes available' {
            Set-BusyTagDeviceAvailability -Available $false -PortName 'COM3'

            Set-BusyTagDeviceAvailability -Available $true -PortName 'COM3'

            Test-Path -LiteralPath $DeviceOfflinePath | Should -BeFalse
            Get-LogText | Should -Match 'DEVICE ONLINE'
        }

        It 'logs nothing when available and no flag is present' {
            Set-BusyTagDeviceAvailability -Available $true -PortName 'COM3'

            Test-Path -LiteralPath $DeviceOfflinePath | Should -BeFalse
            Test-Path -LiteralPath $LogPath | Should -BeFalse
        }
    }

    Context 'Test-BusyTagSerialPortAvailable' {
        It 'returns false for a port that is not registered' {
            Test-BusyTagSerialPortAvailable -PortName 'COM999' | Should -BeFalse
        }
    }
}
