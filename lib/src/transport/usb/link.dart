import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import '../../common/log.dart';
import '../../model/connect_error.dart';
import '../../model/discovered.dart';
import '../../model/enums.dart';
import '../transport.dart';
import 'isolate.dart';

abstract class SerialUsbTransportBase extends Transport {
  final Isolate _isolate;
  final ReceivePort _eventPort;
  final Stream<dynamic> _events;
  final SendPort _commandPort;
  final Map<int, Completer<void>> _inFlight = {};
  final Completer<void> _exited = Completer<void>();
  StreamSubscription<dynamic>? _eventSub;
  int _writeSeq = 0;

  SerialUsbTransportBase(
    this._isolate,
    this._eventPort,
    this._events,
    this._commandPort,
  );

  static Future<T> createFor<T extends SerialUsbTransportBase>(
    DesktopUsbDiscoveredDevice device,
    T Function(
      Isolate isolate,
      ReceivePort eventPort,
      Stream<dynamic> events,
      SendPort commandPort,
    )
    build,
  ) async {
    final eventPort = ReceivePort();
    final events = eventPort.asBroadcastStream();
    final boot = Completer<Object>();

    late StreamSubscription<dynamic> bootSub;
    bootSub = events.listen((message) {
      if (boot.isCompleted) return;
      if (message is DesktopUsbReady) {
        boot.complete(message);
      } else if (message is DesktopUsbFault) {
        boot.complete(message);
      }
    });

    final isolate = await Isolate.spawn<DesktopUsbIsolateConfig>(
      desktopUsbIsolateEntry,
      DesktopUsbIsolateConfig(device.portName, eventPort.sendPort),
      errorsAreFatal: false,
      debugName: 'flipper-usb-${device.portName}',
    );

    final result = await boot.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () =>
          const DesktopUsbFault('Timed out opening USB serial port'),
    );
    await bootSub.cancel();

    if (result is DesktopUsbFault) {
      isolate.kill(priority: Isolate.immediate);
      eventPort.close();
      throw StateError(result.message);
    }
    final ready = result as DesktopUsbReady;
    return build(isolate, eventPort, events, ready.commandPort);
  }

  @override
  bool get supportsCli => true;

  @override
  FlipperMode get initialMode => FlipperMode.cli;

  @override
  int get storageChunkSize => 1024;

  @override
  Future<void> open() async {
    _eventSub = _events.listen(_onIsolateMessage);
  }

  void _onIsolateMessage(dynamic message) {
    if (message is DesktopUsbBytes) {
      addBytes(message.bytes);
    } else if (message is DesktopUsbWriteAck) {
      final pending = _inFlight.remove(message.seq);
      if (message.error != null) {
        // A dropped link by its type, as on Android: when the session has moved
        // on by the time this lands, nothing else says that it was one.
        final error = FlipperTransportError(
          'Serial write failed: ${message.error}',
        );
        if (pending != null && !pending.isCompleted) {
          pending.completeError(error);
        }
        onTransportFault(error);
      } else {
        if (pending == null || pending.isCompleted) return;
        pending.complete();
      }
    } else if (message is DesktopUsbFault) {
      Log.error('[FlipperClient] desktop USB fault: ${message.message}');
      onTransportFault(StateError(message.message));
    } else if (message is DesktopUsbExited) {
      if (!_exited.isCompleted) _exited.complete();
      onTransportFault(StateError('USB isolate exited'));
    }
  }

  @override
  Future<void> rawWrite(Uint8List bytes) =>
      _sendAcked((seq) => DesktopUsbWriteRequest(bytes, seq));

  Future<void> _setDtr(bool on) =>
      _sendAcked((seq) => DesktopUsbSetDtr(on, seq));

  /// Sends the command [build] makes for a sequence number, done once the
  /// isolate acknowledges it.
  Future<void> _sendAcked(Object Function(int seq) build) {
    if (!isActive) {
      return Future.error(StateError(transportClosedMessage));
    }
    final seq = _writeSeq++;
    final completer = Completer<void>();
    _inFlight[seq] = completer;
    _commandPort.send(build(seq));
    return completer.future;
  }

  @override
  Future<void> nudgeCli() async {
    if (!isActive) {
      throw StateError(transportClosedMessage);
    }
    // The Flipper ends its shell when DTR drops and starts another when it
    // rises. A byte that lands in between has no shell to read it: older
    // firmware, OFW too, then takes nothing more over this USB link until a
    // replug, and fixed firmware drops it. The pause after the rise lets the
    // Flipper attach the new shell before the Enter. Each change is awaited
    // as done, so a port still busy with a write cannot run them together.
    await _setDtr(false);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await _setDtr(true);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await writeAscii('\r');
  }

  void _failInFlight(Object error) {
    final pending = List<Completer<void>>.from(_inFlight.values);
    _inFlight.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) completer.completeError(error);
    }
  }

  @override
  void onFaultExtra(Object error) {
    _failInFlight(error);
    // Releases the port, which nothing else will. onTransportFault has already
    // set the lifecycle to closed, and close() returns early unless it is
    // active - so after a fault doClose() is unreachable, and doClose() is the
    // only thing that sends DesktopUsbShutdown, which is the only thing that
    // makes the isolate call port.close()/dispose(). Without this a faulted USB
    // link left the COM handle open for the life of the process, the isolate
    // still spinning its read loop, and auto-reconnect opening a second port on
    // the same COM 600 ms later - against a port its own orphan still held.
    //
    // The BLE subclass has always done its equivalent here (_markBleDisconnected
    // and _clearBleCallbacks); USB simply never got one.
    //
    // Fire-and-forget with its own catch, because onFaultExtra is void and must
    // not throw. Not a bare unawaited: the app's guarded() lives above this
    // submodule, so the attribution a failure needs is spelled out here instead
    // of arriving in the log as [uncaught] with nothing naming the operation.
    // _exited is deliberately NOT completed here, and that is the whole fix.
    //
    // _release sends DesktopUsbShutdown and then waits on _exited - bounded at
    // 2 s - before killing the isolate, because the isolate is what actually
    // calls port.close() and port.dispose() when it dequeues that message.
    // Completing _exited here resolved that wait on the next microtask, so the
    // kill landed microseconds after the send and the isolate never got to run
    // shutdown(). Killing a Dart isolate runs no C-level cleanup, so the handle
    // and the sp_port struct leaked to the process - and with the isolate dead,
    // nothing could ever send the message again. Measured over ten runs against
    // a model of the real read loop: the port closed 0/10 times with this
    // completed here, and 10/10 times without.
    //
    // The isolate completes it itself on DesktopUsbExited (see above), and
    // _eventSub is still live at this point - it is cancelled inside _release,
    // after the wait - so that message still arrives. onTimeout is the backstop
    // for an isolate that is already gone or wedged, which is what it was
    // written to be.
    unawaited(
      _release().catchError((Object e) {
        Log.error(
          '[Transport] releasing the USB port after a fault failed: $e',
        );
      }),
    );
  }

  @override
  Future<void> doClose() => _release();

  // Idempotent: reached from doClose on an orderly close and from onFaultExtra
  // on a fault, and after a fault both can run.
  bool _released = false;

  /// Whether the release has run to completion - i.e. the isolate confirmed it
  /// was gone (or the wait timed out) and the kill has happened.
  ///
  /// Exists for the test that pins the thing a source assertion could not see:
  /// that the release *waits* rather than killing the isolate out from under
  /// the port close it just asked for.
  // Visible for the test below; not part of the transport's contract.
  bool get releaseFinished => _releaseFinished;
  bool _releaseFinished = false;

  Future<void> _release() async {
    if (_released) return;
    _released = true;
    // SendPort.send to a dead isolate is a silent no-op, so no guard needed.
    _commandPort.send(const DesktopUsbShutdown());
    await _exited.future.timeout(const Duration(seconds: 2), onTimeout: () {});
    _isolate.kill(priority: Isolate.beforeNextEvent);
    await _eventSub?.cancel();
    _eventSub = null;
    _eventPort.close();
    _failInFlight(StateError(transportClosedMessage));
    _releaseFinished = true;
  }
}
