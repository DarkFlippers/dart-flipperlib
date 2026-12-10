// Connecting to an address the caller stored, which is the one BLE id in this
// library that does not come from the plugin (#444).
//
// universal_ble 3.0.0 emits lower-case ids on every native platform; 2.x let
// each platform report its own case, and Android upper-cased MACs while Apple
// reported its peer UUID as the upper-case `uuidString`. The plugin still
// accepts either as input, so the connect succeeds and everything that
// compares afterwards fails: the device cache, and then the transport's
// callback dispatch, which is keyed by the id the transport was built with.
// A link that reports connected and carries nothing.
//
// These drive the real `connectBleAddress` with the plugin replaced through
// `UniversalBle.setInstance` - which is public, and is what makes this
// behavioural rather than a source assertion. No binding and no channel mock:
// the only plugin call on this path is the availability read, and the fake
// answers it.
import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:universal_ble/universal_ble.dart' as uble;

import 'plain_link.dart';

/// The plugin, with the one read this path makes answered and everything else
/// a failure rather than a default - a call that should not happen here should
/// say so by name.
class _PoweredOnPlugin extends uble.UniversalBlePlatform {
  @override
  Future<uble.AvailabilityState> getBluetoothAvailabilityState() async =>
      uble.AvailabilityState.poweredOn;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('not on this path: ${invocation.memberName}');
}

/// The real client with the link stood in for, at `openTransport`: what is
/// handed there is the device the link is opened for.
class _Client extends FlipperClient {
  final List<FlipperDevice> handed = [];

  @override
  Future<Transport> openTransport(FlipperDevice device) async {
    handed.add(device);
    return PlainLink();
  }
}

void main() {
  setUp(() => uble.UniversalBle.setInstance(_PoweredOnPlugin()));

  // The spelling a 2.x build of the host wrote into its store, and the one
  // the plugin reports for the same Flipper today.
  const stored = '80:E1:27:AA:BB:CC';
  const reported = '80:e1:27:aa:bb:cc';

  test('a stored upper-case MAC becomes the id everything else uses', () async {
    final client = _Client();
    addTearDown(client.dispose);

    final device = await client.connectBleAddress(stored, name: 'Flipper Zoe');

    // One object, so one assertion: the link is opened for the device this
    // method built, which it returns, and `_rememberDevice` stores that same
    // instance. The id the link is opened for is the one that matters - it is
    // what the transport registers its callback dispatch under - and finding
    // the live session again is the second case's subject.
    expect(client.handed.single.id, reported);
    expect(device.id, same(client.handed.single.id));
  });

  test('and the same stored spelling finds the live session again', () async {
    // What a remembered device actually does: the store hands out the same
    // string every time, so the second call must swap to the session the
    // first one opened instead of dialling again. That is what the device
    // cache is for, and an uncanonical key misses it silently - every
    // reconnect becomes a cold connect.
    final client = _Client();
    addTearDown(client.dispose);

    final first = await client.connectBleAddress(stored);
    final again = await client.connectBleAddress(stored);
    final reportedOne = await client.connectBleAddress(reported);

    expect(client.handed, hasLength(1), reason: 'a later call dialled again');
    expect(
      identical(again, first),
      isTrue,
      reason: 'the stored spelling did not find the device it just opened',
    );
    expect(
      identical(reportedOne, first),
      isTrue,
      reason: 'the spelling the plugin reports found a different device',
    );
    expect(client.devices, hasLength(1));
  });
}
