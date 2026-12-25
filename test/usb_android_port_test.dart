import 'dart:async';

import 'package:flipperlib/src/model/discovered.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flipperlib/src/transport/usb/android.dart';
import 'package:flipperlib/src/transport/usb/platform.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:usb_serial/usb_serial.dart';

/// What the Android transport asks of an open port: DTR, writes that fail, and
/// giving the port back.
///
/// Not covered: what usb_serial's drivers make of the calls. That is Java, and
/// is checked on a phone.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const serial = MethodChannel('usb_serial');
  const port = MethodChannel('usb_port_1');
  const input = EventChannel('usb_port_1/stream');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<String> calls;
  late Map<String, FutureOr<Object?> Function()> answers;
  late MockStreamHandlerEventSink inputSink;

  setUp(() {
    calls = [];
    answers = {'open': () => true, 'close': () => true};
    messenger.setMockMethodCallHandler(
      usbPermissionChannel,
      (_) async => 'granted',
    );
    messenger.setMockMethodCallHandler(serial, (_) async => port.name);
    messenger.setMockMethodCallHandler(port, (call) async {
      final name = call.method == 'setDTR'
          ? 'DTR ${(call.arguments as Map)['value'] == true ? 'up' : 'down'}'
          : call.method;
      calls.add(name);
      return answers[name]?.call();
    });
    messenger.setMockStreamHandler(
      input,
      MockStreamHandler.inline(onListen: (_, sink) => inputSink = sink),
    );
  });

  tearDown(() {
    for (final channel in [usbPermissionChannel, serial, port]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
    messenger.setMockStreamHandler(input, null);
  });

  Never gone() => throw PlatformException(
    code: 'UsbSerialPortAdapter',
    message: 'write failed: Error writing 64 bytes at offset 128',
  );

  Future<Transport> create() => const AndroidUsbPlatform().openTransport(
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

  Future<Transport> connect() async {
    final transport = await create();
    await transport.open();
    calls.clear();
    return transport;
  }

  final bytes = Uint8List(1024);

  test('raises DTR once the port is open', () async {
    await create();

    expect(calls, ['open', 'setPortParameters', 'DTR up']);
  });

  for (final refused in ['setPortParameters', 'DTR up']) {
    test('closes a port that opened and then refused $refused', () async {
      answers[refused] = gone;

      await expectLater(create(), throwsA(isA<PlatformException>()));

      expect(calls.first, 'open');
      expect(calls.skip(calls.indexOf(refused)), [
        refused,
        'DTR down',
        'close',
      ]);
    });
  }

  test('lowers DTR before it closes the port', () async {
    final transport = await connect();

    await transport.close();

    expect(calls, ['DTR down', 'close']);
  });

  test('closes the port when DTR cannot be lowered', () async {
    final transport = await connect();
    answers['DTR down'] = gone;

    await transport.close();

    expect(calls, ['DTR down', 'close']);
  });

  test('a write that fails takes the link down and closes the port', () async {
    final transport = await connect();
    answers['write'] = gone;

    await expectLater(
      transport.write(bytes),
      throwsA(
        isA<FlipperTransportError>().having(
          (e) => e.message,
          'message',
          contains('Error writing 64 bytes at offset 128'),
        ),
      ),
    );
    await pumpEventQueue();

    expect(transport.isClosed, isTrue);
    expect(transport.closeReason, isA<FlipperTransportError>());
    expect(calls, ['write', 'DTR down', 'close']);
  });

  test('what waited behind a failed write is not sent', () async {
    final transport = await connect();
    answers['write'] = gone;

    await Future.wait([
      for (var i = 0; i < 2; i++)
        expectLater(
          transport.write(bytes),
          throwsA(isA<FlipperTransportError>()),
        ),
    ]);

    expect(calls.where((call) => call == 'write'), hasLength(1));
  });

  test('a write our own close cuts off is not a fault', () async {
    final transport = await connect();
    final cut = Completer<Object?>();
    answers['write'] = () => cut.future;
    answers['close'] = () {
      cut.completeError(PlatformException(code: 'UsbSerialPortAdapter'));
      return true;
    };

    final write = expectLater(
      transport.write(bytes),
      throwsA(isA<FlipperTransportError>()),
    );
    await pumpEventQueue();
    await transport.close();
    await write;

    expect(transport.closeReason, isNull);
    expect(calls, ['write', 'DTR down', 'close']);
  });

  // Without a new shell nothing sent afterwards is answered.
  for (final refused in ['DTR down', 'DTR up']) {
    test('a nudge that fails at $refused takes the link down', () async {
      final transport = await connect();
      answers[refused] = gone;

      await expectLater(
        transport.nudgeCli(),
        throwsA(isA<FlipperTransportError>()),
      );
      await pumpEventQueue();

      expect(transport.isClosed, isTrue);
      expect(calls, isNot(contains('write')));
      expect(calls.last, 'close');
    });
  }

  test('a cable pulled out during a write closes the port once', () async {
    final transport = await connect();
    answers['write'] = () {
      inputSink.endOfStream();
      return gone();
    };

    await expectLater(
      transport.write(bytes),
      throwsA(anyOf(isA<FlipperTransportError>(), isA<StateError>())),
    );
    await pumpEventQueue();

    expect(transport.isClosed, isTrue);
    expect(calls, ['write', 'DTR down', 'close']);
  });

  test('a cable that is pulled out closes the port', () async {
    final transport = await connect();

    inputSink.endOfStream();
    await pumpEventQueue();

    expect(transport.isClosed, isTrue);
    expect(calls, ['DTR down', 'close']);
  });
}
