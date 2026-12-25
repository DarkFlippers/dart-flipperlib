import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/session/session.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flipperlib/src/transport/usb/android.dart';
import 'package:flipperlib/src/transport/usb/platform.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:usb_serial/usb_serial.dart';

/// The real client, with the Android transport on whatever runs the test.
class _Client extends FlipperClient {
  @override
  Future<Transport> openTransport(FlipperDevice device) =>
      const AndroidUsbPlatform().openTransport(
        device.source as AndroidUsbDiscoveredDevice,
      );
}

final _source = AndroidUsbDiscoveredDevice(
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
);

/// What the Android transport asks of an open port: DTR, writes that fail,
/// giving the port back, and which failures are reported.
///
/// Not covered: what usb_serial's drivers make of the calls. That is Java, and
/// is checked on a phone.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const serial = MethodChannel('usb_serial');
  const port = MethodChannel('usb_port_1');
  const input = EventChannel('usb_port_1/stream');
  const events = EventChannel('usb_serial/usb_events');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<String> calls;
  late Map<String, FutureOr<Object?> Function()> answers;
  late MockStreamHandlerEventSink inputSink;
  late MockStreamHandlerEventSink eventSink;
  late List<int> attached;

  final settle = usbUnplugSettle;

  /// Waits longer than a report waits to be made.
  Future<void> reportsMade() => Future<void>.delayed(usbUnplugSettle * 2);

  setUp(() {
    usbUnplugSettle = const Duration(milliseconds: 50);
    calls = [];
    answers = {'open': () => true, 'close': () => true};
    attached = [2];
    messenger.setMockMethodCallHandler(
      usbPermissionChannel,
      (_) async => 'granted',
    );
    messenger.setMockMethodCallHandler(serial, (call) async {
      if (call.method != 'listDevices') {
        return await answers['create']?.call() ?? port.name;
      }
      await answers['listDevices']?.call();
      return [
        for (final id in attached)
          {'deviceName': '/dev/bus/usb/001/00$id', 'deviceId': id},
      ];
    });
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
    messenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(onListen: (_, sink) => eventSink = sink),
    );
  });

  tearDown(() async {
    // Or a report of this test is made during the next one.
    await reportsMade();
    usbUnplugSettle = settle;
    for (final channel in [usbPermissionChannel, serial, port]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
    messenger.setMockStreamHandler(input, null);
    messenger.setMockStreamHandler(events, null);
    flipperUsbFaultSink = null;
    Log.sink = null;
  });

  Never gone() => throw PlatformException(
    code: 'UsbSerialPortAdapter',
    message: 'write failed: Error writing 64 bytes at offset 128',
  );

  Never notListed() => throw PlatformException(
    code: 'UsbSerialPortAdapter',
    message: 'No such device',
  );

  Future<Transport> create() =>
      const AndroidUsbPlatform().openTransport(_source);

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

  test('a nudge drops DTR, raises it, and then sends the Enter', () async {
    final transport = await connect();

    await transport.nudgeCli();

    expect(calls, ['DTR down', 'DTR up', 'write']);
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

  group('a failure is reported', () {
    late List<FlipperUsbFault> faults;
    late List<(FlipperLogLevel, String)> lines;

    setUp(() {
      faults = [];
      lines = [];
      flipperUsbFaultSink = faults.add;
      Log.sink = (level, message) => lines.add((level, message));
    });

    Iterable<String> kept() => [
      for (final (level, line) in lines)
        if (level.index >= FlipperLogLevel.warning.index) line,
    ];

    Future<void> through(Future<void> Function() body) async {
      await body();
      await reportsMade();
    }

    Future<void> failedWrite() async {
      final transport = await connect();
      await expectLater(
        transport.write(bytes),
        throwsA(isA<FlipperTransportError>()),
      );
    }

    for (final (step, operation) in [
      ('create', FlipperUsbOperation.open),
      ('open', FlipperUsbOperation.open),
      ('setPortParameters', FlipperUsbOperation.configure),
      ('DTR up', FlipperUsbOperation.dtr),
    ]) {
      test('when connecting fails at $step', () async {
        answers[step] = gone;
        // Fails too, and is the same failure.
        answers['DTR down'] = gone;

        await through(
          () => expectLater(create(), throwsA(isA<PlatformException>())),
        );

        final fault = faults.single;
        expect(fault.operation, operation);
        expect(fault.kind, FlipperUsbFaultKind.error);
        expect(fault.detail, contains('Error writing 64 bytes'));
        expect(fault.linkAge, isNull);
        expect(kept(), [contains('[USB] ${operation.name} failed (error')]);
      });
    }

    test('when the port will not open and says no more', () async {
      answers['open'] = () => false;

      await through(() => expectLater(create(), throwsA(isA<StateError>())));

      expect(faults.single.operation, FlipperUsbOperation.open);
      expect(faults.single.kind, FlipperUsbFaultKind.refused);
      expect(faults.single.detail, isNull);
    });

    test('with the time of the call that failed, not of all before', () async {
      answers['open'] = () {
        sleep(const Duration(milliseconds: 300));
        return true;
      };
      answers['setPortParameters'] = gone;

      await through(() => expectLater(create(), throwsA(anything)));

      expect(
        faults.single.elapsed,
        lessThan(const Duration(milliseconds: 300)),
      );
    });

    test('with the size of a write, and what the driver said of it', () async {
      answers['write'] = gone;

      await through(failedWrite);

      final fault = faults.single;
      expect(fault.operation, FlipperUsbOperation.write);
      expect(fault.kind, FlipperUsbFaultKind.error);
      expect(fault.driver, 'usb_serial CdcAcm');
      expect(fault.writeBytes, bytes.length);
      expect(fault.detail, contains('Error writing 64 bytes at offset 128'));
      expect(fault.linkAge, isNotNull);
      expect(kept(), [
        allOf(
          startsWith('[USB] write failed (error, usb_serial CdcAcm, 1024 '),
          endsWith('Error writing 64 bytes at offset 128'),
        ),
      ]);
    });

    test('as a timeout when the write ran out of its time', () async {
      answers['write'] = () {
        sleep(const Duration(seconds: 2));
        return gone();
      };

      await through(failedWrite);

      expect(faults.single.kind, FlipperUsbFaultKind.timeout);
      expect(faults.single.elapsed, greaterThan(const Duration(seconds: 1)));
    });

    // The driver has five seconds for these, and an open has no limit.
    for (final (step, kind) in [
      ('open', FlipperUsbFaultKind.error),
      ('setPortParameters', FlipperUsbFaultKind.timeout),
    ]) {
      test('as ${kind.name} when $step fails after five seconds', () async {
        answers[step] = () {
          sleep(const Duration(seconds: 5));
          return gone();
        };

        await through(() => expectLater(create(), throwsA(anything)));

        expect(faults.single.kind, kind);
      });
    }

    test('when a write is never answered', () {
      answers['write'] = () => Completer<Object?>().future;

      fakeAsync((async) {
        unawaited(failedWrite());
        async.elapse(const Duration(seconds: 11));
      });

      expect(faults.single.operation, FlipperUsbOperation.write);
      expect(faults.single.kind, FlipperUsbFaultKind.unanswered);
    });

    test('when the CLI nudge cannot change DTR', () async {
      await through(() async {
        final transport = await connect();
        answers['DTR up'] = gone;
        await expectLater(
          transport.nudgeCli(),
          throwsA(isA<FlipperTransportError>()),
        );
      });

      expect(faults.single.operation, FlipperUsbOperation.dtr);
      expect(faults.single.kind, FlipperUsbFaultKind.error);
    });

    test('when the link ends with the cable in', () async {
      await through(() async {
        await connect();
        inputSink.endOfStream();
      });

      expect(faults.single.operation, FlipperUsbOperation.read);
      expect(faults.single.kind, FlipperUsbFaultKind.ended);
      expect(faults.single.detail, isNull);
    });

    // usb_serial 0.6 only ever ends the stream; this is for one that says why.
    test('when reading fails, with what the driver said', () async {
      await through(() async {
        await connect();
        inputSink.error(code: 'UsbSerialPortAdapter', message: 'no buffer');
      });

      expect(faults.single.operation, FlipperUsbOperation.read);
      expect(faults.single.kind, FlipperUsbFaultKind.error);
      expect(faults.single.detail, 'no buffer');
    });

    test('when our own close leaves DTR up', () async {
      await through(() async {
        final transport = await connect();
        answers['DTR down'] = gone;
        await transport.close();
      });

      expect(faults.single.operation, FlipperUsbOperation.close);
      expect(calls, ['DTR down', 'close']);
    });

    test('once, however many calls it fails', () async {
      answers['write'] = () {
        inputSink.endOfStream();
        return gone();
      };
      answers['DTR down'] = gone;

      await through(() async {
        final transport = await connect();
        await Future.wait([
          for (var i = 0; i < 3; i++)
            expectLater(transport.write(bytes), throwsA(anything)),
        ]);
      });

      expect(faults, hasLength(1));
      expect(kept(), hasLength(1));
    });

    group('but not', () {
      tearDown(() => expect(faults, isEmpty));

      test('for a cable that is pulled out', () async {
        await through(() async {
          await connect();
          attached = [];
          inputSink.endOfStream();
        });

        expect(kept(), isEmpty);
        expect(lines.last.$2, startsWith('[USB] the Flipper is gone; '));
      });

      // Android's list is behind the cable by a moment. With the wait the app
      // ships with, or one too short would pass.
      test('for one that leaves the device list half a second later', () {
        usbUnplugSettle = settle;
        answers['write'] = gone;

        fakeAsync((async) {
          unawaited(failedWrite());
          async.elapse(const Duration(milliseconds: 500));
          attached = [];
          async.elapse(settle);
        });

        expect(kept(), isEmpty);
        expect(lines.last.$2, startsWith('[USB] the Flipper is gone; '));
      });

      test('for one pulled out during a write', () async {
        answers['write'] = () {
          attached = [];
          return gone();
        };

        await through(failedWrite);

        expect(kept(), isEmpty);
      });

      test('for one that is back in by the time it is looked for', () async {
        await through(() async {
          await connect();
          attached = [3];
          inputSink.endOfStream();
        });

        expect(kept(), isEmpty);
      });

      // A phone that numbers its devices from the start again once the port is
      // empty gives the same id twice.
      test('for one that is back in with the same id', () async {
        await through(() async {
          await connect();
          inputSink.endOfStream();
          await pumpEventQueue();
          eventSink.success({
            'event': UsbEvent.ACTION_USB_DETACHED,
            'deviceName': '/dev/bus/usb/001/002',
            'deviceId': 2,
          });
        });

        expect(kept(), isEmpty);
      });

      test('for a close after the cable came out', () async {
        await through(() async {
          final transport = await connect();
          attached = [];
          answers['DTR down'] = gone;
          await transport.close();
        });

        expect(kept(), isEmpty);
      });

      // Back in the list by the time that is read, and still no failure.
      test('for an open of a Flipper that is gone', () async {
        answers['create'] = notListed;

        await through(
          () => expectLater(create(), throwsA(isA<FlipperUsbGoneError>())),
        );

        expect(kept(), isEmpty);
      });

      test('for a permission refused at our own request', () async {
        messenger.setMockMethodCallHandler(
          usbPermissionChannel,
          (_) async => 'denied',
        );

        await through(() => expectLater(create(), throwsA(isA<StateError>())));

        expect(lines, isEmpty);
      });

      test('for a permission refused at the plugin\'s request', () async {
        answers['create'] = () => throw PlatformException(
          code: 'UsbSerialPortAdapter',
          message: 'Failed to acquire permissions.',
        );

        await through(
          () => expectLater(create(), throwsA(isA<PlatformException>())),
        );

        expect(kept(), isEmpty);
      });

      test('for a close of our own', () async {
        await through(() async {
          final transport = await connect();
          answers['close'] = () {
            inputSink.endOfStream();
            return true;
          };
          await transport.close();
        });

        expect(lines, isEmpty);
      });

      test('when the device list cannot be read, which the log says', () async {
        answers['listDevices'] = gone;
        answers['write'] = gone;

        await through(failedWrite);

        expect(kept(), [contains('whether the cable is out is not known')]);
      });

      // The session has a line of its own for each step of the drop.
      test('for a cable pulled out during a request of a session', () async {
        final session = FlipperSession(
          _Client(),
          FlipperDevice(
            id: 'usb:1',
            name: 'Flipper Test',
            link: FlipperLink.usb,
            source: _source,
          ),
        );
        await session.establishLocked();
        void answer(String text) => Timer.run(
          () => inputSink.success(Uint8List.fromList(ascii.encode(text))),
        );
        final onWrites = [
          () => answer(FlipperClient.cliPromptLine),
          () => answer('start_rpc_session\r\n'),
          () {
            attached = [];
            answers['create'] = notListed;
            gone();
          },
        ].iterator;
        answers['write'] = () => (onWrites..moveNext()).current();

        await expectLater(
          session.callRpcFrames(Main(systemPingRequest: PingRequest())),
          throwsA(anything),
        );
        await Future<void>.delayed(FlipperClient.reconnectSettle * 1.5);

        expect(kept(), isEmpty);
        for (final step in [
          '[RPC] tx failed',
          '[FlipperClient] transport closed',
          '[FlipperClient] connect failed',
          '[FlipperClient] reconnect failed',
        ]) {
          expect(lines.map((line) => line.$2), contains(startsWith(step)));
        }
      });
    });
  });
}
