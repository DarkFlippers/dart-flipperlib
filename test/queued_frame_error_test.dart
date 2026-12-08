import 'dart:async';
import 'dart:typed_data';

import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/session/session.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';

/// What a multi-frame command's body is told when a frame it queued is taken
/// out of the queue before it went out.
///
/// The body awaits each frame's send and rethrows what it gets, so that is
/// the error the caller of `callRpcFramesMulti` sees - and `storageWriteChunked`
/// decides by `isLinkDropError` whether to restart the upload. These run a
/// real `FlipperSession` over a transport that answers nothing: the queue,
/// the worker and the timeout are the library's own.
///
/// A frame pulled out of the queue used to fail with a sentence of this
/// library's own, `Request dropped: <reason>`, which `isLinkDropError` took
/// for a drop whatever the reason. So a Flipper that stopped answering read
/// as a link that went: the upload restarted into the session still waiting
/// on it, and a host took the Flipper for gone while it was there.
/// qUnleashed#593.
class _Client extends FlipperClient {
  _Client(this._link);

  final Transport _link;
  var _opened = 0;

  /// The first open is the link; a reconnect after it finds nothing.
  @override
  Future<Transport> openTransport(FlipperDevice device) async {
    if (_opened++ > 0) throw StateError('No Flipper to reconnect to');
    return _link;
  }

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> awaitRadioSettled() async {}
}

/// Up, in RPC mode, and silent. Every write after the first [freeWrites]
/// waits for [gate], which holds the worker on that frame as a slow link
/// would.
class _Link extends Transport {
  _Link({this.freeWrites = 1 << 30});

  final int freeWrites;
  final gate = Completer<void>();
  var _writes = 0;

  /// The frames handed to the link so far, the one [gate] holds included.
  int get writes => _writes;

  @override
  bool get supportsCli => false;

  @override
  FlipperMode get initialMode => FlipperMode.rpc;

  @override
  Future<void> open() async {}

  @override
  Future<void> rawWrite(Uint8List bytes) async {
    if (_writes++ >= freeWrites) await gate.future;
  }

  @override
  Future<void> nudgeCli() async {}

  @override
  Future<void> doClose() async {}
}

class _UsbSource extends UsbDiscoveredDevice {
  @override
  String get id => 'usb:1';

  @override
  String get name => 'Flipper Test';
}

final _device = FlipperDevice(
  id: 'usb:1',
  name: 'Flipper Test',
  link: FlipperLink.usb,
  source: _UsbSource(),
);

Main _write({required bool hasNext}) => Main(
  hasNext: hasNext,
  storageWriteRequest: WriteRequest()
    ..path = '/ext/nfc/assets/mf_classic_dict_user.nfc'
    ..ensureFile().data = const [1, 2, 3],
);

void main() {
  test('a frame that times out waiting to go out fails as a timeout, not as '
      'a link that dropped', () async {
    final link = _Link();
    final client = _Client(link);
    final session = FlipperSession(client, _device);
    await session.establishLocked();

    // Sent and never answered: it parks the worker on its answer, as a
    // command the firmware is still busy with does, so nothing after it
    // goes out.
    final held = session.callRpcFrames(
      Main(systemPingRequest: PingRequest()),
      pipelined: false,
      timeout: const Duration(milliseconds: 300),
    );
    final upload = session.callRpcFramesMulti(
      (send) => send(_write(hasNext: false)),
      timeout: const Duration(milliseconds: 50),
    );

    Object? failure;
    try {
      await upload;
    } catch (error) {
      failure = error;
    }
    // Had the frame gone out, its answer would time out as well - after it
    // was sent, not in the queue, which is the case here.
    expect(link.writes, 1, reason: 'only the request holding the worker');
    expect(failure, isA<TimeoutException>());
    expect(
      client.isLinkDropError(failure!),
      isFalse,
      reason: 'the link never went, so an upload is not restarted for it',
    );

    await expectLater(held, throwsA(isA<TimeoutException>()));
    await session.teardownLocked('test over');
  });

  test('a frame still queued when the link drops fails with the link\'s own '
      'error, so it is restarted as a drop', () async {
    // The upload's first frame goes out; the second is held on the wire and
    // the third waits behind it in the queue when the link goes.
    final link = _Link(freeWrites: 1);
    final client = _Client(link);
    final session = FlipperSession(client, _device);
    await session.establishLocked();

    final upload = session.callRpcFramesMulti((send) async {
      await send(_write(hasNext: true));
      await Future.wait([
        send(_write(hasNext: true)),
        send(_write(hasNext: false)),
      ], eagerError: true);
    });
    await pumpEventQueue();
    expect(link.writes, 2, reason: 'the first frame sent, the second held');

    final drop = FlipperTransportError('BLE link lost');
    link.onTransportFault(drop);

    Object? failure;
    try {
      await upload;
    } catch (error) {
      failure = error;
    }
    // The link's error, with the frame on the wire named after it.
    expect(
      failure,
      isA<FlipperTransportError>().having(
        (e) => e.message,
        'message',
        startsWith('${drop.message}; active'),
      ),
    );
    expect(client.isLinkDropError(failure!), isTrue);
    // Failed with the command when the link went, inside the reconnect: the
    // teardown after a reconnect that fails would fail it with the same
    // error, but not before the settle is over.
    expect(session.isConnecting, isTrue);

    // Lets the frame on the wire finish, and the reconnect fail and end the
    // session, so that nothing outlives the test.
    link.gate.complete();
    await Future<void>.delayed(
      FlipperClient.reconnectSettle + const Duration(milliseconds: 100),
    );
  });
}
