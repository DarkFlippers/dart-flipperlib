import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../common/log.dart';
import '../model/connect_error.dart';
import '../model/enums.dart';

/// Awaits [pending] for at most [limit], and does not leak the port if the
/// open lands afterwards.
///
/// A function rather than inline at the one call site so a test can hand this
/// a `Completer` and a short [limit] and watch both halves of the contract.
/// Through `FlipperSession.establishLocked` it would have to wait out
/// `FlipperClient.usbOpenTimeout`, which is a constant.
///
/// The late-arrival close is the half worth a test. A platform that answers
/// after the deadline hands back a *live* transport nobody is holding, and on
/// desktop that is an exclusively-opened serial port - so dropping the future
/// would strand the port for the life of the process and make the next
/// attempt fail with "access is denied", which reads as a different fault
/// entirely.
///
/// [describe] names what was being opened, for the error only. A callback so
/// the string is not built on the path that does not throw.
Future<Transport> openWithin(
  Future<Transport> pending,
  Duration limit,
  String Function() describe,
) {
  return pending.timeout(
    limit,
    onTimeout: () {
      pending.then(
        (transport) {
          Log.warn(
            '[FlipperClient] USB open answered after '
            '${limit.inSeconds}s; closing the port nobody holds',
          );
          return transport.close();
        },
        // The open failing after the deadline is the ordinary case, and
        // this future has no other listener - so swallowing here is what
        // keeps it off the zone, not an error being dropped.
        onError: (Object _, StackTrace _) {},
      ).ignore();
      throw FlipperUsbOpenUnansweredError(describe(), limit);
    },
  );
}

class FlipperTransportError implements Exception {
  final String message;

  FlipperTransportError(this.message);

  @override
  String toString() => message;
}

// Logical transport lifecycle (the byte pipe), distinct from the BLE platform
// link state `BleLinkState` one layer down: `active` means writes/reads are
// allowed, regardless of how the underlying link is being established or torn
// down. Invariant across the layers: once this reaches `closed` the BLE
// subclass is always `BleLinkState.disconnected` (onTransportFault ->
// onFaultExtra -> _markBleDisconnected), so `isActive` and a live platform link
// never disagree.
enum TransportLifecycle { active, closing, closed }

// One buffered transport write. Settles exactly once.
class TransportPendingWrite {
  final Uint8List bytes;
  final Completer<void> _completer = Completer<void>();

  TransportPendingWrite(this.bytes);

  Future<void> get future => _completer.future;

  void complete() {
    if (!_completer.isCompleted) _completer.complete();
  }

  void fail(Object error) {
    if (!_completer.isCompleted) _completer.completeError(error);
  }
}

// Byte transport (BLE / USB serial). Writes are serialized: rawWrite never
// runs concurrently. An unexpected death goes through onTransportFault exactly
// once: pending writes fail, bytesStream closes without an error event, and
// closeReason keeps the diagnosis. close() is the orderly path and never
// throws.
abstract class Transport {
  static const int bleChunkSize = 512;

  final _bytesCtrl = StreamController<List<int>>.broadcast();
  final List<TransportPendingWrite> _writeQueue = [];
  bool _writePumpRunning = false;
  TransportLifecycle _lifecycle = TransportLifecycle.active;
  Object? _closeReason;

  Stream<List<int>> get bytesStream => _bytesCtrl.stream;

  bool get isClosed => _lifecycle == TransportLifecycle.closed;

  bool get isActive => _lifecycle == TransportLifecycle.active;

  Object? get closeReason => _closeReason;

  /// The device was told to restart and is going away, so a close must not
  /// wait for it to answer anything. Read by the Android USB transport, whose
  /// close would otherwise send it a control request.
  bool deviceLeaving = false;

  void addBytes(List<int> bytes) {
    if (!isActive || _bytesCtrl.isClosed) return;
    _bytesCtrl.add(bytes);
  }

  bool get supportsCli;

  FlipperMode get initialMode;

  int get storageChunkSize => bleChunkSize;

  int get maxWriteBatchSize => bleChunkSize;

  Future<void> open();

  Future<void> write(Uint8List bytes) {
    if (!isActive) {
      return Future.error(StateError(transportClosedMessage));
    }
    final pending = TransportPendingWrite(bytes);
    _writeQueue.add(pending);
    _startWritePump();
    return pending.future;
  }

  void _startWritePump() {
    if (_writePumpRunning) return;
    _writePumpRunning = true;
    unawaited(_runWritePump());
  }

  Future<void> _runWritePump() async {
    while (_writeQueue.isNotEmpty) {
      final pending = _writeQueue.removeAt(0);
      if (!isActive) {
        pending.fail(StateError(transportClosedMessage));
        continue;
      }
      try {
        await rawWrite(pending.bytes);
        pending.complete();
      } catch (error) {
        pending.fail(error);
      }
    }
    _writePumpRunning = false;
  }

  /// Sends [bytes]. One that cannot be sent on a transport still active must
  /// take the link down - [onTransportFault] - before it throws: the session
  /// reports a failed write as a link that dropped
  /// (`FlipperClient.isLinkDropError`), and a caller told so waits for the
  /// drop to follow.
  Future<void> rawWrite(Uint8List bytes);

  Future<void> writeAscii(String text) =>
      write(Uint8List.fromList(ascii.encode(text)));

  Future<void> nudgeCli();

  void _failPendingWrites(Object error) {
    while (_writeQueue.isNotEmpty) {
      _writeQueue.removeAt(0).fail(error);
    }
  }

  void onTransportFault(Object reason) {
    if (_lifecycle == TransportLifecycle.closed) return;
    _lifecycle = TransportLifecycle.closed;
    _closeReason = reason;
    logFault('[Transport] fault: $reason');
    _failPendingWrites(reason);
    onFaultExtra(reason);
    if (!_bytesCtrl.isClosed) {
      unawaited(_bytesCtrl.close());
    }
  }

  /// Logs [line], which says that this link failed. As an error, because most
  /// transports cannot tell a fault from a device that was taken away.
  void logFault(String line) => Log.error(line);

  // Releases platform resources and wakes internal waiters after a fault.
  // Must not throw.
  void onFaultExtra(Object error) {}

  Future<void> close() async {
    if (_lifecycle != TransportLifecycle.active) return;
    _lifecycle = TransportLifecycle.closing;
    _failPendingWrites(StateError(transportClosedMessage));
    try {
      await doClose();
    } catch (e) {
      Log.error('[Transport] doClose error: $e');
    }
    _lifecycle = TransportLifecycle.closed;
    if (!_bytesCtrl.isClosed) {
      await _bytesCtrl.close();
    }
  }

  Future<void> doClose();
}

// Completes a one-shot wake-up signal if it is armed and not already fired.
// Shared by the client and the BLE transport, which both juggle several
// `Completer<void>?` signals (queue, scan-phase, budget, rpc-active, disconnect,
// setup-guard) with identical fire semantics.
void fireOnce(Completer<void>? signal) {
  if (signal != null && !signal.isCompleted) signal.complete();
}
