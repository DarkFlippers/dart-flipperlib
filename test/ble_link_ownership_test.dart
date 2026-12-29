import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/transport/ble/gatt.dart';
import 'package:flipperlib/src/transport/ble/link.dart';
import 'package:flipperlib/src/transport/ble/ops.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ble_fixtures.dart';

/// Which transport may tell the platform to disconnect a Flipper,
/// dart-flipperlib#45.
///
/// A transport that a newer one replaced must not: the platform keeps one link
/// per device, and it is the newer transport's by then. "Newer" was read
/// across all Flippers, so with two of them connected, closing the one that
/// connected first sent nothing. The app showed it as disconnected, and the
/// system kept its link.
void main() {
  test('disconnecting the Flipper that connected first ends its link, and '
      'leaves the other one alone', () async {
    final ops = _Ops();
    final client = _Client(ops);
    await client.connect(_flipper('b'));
    await client.connect(_flipper('a'));

    await client.disconnectDevice('b', link: FlipperLink.ble);

    expect(ops.disconnected, ['b']);
    expect([for (final s in client.sessions) s.device.id], ['a']);
    expect(client.isConnected, isTrue);

    await client.disconnectDevice('a', link: FlipperLink.ble);
    expect(ops.disconnected, ['b', 'a']);
  });

  test('a dial to another Flipper that fails leaves the link in the hands of '
      'the one that is connected', () async {
    final ops = _Ops();
    final connected = await _opened('b', ops);

    ops.failDialsTo.add('a');
    await expectLater(_transport('a', ops).configure(), throwsStateError);
    await connected.close();

    expect(ops.disconnected, ['b']);
  });

  test('a transport replaced by a newer one for the same Flipper leaves the '
      'link to it', () async {
    final ops = _Ops();
    // Not opened, so that its close has nothing to wait for. The next test has
    // one that waits, and is asked a second time.
    final older = _transport('b', ops);
    await older.configure();
    final newer = await _opened('b', ops);

    await older.close();
    expect(ops.disconnected, isEmpty, reason: 'the link is the newer one\'s');
    expect(newer.isActive, isTrue);

    UniversalBleTransportBase.abortPendingConnect('b');
    expect(ops.disconnected, ['b'], reason: 'and an abort still finds it');
    await newer.close();
  });

  // The session of a Flipper whose recovery waited too long in the queue is
  // ended off it, so the queue can come free and dial that Flipper in the
  // middle of the close.
  test('a transport replaced while it closes leaves the link to the newer '
      'one', () async {
    final ops = _Ops();
    final older = await _opened('b', ops);
    final answer = ops.holdState = Completer<void>();
    final closing = older.close();
    await pumpEventQueue();
    ops.holdState = null;
    final newer = await _opened('b', ops);

    answer.complete();
    await closing;

    expect(ops.disconnected, isEmpty);
    ops.drop('b');
    expect(newer.isActive, isFalse, reason: 'the newer one still hears a drop');
  });

  test('a newer dial to the same Flipper that failed leaves the disconnect to '
      'the older one', () async {
    final ops = _Ops();
    final connected = await _opened('b', ops);

    ops.failDialsTo.add('b');
    await expectLater(_transport('b', ops).configure(), throwsStateError);
    await connected.close();

    expect(ops.disconnected, ['b']);
  });

  // The app shows the Flipper as gone either way, so the log is the only place
  // that can say the system may still hold the link. The host keeps warnings
  // in a release, and nothing below them.
  test('a disconnect the platform does not confirm is a warning', () {
    fakeAsync((time) {
      final warnings = <String>[];
      Log.sink = (level, message) {
        if (level == FlipperLogLevel.warning) warnings.add(message);
      };
      addTearDown(() => Log.sink = null);
      final ops = _Ops();
      void openAndClose() {
        unawaited(_opened('b', ops).then((transport) => transport.close()));
        time.elapse(const Duration(seconds: 5));
      }

      openAndClose();
      expect(ops.disconnected, ['b']);
      expect(warnings, isEmpty, reason: 'this one was confirmed');

      ops.reportsDisconnects = false;
      openAndClose();
      expect(ops.disconnected, ['b', 'b']);
      expect(warnings, [contains('disconnect not confirmed')]);
    });
  });

  test('an abort for a Flipper whose link dropped sends nothing', () async {
    final ops = _Ops();
    await _opened('b', ops);

    ops.drop('b');
    UniversalBleTransportBase.abortPendingConnect('b');

    expect(ops.disconnected, isEmpty);
  });

  test('a setup that fails after a newer transport took the link leaves it '
      'alone', () async {
    final ops = _Ops();
    final answer = ops.holdDiscovery = Completer<void>();
    final failed = expectLater(
      _transport('b', ops).configure(),
      throwsStateError,
    );
    await pumpEventQueue();
    ops.holdDiscovery = null;
    await _transport('b', ops).configure();

    answer.completeError(StateError('discovery failed'));

    await failed;
    expect(ops.disconnected, isEmpty);
  });

  test('a setup that fails releases the link, and lets go of it', () async {
    final ops = _Ops();
    final answer = ops.holdDiscovery = Completer<void>();
    final failed = expectLater(
      _transport('b', ops).configure(),
      throwsStateError,
    );
    await pumpEventQueue();

    answer.completeError(StateError('discovery failed'));

    await failed;
    expect(ops.disconnected, ['b']);
    UniversalBleTransportBase.abortPendingConnect('b');
    expect(ops.disconnected, ['b'], reason: 'nobody has the link any more');
  });

  group('a dial still in progress', () {
    test('that is aborted ends, and lets go of the link', () async {
      final ops = _Ops();
      ops.holdDialsTo['b'] = Completer<void>();
      final ended = expectLater(
        _transport('b', ops).configure(),
        throwsA(isA<FlipperTransportError>()),
      );

      UniversalBleTransportBase.abortPendingConnect('b');

      await ended;
      expect(ops.disconnected, ['b']);
      UniversalBleTransportBase.abortPendingConnect('b');
      expect(ops.disconnected, ['b'], reason: 'nobody has the link any more');
    });

    test('is not replaced by a dial to another Flipper', () async {
      final ops = _Ops();
      final answer = ops.holdDialsTo['b'] = Completer<void>();
      final first = _transport('b', ops).configure();
      await _transport('a', ops).configure();

      answer.complete();

      await expectLater(first, completes);
    });

    test('is replaced by a newer dial to the same one', () async {
      final ops = _Ops();
      final answer = ops.holdDialsTo['b'] = Completer<void>();
      final first = _transport('b', ops).configure();
      ops.holdDialsTo.remove('b');
      await _transport('b', ops).configure();

      answer.complete();

      await expectLater(
        first,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('superseded'),
          ),
        ),
      );
      expect(ops.disconnected, isEmpty, reason: 'the link is the newer one\'s');
    });
  });
}

FlipperDevice _flipper(String id) => FlipperDevice(
  id: id,
  name: 'Flipper $id',
  link: FlipperLink.ble,
  source: testFlipperDevice(id),
);

TestBleTransport _transport(String id, _Ops ops) =>
    TestBleTransport(testFlipperDevice(id), ops);

/// A transport for [id] that is connected and has its session open.
Future<TestBleTransport> _opened(String id, _Ops ops) async {
  final transport = _transport(id, ops);
  await transport.configure();
  await transport.open();
  return transport;
}

/// A client whose links are real BLE transports over [ops], made the way a
/// platform makes them.
class _Client extends FlipperClient {
  _Client(this.ops);

  final _Ops ops;

  @override
  Future<Transport> openTransport(FlipperDevice device) async {
    final transport = _transport(device.id, ops);
    await transport.configure();
    return transport;
  }
}

/// Any number of Flippers in range, each answering the whole setup.
///
/// A disconnect is reported to the transport at once, unless
/// [reportsDisconnects] is off: without the report a close waits five seconds
/// for it.
class _Ops implements BleOps {
  /// The ids whose dial fails.
  final failDialsTo = <String>{};

  /// What a dial to an id waits for before it succeeds.
  final holdDialsTo = <String, Completer<void>>{};

  /// What a service discovery waits for, whichever Flipper it is for.
  Completer<void>? holdDiscovery;

  /// What the platform waits for before it says whether a link is up.
  Completer<void>? holdState;

  /// Whether the platform says that a link it was told to disconnect is down.
  bool reportsDisconnects = true;

  /// The ids the platform was told to disconnect, in order.
  final disconnected = <String>[];

  final _up = <String>{};
  void Function(String, bool, String?)? _connectionChange;

  @override
  bool get mtuNeedsDiscovery => false;

  @override
  set onConnectionChange(void Function(String, bool, String?)? cb) =>
      _connectionChange = cb;

  @override
  set onValueChange(void Function(String, String, Uint8List, int?)? cb) {}

  @override
  Future<void> connect(String deviceId) async {
    await holdDialsTo[deviceId]?.future;
    if (failDialsTo.contains(deviceId)) {
      throw StateError('Flipper out of range');
    }
    _up.add(deviceId);
  }

  @override
  Future<void> disconnect(String deviceId) async {
    disconnected.add(deviceId);
    if (reportsDisconnects) drop(deviceId);
  }

  /// The link to [deviceId] ends, whoever ended it.
  void drop(String deviceId) {
    if (_up.remove(deviceId)) _connectionChange?.call(deviceId, false, null);
  }

  @override
  Future<BleConnState?> getConnectionState(String deviceId) async {
    await holdState?.future;
    return _up.contains(deviceId)
        ? BleConnState.connected
        : BleConnState.disconnected;
  }

  @override
  Future<int> requestMtu(String deviceId, int mtu) async => 185;

  @override
  Future<List<BleService>> discoverServices(String deviceId) async {
    await holdDiscovery?.future;
    return [BleService(flipperBleServiceUuid, allFlipperChars())];
  }

  /// 1024 as the overflow credit, and a live session as the rpcStatus.
  @override
  Future<Uint8List> read(
    String deviceId,
    String svcId,
    String charId, {
    Duration? timeout,
  }) async => Uint8List.fromList([0x00, 0x00, 0x04, 0x00]);

  @override
  Future<void> subscribeNotifications(
    String deviceId,
    String svcId,
    String charId, {
    Duration? timeout,
  }) async {}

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
}
