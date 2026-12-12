import 'dart:async';
import 'dart:typed_data';

import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/session/protocol.dart';
import 'package:flipperlib/src/session/session.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:protobuf/protobuf.dart' show CodedBufferReader;

/// The answer a Flipper sends when it refuses an update with [code], encoded
/// and decoded the way a real one arrives: a code the proto does not list then
/// takes the same path it does on a device, into the unknown fields.
Main refusedUpdate(int code) => Main.fromBuffer(
  Main(
    commandStatus: CommandStatus.ERROR_INVALID_PARAMETERS,
    systemUpdateResponse: UpdateResponse.fromBuffer([0x08, code]),
  ).writeToBuffer(),
);

/// Answers the update request with [updateFails], or accepts it, and records
/// every request.
class _UpdatingClient extends FlipperClient {
  _UpdatingClient([this.updateFails]);

  final Object? updateFails;
  final sent = <Main>[];
  bool disconnected = false;

  @override
  Future<List<Main>> callRpcFrames(
    Main request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
    void Function(Main frame)? onFrame,
    void Function()? onSent,
    bool retainFrames = true,
    bool interleavable = false,
    bool pipelined = true,
  }) async {
    sent.add(request);
    if (request.hasSystemUpdateRequest() && updateFails != null) {
      throw updateFails!;
    }
    return const [];
  }

  @override
  Future<void> disconnect() async {
    disconnected = true;
  }
}

/// What [runUpdate] throws for a refusal carrying [code].
Future<FlipperUpdateRefusedException> refusalFor(int code) async {
  final client = _UpdatingClient(exceptionFromResponse(refusedUpdate(code)));
  try {
    await client.runUpdate(UpdateRequest(updateManifest: '/ext/update/x'));
  } on FlipperUpdateRefusedException catch (e) {
    return e;
  }
  fail('code $code was not reported as a refusal');
}

void main() {
  final request = UpdateRequest(updateManifest: '/ext/update/f7/update.fuf');

  group('a refused update', () {
    // The firmware's own `UpdatePrepareResult`, in order. The proto's names
    // agree up to 6; from 7 on, the proto's name for a number is the
    // firmware's reason for the number above it.
    const firmware = {
      1: FlipperUpdateRefusal.manifestPathInvalid,
      2: FlipperUpdateRefusal.manifestNotFound,
      3: FlipperUpdateRefusal.manifestInvalid,
      4: FlipperUpdateRefusal.stageMissing,
      5: FlipperUpdateRefusal.stageCorrupted,
      6: FlipperUpdateRefusal.pointerNotWritten,
      7: FlipperUpdateRefusal.pointerMismatch,
      8: FlipperUpdateRefusal.targetMismatch,
      9: FlipperUpdateRefusal.manifestOutdated,
      10: FlipperUpdateRefusal.internalStorageFull,
      11: FlipperUpdateRefusal.unspecified,
    };

    for (final MapEntry(key: code, value: reason) in firmware.entries) {
      test('with code $code reads as ${reason.name}', () async {
        final refusal = await refusalFor(code);

        expect(refusal.reason, reason);
        expect(refusal.code, code);
      });
    }

    // The case the whole table exists for: read through the proto's names,
    // 8 is OutdatedManifestVersion, and the user is told to find a newer
    // build for a Flipper the build was never for.
    test(
      'with code 8 is a target mismatch, whatever the proto calls 8',
      () async {
        expect(
          UpdateResponse_UpdateResultCode.valueOf(8),
          UpdateResponse_UpdateResultCode.OutdatedManifestVersion,
          reason: 'the proto still names 8 this way, or the table is moot',
        );

        expect(
          (await refusalFor(8)).reason,
          FlipperUpdateRefusal.targetMismatch,
        );
      },
    );

    // 11 is past the end of the generated enum, so `code` decodes as OK and
    // the number is only among the unknown fields.
    test('keeps a code the proto does not list', () async {
      expect(refusedUpdate(11).systemUpdateResponse.hasCode(), isFalse);

      expect((await refusalFor(11)).code, 11);
    });

    test('takes a code nobody knows as unspecified, and keeps it', () async {
      final refusal = await refusalFor(42);

      expect(refusal.reason, FlipperUpdateRefusal.unspecified);
      expect(refusal.code, 42);
    });

    // The type runUpdate threw for a refusal before, so a catch written for
    // that still matches.
    test('is still the RPC failure it was', () async {
      final refusal = await refusalFor(8);

      expect(refusal, isA<FlipperRpcInvalidParametersException>());
      expect(refusal.status, CommandStatus.ERROR_INVALID_PARAMETERS);
    });

    test('names its reason and code when printed', () async {
      expect(
        '${await refusalFor(10)}',
        allOf(contains('internalStorageFull'), contains('10')),
      );
    });

    // Rebooting into the updater with nothing staged restarts the Flipper for
    // nothing, and `reboot` then disconnects: the user is left off a Flipper
    // still on its old firmware.
    test('asks for no reboot, and leaves the link up', () async {
      final client = _UpdatingClient(exceptionFromResponse(refusedUpdate(8)));

      await expectLater(
        client.runUpdate(request),
        throwsA(isA<FlipperUpdateRefusedException>()),
      );

      expect(client.sent.where((m) => m.hasSystemRebootRequest()), isEmpty);
      expect(client.disconnected, isFalse);
    });
  });

  group('a failure that is not a refusal', () {
    test('is rethrown as it was', () async {
      final busy = exceptionFromResponse(
        Main(commandStatus: CommandStatus.ERROR_BUSY),
      );
      final client = _UpdatingClient(busy);

      await expectLater(client.runUpdate(request), throwsA(same(busy)));
    });

    // Only ERROR_INVALID_PARAMETERS is the firmware's refusal; any other
    // status failed the request before the package was checked, whatever the
    // answer carries.
    test('is rethrown as it was with another status beside an update '
        'response', () async {
      final busy = exceptionFromResponse(
        Main(
          commandStatus: CommandStatus.ERROR_BUSY,
          systemUpdateResponse: UpdateResponse.fromBuffer([0x08, 8]),
        ),
      );
      final client = _UpdatingClient(busy);

      await expectLater(client.runUpdate(request), throwsA(same(busy)));
    });

    test('is rethrown as it was when it is not an RPC answer', () async {
      final timeout = TimeoutException('no answer');
      final client = _UpdatingClient(timeout);

      await expectLater(client.runUpdate(request), throwsA(same(timeout)));
    });
  });

  test('an accepted update reboots into the updater', () async {
    final client = _UpdatingClient();

    await client.runUpdate(request);

    expect(
      client.sent.where((m) => m.hasSystemRebootRequest()).single,
      isA<Main>().having(
        (m) => m.systemRebootRequest.mode,
        'mode',
        RebootRequest_RebootMode.UPDATE,
      ),
    );
    expect(client.disconnected, isTrue);
  });

  // Everything above builds the failure itself. This is the Flipper's answer
  // arriving as bytes through a real session, which is what has to keep the
  // whole frame on the exception: one built from the status alone would
  // bring back "ERROR_INVALID_PARAMETERS=2" with every other test green.
  group('a refusal through a real session', () {
    for (final code in [8, 11]) {
      test('with code $code keeps its reason', () async {
        final link = _RefusingLink(code);
        final session = FlipperSession(_SessionClient(link), _device);
        await session.establishLocked();
        addTearDown(() => session.teardownLocked('test over'));

        await expectLater(
          session.callRpcFrames(Main(systemUpdateRequest: request)),
          throwsA(
            isA<FlipperRpcException>().having(
              (e) => FlipperUpdateRefusedException.from(e)?.code,
              'the code the refusal carries',
              code,
            ),
          ),
        );
      });
    }
  });
}

class _SessionClient extends FlipperClient {
  _SessionClient(this._link);

  final Transport _link;

  @override
  Future<Transport> openTransport(FlipperDevice device) async => _link;
}

/// Up, in RPC mode, and answers an update request the way a Flipper that
/// refuses it with [code] does.
class _RefusingLink extends Transport {
  _RefusingLink(this.code);

  final int code;

  @override
  bool get supportsCli => false;

  @override
  FlipperMode get initialMode => FlipperMode.rpc;

  @override
  Future<void> open() async {}

  @override
  Future<void> rawWrite(Uint8List bytes) async {
    final sent = Main.fromBuffer(CodedBufferReader(bytes).readBytes());
    if (!sent.hasSystemUpdateRequest()) return;
    final answer = refusedUpdate(code)..commandId = sent.commandId;
    scheduleMicrotask(() => addBytes(RpcProtocol.encode(answer)));
  }

  @override
  Future<void> nudgeCli() async {}

  @override
  Future<void> doClose() async {}
}

final _device = FlipperDevice(
  id: 'usb:1',
  name: 'Flipper Test',
  link: FlipperLink.usb,
  source: DesktopUsbDiscoveredDevice('usb:1', 'Flipper Test'),
);
