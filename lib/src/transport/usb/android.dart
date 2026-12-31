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
import '../../model/usb_fault.dart';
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

/// usb_serial's sentence for a permission the user refused. It asks only where
/// the gate below could not.
const _pluginPermissionDenied = 'Failed to acquire permissions.';

/// usb_serial's sentence for a device that is not plugged in: one that went
/// after the gate answered, or that the gate was not there to look for.
const _pluginDeviceGone = 'No such device';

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
/// Left to usb_serial, which asks the way it always has: a gate that is not
/// there or fails, which is said. A gate torn down with its engine ends the
/// open instead: nothing is left to open it for. So does a device that is not
/// plugged in, as [FlipperUsbGoneError].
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
    case 'granted':
      return;
    case 'gone':
      throw FlipperUsbGoneError(device.deviceName);
    case 'denied':
      throw StateError(_permissionDenied);
    case 'unanswered':
      throw FlipperUsbOpenUnansweredError(device.deviceName, _permissionWait);
    default:
      Log.warn('[USB] permission gate answered "$answer"; usb_serial asks');
  }
}

/// usb_serial picks the driver itself and does not say which. For a Flipper it
/// is always this one: no driver lists the Flipper's ids, and this is the only
/// one picked by the interfaces a device has.
const _driver = 'usb_serial CdcAcm';

/// The least time usb_serial gives a write.
@visibleForTesting
Duration usbWriteLimit = const Duration(seconds: 2);

/// The time it gives a change of DTR or of the port's settings.
@visibleForTesting
Duration usbControlLimit = const Duration(seconds: 5);

/// How a call failed that took [elapsed] and had [limit]. The error is the same
/// for one that ran out of time as for any other, so the time it took decides.
FlipperUsbFaultKind _kindAfter(Duration elapsed, Duration limit) =>
    elapsed < limit ? FlipperUsbFaultKind.error : FlipperUsbFaultKind.timeout;

/// How long after a failure the device list is read. Android takes a device
/// off it a moment after the transfers to that device begin to fail.
@visibleForTesting
Duration usbUnplugSettle = const Duration(seconds: 1);

String _sentence(Object error) =>
    error is PlatformException ? error.message ?? error.code : '$error';

/// Reports [fault], unless it is only [device] being unplugged.
///
/// A cable that is pulled out fails whatever was going on, and usb_serial
/// reports it no differently from a fault. It fails it at once, though: a call
/// that ran out of its time had the cable in, and is a fault wherever the
/// Flipper is by now, because a frozen one is what people unplug.
///
/// Never throws, and nothing waits for it.
Future<void> _reportUnlessUnplugged(
  UsbDevice device,
  FlipperUsbFault fault,
) async {
  final ranOut =
      fault.kind == FlipperUsbFaultKind.timeout ||
      fault.kind == FlipperUsbFaultKind.unanswered;
  if (!ranOut) {
    try {
      if (await _goesAway(device)) {
        Log.info('[USB] the Flipper is gone; $fault');
        return;
      }
    } catch (e) {
      Log.warn('[USB] $fault; whether the cable is out is not known: $e');
      return;
    }
  }
  Log.error('[USB] $fault');
  flipperUsbFaultSink?.call(fault);
}

/// Whether [device] is unplugged by the end of [usbUnplugSettle].
///
/// A device keeps its id until it is unplugged, and a Flipper that restarts gets
/// a new one, so the device list tells. The list alone would miss a cable that
/// is back within the wait, because some phones number their devices from the
/// start again once the port is empty, so Android's word that the device went
/// counts too.
Future<bool> _goesAway(UsbDevice device) async {
  bool isSame(UsbDevice? other) => other?.deviceId == device.deviceId;

  var gone = false;
  final events = UsbSerial.usbEventStream?.listen((event) {
    if (event.event == UsbEvent.ACTION_USB_DETACHED && isSame(event.device)) {
      gone = true;
    }
  });
  try {
    await Future<void>.delayed(usbUnplugSettle);
    // Read before `gone`, which the event may still set while this waits.
    final listed = (await UsbSerial.listDevices()).any(isSame);
    return gone || !listed;
  } finally {
    unawaited(events?.cancel());
  }
}

class AndroidUsbTransport extends Transport {
  final UsbDevice _device;
  final UsbPort _port;
  final Stopwatch _up = Stopwatch()..start();
  StreamSubscription<Uint8List>? _inputSub;

  /// The Flipper left a control request unanswered for all of its time.
  bool _controlTimedOut = false;

  AndroidUsbTransport._(this._device, this._port);

  static Future<AndroidUsbTransport> create(
    AndroidUsbDiscoveredDevice device,
  ) async {
    final usbDevice = device.usbDevice;
    await _ensurePermission(usbDevice);
    final took = Stopwatch()..start();
    var operation = FlipperUsbOperation.open;
    AndroidUsbTransport? transport;
    try {
      final port = await usbDevice.create();
      if (port == null) {
        throw StateError(_permissionDenied);
      }
      final opened = await port.open();
      if (!opened) {
        throw StateError('Failed to open USB port');
      }
      transport = AndroidUsbTransport._(usbDevice, port);
      operation = FlipperUsbOperation.configure;
      took.reset();
      await port.setPortParameters(
        230400,
        UsbPort.DATABITS_8,
        UsbPort.STOPBITS_1,
        UsbPort.PARITY_NONE,
      );
      // The Flipper runs its shell while DTR is up, and usb_serial leaves the
      // line to us since 0.6.0.
      operation = FlipperUsbOperation.dtr;
      took.reset();
      await port.setDTR(true);
      return transport;
    } catch (e) {
      final elapsed = took.elapsed;
      final sentence = _sentence(e);
      if (sentence == _pluginDeviceGone) {
        throw FlipperUsbGoneError(usbDevice.deviceName);
      }
      if (sentence == _pluginPermissionDenied) rethrow;
      // The two thrown in the `try`, where usb_serial answered without an error.
      final refused = e is StateError;
      unawaited(
        _reportUnlessUnplugged(
          usbDevice,
          FlipperUsbFault(
            operation: operation,
            kind: switch (operation) {
              _ when refused => FlipperUsbFaultKind.refused,
              // An open has no limit to run out of: it may have waited for the
              // user to answer usb_serial's own permission request.
              FlipperUsbOperation.open => FlipperUsbFaultKind.error,
              _ => _kindAfter(elapsed, usbControlLimit),
            },
            driver: _driver,
            elapsed: elapsed,
            detail: refused ? null : sentence,
          ),
        ),
      );
      // Open, and nobody holds it yet: nothing else would close it, and the
      // plugin would read from it for the life of the app.
      if (elapsed >= usbControlLimit) transport?._controlTimedOut = true;
      await transport?._release();
      rethrow;
    }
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
      onError: (Object error, StackTrace stackTrace) => _fail(
        error,
        FlipperUsbOperation.read,
        FlipperUsbFaultKind.error,
        _up.elapsed,
        detail: _sentence(error),
      ),
      onDone: () => _fail(
        StateError('USB input stream closed'),
        FlipperUsbOperation.read,
        FlipperUsbFaultKind.ended,
        _up.elapsed,
      ),
    );
  }

  /// Takes the link down for [reason] and reports it, unless it is down or
  /// closing already: a close of ours fails what it interrupts, and that is no
  /// fault.
  void _fail(
    Object reason,
    FlipperUsbOperation operation,
    FlipperUsbFaultKind kind,
    Duration elapsed, {
    String? detail,
    int? writeBytes,
  }) {
    if (!isActive) return;
    onTransportFault(reason);
    _report(operation, kind, elapsed, detail: detail, writeBytes: writeBytes);
  }

  void _report(
    FlipperUsbOperation operation,
    FlipperUsbFaultKind kind,
    Duration elapsed, {
    String? detail,
    int? writeBytes,
  }) {
    unawaited(
      _reportUnlessUnplugged(
        _device,
        FlipperUsbFault(
          operation: operation,
          kind: kind,
          driver: _driver,
          elapsed: elapsed,
          detail: detail,
          writeBytes: writeBytes,
          linkAge: _up.elapsed,
        ),
      ),
    );
  }

  /// Not an error yet: [_reportUnlessUnplugged] says whether it was one.
  @override
  void logFault(String line) => Log.info(line);

  @override
  Future<void> rawWrite(Uint8List bytes) async {
    if (!isActive) {
      throw StateError(transportClosedMessage);
    }
    final FlipperTransportError error;
    final FlipperUsbFaultKind kind;
    String? detail;
    final took = Stopwatch()..start();
    try {
      // The plugin gives up on its own after 2 s plus twice the time the bytes
      // take at the port's baud rate. This one is for a call it never answers,
      // which would block the TX worker forever and with it every queued
      // request.
      await _port.write(bytes).timeout(const Duration(seconds: 10));
      return;
    } on TimeoutException {
      kind = FlipperUsbFaultKind.unanswered;
      error = FlipperTransportError(
        'Android USB write timed out (${bytes.length} bytes); '
        'port presumed dead',
      );
    } catch (e) {
      // The Flipper did not take it all in that time, or the transfer failed,
      // or the Flipper is gone. Some of the bytes may be with it already, so
      // whatever followed on this link would be read as the rest of them.
      kind = _kindAfter(took.elapsed, usbWriteLimit);
      detail = _sentence(e);
      error = FlipperTransportError(
        'Android USB write failed (${bytes.length} bytes): $detail',
      );
    }
    _fail(
      error,
      FlipperUsbOperation.write,
      kind,
      took.elapsed,
      detail: detail,
      writeBytes: bytes.length,
    );
    throw error;
  }

  @override
  Future<void> nudgeCli() async {
    if (!isActive) {
      throw StateError(transportClosedMessage);
    }
    final took = Stopwatch()..start();
    try {
      await _port.setDTR(false);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      took.reset();
      await _port.setDTR(true);
    } catch (e) {
      // Maybe no shell at the other end now, and then nothing sent from here
      // would be answered.
      if (took.elapsed >= usbControlLimit) _controlTimedOut = true;
      final detail = _sentence(e);
      final error = FlipperTransportError(
        'Android USB DTR change failed: $detail',
      );
      _fail(
        error,
        FlipperUsbOperation.dtr,
        _kindAfter(took.elapsed, usbControlLimit),
        took.elapsed,
        detail: detail,
      );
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
  Future<void> doClose() => _release(orderly: true);

  /// Closes the port. Never throws. Runs once: [_fail] and [close] both act
  /// only on an active link.
  ///
  /// [orderly] is a close of a link that worked until now, where a DTR that
  /// will not go down is a failure of its own. After a fault it belongs to that
  /// fault, which is reported already.
  ///
  /// DTR is left alone where the Flipper will not answer: one that is
  /// restarting ([deviceLeaving]), or one that has just let a control request
  /// run out of its time. usb_serial makes that request on Android's main
  /// thread, so waiting for the answer froze the app for five seconds.
  Future<void> _release({bool orderly = false}) async {
    await _inputSub?.cancel();
    _inputSub = null;
    if (!deviceLeaving && !_controlTimedOut) await _lowerDtr(orderly);
    try {
      await _port.close();
    } catch (e) {
      Log.error('[FlipperClient] Android USB close error: $e');
    }
  }

  Future<void> _lowerDtr(bool orderly) async {
    final took = Stopwatch()..start();
    try {
      // Ends the Flipper's shell, or its RPC session, which would otherwise
      // run until the cable is out: since 0.6.0 usb_serial leaves DTR as it is
      // when it closes.
      await _port.setDTR(false);
    } catch (e) {
      Log.info('[USB] DTR not lowered: $e');
      if (orderly) {
        _report(
          FlipperUsbOperation.close,
          _kindAfter(took.elapsed, usbControlLimit),
          took.elapsed,
          detail: _sentence(e),
        );
      }
    }
  }
}
