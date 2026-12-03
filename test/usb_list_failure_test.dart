import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flipperlib/src/transport/usb/android.dart';
import 'package:flipperlib/src/transport/usb/platform.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:universal_ble/universal_ble.dart' as uble;
import 'package:usb_serial/usb_serial.dart';

/// A USB listing that fails must not end the scan before its BLE phase
/// (QUNLEASHED-41): see [FlipperUsbListError].
///
/// Not covered: that the USB presence check keeps a live USB session when
/// the listing fails. Driving it needs an established USB session, which is a
/// transport and an RPC handshake away.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<(FlipperLogLevel, String)> lines;
  late FlipperLogSink? previousSink;
  late FlipperLogLevel previousLevel;

  setUp(() {
    lines = [];
    previousSink = Log.sink;
    previousLevel = Log.level;
    Log.sink = (level, message) => lines.add((level, message));
    Log.level = FlipperLogLevel.info;
    Log.debugResetNotices();
  });

  tearDown(() {
    Log.sink = previousSink;
    Log.level = previousLevel;
  });

  group('AndroidUsbPlatform.loadDevices', () {
    const channel = MethodChannel('usb_serial');
    late List<String> calls;

    // The method name is recorded and checked afterwards, not inside the
    // handler: flutter_test turns anything a mock handler throws, a failed
    // `expect` included, into a PlatformException - the very thing under
    // test, so an assertion there could never fail.
    void answer(Object? Function() reply) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call.method);
            return reply();
          });
    }

    setUp(() => calls = []);

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      expect(calls, ['listDevices']);
    });

    // usb_serial 0.5.2's two failures to list: the engine's code for an
    // exception the plugin did not catch, with the message Sentry recorded
    // for QUNLEASHED-41, and the plugin's own refusal.
    const failures = {'error': _npe, 'UsbSerialPortAdapter': _noList};
    for (final MapEntry(key: code, value: message) in failures.entries) {
      test('$code throws a list error', () async {
        answer(() => throw PlatformException(code: code, message: message));

        await expectLater(
          const AndroidUsbPlatform().loadDevices(),
          throwsA(
            isA<FlipperUsbListError>()
                .having((e) => e.code, 'code', code)
                .having((e) => e.message, 'message', message),
          ),
        );
      });
    }

    // So the translation cannot be "always fail".
    test('a device that lists its USB devices still gets them', () async {
      answer(() => [_flipperJson]);

      final devices = await const AndroidUsbPlatform().loadDevices();

      expect(devices.map((d) => (d.id, d.name, d.link)), [
        (_flipperId, 'Flipper Zero', FlipperLink.usb),
      ]);
    });
  });

  group('a scan', () {
    setUp(() => uble.UniversalBle.setInstance(_PoweredOffPlugin()));

    const noService = FlipperUsbListError('error', _npe);

    FlipperClient clientOver(_Usb usb) {
      final client = FlipperClient.withPlatforms(usb: usb);
      addTearDown(client.dispose);
      return client;
    }

    Future<List<FlipperDevice>> scan(FlipperClient client) =>
        client.refreshDevices(bleTimeout: Duration.zero);

    // The BLE phase's first act is the adapter read, and with no adapter on
    // the host - or the fake's answer where the plugin is asked - it logs the
    // state and returns. Which state depends on the host; that the line is
    // there does not.
    bool reachedBle() =>
        lines.any((l) => l.$2.startsWith('[FlipperClient] BLE adapter state'));

    // USB's own: the BLE phase warns about the host too - Linux CI has no
    // Bluetooth controller and says so.
    List<String> warnings() => [
      for (final l in lines)
        if (l.$1 == FlipperLogLevel.warning && l.$2.startsWith('[USB]')) l.$2,
    ];

    test('whose USB listing fails still reaches its BLE phase', () async {
      final client = clientOver(_Usb((_) => throw noService));

      expect(await scan(client), isEmpty);
      expect(reachedBle(), isTrue);
    });

    // Not `info`: the consumer keeps flipperlib lines only from `warning`
    // up, and nothing else records that the scan ran without USB.
    test('says it listed without USB, at warning, with the cause', () async {
      await scan(clientOver(_Usb((_) => throw noService)));

      expect(warnings(), [
        allOf(contains('cannot list USB devices'), contains('(error)')),
      ]);
    });

    test('says the same failure once, not once per scan', () async {
      final usb = _Usb((_) => throw noService);
      final client = clientOver(usb);

      for (var i = 0; i < 3; i++) {
        await scan(client);
      }

      expect(usb.lists, 3, reason: 'every scan asks again');
      expect(warnings(), hasLength(1));
    });

    // A different code is a different failure, and the first must not hide
    // it - but the set is bounded, so it cannot flood either.
    test('says a different failure too, up to two', () async {
      const codes = ['error', 'UsbSerialPortAdapter', 'third'];
      final client = clientOver(
        _Usb((i) => throw FlipperUsbListError(codes[i], 'cannot list')),
      );

      for (var i = 0; i < codes.length; i++) {
        await scan(client);
      }

      expect(warnings(), [
        contains('(error)'),
        contains('(UsbSerialPortAdapter)'),
      ]);
    });

    // The catch is for a platform that could not ask, not for a bug in one.
    test('still ends on anything else', () async {
      final client = clientOver(_Usb((_) => throw StateError('a bug')));

      await expectLater(scan(client), throwsStateError);
      expect(reachedBle(), isFalse);
    });

    test('lists what a working platform answered', () async {
      final flipper = FlipperDevice(
        id: _flipperId,
        name: 'Flipper Zero',
        link: FlipperLink.usb,
        source: AndroidUsbDiscoveredDevice(UsbDevice.fromJSON(_flipperJson)),
      );
      final client = clientOver(_Usb((_) => [flipper]));

      expect((await scan(client)).map((d) => d.id), [_flipperId]);
      expect(reachedBle(), isTrue);
      expect(warnings(), isEmpty);
    });
  });
}

const _npe =
    "Attempt to invoke virtual method 'java.util.HashMap "
    "android.hardware.usb.UsbManager.getDeviceList()' on a null object "
    'reference';

const _noList = 'Could not get USB device list.';

const _flipperId = '${UsbPlatform.flipperVid}:${UsbPlatform.flipperPid}';

const _flipperJson = {
  'deviceName': '/dev/bus/usb/001/002',
  'vid': UsbPlatform.flipperVid,
  'pid': UsbPlatform.flipperPid,
  'productName': 'Flipper Zero',
  'manufacturerName': 'Flipper Devices Inc.',
  'deviceId': 1002,
  'serialNumber': 'flip_A',
  'interfaceCount': 2,
};

/// A USB platform whose listing is [_answer], given how many came before.
class _Usb extends UsbPlatform {
  _Usb(this._answer);

  final List<FlipperDevice> Function(int call) _answer;
  var lists = 0;

  @override
  Future<List<FlipperDevice>> loadDevices() async => _answer(lists++);

  @override
  Future<Transport> openTransport(UsbDiscoveredDevice device) =>
      throw UnsupportedError('not on this path');
}

/// The plugin with Bluetooth off, and every other call a failure by name -
/// nothing on a scan's path past the adapter read should reach it.
class _PoweredOffPlugin extends uble.UniversalBlePlatform {
  @override
  Future<uble.AvailabilityState> getBluetoothAvailabilityState() async =>
      uble.AvailabilityState.poweredOff;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('not on this path: ${invocation.memberName}');
}
