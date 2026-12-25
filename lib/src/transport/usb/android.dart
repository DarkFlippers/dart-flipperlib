import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart'
    show MethodChannel, MissingPluginException, PlatformException;
import 'package:usb_serial/usb_serial.dart';

import '../../common/log.dart';
import '../../model/connect_error.dart';
import '../../model/device.dart';
import '../../model/discovered.dart';
import '../../model/enums.dart';
import '../transport.dart';
import 'platform.dart';

class AndroidUsbPlatform extends UsbPlatform {
  const AndroidUsbPlatform();

  // Native USB attach / detach broadcasts — true event-driven discovery.
  @override
  Stream<void> get usbEvents =>
      UsbSerial.usbEventStream?.map((_) {}) ?? const Stream<void>.empty();

  @override
  Future<List<FlipperDevice>> loadDevices() async {
    final List<UsbDevice> devices;
    try {
      devices = await UsbSerial.listDevices();
    } on PlatformException catch (e) {
      // usb_serial reports both of its failures to list this way. The
      // one seen in the field (QUNLEASHED-41) is a device with no USB
      // service: the plugin caches `getSystemService(USB_SERVICE)` when it
      // attaches, that answered null, and `listDevices` dereferences it, so
      // the engine answers code `error`. The other is the plugin's own, code
      // `UsbSerialPortAdapter`, when `getDeviceList()` answers null. Not an
      // empty list: see [FlipperUsbListError].
      throw FlipperUsbListError(e.code, e.message);
    }
    return devices
        .map(
          (device) => FlipperDevice(
            id: '${device.vid}:${device.pid}',
            name: (device.productName?.isNotEmpty == true)
                ? device.productName!
                : 'USB VID:0x${device.vid?.toRadixString(16) ?? '?'} PID:0x${device.pid?.toRadixString(16) ?? '?'}',
            link: FlipperLink.usb,
            source: AndroidUsbDiscoveredDevice(device),
            vendorId: device.vid,
            productId: device.pid,
          ),
        )
        .toList(growable: false);
  }

  @override
  Future<Transport> openTransport(UsbDiscoveredDevice device) {
    if (device is! AndroidUsbDiscoveredDevice) {
      throw UnsupportedError(
        'Android USB transport requires Android USB device',
      );
    }
    return AndroidUsbTransport.create(device);
  }
}

/// flipperlib's own USB permission request: `UsbPermissionGate.kt`.
@visibleForTesting
const usbPermissionChannel = MethodChannel('flipperlib/usb');

/// How long the native side keeps waiting for an answer: past
/// `FlipperClient.usbOpenTimeout`, so the session's own deadline is what ends
/// an attempt nobody answers, and this only bounds how long the native poll
/// outlives it. An `unanswered` therefore normally lands after `openWithin`
/// has already thrown, where it is swallowed.
const _permissionWait = Duration(seconds: 95);

const _permissionDenied = 'USB permission denied or port unavailable';

/// Gets USB permission for [device] before usb_serial opens it.
///
/// usb_serial asks on its own, but it finishes only on the reply to its own
/// request - and with the app running, plugging a Flipper in also raises
/// Android's `Open <app>?` dialog, whose confirmation grants the same
/// permission without answering that request. The open then waited out the
/// session's deadline, or read the torn-down request as a refusal, and the
/// cable did nothing. The native side answers as soon as the app holds the
/// permission, whichever dialog gave it; usb_serial then opens without asking.
///
/// Left to usb_serial, which asks the way it always has: a device the native
/// side cannot find (usb_serial reports it missing itself), and a gate that is
/// not there or fails, which is said. A gate torn down with its engine ends
/// the open instead: nothing is left to open it for.
Future<void> _ensurePermission(UsbDevice device) async {
  final String? answer;
  try {
    answer = await usbPermissionChannel.invokeMethod<String>(
      'ensurePermission',
      {
        'deviceName': device.deviceName,
        'timeoutMs': _permissionWait.inMilliseconds,
      },
    );
  } on MissingPluginException {
    Log.warnOnce(
      'usb/permission-gate',
      '[USB] permission gate unavailable; usb_serial asks for permission',
    );
    return;
  } on PlatformException catch (e) {
    if (e.code == 'detached') rethrow;
    Log.warn(
      '[USB] permission gate failed (${e.code}: ${e.message}); '
      'usb_serial asks for permission',
    );
    return;
  }
  switch (answer) {
    case 'granted' || 'gone':
      return;
    case 'denied':
      throw StateError(_permissionDenied);
    case 'unanswered':
      throw FlipperUsbOpenUnansweredError(device.deviceName, _permissionWait);
    default:
      Log.warn('[USB] permission gate answered "$answer"; usb_serial asks');
  }
}

class AndroidUsbTransport extends Transport {
  final UsbPort _port;
  StreamSubscription<Uint8List>? _inputSub;

  AndroidUsbTransport._(this._port);

  static Future<AndroidUsbTransport> create(
    AndroidUsbDiscoveredDevice device,
  ) async {
    await _ensurePermission(device.usbDevice);
    final port = await device.usbDevice.create();
    if (port == null) {
      throw StateError(_permissionDenied);
    }
    final opened = await port.open();
    if (!opened) {
      throw StateError('Failed to open USB port');
    }
    final transport = AndroidUsbTransport._(port);
    try {
      await port.setPortParameters(
        230400,
        UsbPort.DATABITS_8,
        UsbPort.STOPBITS_1,
        UsbPort.PARITY_NONE,
      );
      // The Flipper runs its shell while DTR is up, and usb_serial leaves the
      // line to us since 0.6.0.
      await port.setDTR(true);
    } catch (_) {
      // Open, and nobody holds it yet: nothing else would close it, and the
      // plugin would read from it for the life of the app.
      await transport._release();
      rethrow;
    }
    return transport;
  }

  @override
  bool get supportsCli => true;

  @override
  FlipperMode get initialMode => FlipperMode.cli;

  @override
  int get storageChunkSize => 1024;

  @override
  Future<void> open() async {
    _inputSub = _port.inputStream?.listen(
      addBytes,
      onError: (Object error, StackTrace stackTrace) {
        Log.error('[FlipperClient] Android USB read error: $error');
        onTransportFault(error);
      },
      onDone: () {
        onTransportFault(StateError('USB input stream closed'));
      },
    );
  }

  @override
  Future<void> rawWrite(Uint8List bytes) async {
    if (!isActive) {
      throw StateError(transportClosedMessage);
    }
    final FlipperTransportError error;
    try {
      // The plugin gives up on its own after 2 s and twice the time the bytes
      // take at the port's baud rate. This one is for a call it never answers,
      // which would block the TX worker forever and with it every queued
      // request.
      await _port.write(bytes).timeout(const Duration(seconds: 10));
      return;
    } on TimeoutException {
      error = FlipperTransportError(
        'Android USB write timed out (${bytes.length} bytes); '
        'port presumed dead',
      );
    } on PlatformException catch (e) {
      // The Flipper did not take it all in that time, or is gone. Some of the
      // bytes may be with it already, so whatever followed on this link would
      // be read as the rest of them.
      error = FlipperTransportError(
        'Android USB write failed (${bytes.length} bytes): ${e.message}',
      );
    }
    // A close of ours fails the write it interrupts, and is no fault.
    if (isActive) onTransportFault(error);
    throw error;
  }

  @override
  Future<void> nudgeCli() async {
    if (!isActive) {
      throw StateError(transportClosedMessage);
    }
    try {
      await _port.setDTR(false);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await _port.setDTR(true);
    } on PlatformException catch (e) {
      // Maybe no shell at the other end now, and then nothing sent from here
      // would be answered.
      final error = FlipperTransportError(
        'Android USB DTR change failed: ${e.message}',
      );
      if (isActive) onTransportFault(error);
      throw error;
    }
    await Future<void>.delayed(const Duration(milliseconds: 80));
    await writeAscii('\r');
  }

  // After a fault close() returns early, so doClose() is never reached and
  // nothing else would give the port back: a write can fail with the Flipper
  // still plugged in, and the reconnect needs the port.
  @override
  void onFaultExtra(Object error) => unawaited(_release());

  @override
  Future<void> doClose() => _release();

  bool _released = false;

  /// Closes the port, once. Never throws.
  Future<void> _release() async {
    if (_released) return;
    _released = true;
    await _inputSub?.cancel();
    _inputSub = null;
    try {
      // Ends the Flipper's shell, or its RPC session, which would otherwise
      // run until the cable is out: since 0.6.0 usb_serial leaves DTR as it is
      // when it closes.
      await _port.setDTR(false);
    } catch (e) {
      // What a Flipper that is gone answers, so not an error.
      Log.debug('[FlipperClient] Android USB DTR not lowered: $e');
    }
    try {
      await _port.close();
    } catch (e) {
      Log.error('[FlipperClient] Android USB close error: $e');
    }
  }
}
