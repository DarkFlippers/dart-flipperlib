import 'dart:async';
import 'dart:typed_data';

import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/transport/ble/gatt.dart';
import 'package:flipperlib/src/transport/ble/link.dart';
import 'package:flipperlib/src/transport/ble/ops.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:universal_ble/universal_ble.dart' as uble;

import 'ble_fixtures.dart';

/// The deadline on an automatic reconnect. dart-flipperlib#41.
///
/// The transport's PIN-entry loop exists for a person typing a PIN: when the
/// link drops during the encrypted setup it dials again, and goes on dialling
/// until the link is back or somebody cancels. An automatic reconnect has
/// nobody to cancel it. A Flipper at the edge of range - the dial succeeds,
/// the link drops in setup, then the Flipper stays away - kept the session
/// `connecting`, and the client's lifecycle chain held, for as long as the app
/// ran: a probe saw `open()` still pending after two hours of fake time and
/// 119 dials.
///
/// Driven through a real session and a real [UniversalBleTransportBase], with
/// a fake [BleOps] under it, because the loop is the transport's and the
/// deadline is the session's: a fake on either side would stand in for the
/// half that has to meet the other. The deadline's own bookkeeping is driven
/// over plain links, and the abort's own cases over a transport alone.
void main() {
  late List<String> warnings;
  late List<String> errors;

  setUp(() {
    warnings = [];
    errors = [];
    Log.sink = (level, message) {
      if (level == FlipperLogLevel.warning) warnings.add(message);
      if (level == FlipperLogLevel.error) errors.add(message);
    };
  });

  tearDown(() => Log.sink = null);

  group('an automatic reconnect caught in the PIN-entry loop', () {
    test('ends at its deadline, and the session with it', () async {
      final ops = _Ops(pairingRead: _PairingRead.drops);
      final client = _Client(ops)
        ..reconnectTimeout = const Duration(seconds: 1);
      await client.connect(_device);

      client.first!.onTransportFault(FlipperTransportError('BLE link lost'));
      await _until(() => ops.dials > 0, 'the loop never started dialling');

      await _until(
        () => client.sessions.isEmpty,
        'the reconnect is still running past its deadline',
      );
      expect(client.isConnecting, isFalse);
      expect(
        warnings,
        contains(contains('did not finish within 1s; giving up')),
      );
      // Not "BLE connect aborted", which is what the abort leaves and what a
      // user's cancel says.
      expect(
        errors,
        contains(
          '[FlipperClient] reconnect failed: '
          'Reconnect to Flipper did not finish within 1s',
        ),
      );

      final dials = ops.dials;
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(ops.dials, dials, reason: 'and it stopped dialling');
    });

    // The abort reaches a connect in flight. One that passes while the
    // platform is still getting ready to dial finds nothing to abort, and the
    // transport it then hands over would start a loop of its own.
    test('ends when the deadline passed before the dial began', () async {
      final ops = _Ops(pairingRead: _PairingRead.drops);
      final client = _Client(
        ops,
        beforeDial: const Duration(milliseconds: 1500),
      )..reconnectTimeout = const Duration(seconds: 1);
      await client.connect(_device);

      client.first!.onTransportFault(FlipperTransportError('BLE link lost'));

      await _until(
        () => client.sessions.isEmpty,
        'the reconnect is still running past its deadline',
      );
      expect(ops.pairingReads, 0, reason: 'its transport was never opened');
    });

    // An abort during the steps after the loop's own dial - here a discovery
    // that takes longer than the deadline - fired the guard of a setup attempt
    // that had already failed. The loop then started the next attempt under a
    // guard of its own, which nothing fired, and waited for a PIN.
    test('ends when the deadline passes during its redial', () async {
      final ops = _Ops(
        pairingRead: _PairingRead.dropsOnce,
        reachable: true,
        rediscoveryTakes: const Duration(milliseconds: 1500),
      );
      final client = _Client(ops)
        ..reconnectTimeout = const Duration(seconds: 1);
      await client.connect(_device);

      client.first!.onTransportFault(FlipperTransportError('BLE link lost'));

      await _until(
        () => client.sessions.isEmpty,
        'the PIN-entry loop is waiting for a PIN past the deadline',
      );
      expect(ops.dials, 1, reason: 'the redial did happen');
    });
  });

  group('an automatic reconnect at the end of its setup', () {
    // Past the PIN-entry loop the abort can only send a disconnect, and a
    // platform that has not reported it yet leaves the link looking up. The
    // session committed it: a reconnect the log had just given up on, which a
    // transfer waiting on it took as its link back, and lost again to the
    // abort's own disconnect.
    test('is not committed when the deadline passed during it', () async {
      final ops = _Ops(
        pairingRead: _PairingRead.answers,
        reachable: true,
        rpcStatusSubscribeTakes: const Duration(milliseconds: 1500),
      );
      final client = _Client(ops)
        ..reconnectTimeout = const Duration(seconds: 1);
      await client.connect(_device);

      client.first!.onTransportFault(FlipperTransportError('BLE link lost'));
      final restored = await client.waitForRpcSession(
        const Duration(seconds: 10),
      );

      expect(restored, isFalse);
      expect(client.isConnected, isFalse);
      expect(
        ops.disconnectsWhenSubscribed,
        1,
        reason: 'the abort was sent while the setup ran',
      );
      await _until(() => client.sessions.isEmpty, 'the session did not end');
      expect(
        errors,
        contains(
          '[FlipperClient] reconnect failed: '
          'Reconnect to Flipper did not finish within 1s',
        ),
      );
    });
  });

  group('a reconnect that did not run out of time', () {
    // The deadline belongs to one attempt. Left running after it, it fired
    // during the next reconnect of the same session - a second drop soon
    // after the first is what a Flipper at the edge of range does - logged a
    // deadline that had not passed, and aborted that reconnect.
    test('leaves its deadline behind when it succeeds', () async {
      final client = _PlainClient([
        const _Open(),
        const _Open(),
        const _Open(takes: Duration(milliseconds: 1200)),
      ])..reconnectTimeout = const Duration(milliseconds: 1500);
      await client.connect(_device);

      client.links[0].onTransportFault(FlipperTransportError('BLE link lost'));
      await _until(
        () => client.links.length == 2 && client.isConnected,
        'the first reconnect failed',
      );
      client.links[1].onTransportFault(FlipperTransportError('BLE link lost'));
      await _until(
        () => client.links.length == 3 && client.isConnected,
        'the second reconnect failed',
      );

      expect(warnings, isNot(contains(contains('giving up'))));
    });

    // A failure the deadline did not cause keeps its own name. Its cleanup
    // can outlast the deadline - closing a link waits for the platform to say
    // it is down - and the deadline firing then took the failure over.
    test(
      'keeps its own error when its cleanup outlasts the deadline',
      () async {
        final client = _PlainClient([
          const _Open(),
          _Open(
            openFails: StateError('Peer removed pairing information'),
            closeTakes: const Duration(milliseconds: 1500),
          ),
        ])..reconnectTimeout = const Duration(seconds: 1);
        await client.connect(_device);

        client.links[0].onTransportFault(
          FlipperTransportError('BLE link lost'),
        );
        await _until(
          () => client.sessions.isEmpty,
          'the reconnect did not end',
        );

        expect(
          errors,
          contains(
            '[FlipperClient] reconnect failed: '
            'Bad state: Peer removed pairing information',
          ),
        );
        expect(warnings, isNot(contains(contains('giving up'))));
      },
    );
  });

  group('a connect somebody started', () {
    // The other half of the rule. The loop is right for a person at a PIN
    // prompt, and that person has a Cancel: a deadline here would dismiss the
    // prompt under them.
    test('has no deadline, and still ends on a cancel', () async {
      final ops = _Ops(pairingRead: _PairingRead.drops);
      // Long enough that the dialling starts first, and short enough to be
      // well past when the case looks.
      final client = _Client(ops, firstIsBle: true)
        ..reconnectTimeout = const Duration(milliseconds: 800);

      final connecting = client.connect(_device);
      await _until(() => ops.dials > 0, 'the loop never started dialling');
      await Future<void>.delayed(const Duration(milliseconds: 1500));

      expect(client.isConnecting, isTrue, reason: 'still waiting for a PIN');
      expect(warnings, isNot(contains(contains('giving up'))));

      await client.disconnectDevice('dev', link: FlipperLink.ble);
      await expectLater(
        connecting.timeout(const Duration(seconds: 5)),
        throwsA(isA<FlipperTransportError>()),
      );
    });
  });

  group('the abort', () {
    // A setup step on a link that is up and not answering. The disconnect the
    // abort sends would wake it once the platform reported the link down; a
    // platform that never does left the step waiting out a five-minute pairing
    // timeout, and then retrying it.
    test('wakes a setup step the platform never answers', () async {
      final ops = _Ops(pairingRead: _PairingRead.hangs);
      final transport = TestBleTransport(testFlipperDevice(), ops);
      addTearDown(transport.close);
      await transport.configureConnected('dev');

      final opening = transport.open();
      await _until(() => ops.pairingReads > 0, 'the setup never reached it');
      UniversalBleTransportBase.abortPendingConnect('dev');

      await expectLater(
        opening.timeout(const Duration(seconds: 5)),
        throwsA(isA<FlipperTransportError>()),
      );
    });

    // The connection owner is whichever transport took the platform link
    // last, so while one session is still waiting to dial it can be the other
    // Flipper's live link. An abort for the first used to disconnect that one.
    //
    // The other Flipper's id is the shape Apple platforms give, upper case,
    // and the abort names it the way a session does, in canonical form: the
    // check has to compare the canonical ids, or the control below finds
    // nothing.
    test('leaves another Flipper\'s link alone', () async {
      const appleId = 'A1B2C3D4-0000-4000-8000-00000000000B';
      final ops = _Ops(pairingRead: _PairingRead.answers);
      final other = TestBleTransport(
        BleDiscoveredDevice(uble.BleDevice(deviceId: appleId, name: 'B')),
        ops,
      );
      addTearDown(other.close);
      await other.configureConnected(canonicalBleDeviceId(appleId));
      await other.open();

      UniversalBleTransportBase.abortPendingConnect('dev');
      expect(ops.disconnects, 0);

      // The control: the same call for its own device does reach it, so the
      // zero above is the device check and not an abort that reaches nothing.
      UniversalBleTransportBase.abortPendingConnect(
        canonicalBleDeviceId(appleId),
      );
      expect(ops.disconnects, 1);
    });
  });
}

final _device = FlipperDevice(
  id: 'dev',
  name: 'Flipper',
  link: FlipperLink.ble,
  source: testFlipperDevice(),
);

Future<void> _until(bool Function() condition, String failure) async {
  final waited = Stopwatch()..start();
  while (!condition()) {
    if (waited.elapsed > const Duration(seconds: 10)) fail(failure);
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

enum _PairingRead {
  /// The link drops under it, which sends `open()` into the PIN-entry loop.
  drops,

  /// Never answers, and the link never reports a drop.
  hangs,

  /// The link drops under the first, and every later one never answers.
  dropsOnce,

  /// Answers, so the setup completes.
  answers,
}

/// A Flipper that answers discovery, then does what [pairingRead] says at its
/// reads, and stays out of reach for every dial - unless [reachable], when a
/// dial brings the link up.
///
/// The link's state is what [getConnectionState] reports: up from the start
/// when [reachable], down after a drop or a disconnect. A disconnect is not
/// reported to the transport: the platform is taking its time over it.
class _Ops implements BleOps {
  _Ops({
    required this.pairingRead,
    this.reachable = false,
    this.rediscoveryTakes = Duration.zero,
    this.rpcStatusSubscribeTakes = Duration.zero,
  }) : _linkUp = reachable;

  final _PairingRead pairingRead;
  final bool reachable;

  /// How long a discovery after the first pairing read takes: the PIN-entry
  /// loop's own, after its redial.
  final Duration rediscoveryTakes;

  /// How long the rpcStatus subscribe at the end of the setup takes.
  final Duration rpcStatusSubscribeTakes;

  /// The disconnects sent by the time that subscribe ended: the abort's,
  /// which is sent while the setup is still running, and not the teardown's.
  int? disconnectsWhenSubscribed;

  bool _linkUp;

  void Function(String, bool, String?)? _connectionChange;

  int dials = 0;
  int pairingReads = 0;
  int disconnects = 0;

  @override
  bool get mtuNeedsDiscovery => false;

  @override
  set onConnectionChange(void Function(String, bool, String?)? cb) =>
      _connectionChange = cb;

  @override
  set onValueChange(void Function(String, String, Uint8List, int?)? cb) {}

  @override
  Future<void> connect(String deviceId) async {
    dials++;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    if (!reachable) throw StateError('Flipper out of range');
    _linkUp = true;
  }

  @override
  Future<BleConnState?> getConnectionState(String deviceId) async =>
      _linkUp ? BleConnState.connected : BleConnState.disconnected;

  @override
  Future<int> requestMtu(String deviceId, int mtu) async => 185;

  @override
  Future<List<BleService>> discoverServices(String deviceId) async {
    if (pairingReads > 0) await Future<void>.delayed(rediscoveryTakes);
    return [BleService(flipperBleServiceUuid, allFlipperChars())];
  }

  @override
  Future<Uint8List> read(
    String deviceId,
    String svcId,
    String charId, {
    Duration? timeout,
  }) {
    pairingReads++;
    switch (pairingRead) {
      case _PairingRead.drops:
        return _drop(deviceId);
      case _PairingRead.dropsOnce:
        if (pairingReads == 1) return _drop(deviceId);
        return Completer<Uint8List>().future;
      case _PairingRead.hangs:
        return Completer<Uint8List>().future;
      case _PairingRead.answers:
        return Future.value(Uint8List.fromList([0x00, 0x04]));
    }
  }

  Future<Uint8List> _drop(String deviceId) {
    _linkUp = false;
    Timer.run(() => _connectionChange?.call(deviceId, false, null));
    return Completer<Uint8List>().future;
  }

  @override
  Future<void> subscribeNotifications(
    String deviceId,
    String svcId,
    String charId, {
    Duration? timeout,
  }) async {
    if (charId.toLowerCase() == UniversalBleTransportBase.rpcStatusCharUuid) {
      await Future<void>.delayed(rpcStatusSubscribeTakes);
      disconnectsWhenSubscribed = disconnects;
    }
  }

  @override
  Future<void> subscribeIndications(
    String deviceId,
    String svcId,
    String charId, {
    Duration? timeout,
  }) async {}

  @override
  Future<void> write(
    String deviceId,
    String svcId,
    String charId,
    Uint8List data, {
    bool withoutResponse = false,
  }) async {}

  @override
  Future<void> disconnect(String deviceId) async {
    disconnects++;
    _linkUp = false;
  }
}

/// A client whose first link is [first], a plain one that is up at once -
/// unless [firstIsBle] - and whose every later link is a real BLE transport
/// over [ops], handed over [beforeDial] after it was asked for.
class _Client extends FlipperClient {
  _Client(this.ops, {this.firstIsBle = false, this.beforeDial = Duration.zero});

  final _Ops ops;
  final bool firstIsBle;
  final Duration beforeDial;
  _Link? first;

  @override
  Future<Transport> openTransport(FlipperDevice device) async {
    if (first == null && !firstIsBle) return first = _Link();
    await Future<void>.delayed(beforeDial);
    final transport = TestBleTransport(testFlipperDevice(), ops);
    await transport.configureConnected('dev');
    return transport;
  }
}

/// One link a [_PlainClient] hands over: after [takes], failing to open with
/// [openFails] if set, and taking [closeTakes] to close.
class _Open {
  const _Open({
    this.takes = Duration.zero,
    this.openFails,
    this.closeTakes = Duration.zero,
  });

  final Duration takes;
  final Object? openFails;
  final Duration closeTakes;
}

/// A client whose links are plain ones, handed over as [plan] says, one entry
/// per link asked for - the user's connect first, then each reconnect.
class _PlainClient extends FlipperClient {
  _PlainClient(this.plan);

  final List<_Open> plan;
  final links = <_Link>[];

  @override
  Future<Transport> openTransport(FlipperDevice device) async {
    final step = plan[links.length];
    final link = _Link(step);
    links.add(link);
    await Future<void>.delayed(step.takes);
    return link;
  }
}

/// A link that is up, speaks RPC and does nothing - unless [step] says
/// otherwise.
class _Link extends Transport {
  _Link([this.step = const _Open()]);

  final _Open step;

  @override
  bool get supportsCli => false;

  @override
  FlipperMode get initialMode => FlipperMode.rpc;

  @override
  Future<void> open() async {
    final fails = step.openFails;
    if (fails != null) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      throw fails;
    }
  }

  @override
  Future<void> rawWrite(Uint8List bytes) async {}

  @override
  Future<void> nudgeCli() async {}

  @override
  Future<void> doClose() => Future<void>.delayed(step.closeTakes);
}
