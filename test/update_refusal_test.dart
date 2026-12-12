import 'dart:async';

import 'package:flipperlib/flipperlib.dart';
import 'package:flutter_test/flutter_test.dart';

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
/// what else it is asked.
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
    // agree up to 6 and are one reason behind from 7 on.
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

    test('is still the RPC failure it was', () async {
      final refusal = await refusalFor(8);

      expect(refusal, isA<FlipperRpcException>());
      expect(refusal.status, CommandStatus.ERROR_INVALID_PARAMETERS);
    });

    test('names its reason and code when printed', () async {
      expect(
        '${await refusalFor(10)}',
        allOf(contains('internalStorageFull'), contains('10')),
      );
    });

    // Rebooting into the updater with nothing staged restarts the Flipper for
    // no reason and drops the link the caller needs to report the refusal on.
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
}
