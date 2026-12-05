// Waiting for a remembered Flipper to come in range (qUnleashed#529).
//
// The wait is a probe, not a connect: the platform keeps a connect pending,
// and when it completes the link is closed again at once and the host dials
// the address the usual way. These cases drive the real `waitForBleAddress`
// with the plugin replaced through `UniversalBle.setInstance`, so what is
// asserted is what reaches the plugin - which flag, which timeout, and that
// every probe is let go of - rather than what the client meant to send.
import 'dart:async';
import 'dart:typed_data';

import 'package:flipperlib/flipperlib.dart';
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
  final disconnects = <Duration>[];
  final _clock = Stopwatch()..start();
  Duration get now => _clock.elapsed;
  var subscriptions = 0;
  var _connected = false;

  /// Thrown by every connect while set, as a platform refusing one does.
  Object? connectThrows;

  /// Thrown by the next adapter read, once.
  Object? stateThrows;

  /// Holds the next adapter read until completed, once.
  Completer<void>? holdState;

  /// When each adapter read was made, held ones included.
  final stateReads = <Duration>[];

  /// Holds every disconnect while set and until completed.
  Completer<void>? holdDisconnect;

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
  Future<uble.AvailabilityState> getBluetoothAvailabilityState() async {
    stateReads.add(_clock.elapsed);
    final hold = holdState;
    holdState = null;
    if (hold != null) await hold.future;
    final thrown = stateThrows;
    stateThrows = null;
    if (thrown != null) throw thrown;
    return state;
  }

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
    final thrown = connectThrows;
    if (thrown != null) throw thrown;
  }

  @override
  Future<void> disconnect(String deviceId) async {
    log.add('disconnect $deviceId');
    disconnects.add(_clock.elapsed);
    final hold = holdDisconnect;
    if (hold != null) await hold.future;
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

/// A platform that waits the way [pendingConnect] says. Opening a link is
/// recorded, and refused unless [links] is set - which is all the case that
/// dials needs to see.
class _Platform extends UniversalBlePlatformBase {
  _Platform(this.pendingConnect, this.log);

  @override
  final BlePendingConnect pendingConnect;
  final List<String> log;
  var links = false;
  final opened = <_Link>[];

  /// How long each link's close takes.
  var closeTakes = Duration.zero;

  /// What [readAccess] answers instead of reading the plugin, while set: the
  /// Android permission an adapter state cannot show.
  BleAccess? access;

  @override
  Future<BleAccess> readAccess() async => access ?? super.readAccess();

  @override
  String get platformLabel => 'test';

  @override
  Future<Transport> openTransport(BleDiscoveredDevice device) async {
    log.add('open ${device.id}');
    if (!links) throw StateError('no link in this test');
    final link = _Link(closeTakes);
    opened.add(link);
    return link;
  }
}

/// A link that comes up and does nothing until a case drops it.
class _Link extends Transport {
  _Link(this.closeTakes);

  final Duration closeTakes;

  @override
  Future<void> open() async {}

  @override
  Future<void> doClose() => Future<void>.delayed(closeTakes);

  @override
  bool get supportsCli => false;

  @override
  FlipperMode get initialMode => FlipperMode.rpc;

  @override
  Future<void> rawWrite(Uint8List bytes) async {}

  @override
  Future<void> nudgeCli() async {}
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
  late _Platform platform;

  FlipperClient clientFor(BlePendingConnect pending) {
    platform = _Platform(pending, log);
    final client = FlipperClient.withPlatforms(ble: platform);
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

    // Only the rearm period running out is armed again at once. A GATT error
    // or a refused permission retried without a pause is a hot loop.
    // Called off while the failed attempt's probe is still being released:
    // after one race and before the pause. The pause is not to wait out the
    // gap, or a connect that called it off waits out [bleWaitLetGo].
    test('a wait called off between two attempts ends at once', () async {
      plugin.connectThrows = StateError('GATT 133');
      final release = plugin.holdDisconnect = Completer<void>();
      final wait = clientFor(BlePendingConnect.autoConnect)
          .waitForBleAddress(_id, rearm: _never, gap: _never);
      await _until(() => plugin.disconnects.isNotEmpty, 'the release');

      final cancelled = wait.cancel();
      plugin.holdDisconnect = null;
      release.complete();

      await cancelled.timeout(const Duration(seconds: 2));
      expect(await wait.found, isFalse);
    });

    test('a pending connect that fails is tried again after the gap', () async {
      plugin.connectThrows = StateError('GATT 133');
      const gap = Duration(milliseconds: 250);
      final wait = clientFor(BlePendingConnect.autoConnect)
          .waitForBleAddress(_id, rearm: _never, gap: gap);
      await _until(() => plugin.connects.length == 2, 'the retry');

      final [first, second] = plugin.connects;
      // A lower bound only, as above.
      expect(second.at - first.at, greaterThanOrEqualTo(gap));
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
      // And not at once: the dial that follows meets a CoreBluetooth still
      // tearing the probe down otherwise, which is what the session's own
      // reconnect settles for. A lower bound only.
      expect(
        plugin.now - plugin.disconnects.single,
        greaterThanOrEqualTo(FlipperClient.reconnectSettle),
      );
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

    test('says whether it is listening or waiting for the radio', () async {
      plugin.state = uble.AvailabilityState.poweredOff;
      final wait = clientFor(BlePendingConnect.autoConnect)
          .waitForBleAddress(_id, rearm: _never, gap: _never);
      await _until(() => !wait.radioOn.value, 'the radio read as off');
      expect(plugin.connects, isEmpty);

      plugin.setPower(uble.AvailabilityState.poweredOn);
      await _until(() => plugin.connects.isNotEmpty, 'the pending connect');
      expect(wait.radioOn.value, isTrue);

      plugin.setPower(uble.AvailabilityState.poweredOff);
      await _until(() => !wait.radioOn.value, 'the radio going away');
      await wait.cancel();
    });

    test(
      'an adapter that cannot be read is read again after the gap',
      () async {
        plugin.stateThrows = StateError('adapter busy');
        const gap = Duration(milliseconds: 250);
        final wait = clientFor(BlePendingConnect.autoConnect)
            .waitForBleAddress(_id, rearm: _never, gap: gap);

        await _until(
          () => plugin.connects.isNotEmpty,
          'the read after the gap',
        );
        // Not at once: an adapter that keeps throwing would be a hot loop.
        expect(plugin.stateReads[1] - plugin.stateReads[0], greaterThan(gap));
        await wait.cancel();
      },
    );

    // The read goes through the plugin's queue, which can hold it for its
    // ten seconds; a wait called off meanwhile is not to go on and dial.
    test('a wait called off during the adapter read does not dial', () async {
      final read = plugin.holdState = Completer<void>();
      final wait = clientFor(BlePendingConnect.autoConnect)
          .waitForBleAddress(_id, rearm: _never, gap: _never);
      await _until(() => plugin.stateReads.isNotEmpty, 'the read');

      final cancelled = wait.cancel();
      read.complete();
      await cancelled;

      expect(await wait.found, isFalse);
      expect(plugin.connects, isEmpty);
    });

    // Android's adapter state says on with the permission refused, so the
    // wait reads the permission too: without it every pending connect fails
    // while the host says it listens.
    test('a refused permission is said, and not dialled', () async {
      final client = clientFor(BlePendingConnect.autoConnect);
      platform.access = BleAccess.denied;
      final wait = client.waitForBleAddress(
        _id,
        rearm: _never,
        gap: const Duration(milliseconds: 100),
      );
      await _until(() => !wait.radioOn.value, 'the refusal said');
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(plugin.connects, isEmpty, reason: 'read again, still refused');

      platform.access = null;
      await _until(() => plugin.connects.isNotEmpty, 'the read after a grant');
      expect(wait.radioOn.value, isTrue);
      await wait.cancel();
    });

    // CoreBluetooth says `unknown` for a moment at every launch: not a radio
    // the host should call unavailable, and not one to dial either.
    test(
      'an adapter that reads `unknown` is neither unavailable nor dialled',
      () async {
        plugin.state = uble.AvailabilityState.unknown;
        final wait = clientFor(BlePendingConnect.autoConnect)
            .waitForBleAddress(_id, rearm: _never, gap: _never);
        await _until(() => plugin.stateReads.isNotEmpty, 'the read');
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(wait.radioOn.value, isTrue);
        expect(plugin.connects, isEmpty);

        plugin.setPower(uble.AvailabilityState.poweredOn);
        await _until(() => plugin.connects.isNotEmpty, 'the connect once on');
        await wait.cancel();
      },
    );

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

  test(
    'a wait asked for while a cancelled one lets go starts after it',
    () async {
      // Handing back the cancelled one would end the new wait before it began;
      // starting beside it would let the old release call the new connect off.
      final client = clientFor(BlePendingConnect.autoConnect);
      final first = client.waitForBleAddress(_id, rearm: _never, gap: _never);
      await _until(() => plugin.connects.isNotEmpty, 'the first connect');

      final letGo = first.cancel();
      final second = client.waitForBleAddress(_id, rearm: _never, gap: _never);
      await letGo;

      expect(identical(first, second), isFalse);
      expect(await first.found, isFalse);
      await _until(() => plugin.connects.length == 2, 'the second connect');
      expect(log, ['connect $_id', 'disconnect $_id', 'connect $_id']);
      plugin.comeInRange(_id);
      expect(await second.found, isTrue);
    },
  );

  test(
    'a release that hangs holds a connect up for the let-go bound only',
    () async {
      platform = _Platform(BlePendingConnect.autoConnect, log)..links = true;
      final client = FlipperClient.withPlatforms(ble: platform);
      addTearDown(client.dispose);
      final wait = client.waitForBleAddress(_id, rearm: _never, gap: _never);
      await _until(() => plugin.connects.isNotEmpty, 'the pending connect');
      final hung = plugin.holdDisconnect = Completer<void>();
      addTearDown(() {
        plugin.holdDisconnect = null;
        if (!hung.isCompleted) hung.complete();
      });

      final clock = Stopwatch()..start();
      await client.connectBleAddress(_id);

      expect(clock.elapsed, greaterThanOrEqualTo(FlipperClient.bleWaitLetGo));
      expect(
        clock.elapsed,
        lessThan(FlipperClient.bleWaitLetGo + const Duration(seconds: 3)),
      );
      expect(platform.opened, hasLength(1), reason: 'and it went ahead');
      hung.complete();
      expect(await wait.found, isFalse);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'a new wait behind a release that hangs starts after the let-go bound',
    () async {
      // Its host says it waits from the moment it asks, so a wait held
      // behind the old one for as long as the plugin hangs would be a row
      // saying "waiting" with nothing listening.
      final client = clientFor(BlePendingConnect.autoConnect);
      final first = client.waitForBleAddress(_id, rearm: _never, gap: _never);
      await _until(() => plugin.connects.isNotEmpty, 'the pending connect');
      final hung = plugin.holdDisconnect = Completer<void>();
      addTearDown(() {
        plugin.holdDisconnect = null;
        if (!hung.isCompleted) hung.complete();
      });
      final reads = plugin.stateReads.length;

      unawaited(first.cancel());
      final clock = Stopwatch()..start();
      client.waitForBleAddress(_id, rearm: _never, gap: _never);
      while (plugin.stateReads.length == reads &&
          clock.elapsed < const Duration(seconds: 15)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      expect(plugin.stateReads.length, greaterThan(reads));
      expect(clock.elapsed, greaterThanOrEqualTo(FlipperClient.bleWaitLetGo));
      expect(
        clock.elapsed,
        lessThan(FlipperClient.bleWaitLetGo + const Duration(seconds: 3)),
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'a connect calls off a wait asked for while it let go of another',
    () async {
      // The second starts as soon as the first has let go, which is while
      // the connect still waits for it: left alone, it would be a pending
      // connect beside the session's.
      platform = _Platform(BlePendingConnect.autoConnect, log)..links = true;
      final client = FlipperClient.withPlatforms(ble: platform);
      addTearDown(client.dispose);
      final first = client.waitForBleAddress(_id, rearm: _never, gap: _never);
      await _until(() => plugin.connects.isNotEmpty, 'the pending connect');
      final release = plugin.holdDisconnect = Completer<void>();

      final connecting = client.connectBleAddress(_id);
      await _until(() => first.isCancelled, 'the connect calling it off');
      final second = client.waitForBleAddress(_id, rearm: _never, gap: _never);
      plugin.holdDisconnect = null;
      release.complete();
      await connecting;

      expect(await second.found.timeout(const Duration(seconds: 2)), isFalse);
      expect(
        plugin.connects,
        hasLength(1),
        reason: 'the second never reached the platform',
      );
      expect(platform.opened, hasLength(1));
    },
  );

  test('dispose calls every wait off and lets go of its probe', () async {
    platform = _Platform(BlePendingConnect.autoConnect, log);
    final client = FlipperClient.withPlatforms(ble: platform);
    final wait = client.waitForBleAddress(_id, rearm: _never, gap: _never);
    await _until(() => plugin.connects.isNotEmpty, 'the pending connect');

    await client.dispose();

    expect(await wait.found, isFalse);
    expect(log, ['connect $_id', 'disconnect $_id']);
  });

  group('a link that keeps dropping', () {
    // The client gives up on a link that keeps dropping right after it comes
    // up: on the drop after [FlipperClient.maxQuickDropStreak] reconnects. A
    // host waiting for that Flipper again would undo it by the next drop.

    /// Connects, then drops the link as soon as each reconnect brings it back,
    /// until the session stops reconnecting.
    Future<void> dropUntilWithheld(
      FlipperClient client, {
      void Function()? beforeLastDrop,
    }) async {
      platform.links = true;
      await client.connectBleAddress(_id);
      for (var reconnects = 0; ; reconnects++) {
        final link = platform.opened.last;
        final last = reconnects == FlipperClient.maxQuickDropStreak;
        if (last) beforeLastDrop?.call();
        link.onTransportFault(StateError('link dropped'));
        if (last) break;
        await _until(
          () => platform.opened.length == reconnects + 2,
          'reconnect ${reconnects + 1}',
        );
      }
      await _until(() => client.sessions.isEmpty, 'the session to end');
    }

    test('ends a wait for it without dialling', () async {
      final client = clientFor(BlePendingConnect.autoConnect);
      await dropUntilWithheld(client);

      final wait = client.waitForBleAddress(_id, rearm: _never, gap: _never);

      expect(await wait.found, isFalse);
      expect(plugin.connects, isEmpty);
    });

    test('is marked before its session says it is gone', () async {
      // The session reports nothing connected before it has closed the link,
      // and a close can take seconds. A host that waits again on that report
      // must already find the Flipper marked.
      final client = clientFor(BlePendingConnect.autoConnect);
      platform.closeTakes = const Duration(milliseconds: 300);
      final waits = <FlipperBleWait>[];
      var lastDrop = false;
      final sub = client.sessionsStream.listen((now) {
        if (lastDrop &&
            waits.isEmpty &&
            !now.any((s) => s.connected || s.connecting)) {
          waits.add(client.waitForBleAddress(_id, rearm: _never, gap: _never));
        }
      });
      addTearDown(sub.cancel);

      await dropUntilWithheld(client, beforeLastDrop: () => lastDrop = true);

      expect(waits, hasLength(1), reason: 'premise: it waited on the report');
      expect(
        await waits.single.found.timeout(const Duration(seconds: 2)),
        isFalse,
      );
      expect(plugin.connects, isEmpty);
    });

    test('until a connect to it succeeds', () async {
      final client = clientFor(BlePendingConnect.autoConnect);
      await dropUntilWithheld(client);
      await client.connectBleAddress(_id);
      await client.disconnectDevice(_id, link: FlipperLink.ble);

      final wait = client.waitForBleAddress(_id, rearm: _never, gap: _never);

      await _until(() => plugin.connects.isNotEmpty, 'the pending connect');
      await wait.cancel();
    });

    test('a session that stops for another reason does not', () async {
      // Reconnecting switched off is the host's choice, not a verdict on the
      // link.
      final client = clientFor(BlePendingConnect.autoConnect)
        ..autoReconnect = false;
      platform.links = true;
      await client.connectBleAddress(_id);
      platform.opened.single.onTransportFault(StateError('link dropped'));
      await _until(() => client.sessions.isEmpty, 'the session to end');

      final wait = client.waitForBleAddress(_id, rearm: _never, gap: _never);

      await _until(() => plugin.connects.isNotEmpty, 'the pending connect');
      await wait.cancel();
    });
  });
}
