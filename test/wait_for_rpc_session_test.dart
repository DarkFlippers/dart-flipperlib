import 'dart:async';
import 'dart:typed_data';

import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';

/// Waiting for the session to come back, which `storageWriteChunked` and
/// `storageReadChunked` do before they go on with a transfer the link died
/// under. qUnleashed#615.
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
///
/// And a third, with two Flippers: a task bound to the one that is not active
/// asked the facade, which answers for the active one. It heard none of its
/// own Flipper's events and waited out the whole timeout after that Flipper
/// had come back, or after it had gone for good. dart-flipperlib#39.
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

    // Outside a task the wait follows the active session through the facade,
    // whose stream is a different one from the session's own: the two cases
    // above, again, down that path.
    test('outside a task, the wait outlasts a reconnect', () async {
      final client = _Reconnecting(takes: const Duration(milliseconds: 400));
      await client.connect(_device);

      client.links.first.onTransportFault(
        FlipperTransportError('BLE link lost'),
      );
      final restored = await client
          .waitForRpcSession(wait)
          .timeout(answerWithin);

      expect(restored, isTrue);
      expect(client.links, hasLength(2), reason: 'it did reconnect');
    });

    test(
      'outside a task, a reconnect that fails ends the wait early',
      () async {
        final client = _Reconnecting(
          takes: const Duration(milliseconds: 400),
          fails: true,
        );
        await client.connect(_device);

        client.links.first.onTransportFault(
          FlipperTransportError('BLE link lost'),
        );
        final restored = await client
            .waitForRpcSession(wait)
            .timeout(answerWithin);

        expect(restored, isFalse);
      },
    );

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

  // A is bound and B is active. B stays in CLI, so nothing the active session
  // says - its mode, its events - can stand in for A's.
  group('a task bound to the Flipper that is not active', () {
    test('hears its own Flipper come back', () async {
      final client = _TwoFlippers(takes: const Duration(milliseconds: 400));
      final binding = await client.bindAThenActivateB();

      final restored = await binding.run(() {
        client
            .linksOf(_device)
            .first
            .onTransportFault(FlipperTransportError('BLE link lost'));
        return client.waitForRpcSession(wait).timeout(answerWithin);
      });

      expect(restored, isTrue);
      expect(client.linksOf(_device), hasLength(2), reason: 'A reconnected');
      expect(client.connectedDevice, _other, reason: 'B is still in front');
    });

    test('hears its own Flipper\'s reconnect fail', () async {
      final client = _TwoFlippers(
        takes: const Duration(milliseconds: 400),
        fails: true,
      );
      final binding = await client.bindAThenActivateB();

      final restored = await binding.run(() {
        client
            .linksOf(_device)
            .first
            .onTransportFault(FlipperTransportError('BLE link lost'));
        return client.waitForRpcSession(wait).timeout(answerWithin);
      });

      expect(restored, isFalse);
    });

    // The early answer, for a task whose Flipper is already gone while the
    // other one is connected: the facade reads connected, so it used to wait.
    test('is answered at once when its Flipper is already gone', () async {
      final client = _TwoFlippers(fails: true);
      final binding = await client.bindAThenActivateB();

      client
          .linksOf(_device)
          .first
          .onTransportFault(FlipperTransportError('BLE link lost'));
      final retiring = Stopwatch()..start();
      while (client.sessions.length > 1) {
        if (retiring.elapsed > answerWithin) fail('A was never retired');
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      final restored = await binding.run(
        () => client.waitForRpcSession(wait).timeout(answerWithin),
      );

      expect(restored, isFalse);
    });

    // What the wait is for: a read on A, from a task bound to A while B is in
    // front, carried through A's reconnect by the read's own restart.
    // dart-flipperlib#42 on top of #39 - the app's own retries go once this
    // holds.
    test('carries a read on its own Flipper through its reconnect', () async {
      final client = _TwoFlippers(takes: const Duration(milliseconds: 400));
      final binding = await client.bindAThenActivateB();

      final bytes = await binding.run(() {
        client.dropNextRead = true;
        return client.storageReadChunked('/ext/x').timeout(answerWithin);
      });

      expect(bytes, client.file);
      expect(client.reads, [0, 0], reason: 'the lost window, asked again');
      expect(client.linksOf(_device), hasLength(2), reason: 'A reconnected');
      expect(client.connectedDevice, _other, reason: 'B is still in front');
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

final _other = FlipperDevice(
  id: 'usb:2',
  name: 'Flipper Other',
  link: FlipperLink.usb,
  source: DesktopUsbDiscoveredDevice('usb:2', 'Flipper Other'),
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

/// Two Flippers: [_device], A, speaks RPC, and [_other], B, stays in CLI.
/// Each first link opens at once; every later one - A's reconnect - after
/// [takes], or fails when [fails] is set.
///
/// A storage read is answered here with [file], in one frame - unless
/// [dropNextRead] is set, when A's link goes down under it.
class _TwoFlippers extends FlipperClient {
  _TwoFlippers({this.takes = Duration.zero, this.fails = false});

  final Duration takes;
  final bool fails;
  final _links = <String, List<_Link>>{};

  final file = List<int>.generate(3000, (i) => i & 0xff);
  bool dropNextRead = false;

  /// The offset of every read window asked for.
  final reads = <int>[];

  @override
  Future<List<Main>> callRpcFrames(
    Main request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
    void Function(Main frame)? onFrame,
    void Function()? onSent,
    bool retainFrames = true,
    bool interleavable = false,
    bool pipelined = true,
  }) async {
    if (!request.hasStorageReadRequest()) {
      return super.callRpcFrames(
        request,
        timeout: timeout,
        priority: priority,
        onFrame: onFrame,
        onSent: onSent,
        retainFrames: retainFrames,
        interleavable: interleavable,
        pipelined: pipelined,
      );
    }
    reads.add(request.storageReadRequest.offset);
    await Future<void>.delayed(Duration.zero);
    if (dropNextRead) {
      dropNextRead = false;
      final lost = FlipperTransportError('BLE link lost');
      linksOf(_device).last.onTransportFault(lost);
      throw lost;
    }
    onFrame?.call(
      Main()
        ..storageReadResponse = (ReadResponse()
          ..ranged = true
          ..file = (File()..data = file)),
    );
    return const [];
  }

  List<_Link> linksOf(FlipperDevice device) => _links[device.id] ?? const [];

  /// Connects A, binds it, then connects B, which takes the front.
  Future<FlipperSessionBinding> bindAThenActivateB() async {
    await connect(_device);
    final binding = bindCurrentSession();
    await connect(_other);
    return binding;
  }

  @override
  Future<Transport> openTransport(FlipperDevice device) async {
    final held = _links.putIfAbsent(device.id, () => []);
    if (held.isNotEmpty) {
      await Future<void>.delayed(takes);
      if (fails) throw FlipperTransportError('Flipper did not come back');
    }
    final link = _Link(
      device.id == _other.id ? FlipperMode.cli : FlipperMode.rpc,
    );
    held.add(link);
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

/// A link that is up, comes up in [initialMode] - RPC unless said otherwise -
/// and does nothing.
class _Link extends Transport {
  _Link([this.initialMode = FlipperMode.rpc]);

  @override
  bool get supportsCli => false;

  @override
  final FlipperMode initialMode;

  @override
  Future<void> open() async {}

  @override
  Future<void> rawWrite(Uint8List bytes) async {}

  @override
  Future<void> nudgeCli() async {}

  @override
  Future<void> doClose() async {}
}
