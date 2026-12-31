# Changelog

## Unreleased

Changed:

- USB on Android uses `usb_serial` 0.6, which has other drivers. A write that
  the Flipper does not take now ends the link instead of passing for sent, and
  the port is closed after every fault, not only when the app disconnects.

Added:

- `flipperUsbFaultSink` is told what failed on a USB link on Android: the
  operation, how it failed, the driver and its sentence, the size of the write
  and the times. A cable that was pulled out is not a failure: the log says at
  info that the link dropped. A step it cut short, such as the CLI handshake,
  may still log a failure of its own.
- `FlipperUsbPermissionDeniedError`, for a USB open on Android that the user
  refused. It is a `StateError`, as it was, also where `usb_serial` asked,
  which threw a `PlatformException`.
- `FlipperUsbGoneError`, for a USB open on Android when the Flipper is not
  plugged in any more.
- `storageWriteChunked` takes `persistent`, for a file that takes longer than
  the link usually lasts: it is sent again after every drop, not once, until
  three restarts in a row have got no further than an attempt before them.
  `onRestart` is called for each.
- `FlipperUnsentTimeoutException`, a `TimeoutException` for a request that ran
  out of time in the queue, before any of it was sent. It says nothing about
  the Flipper, and the request can be made again.

Breaking:

- `UpdateResponse_UpdateResultCode` numbers its values as the firmware sends
  them: `ManifestPointerCheckError` is 7, and `TargetMismatch`,
  `OutdatedManifestVersion`, `IntFull` and `UnspecifiedError` move to 8-11.
  The proto had been one behind the firmware from 7 on since July 2023.
- `updateStatus()` is gone. The protocol has no update status request; it sent
  the stage request with no manifest, which the firmware cannot handle.

Fixed:

- USB on Android: closing the link to a Flipper that was told to restart, or
  that let a control request time out, sends it nothing more. The request held
  Android's main thread for up to five seconds, and after a restart was
  reported as a failure.
- With two Flippers connected over Bluetooth, disconnecting the one that
  connected first ends its link. It was shown as disconnected, and the system
  kept the link. A connect to another Flipper was enough for that, also one that
  failed. A disconnect that the system does not confirm is a warning now.
- `reboot`, and `runUpdate` with it, while a file is being uploaded: the request
  waited for the end of the file, and the link was let go before that. It goes
  out between two pieces of the file now, and the link is kept until it has.
- USB on desktop: a switch to RPC no longer jams a Flipper whose firmware
  leaves data that comes with no shell unread until a replug. The CLI nudge
  sends nothing while DTR is low, takes only the new shell's prompt as the
  answer, and fails when DTR will not change.
- A firmware upload over USB no longer stops on Macs where a 0xFF from the
  Flipper arrives twice: command ids that contain this byte are not used, so
  the answers an upload waits for do not have it either.
- An upload over USB that gets no answer to a pacing ping sends it once more
  before it fails.
- An upload stops at the first error the Flipper answers with, and fails with
  it. It used to send the rest of the file first, which opened the file on the
  Flipper again and again, and only then said what the error was.

## 1.0.0

- Declare Android, iOS, Linux, macOS and Windows as supported plugin platforms.
- Upgrade `universal_ble` to 2.x.
- Drop the unused `permission_handler` dependency.
- Add an example app.

## 0.1.0

First public release.

- Multi-session client over BLE and USB with instant activation swaps.
- Protobuf RPC API split into typed per-namespace extensions.
- Chunked storage transfers with progress and link-drop retries.
- CLI mode with command execution and raw byte streams.
- STM32WB55 DFU recovery: firmware, wireless stack, option bytes.
