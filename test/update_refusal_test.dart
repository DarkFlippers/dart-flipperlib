import 'dart:async';
import 'dart:typed_data';

import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/session/protocol.dart';
import 'package:flipperlib/src/session/session.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'plain_link.dart';

/// The answer a Flipper sends when it refuses an update with [code]. The
/// update response is decoded from bytes, so a code newer than the proto
/// takes the path it does on a device, into the unknown fields.
Main refusedUpdate(int code) => Main(
  commandStatus: CommandStatus.ERROR_INVALID_PARAMETERS,
  systemUpdateResponse: UpdateResponse.fromBuffer([0x08, code]),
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
    // The firmware's own `UpdatePrepareResult`, in order, and the proto's name
    // for each number.
    const firmware = {
      1: (
        FlipperUpdateRefusal.manifestPathInvalid,
        UpdateResponse_UpdateResultCode.ManifestPathInvalid,
      ),
      2: (
        FlipperUpdateRefusal.manifestNotFound,
        UpdateResponse_UpdateResultCode.ManifestFolderNotFound,
      ),
      3: (
        FlipperUpdateRefusal.manifestInvalid,
        UpdateResponse_UpdateResultCode.ManifestInvalid,
      ),
      4: (
        FlipperUpdateRefusal.stageMissing,
        UpdateResponse_UpdateResultCode.StageMissing,
      ),
      5: (
        FlipperUpdateRefusal.stageCorrupted,
        UpdateResponse_UpdateResultCode.StageIntegrityError,
      ),
      6: (
        FlipperUpdateRefusal.pointerNotWritten,
        UpdateResponse_UpdateResultCode.ManifestPointerError,
      ),
      7: (
        FlipperUpdateRefusal.pointerMismatch,
        UpdateResponse_UpdateResultCode.ManifestPointerCheckError,
      ),
      8: (
        FlipperUpdateRefusal.targetMismatch,
        UpdateResponse_UpdateResultCode.TargetMismatch,
      ),
      9: (
        FlipperUpdateRefusal.manifestOutdated,
        UpdateResponse_UpdateResultCode.OutdatedManifestVersion,
      ),
      10: (
        FlipperUpdateRefusal.internalStorageFull,
        UpdateResponse_UpdateResultCode.IntFull,
      ),
      11: (
        FlipperUpdateRefusal.unspecified,
        UpdateResponse_UpdateResultCode.UnspecifiedError,
      ),
    };

    for (final MapEntry(key: code, value: (reason, _)) in firmware.entries) {
      test('with code $code reads as ${reason.name}', () async {
        final refusal = await refusalFor(code);

        expect(refusal.reason, reason);
        expect(refusal.code, code);
      });
    }

    // Regenerated from a proto one behind again, 8 - a build for another
    // Flipper - would read as OutdatedManifestVersion to anything reading
    // `code` by name.
    test('the proto numbers every reason as the firmware does', () {
      for (final MapEntry(key: code, value: (_, proto)) in firmware.entries) {
        expect(proto.value, code, reason: proto.name);
      }
    });

    test('takes a code nobody knows as unspecified, and keeps it', () async {
      expect(
        refusedUpdate(42).systemUpdateResponse.hasCode(),
        isFalse,
        reason: 'the proto lists 42, so the unknown fields go untested',
      );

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
    test('reaches the caller as it was', () async {
      final busy = exceptionFromResponse(
        Main(commandStatus: CommandStatus.ERROR_BUSY),
      );
      final client = _UpdatingClient(busy);

      await expectLater(client.runUpdate(request), throwsA(same(busy)));
    });

    // Only ERROR_INVALID_PARAMETERS is the firmware's refusal; any other
    // status failed the request before the package was checked, whatever the
    // answer carries.
    test('is not a refusal with another status beside an update response', () {
      final busy = exceptionFromResponse(
        Main(
          commandStatus: CommandStatus.ERROR_BUSY,
          systemUpdateResponse: UpdateResponse.fromBuffer([0x08, 8]),
        ),
      );

      expect(busy, isA<FlipperRpcBusyException>());
      expect(busy, isNot(isA<FlipperUpdateRefusedException>()));
    });

    test('reaches the caller as it was when it is not an RPC answer', () async {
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
  // bring back "ERROR_INVALID_PARAMETERS=15" with every other test green.
  group('a refusal through a real session', () {
    for (final code in [8, 42]) {
      test('with code $code keeps its reason', () async {
        final link = _RefusingLink(code);
        final session = FlipperSession(_SessionClient(link), _device);
        await session.establishLocked();
        addTearDown(() => session.teardownLocked('test over'));

        await expectLater(
          session.callRpcFrames(Main(systemUpdateRequest: request)),
          throwsA(
            isA<FlipperUpdateRefusedException>().having(
              (e) => e.code,
              'code',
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
class _RefusingLink extends PlainLink {
  _RefusingLink(this.code);

  final int code;

  @override
  Future<void> rawWrite(Uint8List bytes) async {
    for (final sent in FrameBuffer().push(bytes).frames) {
      if (!sent.hasSystemUpdateRequest()) continue;
      final answer = refusedUpdate(code)..commandId = sent.commandId;
      scheduleMicrotask(() => addBytes(RpcProtocol.encode(answer)));
    }
  }
}

final _device = FlipperDevice(
  id: 'usb:1',
  name: 'Flipper Test',
  link: FlipperLink.usb,
  source: DesktopUsbDiscoveredDevice('usb:1', 'Flipper Test'),
);
