import 'package:flipperlib/flipperlib.dart'
    show FlipperClient, FlipperUsbOpenUnansweredError;
import 'package:flipperlib/src/model/connect_error.dart';
import 'package:flipperlib/src/model/discovered.dart';
import 'package:flipperlib/src/transport/usb/android.dart';
import 'package:flipperlib/src/transport/usb/platform.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:usb_serial/usb_serial.dart';

/// The Android USB open asks flipperlib's own plugin for permission before
/// usb_serial opens the port. See `UsbPermissionGate.kt` for why
/// usb_serial's own request is not enough: with the app running, Android's
/// `Open <app>?` dialog grants the permission without answering it.
///
/// Not covered: the native side - that it answers `granted` once
/// `UsbManager.hasPermission` turns true, whichever dialog granted it. There
/// is no Android test harness in this repository; that half is checked on a
/// phone.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const serial = MethodChannel('usb_serial');
  const port = MethodChannel('usb_port_1');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<String> calls;
  late Map<Object?, Object?> asked;

  // Recorded and checked afterwards, not asserted inside the handlers:
  // flutter_test turns anything a mock handler throws into a
  // PlatformException - which is one of the answers under test - except a
  // MissingPluginException, which reaches the caller as itself.
  void permission(Object? Function() reply) {
    messenger.setMockMethodCallHandler(usbPermissionChannel, (call) async {
      calls.add('gate:${call.method}');
      asked = call.arguments as Map<Object?, Object?>;
      return reply();
    });
  }

  setUp(() {
    calls = [];
    asked = {};
    messenger.setMockMethodCallHandler(serial, (call) async {
      calls.add('usb_serial:${call.method}');
      return port.name;
    });
    messenger.setMockMethodCallHandler(port, (call) async {
      calls.add('port:${call.method}');
      return call.method == 'open' ? true : null;
    });
  });

  tearDown(() {
    for (final channel in [usbPermissionChannel, serial, port]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  Future<Object> open() => const AndroidUsbPlatform().openTransport(
    AndroidUsbDiscoveredDevice(
      UsbDevice(
        '/dev/bus/usb/001/002',
        UsbPlatform.flipperVid,
        UsbPlatform.flipperPid,
        'Flipper',
        null,
        2,
        null,
        2,
      ),
    ),
  );

  test('asks for permission first, then lets usb_serial open', () async {
    permission(() => 'granted');

    await open();

    expect(calls.take(2), ['gate:ensurePermission', 'usb_serial:create']);
    expect(asked['deviceName'], '/dev/bus/usb/001/002');
    // Past the session's own deadline, so the session is what gives up.
    expect(
      asked['timeoutMs'],
      greaterThan(FlipperClient.usbOpenTimeout.inMilliseconds),
    );
  });

  test('a refusal is reported without usb_serial asking again', () async {
    permission(() => 'denied');

    await expectLater(
      open(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'USB permission denied or port unavailable',
        ),
      ),
    );
    expect(calls, ['gate:ensurePermission']);
  });

  test('no answer is reported without usb_serial asking again', () async {
    permission(() => 'unanswered');

    await expectLater(open(), throwsA(isA<FlipperUsbOpenUnansweredError>()));
    expect(calls, ['gate:ensurePermission']);
  });

  test('a device the gate cannot find ends the open', () async {
    permission(() => 'gone');

    await expectLater(open(), throwsA(isA<FlipperUsbGoneError>()));

    expect(calls, ['gate:ensurePermission']);
  });

  test('a gate that fails falls back to usb_serial asking', () async {
    permission(() => throw PlatformException(code: 'boom'));

    await open();

    expect(calls.take(2), ['gate:ensurePermission', 'usb_serial:create']);
  });

  test('a gate that is not there falls back to usb_serial asking', () async {
    permission(() => throw MissingPluginException());

    await open();

    expect(calls.take(2), ['gate:ensurePermission', 'usb_serial:create']);
  });

  test('an answer the gate does not give falls back to usb_serial', () async {
    permission(() => 'maybe');

    await open();

    expect(calls.take(2), ['gate:ensurePermission', 'usb_serial:create']);
  });

  // The engine is going away: there is nothing left to open the port for.
  test('a gate torn down with its engine ends the open', () async {
    permission(() => throw PlatformException(code: 'detached'));

    await expectLater(open(), throwsA(isA<PlatformException>()));
    expect(calls, ['gate:ensurePermission']);
  });
}
