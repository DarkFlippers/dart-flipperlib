// Waiting for a remembered Flipper to come in range (qUnleashed#529).
//
// The wait is a probe, not a connect: the platform keeps a connect pending,
// and when it completes the link is closed again at once and the host dials
// the address the usual way. These cases drive the real `waitForBleAddress`
// with the plugin replaced through `UniversalBle.setInstance`, so what is
// asserted is what reaches the plugin - which flag, which timeout, and that
// every probe is let go of - rather than what the client meant to send.
import 'dart:async';

import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/session/session.dart';
import 'package:flipperlib/src/transport/ble/platform.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:universal_ble/universal_ble.dart' as uble;

/// One `connect` the plugin was asked for.
typedef _Connect = ({
  String id,
  bool autoConnect,
  Duration? timeout,
  Duration at,
});

/// The plugin, answering only what the wait asks of it. Connects stay
/// pending until a case says the Flipper came in range, as a pending connect
/// does on a phone; everything else is a failure by name.
class _Plugin extends uble.UniversalBlePlatform {
  _Plugin(this.log, this.state);

  final List<String> log;
  uble.AvailabilityState state;
  final connects = <_Connect>[];
  final _clock = Stopwatch()..start();
  var subscriptions = 0;
  var _connected = false;

  late final _power = StreamController<uble.AvailabilityState>.broadcast(
    onListen: () => subscriptions++,
  );

  @override
  Stream<uble.AvailabilityState> get availabilityStream => _power.stream;

  void setPower(uble.AvailabilityState next) {
    state = next;
    _power.add(next);
  }

  /// The pending connect completes, as it does when the Flipper advertises.
  void comeInRange(String id) {
    _connected = true;
    updateConnection(id, true);
  }

  @override
  Future<uble.AvailabilityState> getBluetoothAvailabilityState() async => state;

  @override
  Future<void> connect(
    String deviceId, {
    Duration? connectionTimeout,
    bool autoConnect = false,
    uble.ConnectionPlatformConfig? platformConfig,
  }) async {
    log.add('connect $deviceId');
    connects.add((
      id: deviceId,
      autoConnect: autoConnect,
      timeout: connectionTimeout,
      at: _clock.elapsed,
    ));
  }

  @override
  Future<void> disconnect(String deviceId) async {
    log.add('disconnect $deviceId');
    _connected = false;
    updateConnection(deviceId, false);
  }

  @override
  Future<uble.BleConnectionState> getConnectionState(String deviceId) async =>
      _connected
      ? uble.BleConnectionState.connected
      : uble.BleConnectionState.disconnected;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('not on this path: ${invocation.memberName}');
}

/// A platform that waits the way [pendingConnect] says, and has no links:
/// opening one is recorded and refused, which is all the case that dials
/// needs to see.
class _Platform extends UniversalBlePlatformBase {
  _Platform(this.pendingConnect, this.log);

  @override
  final BlePendingConnect pendingConnect;
  final List<String> log;

  @override
  String get platformLabel => 'test';

  @override
  Future<Transport> openTransport(BleDiscoveredDevice device) async {
    log.add('open ${device.id}');
    throw StateError('no link in this test');
  }
}

const _id = '80:e1:27:aa:bb:cc';

/// Long enough never to be what ends a case: a case that needs one of these
/// to run out passes its own.
const _never = Duration(hours: 1);

Future<void> _until(bool Function() condition, String what) async {
  // A stopwatch and not `DateTime`, which the protobuf export shadows with the
  // firmware's own message of that name.
  final clock = Stopwatch()..start();
  while (!condition()) {
    if (clock.elapsed > const Duration(seconds: 5)) {
      fail('timed out waiting for $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

void main() {
  late List<String> log;
  late _Plugin plugin;

  FlipperClient clientFor(BlePendingConnect pending) {
    final client = FlipperClient.withPlatforms(ble: _Platform(pending, log));
    addTearDown(client.dispose);
    return client;
  }

  setUp(() {
    log = [];
    plugin = _Plugin(log, uble.AvailabilityState.poweredOn);
    uble.UniversalBle.setInstance(plugin);
  });

  group('how each platform waits', () {
    test('Android asks for autoConnect, bounded by the rearm period', () async {
      final wait = clientFor(
        BlePendingConnect.autoConnect,
      ).waitForBleAddress(_id, rearm: const Duration(minutes: 7), gap: _never);
      await _until(() => plugin.connects.isNotEmpty, 'the pending connect');

      expect(plugin.connects.single.autoConnect, isTrue);
      expect(plugin.connects.single.timeout, const Duration(minutes: 7));
      await wait.cancel();
    });

    test('Apple asks for a plain connect: autoConnect there is the system '
        'reconnecting after a drop', () async {
      final wait = clientFor(
        BlePendingConnect.unbounded,
      ).waitForBleAddress(_id, rearm: const Duration(minutes: 7), gap: _never);
      await _until(() => plugin.connects.isNotEmpty, 'the pending connect');

      expect(plugin.connects.single.autoConnect, isFalse);
      expect(plugin.connects.single.timeout, const Duration(minutes: 7));
      await wait.cancel();
    });

    test(
      'Windows and Linux make an attempt, pause, and make another',
      () async {
        const attempt = Duration(milliseconds: 20);
        const gap = Duration(milliseconds: 250);
        final wait = clientFor(BlePendingConnect.poll)
            .waitForBleAddress(_id, rearm: _never, attempt: attempt, gap: gap);
        await _until(() => plugin.connects.length == 2, 'the second attempt');

        final [first, second] = plugin.connects;
        expect(first.autoConnect, isFalse);
        expect(first.timeout, attempt);
        // A lower bound only: the pause is what this asserts, and a loaded
        // machine can only make it longer.
        expect(second.at - first.at, greaterThanOrEqualTo(gap));
        // The attempt that ran out was let go of before the next one.
        expect(log, ['connect $_id', 'disconnect $_id', 'connect $_id']);
        await wait.cancel();
      },
    );

    test('a pending connect that runs out is armed again at once', () async {
      // The gap is an hour, so a second connect inside the case can only be
      // the re-arm and not a retry after a pause.
      final wait = clientFor(BlePendingConnect.autoConnect).waitForBleAddress(
        _id,
        rearm: const Duration(milliseconds: 30),
        gap: _never,
      );
      await _until(() => plugin.connects.length == 2, 'the re-arm');

      expect(log, ['connect $_id', 'disconnect $_id', 'connect $_id']);
      await wait.cancel();
    });
  });

  group('the probe is closed before anything else happens', () {
    test('found: closed, then true, and the host dials', () async {
      final wait = clientFor(BlePendingConnect.autoConnect)
          .waitForBleAddress(_id, rearm: _never, gap: _never);
      await _until(() => plugin.connects.isNotEmpty, 'the pending connect');

      plugin.comeInRange(_id);

      expect(await wait.found, isTrue);
      expect(log, ['connect $_id', 'disconnect $_id']);
    });

    test('cancelled: closed, then false, and nothing is armed again', () async {
      final wait = clientFor(BlePendingConnect.autoConnect)
          .waitForBleAddress(_id, rearm: _never, gap: _never);
      await _until(() => plugin.connects.isNotEmpty, 'the pending connect');

      await wait.cancel();

      expect(await wait.found, isFalse);
      expect(log, ['connect $_id', 'disconnect $_id']);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(plugin.connects, hasLength(1));
    });

    test('a connect to the same Flipper calls the wait off first', () async {
      // Two GATT clients for one device on Android otherwise: the wait's
      // pending connect and the session's. The order is the assertion - the
      // probe is let go of before the session asks for a link.
      final client = clientFor(BlePendingConnect.autoConnect);
      final wait = client.waitForBleAddress(_id, rearm: _never, gap: _never);
      await _until(() => plugin.connects.isNotEmpty, 'the pending connect');

      await expectLater(
        client.connectBleAddress(_id.toUpperCase()),
        throwsStateError,
      );

      expect(await wait.found, isFalse);
      expect(log, ['connect $_id', 'disconnect $_id', 'open $_id']);
    });
  });

  group('the radio', () {
    test('off at the start: nothing is dialled until it comes on', () async {
      plugin.state = uble.AvailabilityState.poweredOff;
      final wait = clientFor(BlePendingConnect.autoConnect)
          .waitForBleAddress(_id, rearm: _never, gap: _never);
      await _until(() => plugin.subscriptions == 1, 'the power watch');
      expect(plugin.connects, isEmpty);

      plugin.setPower(uble.AvailabilityState.poweredOn);
      await _until(() => plugin.connects.isNotEmpty, 'the pending connect');
      await wait.cancel();
    });

    test('switched off while waiting: the pending connect is let go of, and '
        'armed again when it comes back', () async {
      final wait = clientFor(BlePendingConnect.autoConnect)
          .waitForBleAddress(_id, rearm: _never, gap: _never);
      await _until(() => plugin.connects.isNotEmpty, 'the pending connect');

      plugin.setPower(uble.AvailabilityState.poweredOff);
      await _until(
        () => log.contains('disconnect $_id'),
        'the probe being let go of',
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        plugin.connects,
        hasLength(1),
        reason: 'dialled with the radio off',
      );

      plugin.setPower(uble.AvailabilityState.poweredOn);
      await _until(() => plugin.connects.length == 2, 'the second arm');
      await wait.cancel();
    });

    test('`unknown` in passing does not end the pending connect', () async {
      final wait = clientFor(BlePendingConnect.autoConnect)
          .waitForBleAddress(_id, rearm: _never, gap: _never);
      await _until(() => plugin.connects.isNotEmpty, 'the pending connect');

      plugin.setPower(uble.AvailabilityState.unknown);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(log, ['connect $_id']);
      await wait.cancel();
    });

    test('no adapter at all: false, without subscribing to anything', () async {
      // The subscription is a first touch of the bluez backend, which a
      // machine without a controller cannot survive - see
      // `plugin_reach_guard_test.dart`.
      plugin.state = uble.AvailabilityState.unsupported;
      final wait = clientFor(BlePendingConnect.poll)
          .waitForBleAddress(_id, rearm: _never, gap: _never);

      expect(await wait.found, isFalse);
      expect(plugin.connects, isEmpty);
      expect(plugin.subscriptions, 0);
    });
  });

  test('one wait per address, whatever its spelling', () async {
    final client = clientFor(BlePendingConnect.autoConnect);
    final first = client.waitForBleAddress(_id, rearm: _never, gap: _never);
    final second = client.waitForBleAddress(_id.toUpperCase());

    expect(identical(first, second), isTrue);
    await _until(() => plugin.connects.isNotEmpty, 'the pending connect');
    expect(plugin.connects, hasLength(1));
    await first.cancel();
  });

  test('a Flipper the client stopped reconnecting is not waited for', () async {
    // The client gives up on a link that keeps dropping right after it comes
    // up. A host waiting for it again would undo that by the next drop.
    final client = clientFor(BlePendingConnect.autoConnect);
    final device = FlipperDevice(
      id: _id,
      name: 'Flipper Zoe',
      link: FlipperLink.ble,
      source: BleDiscoveredDevice(uble.BleDevice(deviceId: _id, name: 'Zoe')),
    );
    client.onReconnectWithheld(FlipperSession(client, device));

    final wait = client.waitForBleAddress(_id, rearm: _never, gap: _never);

    expect(await wait.found, isFalse);
    expect(plugin.connects, isEmpty);
  });
}
