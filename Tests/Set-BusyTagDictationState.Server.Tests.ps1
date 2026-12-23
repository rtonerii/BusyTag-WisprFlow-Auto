<#
=============================================
Name:           Set-BusyTagDictationState.Server.Tests.ps1
Author:         Rick Toner (Rick@XferWorx.com)
Create date:    12/22/2026
Description:    Pester 5 unit and AST tests for BusyTag warm-controller serve mode and speedups.
Version:        1.00.000
Published:
Modified By:    Rick Toner
Modified Date:  12/22/2026
Notes:          Loads functions via the PowerShell AST without executing the runtime script or opening any serial port.
Open Source:    This script is intended for public open-source distribution with the repository.
Restrictions:   See the repository README and license terms when published.
=============================================
#>

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:ControllerPath = Join-Path $script:RepoRoot 'Scripts\Runtime\Set-BusyTagDictationState.ps1'

    $script:ParseTokens = $null
    $script:ParseErrors = $null
    $script:ControllerAst = [System.Management.Automation.Language.Parser]::ParseFile(
        $script:ControllerPath,
        [ref]$script:ParseTokens,
        [ref]$script:ParseErrors
    )

    $script:FunctionsByName = @{}
    $functionAsts = $script:ControllerAst.FindAll(
        { param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] },
        $false
    )
    foreach ($fnAst in $functionAsts) {
        $script:FunctionsByName[$fnAst.Name] = $fnAst
        . ([scriptblock]::Create($fnAst.Extent.Text))
    }

    function Get-ParameterAttributeInfo {
        param([System.Management.Automation.Language.ParameterAst]$ParameterAst)

        $paramAttr = $ParameterAst.Attributes | Where-Object {
            $_ -is [System.Management.Automation.Language.AttributeAst] -and
            $_.TypeName.Name -eq 'Parameter'
        } | Select-Object -First 1

        $setName = $null
        $isMandatory = $false
        if ($null -ne $paramAttr) {
            foreach ($namedArg in $paramAttr.NamedArguments) {
                if ($namedArg.ArgumentName -eq 'ParameterSetName') {
                    $setName = $namedArg.Argument.Value
                }
                if ($namedArg.ArgumentName -eq 'Mandatory') {
                    $isMandatory = $namedArg.ExpressionOmitted -or ($namedArg.Argument.Extent.Text -eq '$true')
                }
            }
        }

        [pscustomobject]@{
            Name             = $ParameterAst.Name.VariablePath.UserPath
            ParameterSetName = $setName
            Mandatory        = $isMandatory
            StaticTypeName   = $ParameterAst.StaticType.Name
        }
    }
}

Describe 'Set-BusyTagDictationState.ps1 syntax and parameter sets' {
    It 'parses cleanly with no syntax errors' {
        $script:ParseErrors | Should -BeNullOrEmpty
    }

    It 'defines both Action and Serve parameter sets with the expected parameters' {
        $params = @{}
        foreach ($p in $script:ControllerAst.ParamBlock.Parameters) {
            $info = Get-ParameterAttributeInfo -ParameterAst $p
            $params[$info.Name] = $info
        }

        $params.Keys | Should -Contain 'Action'
        $params['Action'].ParameterSetName | Should -Be 'Action'
        $params['Action'].Mandatory | Should -BeTrue

        $actionParamAst = $script:ControllerAst.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'Action' }
        $validateSetAttr = $actionParamAst.Attributes | Where-Object {
            $_ -is [System.Management.Automation.Language.AttributeAst] -and $_.TypeName.Name -eq 'ValidateSet'
        } | Select-Object -First 1
        $validateSetAttr | Should -Not -BeNullOrEmpty
        @($validateSetAttr.PositionalArguments.Value) | Should -Be @('Start', 'Stop')

        $params.Keys | Should -Contain 'RequestId'
        $params['RequestId'].ParameterSetName | Should -Be 'Action'
        $params['RequestId'].Mandatory | Should -BeFalse

        $params.Keys | Should -Contain 'Serve'
        $params['Serve'].ParameterSetName | Should -Be 'Serve'
        $params['Serve'].Mandatory | Should -BeTrue
        $params['Serve'].StaticTypeName | Should -Be 'SwitchParameter'

        $params.Keys | Should -Contain 'ParentProcessId'
        $params['ParentProcessId'].ParameterSetName | Should -Be 'Serve'
        $params['ParentProcessId'].Mandatory | Should -BeTrue
        $params['ParentProcessId'].StaticTypeName | Should -Be 'Int32'
    }

    It 'defines the warm-controller functions and preserves existing tested functions' {
        $expectedFunctions = @(
            'Invoke-BusyTagAction',
            'Invoke-BusyTagServer',
            'Resolve-BusyTagPendingAction',
            'Test-BusyTagParentProcessAlive',
            'Get-BusyTagState',
            'Test-BusyTagRequestCurrent',
            'Get-BusyTagDesiredState',
            'Test-DictationRequested',
            'Set-BusyTagDeviceAvailability',
            'Test-BusyTagSerialPortAvailable'
        )
        foreach ($name in $expectedFunctions) {
            $script:FunctionsByName.Keys | Should -Contain $name
        }
    }
}

Describe 'Resolve-BusyTagPendingAction' {
    It 'returns Start when IsRequested is true and RequestId differs from the last applied RequestId' {
        $desired = [pscustomobject]@{ RequestId = 'session-1-2'; IsRequested = $true }
        $result = Resolve-BusyTagPendingAction -DesiredState $desired -LastAppliedRequestId 'session-1-1'

        $result | Should -Not -BeNullOrEmpty
        $result.Action | Should -Be 'Start'
        $result.RequestId | Should -Be 'session-1-2'
    }

    It 'returns Stop when IsRequested is false and RequestId differs from the last applied RequestId' {
        $desired = [pscustomobject]@{ RequestId = 'session-1-3'; IsRequested = $false }
        $result = Resolve-BusyTagPendingAction -DesiredState $desired -LastAppliedRequestId 'session-1-2'

        $result | Should -Not -BeNullOrEmpty
        $result.Action | Should -Be 'Stop'
        $result.RequestId | Should -Be 'session-1-3'
    }

    It 'returns an action when no RequestId has been applied yet' {
        $desiredStart = [pscustomobject]@{ RequestId = 'session-1-1'; IsRequested = $true }
        $desiredStop = [pscustomobject]@{ RequestId = 'session-1-1'; IsRequested = $false }

        (Resolve-BusyTagPendingAction -DesiredState $desiredStart -LastAppliedRequestId '').Action | Should -Be 'Start'
        (Resolve-BusyTagPendingAction -DesiredState $desiredStop -LastAppliedRequestId '').Action | Should -Be 'Stop'
    }

    It 'returns null when RequestId matches the last applied RequestId' {
        $desiredStart = [pscustomobject]@{ RequestId = 'session-1-5'; IsRequested = $true }
        $desiredStop = [pscustomobject]@{ RequestId = 'session-1-5'; IsRequested = $false }

        Resolve-BusyTagPendingAction -DesiredState $desiredStart -LastAppliedRequestId 'session-1-5' | Should -BeNullOrEmpty
        Resolve-BusyTagPendingAction -DesiredState $desiredStop -LastAppliedRequestId 'session-1-5' | Should -BeNullOrEmpty
    }

    It 'returns null when DesiredState is null or missing required fields' {
        Resolve-BusyTagPendingAction -DesiredState $null -LastAppliedRequestId '' | Should -BeNullOrEmpty
        Resolve-BusyTagPendingAction -DesiredState ([pscustomobject]@{ RequestId = ''; IsRequested = $true }) -LastAppliedRequestId '' | Should -BeNullOrEmpty
        Resolve-BusyTagPendingAction -DesiredState ([pscustomobject]@{ RequestId = '   '; IsRequested = $false }) -LastAppliedRequestId '' | Should -BeNullOrEmpty
        Resolve-BusyTagPendingAction -DesiredState ([pscustomobject]@{ IsRequested = $true }) -LastAppliedRequestId '' | Should -BeNullOrEmpty
        Resolve-BusyTagPendingAction -DesiredState ([pscustomobject]@{ RequestId = 'session-1-1' }) -LastAppliedRequestId '' | Should -BeNullOrEmpty
    }
}

Describe 'Test-BusyTagParentProcessAlive' {
    It 'returns true for the current process ID' {
        Test-BusyTagParentProcessAlive -ProcessId $PID | Should -BeTrue
    }

    It 'returns false for non-positive or non-existent process IDs' {
        Test-BusyTagParentProcessAlive -ProcessId 0 | Should -BeFalse
        Test-BusyTagParentProcessAlive -ProcessId -42 | Should -BeFalse
        Test-BusyTagParentProcessAlive -ProcessId ([int]::MaxValue) | Should -BeFalse
    }
}

Describe 'Serial port and latency optimizations (AST checks)' {
    It 'has no Start-Sleep -Milliseconds 100 after any serial port Open call' {
        $sleep100Commands = @($script:ControllerAst.FindAll(
            {
                param($node)
                if ($node -isnot [System.Management.Automation.Language.CommandAst]) { return $false }
                if ($node.GetCommandName() -ne 'Start-Sleep') { return $false }
                return $node.Extent.Text -match '-Milliseconds\s+100\b'
            },
            $true
        ))

        foreach ($sleepCmd in $sleep100Commands) {
            # Any remaining 100 ms sleep must only be inside a Get-Process shutdown wait loop,
            # never after a serial port Open().
            $parent = $sleepCmd.Parent
            $inProcessWaitLoop = $false
            while ($null -ne $parent) {
                if ($parent -is [System.Management.Automation.Language.WhileStatementAst] -and
                    $parent.Condition.Extent.Text -match 'Get-Process') {
                    $inProcessWaitLoop = $true
                    break
                }
                $parent = $parent.Parent
            }
            $inProcessWaitLoop | Should -BeTrue -Because "Start-Sleep -Milliseconds 100 at line $($sleepCmd.Extent.StartLineNumber) must not appear after serial port Open()"
        }

        $openCalls = @($script:ControllerAst.FindAll(
            {
                param($node)
                $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
                $node.Member.Extent.Text -eq 'Open'
            },
            $true
        ))
        $openCalls.Count | Should -BeGreaterOrEqual 2
    }

    It 'uses a 300 ms Thread.Yield spin with 15 ms fallback sleep and 2500 ms default timeout in Invoke-BusyTagCommand' {
        $cmdAst = $script:FunctionsByName['Invoke-BusyTagCommand']
        $timeoutParam = $cmdAst.Body.ParamBlock.Parameters | Where-Object {
            $_.Name.VariablePath.UserPath -eq 'TimeoutMilliseconds'
        }
        $timeoutParam | Should -Not -BeNullOrEmpty
        $timeoutParam.DefaultValue.Value | Should -Be 2500

        $yieldCalls = @($cmdAst.FindAll(
            {
                param($node)
                $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
                $node.Member.Extent.Text -eq 'Yield' -and
                $node.Expression.Extent.Text -match 'System\.Threading\.Thread'
            },
            $true
        ))
        $yieldCalls | Should -HaveCount 1
        $yieldParent = $yieldCalls[0].Parent
        $yieldDiscarded =
            ($yieldParent -is [System.Management.Automation.Language.ConvertExpressionAst] -and
                $yieldParent.Type.TypeName.Name -eq 'void') -or
            ($yieldParent.Parent -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                $yieldParent.Parent.Left.Extent.Text -eq '$null')
        $yieldDiscarded | Should -BeTrue -Because 'Thread.Yield() returns a bool that must be discarded so it does not pollute command output'

        $cmdAst.Extent.Text | Should -Match 'ElapsedMilliseconds\s+-lt\s+300\b'

        $sleepCommands = @($cmdAst.FindAll(
            {
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq 'Start-Sleep'
            },
            $true
        ))
        $sleepCommands | Should -HaveCount 1
        $sleepCommands[0].Extent.Text | Should -Match '-Milliseconds\s+15\b'
        $sleepCommands[0].Extent.Text | Should -Not -Match '-Milliseconds\s+2\b'
        $sleepCommands[0].Extent.Text | Should -Not -Match '-Milliseconds\s+20\b'
    }

    It 'uses a single Get-Process -Name BusyTag,Luxafor* call pattern everywhere in Invoke-BusyTagAction' {
        $actionAst = $script:FunctionsByName['Invoke-BusyTagAction']
        $getProcessCalls = @($actionAst.FindAll(
            {
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq 'Get-Process'
            },
            $true
        ))

        $getProcessCalls.Count | Should -BeGreaterOrEqual 3
        foreach ($call in $getProcessCalls) {
            $elements = $call.CommandElements
            $nameIndex = -1
            for ($i = 0; $i -lt $elements.Count; $i++) {
                if ($elements[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and
                    $elements[$i].ParameterName -eq 'Name') {
                    $nameIndex = $i
                    break
                }
            }
            $nameIndex | Should -BeGreaterThan 0
            $nameArg = $elements[$nameIndex + 1]
            $nameArg | Should -BeOfType [System.Management.Automation.Language.ArrayLiteralAst]
            @($nameArg.Elements.Value) | Should -Be @('BusyTag', 'Luxafor*')
        }
    }

    It 'sends LED (AT+SC=) before image (AT+SP=) on both Start and Stop and keeps supersede checks between them' {
        $actionAst = $script:FunctionsByName['Invoke-BusyTagAction']
        $dispatchIf = $actionAst.FindAll(
            {
                param($node)
                $node -is [System.Management.Automation.Language.IfStatementAst] -and
                $null -ne $node.ElseClause -and
                $node.Clauses[0].Item1.Extent.Text -match '\$Action\s+-eq\s+''Start'''
            },
            $true
        ) | Select-Object -First 1

        $dispatchIf | Should -Not -BeNullOrEmpty

        $startBlock = $dispatchIf.Clauses[0].Item2
        $startCommands = @($startBlock.FindAll(
            {
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq 'Invoke-BusyTagCommand'
            },
            $true
        ))
        $startLed = $startCommands | Where-Object { $_.Extent.Text -match 'AT\+SC=' } | Select-Object -First 1
        $startImage = $startCommands | Where-Object { $_.Extent.Text -match 'AT\+SP=' } | Select-Object -First 1
        $startLed | Should -Not -BeNullOrEmpty
        $startImage | Should -Not -BeNullOrEmpty
        $startLed.Extent.StartOffset | Should -BeLessThan $startImage.Extent.StartOffset

        $supersedeChecks = @($startBlock.FindAll(
            {
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq 'Test-BusyTagRequestCurrent'
            },
            $true
        ))
        $betweenChecks = @($supersedeChecks | Where-Object {
            $_.Extent.StartOffset -gt $startLed.Extent.StartOffset -and
            $_.Extent.StartOffset -lt $startImage.Extent.StartOffset
        })
        $betweenChecks.Count | Should -BeGreaterOrEqual 1

        $stopBlock = $dispatchIf.ElseClause
        $stopCommands = @($stopBlock.FindAll(
            {
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq 'Invoke-BusyTagCommand'
            },
            $true
        ))
        $stopLed = $stopCommands | Where-Object { $_.Extent.Text -match 'AT\+SC=' } | Select-Object -First 1
        $stopImage = $stopCommands | Where-Object { $_.Extent.Text -match 'AT\+SP=' } | Select-Object -First 1
        $stopLed | Should -Not -BeNullOrEmpty
        $stopImage | Should -Not -BeNullOrEmpty
        $stopLed.Extent.StartOffset | Should -BeLessThan $stopImage.Extent.StartOffset
    }

    It 'uses return instead of exit inside Invoke-BusyTagAction and keeps the shared mutex' {
        $actionAst = $script:FunctionsByName['Invoke-BusyTagAction']
        $exitNodes = @($actionAst.FindAll(
            { param($node) $node -is [System.Management.Automation.Language.ExitStatementAst] },
            $true
        ))
        $exitNodes | Should -BeNullOrEmpty
        $actionAst.Extent.Text | Should -Match 'Local\\XferWorx\.BusyTag\.WisprFlow'
    }

    It 'uses the named wake event and lifecycle log lines in Invoke-BusyTagServer' {
        $serverAst = $script:FunctionsByName['Invoke-BusyTagServer']
        $serverAst.Extent.Text | Should -Match 'Local\\XferWorx\.BusyTag\.WisprFlow\.Wake'
        $serverAst.Extent.Text | Should -Match 'SERVER STARTED'
        $serverAst.Extent.Text | Should -Match 'SERVER STOPPED'
    }
}

Describe 'Invoke-BusyTagServer loop behavior (mocked, no serial port)' {
    It 'applies a new desired state once, ignores unchanged RequestId, and logs SERVER STARTED and SERVER STOPPED' {
        $script:testLogs = [System.Collections.Generic.List[string]]::new()
        $script:testApplied = [System.Collections.Generic.List[object]]::new()
        $script:testAliveChecks = 0

        Mock Write-AutomationLog { $script:testLogs.Add($Message) }
        Mock Test-BusyTagParentProcessAlive {
            $script:testAliveChecks++
            return $script:testAliveChecks -lt 2
        }
        Mock Get-BusyTagDesiredState {
            [pscustomobject]@{ RequestId = 'sess-1-1'; IsRequested = $true }
        }
        Mock Invoke-BusyTagAction {
            $script:testApplied.Add([pscustomobject]@{ Action = $Action; RequestId = $RequestId })
            return 0
        }

        $wakeName = "Local\XferWorx.BusyTag.Test.$([guid]::NewGuid().ToString('N'))"
        $fakeConfig = [pscustomobject]@{ Port = 'COM99'; BaudRate = 1500000 }

        Invoke-BusyTagServer -ParentProcessId 12345 -Config $fakeConfig -WakeEventName $wakeName -WaitTimeoutMilliseconds 30

        $script:testApplied.Count | Should -Be 1
        $script:testApplied[0].Action | Should -Be 'Start'
        $script:testApplied[0].RequestId | Should -Be 'sess-1-1'
        ($script:testLogs -join "`n") | Should -Match 'SERVER STARTED'
        ($script:testLogs -join "`n") | Should -Match 'SERVER STOPPED'
    }

    It 'immediately checks again and drains a newer desired state arriving during an action' {
        $script:testLogs = [System.Collections.Generic.List[string]]::new()
        $script:testApplied = [System.Collections.Generic.List[object]]::new()
        $script:testDesiredQueue = [System.Collections.Generic.Queue[object]]::new()
        $script:testDesiredQueue.Enqueue([pscustomobject]@{ RequestId = 'sess-2-1'; IsRequested = $true })
        $script:testDesiredQueue.Enqueue([pscustomobject]@{ RequestId = 'sess-2-2'; IsRequested = $false })
        $script:testLastDesired = [pscustomobject]@{ RequestId = 'sess-2-2'; IsRequested = $false }
        $script:testAliveChecks = 0

        Mock Write-AutomationLog { $script:testLogs.Add($Message) }
        Mock Test-BusyTagParentProcessAlive {
            $script:testAliveChecks++
            return $script:testAliveChecks -lt 2
        }
        Mock Get-BusyTagDesiredState {
            if ($script:testDesiredQueue.Count -gt 0) {
                $script:testLastDesired = $script:testDesiredQueue.Dequeue()
            }
            return $script:testLastDesired
        }
        Mock Invoke-BusyTagAction {
            $script:testApplied.Add([pscustomobject]@{ Action = $Action; RequestId = $RequestId })
            return 0
        }

        $wakeName = "Local\XferWorx.BusyTag.Test.$([guid]::NewGuid().ToString('N'))"
        $fakeConfig = [pscustomobject]@{ Port = 'COM99'; BaudRate = 1500000 }

        Invoke-BusyTagServer -ParentProcessId 12345 -Config $fakeConfig -WakeEventName $wakeName -WaitTimeoutMilliseconds 30

        $script:testApplied.Count | Should -Be 2
        $script:testApplied[0].Action | Should -Be 'Start'
        $script:testApplied[0].RequestId | Should -Be 'sess-2-1'
        $script:testApplied[1].Action | Should -Be 'Stop'
        $script:testApplied[1].RequestId | Should -Be 'sess-2-2'
    }

    It 'logs an unexpected action exception without ending the server and still processes later requests' {
        $script:testLogs = [System.Collections.Generic.List[string]]::new()
        $script:testApplied = [System.Collections.Generic.List[object]]::new()
        $script:testDesiredQueue = [System.Collections.Generic.Queue[object]]::new()
        $script:testDesiredQueue.Enqueue([pscustomobject]@{ RequestId = 'sess-3-1'; IsRequested = $true })
        $script:testDesiredQueue.Enqueue([pscustomobject]@{ RequestId = 'sess-3-2'; IsRequested = $false })
        $script:testLastDesired = [pscustomobject]@{ RequestId = 'sess-3-2'; IsRequested = $false }
        $script:testAliveChecks = 0

        Mock Write-AutomationLog { $script:testLogs.Add($Message) }
        Mock Test-BusyTagParentProcessAlive {
            $script:testAliveChecks++
            return $script:testAliveChecks -lt 3
        }
        Mock Get-BusyTagDesiredState {
            if ($script:testDesiredQueue.Count -gt 0) {
                $script:testLastDesired = $script:testDesiredQueue.Dequeue()
            }
            return $script:testLastDesired
        }
        Mock Invoke-BusyTagAction {
            $script:testApplied.Add([pscustomobject]@{ Action = $Action; RequestId = $RequestId })
            if ($RequestId -eq 'sess-3-1') {
                throw 'Simulated unexpected action failure'
            }
            return 0
        }

        $wakeName = "Local\XferWorx.BusyTag.Test.$([guid]::NewGuid().ToString('N'))"
        $fakeConfig = [pscustomobject]@{ Port = 'COM99'; BaudRate = 1500000 }

        Invoke-BusyTagServer -ParentProcessId 12345 -Config $fakeConfig -WakeEventName $wakeName -WaitTimeoutMilliseconds 30

        $script:testApplied.Count | Should -Be 2
        $script:testApplied[0].Action | Should -Be 'Start'
        $script:testApplied[0].RequestId | Should -Be 'sess-3-1'
        $script:testApplied[1].Action | Should -Be 'Stop'
        $script:testApplied[1].RequestId | Should -Be 'sess-3-2'
        ($script:testLogs -join "`n") | Should -Match 'ERROR:.*Simulated unexpected action failure'
        ($script:testLogs -join "`n") | Should -Match 'SERVER STOPPED'
    }

    It 'keeps looping and processes a second desired state when Write-AutomationLog and Invoke-BusyTagAction both throw' {
        $script:testLogAttempts = 0
        $script:testApplied = [System.Collections.Generic.List[object]]::new()
        $script:testDesiredQueue = [System.Collections.Generic.Queue[object]]::new()
        $script:testDesiredQueue.Enqueue([pscustomobject]@{ RequestId = 'sess-4-1'; IsRequested = $true })
        $script:testDesiredQueue.Enqueue([pscustomobject]@{ RequestId = 'sess-4-2'; IsRequested = $false })
        $script:testLastDesired = [pscustomobject]@{ RequestId = 'sess-4-2'; IsRequested = $false }
        $script:testAliveChecks = 0

        Mock Write-AutomationLog {
            $script:testLogAttempts++
            throw 'The process cannot access the file because it is being used by another process.'
        }
        Mock Test-BusyTagParentProcessAlive {
            $script:testAliveChecks++
            return $script:testAliveChecks -lt 3
        }
        Mock Get-BusyTagDesiredState {
            if ($script:testDesiredQueue.Count -gt 0) {
                $script:testLastDesired = $script:testDesiredQueue.Dequeue()
            }
            return $script:testLastDesired
        }
        Mock Invoke-BusyTagAction {
            $script:testApplied.Add([pscustomobject]@{ Action = $Action; RequestId = $RequestId })
            if ($RequestId -eq 'sess-4-1') {
                throw 'Simulated action failure under locked log'
            }
            return 0
        }

        $wakeName = "Local\XferWorx.BusyTag.Test.$([guid]::NewGuid().ToString('N'))"
        $fakeConfig = [pscustomobject]@{ Port = 'COM99'; BaudRate = 1500000 }

        { Invoke-BusyTagServer -ParentProcessId 12345 -Config $fakeConfig -WakeEventName $wakeName -WaitTimeoutMilliseconds 30 } |
            Should -Not -Throw

        $script:testApplied.Count | Should -Be 2
        $script:testApplied[0].Action | Should -Be 'Start'
        $script:testApplied[0].RequestId | Should -Be 'sess-4-1'
        $script:testApplied[1].Action | Should -Be 'Stop'
        $script:testApplied[1].RequestId | Should -Be 'sess-4-2'
        $script:testLogAttempts | Should -BeGreaterOrEqual 3
    }
}
