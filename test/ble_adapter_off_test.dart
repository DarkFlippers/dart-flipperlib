import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/transport/ble/platform.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:universal_ble/universal_ble.dart' as uble;

import 'plain_link.dart';

/// A direct connect to an adapter that is still off once the wait for it is
/// over is refused, not dialled (qUnleashed#436): see
/// [FlipperBluetoothOffError].
///
/// The wait here ends because the plugin's stream does, not on the clock:
/// `bleAvailabilityWait` is a constant, and both endings take the same path -
/// out of the wait without `poweredOn`, into the read after it.
void main() {
  test('an adapter still off when the wait is over is not dialled', () async {
    final ble = _Ble([_off, _off]);
    final client = _client(ble, adapterChanges: const Stream.empty());

    await expectLater(
      client.connectBleAddress(_address),
      throwsA(isA<FlipperBluetoothOffError>()),
    );
    expect(client.dialled, isEmpty);
  });

  test('an adapter that comes on during the wait is dialled', () async {
    final ble = _Ble([_off]);
    final client = _client(
      ble,
      adapterChanges: Stream.value(uble.AvailabilityState.poweredOn),
    );

    await client.connectBleAddress(_address);

    expect(client.dialled, hasLength(1));
    expect(ble.reads, 1, reason: 'a wait that ended on poweredOn is enough');
  });

  // What reading again after the wait is for.
  test(
    'an adapter that came on without the stream saying so is dialled',
    () async {
      final client = _client(
        _Ble([_off, uble.AvailabilityState.poweredOn]),
        adapterChanges: const Stream.empty(),
      );

      await client.connectBleAddress(_address);

      expect(client.dialled, hasLength(1));
    },
  );

  // Only `poweredOff` is refused. The connect still reports the rest with the
  // platform's own error, which is what it did for all of them before.
  test('an adapter in any other state is left to the connect', () async {
    final client = _client(
      _Ble([
        uble.AvailabilityState.unauthorized,
        uble.AvailabilityState.unauthorized,
      ]),
      adapterChanges: const Stream.empty(),
    );

    await client.connectBleAddress(_address);

    expect(client.dialled, hasLength(1));
  });

  test('an adapter that cannot be read after the wait is dialled', () async {
    final client = _client(
      _Ble([_off, StateError('the platform did not answer')]),
      adapterChanges: const Stream.empty(),
    );

    await client.connectBleAddress(_address);

    expect(client.dialled, hasLength(1));
  });
}

const _address = '80:e1:26:65:74:53';
const _off = uble.AvailabilityState.poweredOff;

_Client _client(
  BlePlatform ble, {
  required Stream<uble.AvailabilityState> adapterChanges,
}) {
  uble.UniversalBle.setInstance(_Plugin(adapterChanges));
  final client = _Client(ble);
  addTearDown(client.dispose);
  return client;
}

/// The real client with the link stood in for, as
/// `ble_connect_address_test.dart` takes it.
class _Client extends FlipperClient {
  _Client(BlePlatform ble) : super.withPlatforms(ble: ble);

  final List<FlipperDevice> dialled = [];

  @override
  Future<Transport> openTransport(FlipperDevice device) async {
    dialled.add(device);
    return PlainLink();
  }
}

/// A BLE platform whose availability reads answer [_answers] in turn - a
/// state, or something to throw - and every other call a failure by name.
class _Ble implements BlePlatform {
  _Ble(this._answers);

  final List<Object> _answers;
  var reads = 0;

  @override
  Future<uble.AvailabilityState> availabilityState() async {
    final answer = _answers[reads++];
    if (answer is uble.AvailabilityState) return answer;
    throw answer;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('not on this path: ${invocation.memberName}');
}

/// The plugin, for the one thing the wait asks of it: the adapter's changes.
class _Plugin extends uble.UniversalBlePlatform {
  _Plugin(this.availabilityStream);

  @override
  final Stream<uble.AvailabilityState> availabilityStream;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('not on this path: ${invocation.memberName}');
}
