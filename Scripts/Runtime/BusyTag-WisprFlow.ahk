#Requires AutoHotkey v2.0
#SingleInstance Force
#MaxThreads 10
Persistent

; Modifier-only chords can generate repeated key events while a key is held.
; Keep AutoHotkey's flood protection enabled, but allow normal hold/retry use
; without showing the emergency hotkey-count dialog.
A_HotkeyInterval := 1000
A_MaxHotkeysPerInterval := 250

global BusyTagIsDictating := false
global BusyTagRuntimeScript := A_ScriptDir "\Set-BusyTagDictationState.ps1"
global BusyTagLogDirectory := EnvGet("LOCALAPPDATA") "\XferWorx\BusyTag-WisprFlow\Logs"
global BusyTagRequestFlag := BusyTagLogDirectory "\DictationRequested.flag"
global BusyTagStatusFile := BusyTagLogDirectory "\BusyTagAutomation.status"
global BusyTagPowerShellHostFile := EnvGet("LOCALAPPDATA") "\XferWorx\BusyTag-WisprFlow\Runtime\PowerShellHost.txt"
global BusyTagDesiredStateFile := BusyTagLogDirectory "\DesiredState.json"
global BusyTagDeviceOfflineFlag := BusyTagLogDirectory "\DeviceOffline.flag"
global BusyTagSessionId := A_NowUTC "-" ProcessExist()
global BusyTagRequestSequence := 0
global BusyTagPendingAction := ""
global BusyTagPendingRequestId := ""
global BusyTagReconnectInFlight := false
global BusyTagActionDebounceMilliseconds := 75
global BusyTagReconnectPollMilliseconds := 5000
; 2026-12-22: Track the warm PowerShell controller process, process handle,
; wake event, and relaunch cooldown so transitions signal an existing host
; instead of spawning one and shutdown terminates only the exact process instance.
global BusyTagWakeEventName := "Local\XferWorx.BusyTag.WisprFlow.Wake"
global BusyTagServerPid := 0
global BusyTagServerHandle := 0
global BusyTagServerLastLaunchTick := 0
global BusyTagServerRelaunchCooldownMilliseconds := 30000
; 2026-08-20: Use the PowerShell host selected during installation.
; Prior 2026-08-20 logic:
global WindowsPowerShell := A_WinDir "\System32\WindowsPowerShell\v1.0\powershell.exe"

DirCreate(BusyTagLogDirectory)
try {
    selectedHost := Trim(FileRead(BusyTagPowerShellHostFile))
    if (selectedHost != "" && FileExist(selectedHost))
        WindowsPowerShell := selectedHost
} catch {
    ; Retain the built-in Windows PowerShell fallback when the selection file
    ; is unavailable or unreadable.
    selectedHost := ""
}
WriteBusyTagRuntimeStatus("Running")
SetDictationRequested(false)
; 2026-12-22: Launch the warm controller hidden once at startup using the same
; PowerShell host and remember its PID.
; Prior 2026-12-22 logic:
; (No background controller was started; each hotkey transition spawned pwsh.)
StartBusyTagServer(true)
SetTimer(CheckBusyTagDeviceConnection, BusyTagReconnectPollMilliseconds)
OnExit(ShutdownBusyTagRuntime)

; The tilde (~) lets the original Ctrl+Windows keystrokes continue to Wispr Flow.
; Start hooks require the other modifier to already be held, so a standalone Ctrl
; or Windows press cannot enter dictation mode.
; 2026-09-03: Replace broad modifier listeners with chord-specific start hooks so
; standalone Ctrl presses do not trigger a color change.
; ~*LControl::UpdateBusyTagState()
; ~*RControl::UpdateBusyTagState()
; ~*LWin::UpdateBusyTagState()
; ~*RWin::UpdateBusyTagState()
; ~*LControl Up::UpdateBusyTagState()
; ~*RControl Up::UpdateBusyTagState()
; ~*LWin Up::UpdateBusyTagState()
; ~*RWin Up::UpdateBusyTagState()
;
; UpdateBusyTagState(*) {
;     global BusyTagIsDictating
;
;     ctrlIsDown := GetKeyState("LControl", "P") || GetKeyState("RControl", "P")
;     winIsDown := GetKeyState("LWin", "P") || GetKeyState("RWin", "P")
;     chordIsDown := ctrlIsDown && winIsDown
;
;
;     if (chordIsDown && !BusyTagIsDictating) {
;         BusyTagIsDictating := true
;         SetDictationRequested(true)
;         RunBusyTagAction("Start")
;     } else if (!chordIsDown && BusyTagIsDictating) {
;         BusyTagIsDictating := false
;         SetDictationRequested(false)
;         RunBusyTagAction("Stop")
;     }
; }

~^LWin::StartBusyTagDictation()
~^RWin::StartBusyTagDictation()
~#LControl::StartBusyTagDictation()
~#RControl::StartBusyTagDictation()
~*LControl Up::StopBusyTagDictation()
~*RControl Up::StopBusyTagDictation()
~*LWin Up::StopBusyTagDictation()
~*RWin Up::StopBusyTagDictation()

; Starts dictation mode once AutoHotkey detects the second key of a Ctrl+Windows chord.
StartBusyTagDictation(*) {
    global BusyTagIsDictating

    if (BusyTagIsDictating)
        return

    BusyTagIsDictating := true
    ; 2026-09-18: Publish a versioned request and debounce the device action so
    ; rapid press/release cycles converge on the newest requested state.
    ; Prior 2026-09-18 logic:
    ; SetDictationRequested(true)
    ; RunBusyTagAction("Start")
    requestId := SetDictationRequested(true)
    QueueBusyTagAction("Start", requestId)
}

; Stops dictation mode when either key in an active Ctrl+Windows chord is released.
StopBusyTagDictation(*) {
    global BusyTagIsDictating

    if (!BusyTagIsDictating)
        return

    BusyTagIsDictating := false
    ; 2026-09-18: Publish a versioned request and debounce the device action so
    ; a stale Stop cannot overtake a newer Start at the PowerShell mutex.
    ; Prior 2026-09-18 logic:
    ; SetDictationRequested(false)
    ; RunBusyTagAction("Stop")
    requestId := SetDictationRequested(false)
    QueueBusyTagAction("Stop", requestId)
}

SetDictationRequested(isRequested) {
    ; 2026-09-18: Add the desired-state path and request sequence needed for
    ; atomic versioned requests.
    ; Prior 2026-09-18 logic:
    ; global BusyTagRequestFlag
    global BusyTagRequestFlag, BusyTagDesiredStateFile, BusyTagSessionId, BusyTagRequestSequence

    ; 2026-09-18: Keep the compatibility flag, but also atomically publish a
    ; unique request ID so serialized PowerShell actions can reject stale work.
    ; Prior 2026-09-18 logic:
    ; if (isRequested) {
    ;     try FileDelete(BusyTagRequestFlag)
    ;     FileAppend(A_Now, BusyTagRequestFlag, "UTF-8")
    ; } else {
    ;     try FileDelete(BusyTagRequestFlag)
    ; }
    Critical "On"
    try {
        BusyTagRequestSequence += 1
        requestId := BusyTagSessionId "-" BusyTagRequestSequence

        if (isRequested) {
            try FileDelete(BusyTagRequestFlag)
            FileAppend(A_Now, BusyTagRequestFlag, "UTF-8")
        } else {
            try FileDelete(BusyTagRequestFlag)
        }

        requestedJson := isRequested ? "true" : "false"
        ; 2026-09-18: Build the JSON envelope explicitly because AutoHotkey's
        ; Format function preserves doubled outer braces instead of escaping them.
        ; Prior 2026-09-18 logic:
        ; stateText := Format('{{"RequestId":"{1}","IsRequested":{2},"Updated":"{3}"}}',
        ;     requestId, requestedJson, A_NowUTC)
        ; 2026-09-18: Keep implicit string concatenation on one expression line
        ; so AutoHotkey does not parse the continued JSON fragment as an action.
        ; Prior 2026-09-18 logic:
        ; stateText := '{"RequestId":"' requestId '","IsRequested":' requestedJson
        ;     ',"Updated":"' A_NowUTC '"}'
        stateText := '{"RequestId":"' requestId '","IsRequested":' requestedJson ',"Updated":"' A_NowUTC '"}'
        temporaryStateFile := BusyTagDesiredStateFile "." ProcessExist() ".tmp"
        try FileDelete(temporaryStateFile)
        FileAppend(stateText, temporaryStateFile, "UTF-8")
        FileMove(temporaryStateFile, BusyTagDesiredStateFile, 1)
        return requestId
    } finally {
        Critical "Off"
    }
}

; Coalesces closely spaced hotkey transitions before starting device work.
QueueBusyTagAction(action, requestId) {
    global BusyTagPendingAction, BusyTagPendingRequestId, BusyTagActionDebounceMilliseconds

    BusyTagPendingAction := action
    BusyTagPendingRequestId := requestId
    SetTimer(FlushBusyTagAction, -BusyTagActionDebounceMilliseconds)
}

; Starts only the newest debounced action and leaves reconnect work to the port monitor.
FlushBusyTagAction() {
    global BusyTagPendingAction, BusyTagPendingRequestId, BusyTagDeviceOfflineFlag

    if (BusyTagPendingAction = "" || FileExist(BusyTagDeviceOfflineFlag))
        return

    action := BusyTagPendingAction
    requestId := BusyTagPendingRequestId
    BusyTagPendingAction := ""
    BusyTagPendingRequestId := ""
    RunBusyTagAction(action, requestId)
}

; 2026-09-18: Pass the desired-state version and avoid blocking the hotkey thread.
; Prior 2026-09-18 logic:
; RunBusyTagAction(action) {
RunBusyTagAction(action, requestId, waitForCompletion := false) {
    global BusyTagRuntimeScript, WindowsPowerShell

    ; Prior 2026-09-18 logic:
    ; command := Format('"{1}" -NoProfile -ExecutionPolicy Bypass -File "{2}" -Action {3}',
    ;     WindowsPowerShell, BusyTagRuntimeScript, action)
    command := Format('"{1}" -NoProfile -ExecutionPolicy Bypass -File "{2}" -Action {3} -RequestId "{4}"',
        WindowsPowerShell, BusyTagRuntimeScript, action, requestId)

    try {
        ; Prior 2026-09-18 logic:
        ; exitCode := RunWait(command, A_ScriptDir, "Hide")
        ; if (exitCode != 0)
        ;     TrayTip("BusyTag automation", "The " action " action failed. Check the Logs folder.", 5)
        if (waitForCompletion) {
            exitCode := RunWait(command, A_ScriptDir, "Hide")
            if (exitCode != 0)
                TrayTip("BusyTag automation", "The " action " action failed. Check the Logs folder.", 5)
        } else {
            ; 2026-12-22: Signal the warm controller event instead of spawning a
            ; new PowerShell process; if OpenEventW fails, fall back to one-shot
            ; Run and relaunch the server at most once per 30 seconds.
            ; Prior 2026-12-22 logic:
            ; Run(command, A_ScriptDir, "Hide")
            if (!SignalBusyTagServer()) {
                Run(command, A_ScriptDir, "Hide")
                StartBusyTagServer()
            }
        }
    } catch as err {
        TrayTip("BusyTag automation", err.Message, 5)
    }
}

; Launches the warm PowerShell controller hidden and records its process handle.
StartBusyTagServer(force := false) {
    global BusyTagRuntimeScript, WindowsPowerShell
    global BusyTagServerPid, BusyTagServerHandle
    global BusyTagServerLastLaunchTick, BusyTagServerRelaunchCooldownMilliseconds

    if (!force && BusyTagServerLastLaunchTick != 0) {
        elapsed := A_TickCount - BusyTagServerLastLaunchTick
        if (elapsed >= 0 && elapsed < BusyTagServerRelaunchCooldownMilliseconds)
            return false
    }

    ; 2026-12-22: Close any earlier server process handle before relaunching so
    ; old handles are not leaked and exited PIDs are released.
    if (BusyTagServerHandle) {
        try DllCall("kernel32\CloseHandle", "Ptr", BusyTagServerHandle, "Int")
        BusyTagServerHandle := 0
    }

    command := Format('"{1}" -NoProfile -ExecutionPolicy Bypass -File "{2}" -Serve -ParentProcessId {3}',
        WindowsPowerShell, BusyTagRuntimeScript, ProcessExist())
    serverPid := 0
    try {
        BusyTagServerLastLaunchTick := A_TickCount
        Run(command, A_ScriptDir, "Hide", &serverPid)
        BusyTagServerPid := serverPid
        ; 2026-12-22: Open and retain a SYNCHRONIZE | PROCESS_TERMINATE
        ; (0x00100001) handle to the server process so Windows cannot reuse its
        ; PID and shutdown terminates only this exact process instance.
        ; Prior 2026-12-22 logic:
        ; (Stored only BusyTagServerPid without holding a process handle.)
        if (serverPid)
            BusyTagServerHandle := DllCall("kernel32\OpenProcess", "UInt", 0x00100001, "Int", 0, "UInt", serverPid, "Ptr")
        return true
    } catch {
        BusyTagServerPid := 0
        BusyTagServerHandle := 0
        return false
    }
}

; Signals the warm controller's named auto-reset wake event.
SignalBusyTagServer() {
    global BusyTagWakeEventName

    ; EVENT_MODIFY_STATE (0x0002)
    eventHandle := DllCall("kernel32\OpenEventW", "UInt", 0x0002, "Int", 0, "WStr", BusyTagWakeEventName, "Ptr")
    if (!eventHandle)
        return false

    signaled := false
    try {
        signaled := DllCall("kernel32\SetEvent", "Ptr", eventHandle, "Int") != 0
    } finally {
        DllCall("kernel32\CloseHandle", "Ptr", eventHandle, "Int")
    }
    return signaled
}

; Closes the warm PowerShell controller process during listener shutdown.
StopBusyTagServer() {
    global BusyTagServerPid, BusyTagServerHandle

    ; 2026-12-22: Terminate through the held process handle only when
    ; WaitForSingleObject confirms the process is still running, avoiding
    ; PID-reuse termination of an unrelated process.
    ; Prior 2026-12-22 logic:
    ; if (!BusyTagServerPid)
    ;     return
    ;
    ; try {
    ;     if (ProcessExist(BusyTagServerPid))
    ;         ProcessClose(BusyTagServerPid)
    ; } catch {
    ; }
    ; BusyTagServerPid := 0
    handle := BusyTagServerHandle
    BusyTagServerHandle := 0
    BusyTagServerPid := 0

    if (!handle)
        return

    try {
        ; WAIT_TIMEOUT (0x102) confirms the original server process is still running.
        waitResult := DllCall("kernel32\WaitForSingleObject", "Ptr", handle, "UInt", 0, "UInt")
        if (waitResult = 0x102)
            DllCall("kernel32\TerminateProcess", "Ptr", handle, "UInt", 0, "Int")
    } catch {
    } finally {
        try DllCall("kernel32\CloseHandle", "Ptr", handle, "Int")
    }
}

; Checks the device-offline marker without launching a polling process.
CheckBusyTagDeviceConnection(*) {
    global BusyTagDeviceOfflineFlag, BusyTagReconnectInFlight
    global BusyTagIsDictating, BusyTagRequestSequence, BusyTagSessionId
    global BusyTagPendingAction, BusyTagPendingRequestId

    if (!FileExist(BusyTagDeviceOfflineFlag)) {
        BusyTagReconnectInFlight := false
        return
    }

    ; 2026-12-22: Strip line breaks as well; AutoHotkey's default Trim removes
    ; only spaces and tabs, so a trailing CRLF made the port lookup always fail
    ; and the offline marker never cleared.
    ; Prior 2026-12-22 logic:
    ; try portName := Trim(FileRead(BusyTagDeviceOfflineFlag))
    try portName := Trim(FileRead(BusyTagDeviceOfflineFlag), " `t`r`n")
    catch
        return

    if (portName = "" || BusyTagReconnectInFlight || !IsBusyTagSerialPortAvailable(portName))
        return

    BusyTagReconnectInFlight := true
    BusyTagPendingAction := ""
    BusyTagPendingRequestId := ""
    ; 2026-12-22: Publish a fresh RequestId on reconnect so the warm controller
    ; sees a RequestId change and clears the offline marker instead of skipping
    ; the previously processed RequestId.
    ; Prior 2026-12-22 logic:
    ; currentRequestId := BusyTagSessionId "-" BusyTagRequestSequence
    currentRequestId := SetDictationRequested(BusyTagIsDictating)
    currentAction := BusyTagIsDictating ? "Start" : "Stop"
    RunBusyTagAction(currentAction, currentRequestId)
    SetTimer(ResetBusyTagReconnectAttempt, -10000)
}

; Uses the Windows DOS-device map to detect a COM port with negligible polling cost.
IsBusyTagSerialPortAvailable(portName) {
    targetBuffer := Buffer(2048, 0)
    return DllCall("QueryDosDevice", "Str", portName, "Ptr", targetBuffer.Ptr,
        "UInt", targetBuffer.Size // 2, "UInt") != 0
}

; Allows another reconnect attempt if the prior attempt did not clear the offline marker.
ResetBusyTagReconnectAttempt() {
    global BusyTagReconnectInFlight
    BusyTagReconnectInFlight := false
}

; Writes the final runtime state and attempts one last restoration when AHK exits.
ShutdownBusyTagRuntime(*) {
    ; 2026-09-18: Wait only for the final shutdown restoration; normal hotkey
    ; transitions now run asynchronously to keep the listener responsive.
    ; Prior 2026-09-18 logic:
    ; SetDictationRequested(false)
    ; RunBusyTagAction("Stop")
    requestId := SetDictationRequested(false)
    WriteBusyTagRuntimeStatus("Stopping")
    RunBusyTagAction("Stop", requestId, true)
    ; 2026-12-22: Close the warm controller process after the final one-shot Stop finishes.
    ; Prior 2026-12-22 logic:
    ; (No persistent controller process existed to close.)
    StopBusyTagServer()
    WriteBusyTagRuntimeStatus("Stopped")
}

; Publishes a local marker so setup can verify this exact listener loaded.
WriteBusyTagRuntimeStatus(status) {
    global BusyTagStatusFile

    try FileDelete(BusyTagStatusFile)
    statusText := "Status=" status "`nPID=" ProcessExist() "`nScript=" A_ScriptFullPath "`nUpdated=" A_Now "`n"
    FileAppend(statusText, BusyTagStatusFile, "UTF-8")
}
