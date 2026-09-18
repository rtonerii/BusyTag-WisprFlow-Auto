# BusyTag + Wispr Flow runtime notes

<p align="center">
  <img src="../Images/Dictating-WisprFlow-240x280.png" alt="Wispr Flow dictation active" width="200">
</p>

This file documents the runtime sequence implemented by `Scripts/Runtime/BusyTag-WisprFlow.ahk` and `Scripts/Runtime/Set-BusyTagDictationState.ps1`. For installation, configuration, paths, and diagnostics, use the repository [README](../README.md).

## Hotkey coordination

The AutoHotkey listener watches for the modifier-only **Ctrl+Windows** chord while passing the original keys through to Wispr Flow.

When both keys are down, it creates `DictationRequested.flag` and publishes a versioned `DesiredState.json` request for `Start`. When either key is released, it removes the compatibility flag and publishes a newer request for `Stop`.

Device actions are debounced for 75 milliseconds so very short press/release bursts converge on the newest requested state. PowerShell is launched asynchronously after the debounce interval, keeping the hotkey listener responsive while device work is serialized separately.

## Start sequence

`Set-BusyTagDictationState.ps1 -Action Start`:

1. Acquires a named mutex so Start and Stop cannot corrupt saved state.
2. Confirms that its request ID still matches the newest desired state.
3. Checks that the configured serial port is registered before closing any desktop applications.
4. Closes BusyTag and Luxafor processes when necessary to release the serial port.
5. Opens the configured port and captures the current image and LED state only when no valid baseline is already saved.
6. Refuses to save the dictation image as its own restoration baseline.
7. Attempts to show the configured dictation image directly.
8. If the device reports a missing image, uploads the local image with capped retries.
9. Rechecks the request ID between slow operations.
10. Shows the dictation image and sets the configured LED value.

## Stop sequence

`Set-BusyTagDictationState.ps1 -Action Stop`:

1. Acquires the same named mutex.
2. Confirms that its request ID still matches the newest desired state.
3. Confirms that the configured serial port is registered.
4. Loads the first saved image and LED baseline.
5. Restores both values.
6. Deletes the saved state only after successful restoration.

BusyTag and Luxafor remain closed after the override. They can be reopened when Teams synchronization or manual display selection is needed.

## Cancellation and reliability

The request flag is removed immediately when either key is released. A device upload cannot safely be interrupted halfway through, so the controller checks the flag during upload and rechecks the versioned request before it continues. Superseded Start and Stop processes exit without changing the device after they acquire the mutex.

The fast path avoids listing every device image on each hotkey press. The slower upload path is used only when the expected image is missing. Retries are capped, the named mutex prevents overlapping device commands, and the request ID prevents mutex waiters from applying out-of-date transitions.

The AutoHotkey listener raises its hotkey interval threshold to tolerate rapid modifier events without showing the AutoHotkey flood-warning dialog.

When the configured COM port is absent, the controller records `DeviceOffline.flag` and logs one `DEVICE OFFLINE` transition rather than treating every keypress as an exception. AutoHotkey suppresses device actions while this marker exists and checks the Windows device map every five seconds without launching a polling process. When the port returns, it submits only the latest desired Start or Stop state; the controller logs `DEVICE ONLINE` and removes the marker.

## Runtime data location

Runtime logs, status markers, request flags, and temporary saved state are stored under the current user's profile:

```text
%LOCALAPPDATA%\XferWorx\BusyTag-WisprFlow\Logs
```

The folder is created automatically when the runtime starts. `DesiredState.json` contains the newest versioned request, `PreviousState.json` contains the first restorable baseline during an active override, and `DeviceOffline.flag` pauses device work while the configured port is absent. `.log` files older than the configured retention period are removed during startup; status and state files are not removed by that cleanup.
