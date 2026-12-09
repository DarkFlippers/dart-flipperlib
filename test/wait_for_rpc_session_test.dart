import 'dart:async';
import 'dart:typed_data';

import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';

/// Waiting for the session to come back, which `storageWriteChunked` does
/// before it restarts an upload the link died under. qUnleashed#615.
///
/// Two faults, one on each side of it:
///
/// - **A link already gone** sends no event, so the wait sat out its whole
///   timeout - and a file manager batch asks once per file: thirty seconds
///   per remaining file after the Flipper went away. It is now answered at
///   once.
/// - **A reconnect** raises `connecting` on its way back, without the
///   `reconnecting` flag of the drop before it, and the wait took that for a
///   terminal disconnect: it answered `false` about 600 ms in, so the upload
///   failed while the reconnect that would have carried it was under way.
///
/// The second is driven through a real session and a real reconnect, because
/// a fake that only raises the final state cannot tell the two apart. The
/// early answer is pinned with a fake as well, where the client's state can be
/// set without a timing race.
void main() {
  // A thirty-second wait and a deadline well inside it: a case fails on the
  // deadline if the wait runs its course.
  const wait = Duration(seconds: 30);
  const answerWithin = Duration(seconds: 5);

  group('through a real reconnect', () {
    test('the wait outlasts the `connecting` of a reconnect', () async {
      final client = _Reconnecting(takes: const Duration(milliseconds: 400));
      await client.connect(_device);

      final restored = await client.runTask(
        FlipperRequestPriority.background,
        () async {
          client.links.first.onTransportFault(
            FlipperTransportError('BLE link lost'),
          );
          await pumpEventQueue();
          return client.waitForRpcSession(wait).timeout(answerWithin);
        },
      );

      expect(restored, isTrue);
      expect(client.links, hasLength(2), reason: 'it did reconnect');
    });

    // What an upload does: it asks the moment its write fails, before the
    // session's recovery has run, so the wait sees the `reconnecting` of the
    // drop as well. The case above asks after it, and sees only `connecting`.
    test(
      'a wait asked before the recovery runs sits through `reconnecting`',
      () async {
        final client = _Reconnecting(takes: const Duration(milliseconds: 400));
        await client.connect(_device);

        final restored = await client.runTask(
          FlipperRequestPriority.background,
          () {
            client.links.first.onTransportFault(
              FlipperTransportError('BLE link lost'),
            );
            return client.waitForRpcSession(wait).timeout(answerWithin);
          },
        );

        expect(restored, isTrue);
        expect(client.links, hasLength(2), reason: 'it did reconnect');
      },
    );

    test('a reconnect that fails still ends the wait early', () async {
      final client = _Reconnecting(fails: true);
      await client.connect(_device);

      final restored = await client.runTask(
        FlipperRequestPriority.background,
        () async {
          client.links.first.onTransportFault(
            FlipperTransportError('BLE link lost'),
          );
          await pumpEventQueue();
          return client.waitForRpcSession(wait).timeout(answerWithin);
        },
      );

      expect(restored, isFalse);
    });

    // What the file manager asks after a file failed: is the Flipper this
    // batch is bound to gone, or on its way back?
    test('the binding says connecting while it reconnects, and neither once '
        'the reconnect has failed', () async {
      final client = _Reconnecting(
        takes: const Duration(milliseconds: 400),
        fails: true,
      );
      await client.connect(_device);

      await client.runTask(FlipperRequestPriority.background, () async {
        client.links.first.onTransportFault(
          FlipperTransportError('BLE link lost'),
        );
        await pumpEventQueue();

        final during = client.bindCurrentSession();
        expect(during.isAlive, isFalse);
        expect(during.isConnecting, isTrue);

        expect(
          await client.waitForRpcSession(wait).timeout(answerWithin),
          isFalse,
        );
        final after = client.bindCurrentSession();
        expect(after.isAlive, isFalse);
        expect(after.isConnecting, isFalse);
      });
    });
  });

  group('the early answer', () {
    test('is given at once when the link is already gone', () async {
      final client = _Settable();

      expect(
        await client.waitForRpcSession(wait).timeout(answerWithin),
        isFalse,
      );
    });

    test('leaves a client that is connecting to the wait', () async {
      final client = _Settable(connecting: true);

      final answer = client.waitForRpcSession(wait);
      await Future<void>.delayed(Duration.zero);
      client.comeBack();

      expect(await answer.timeout(answerWithin), isTrue);
    });

    test('leaves a session whose recovery is queued to the wait', () async {
      final client = _Settable(connected: true);

      final answer = client.waitForRpcSession(wait);
      await Future<void>.delayed(Duration.zero);
      client.comeBack();

      expect(await answer.timeout(answerWithin), isTrue);
    });
  });
}

final _device = FlipperDevice(
  id: 'usb:1',
  name: 'Flipper Test',
  link: FlipperLink.usb,
  source: DesktopUsbDiscoveredDevice('usb:1', 'Flipper Test'),
);

/// A client whose links are [_Link]s: the first opens at once, every later one
/// - the reconnect - after [takes], or fails when [fails] is set.
class _Reconnecting extends FlipperClient {
  _Reconnecting({this.takes = Duration.zero, this.fails = false});

  final Duration takes;
  final bool fails;
  final links = <_Link>[];

  @override
  Future<Transport> openTransport(FlipperDevice device) async {
    if (links.isNotEmpty) {
      await Future<void>.delayed(takes);
      if (fails) throw FlipperTransportError('Flipper did not come back');
    }
    final link = _Link();
    links.add(link);
    return link;
  }
}

/// A client whose state a case sets by hand, for the early answer.
class _Settable extends FlipperClient {
  _Settable({this.connected = false, this.connecting = false});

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
  Transport? get transport => _back ? _Link() : null;

  @override
  Stream<FlipperConnectionState> get connectionStream => _states.stream;

  /// The link is up again and speaking RPC.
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

/// A link that is up, speaks RPC and does nothing.
class _Link extends Transport {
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
