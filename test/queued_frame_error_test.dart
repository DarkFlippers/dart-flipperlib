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

  @override
  Future<Transport> openTransport(FlipperDevice device) async => _link;
}

/// Up, in RPC mode, and silent. The write numbered [hold], counted from 0,
/// waits for [gate], which holds the worker on that frame as a slow link
/// would.
class _Link extends Transport {
  _Link({this.hold});

  final int? hold;
  final gate = Completer<void>();

  /// The frames handed to the link so far, a held one included.
  var writes = 0;

  @override
  bool get supportsCli => false;

  @override
  FlipperMode get initialMode => FlipperMode.rpc;

  @override
  Future<void> open() async {}

  @override
  Future<void> rawWrite(Uint8List bytes) async {
    if (writes++ == hold) await gate.future;
  }

  @override
  Future<void> nudgeCli() async {}

  @override
  Future<void> doClose() async {}
}

final _device = FlipperDevice(
  id: 'usb:1',
  name: 'Flipper Test',
  link: FlipperLink.usb,
  source: DesktopUsbDiscoveredDevice('usb:1', 'Flipper Test'),
);

Main _write({required bool hasNext}) => Main(
  hasNext: hasNext,
  storageWriteRequest: WriteRequest()
    ..path = '/ext/nfc/assets/mf_classic_dict_user.nfc'
    ..ensureFile().data = const [1, 2, 3],
);

final _sentAndUnanswered = allOf(
  isA<TimeoutException>(),
  isNot(isA<FlipperUnsentTimeoutException>()),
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
      timeout: const Duration(milliseconds: 100),
    );
    final upload = session.callRpcFramesMulti(
      (send) => send(_write(hasNext: false)),
      timeout: const Duration(milliseconds: 50),
    );

    await expectLater(
      upload,
      throwsA(
        isA<FlipperUnsentTimeoutException>().having(
          client.isLinkDropError,
          'a link drop - so an upload restarted for it',
          isFalse,
        ),
      ),
    );
    // Had the frame gone out, its answer would time out as well - after it
    // was sent, not in the queue, which is the case here.
    expect(link.writes, 1, reason: 'only the request holding the worker');

    await expectLater(held, throwsA(_sentAndUnanswered));
    await session.teardownLocked('test over');
  });

  test('a request says whether it was sent before its time ran out', () async {
    final client = _Client(_Link());
    final session = FlipperSession(client, _device);
    await session.establishLocked();

    // An upload that has begun keeps every other request in the queue.
    final upload = session.callRpcFramesMulti((send) async {
      await send(_write(hasNext: true));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await send(_write(hasNext: false));
    }, timeout: const Duration(milliseconds: 150));
    await pumpEventQueue();
    Future<void> ask() => session.callRpcFrames(
      Main(systemPingRequest: PingRequest()),
      timeout: const Duration(milliseconds: 50),
    );

    await expectLater(ask(), throwsA(isA<FlipperUnsentTimeoutException>()));
    // Both of its frames went out, and no answer came.
    await expectLater(upload, throwsA(_sentAndUnanswered));
    await expectLater(ask(), throwsA(_sentAndUnanswered));
    await session.teardownLocked('test over');
  });

  // Part of it may have reached the Flipper, so it must not be asked again as
  // if nothing had.
  test('a request whose write hangs was not left unsent', () async {
    final link = _Link(hold: 0);
    final session = FlipperSession(_Client(link), _device);
    await session.establishLocked();

    await expectLater(
      session.callRpcFrames(
        Main(systemPingRequest: PingRequest()),
        timeout: const Duration(milliseconds: 50),
      ),
      throwsA(_sentAndUnanswered),
    );
    expect(link.writes, 1);

    link.gate.complete();
    await session.teardownLocked('test over');
  });

  test('nor was an upload whose first write hangs', () async {
    final link = _Link(hold: 0);
    final session = FlipperSession(_Client(link), _device);
    await session.establishLocked();

    final upload = session.callRpcFramesMulti(
      (send) => Future.wait([
        send(_write(hasNext: true)),
        send(_write(hasNext: false)),
      ], eagerError: true),
      timeout: const Duration(milliseconds: 50),
    );

    await expectLater(upload, throwsA(_sentAndUnanswered));
    expect(link.writes, 1, reason: 'the other frame never left the queue');

    link.gate.complete();
    await session.teardownLocked('test over');
  });

  // The Flipper has the first frame, so the upload is not one it never saw,
  // though the last frame is still in the queue.
  test('an upload that times out halfway was not left unsent', () async {
    final link = _Link(hold: 1);
    final session = FlipperSession(_Client(link), _device);
    await session.establishLocked();

    final upload = session.callRpcFramesMulti((send) async {
      await send(_write(hasNext: true));
      await Future.wait([
        send(_write(hasNext: true)),
        send(_write(hasNext: false)),
      ], eagerError: true);
    }, timeout: const Duration(milliseconds: 50));

    await expectLater(upload, throwsA(_sentAndUnanswered));
    expect(link.writes, 2, reason: 'the last frame never left the queue');

    link.gate.complete();
    await session.teardownLocked('test over');
  });

  test('a frame still queued when the link drops fails with the link\'s own '
      'error, so it is restarted as a drop', () async {
    // The upload's first frame goes out; the second is held on the wire and
    // the third waits behind it in the queue when the link goes.
    final link = _Link(hold: 1);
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

    // The link's error, with the frame on the wire named after it.
    await expectLater(
      upload,
      throwsA(
        isA<FlipperTransportError>()
            .having(
              (e) => e.message,
              'message',
              startsWith('${drop.message}; active'),
            )
            .having(client.isLinkDropError, 'a link drop', isTrue),
      ),
    );
    // Failed with the command when the link went, inside the reconnect: the
    // teardown after a reconnect that fails would fail it with the same
    // error, but not before the reconnect's settle is over.
    expect(session.isConnecting, isTrue);

    // Lets the frame on the wire finish, and ends the session: the reconnect
    // then gives up after its settle rather than open the link again.
    link.gate.complete();
    await session.teardownLocked('test over');
  });
}
