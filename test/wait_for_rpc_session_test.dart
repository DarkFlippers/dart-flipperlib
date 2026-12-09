import 'dart:async';
import 'dart:typed_data';

import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';

/// Waiting for the session to come back, which `storageWriteChunked` does
/// before it restarts an upload the link died under.
///
/// The wait ends early on a terminal disconnect - but only one it *hears*. A
/// link that was already gone when the wait began sends no event, so the wait
/// sat out its whole timeout, and a file manager batch asks once per file:
/// thirty seconds per remaining file after the Flipper went away. qUnleashed#615.
///
/// The two cases that must still wait are the ones the early answer could
/// swallow: a session still reading connected while its fault recovery is
/// queued, and one reconnecting. Each is driven to come back, so an early
/// `false` fails it rather than looking like an ordinary timeout.
class _Flipper extends FlipperClient {
  _Flipper({this.connected = false, this.connecting = false});

  bool connected;
  bool connecting;
  bool _back = false;

  final _states = StreamController<FlipperConnectionState>.broadcast();

  @override
  bool get isConnected => connected;

  @override
  bool get isConnecting => connecting;

  @override
  FlipperMode get mode => _back ? FlipperMode.rpc : FlipperMode.disconnected;

  @override
  Transport? get transport => _back ? _LiveTransport() : null;

  @override
  Stream<FlipperConnectionState> get connectionStream => _states.stream;

  /// The link is up again and speaking RPC, as the reconnect leaves it.
  void comeBack() {
    _back = true;
    connected = true;
    connecting = false;
    _states.add(
      const FlipperConnectionState(
        mode: FlipperMode.rpc,
        device: null,
        connected: true,
      ),
    );
  }
}

class _LiveTransport extends Transport {
  @override
  bool get supportsCli => false;

  @override
  FlipperMode get initialMode => FlipperMode.rpc;

  @override
  Future<void> open() async {}

  @override
  Future<void> rawWrite(Uint8List bytes) async {}

  @override
  Future<void> nudgeCli() async {}

  @override
  Future<void> doClose() async {}
}

void main() {
  // A thirty-second wait and a one-second deadline on the answer: the case
  // fails on the deadline if the wait runs its course.
  const wait = Duration(seconds: 30);
  const answerWithin = Duration(seconds: 1);

  test('a link that is already gone is answered at once', () async {
    final client = _Flipper();

    expect(await client.waitForRpcSession(wait).timeout(answerWithin), isFalse);
  });

  test('a reconnect in progress is still waited for', () async {
    final client = _Flipper(connecting: true);

    final answer = client.waitForRpcSession(wait);
    await Future<void>.delayed(Duration.zero);
    client.comeBack();

    expect(await answer.timeout(answerWithin), isTrue);
  });

  test(
    'a session whose recovery is still queued is still waited for',
    () async {
      final client = _Flipper(connected: true);

      final answer = client.waitForRpcSession(wait);
      await Future<void>.delayed(Duration.zero);
      client.comeBack();

      expect(await answer.timeout(answerWithin), isTrue);
    },
  );
}
