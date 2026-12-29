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
    final older = await _opened('b', ops);
    final newer = await _opened('b', ops);

    await older.close();
    expect(ops.disconnected, isEmpty, reason: 'the link is the newer one\'s');
    expect(newer.isActive, isTrue);

    UniversalBleTransportBase.abortPendingConnect('b');
    expect(ops.disconnected, ['b'], reason: 'and an abort still finds it');
    await newer.close();
  });

  test('a newer dial to the same Flipper that failed hands the link '
      'back', () async {
    final ops = _Ops();
    final connected = await _opened('b', ops);

    ops.failDialsTo.add('b');
    await expectLater(_transport('b', ops).configure(), throwsStateError);
    await connected.close();

    expect(ops.disconnected, ['b']);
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
    final first = _transport('b', ops).configure();
    // Listened to before it fails, or the failure is an unhandled one.
    final failed = expectLater(first, throwsStateError);
    await pumpEventQueue();
    ops.holdDiscovery = null;
    await _transport('b', ops).configure();

    answer.completeError(StateError('discovery failed'));

    await failed;
    expect(ops.disconnected, isEmpty);
  });

  group('a dial still in progress', () {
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

BleDiscoveredDevice _discovered(String id) =>
    BleDiscoveredDevice(uble.BleDevice(deviceId: id, name: 'Flipper $id'));

FlipperDevice _flipper(String id) => FlipperDevice(
  id: id,
  name: 'Flipper $id',
  link: FlipperLink.ble,
  source: _discovered(id),
);

TestBleTransport _transport(String id, _Ops ops) =>
    TestBleTransport(_discovered(id), ops);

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
/// A disconnect is reported to the transport at once, as a platform does, or
/// every close would wait out its confirmation.
class _Ops implements BleOps {
  /// The ids whose dial fails.
  final failDialsTo = <String>{};

  /// What a dial to an id waits for before it succeeds.
  final holdDialsTo = <String, Completer<void>>{};

  /// What a service discovery waits for, whichever Flipper it is for.
  Completer<void>? holdDiscovery;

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
    drop(deviceId);
  }

  /// The link to [deviceId] ends, whoever ended it.
  void drop(String deviceId) {
    if (_up.remove(deviceId)) _connectionChange?.call(deviceId, false, null);
  }

  @override
  Future<BleConnState?> getConnectionState(String deviceId) async =>
      _up.contains(deviceId)
      ? BleConnState.connected
      : BleConnState.disconnected;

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
