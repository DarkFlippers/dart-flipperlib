import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/session/protocol.dart';
import 'package:flipperlib/src/session/session.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'plain_link.dart';

/// An upload the Flipper answers with an error before all of it was sent.
///
/// The firmware answers a write once: after its last frame, or at the first
/// frame it could not write. After an error it has closed the file and
/// forgotten the write, so the next frame of the same command opens the file
/// from the start with CREATE_ALWAYS (`rpc_system_storage_write_process`).
/// The upload used to go on to its last frame all the same and only then
/// fail. dart-flipperlib#52.
class _Client extends FlipperClient {
  _Client(this._link);

  final Transport _link;

  /// How often the upload waited for a session to restart in.
  int waits = 0;

  @override
  Future<Transport> openTransport(FlipperDevice device) async => _link;

  @override
  Future<bool> waitForRpcSession(Duration timeout) {
    waits++;
    return super.waitForRpcSession(timeout);
  }
}

/// A Flipper that answers pings, and refuses every write frame from
/// [refuseFrom] on, as one whose card fails does.
class _RefusingLink extends PlainLink {
  _RefusingLink({
    this.refuseFrom = 3,
    this.refusalWaitsForPing = false,
    this.answersPings = true,
    this.onRefused,
  });

  /// The first write frame refused, counted from 1.
  final int refuseFrom;

  /// Keeps a refusal back until the next ping, so that it is read while the
  /// upload waits for that ping's answer.
  final bool refusalWaitsForPing;

  final bool answersPings;

  final void Function()? onRefused;

  final _requests = FrameBuffer();
  final _held = <Main>[];

  /// The write frames it was sent, in order.
  final writes = <Main>[];

  /// The files it was told to delete.
  final deletes = <String>[];

  int pings = 0;

  @override
  Future<void> rawWrite(Uint8List bytes) async {
    for (final request in _requests.push(bytes).frames) {
      final id = request.commandId;
      if (request.hasStorageWriteRequest()) {
        writes.add(request);
        if (writes.length < refuseFrom) continue;
        final refusal = Main(
          commandId: id,
          commandStatus: CommandStatus.ERROR_STORAGE_INTERNAL,
          empty: Empty(),
        );
        if (refusalWaitsForPing) {
          _held.add(refusal);
        } else {
          _answer(refusal);
        }
        onRefused?.call();
      } else if (request.hasSystemPingRequest()) {
        pings++;
        _held
          ..forEach(_answer)
          ..clear();
        if (answersPings) {
          _answer(Main(commandId: id, systemPingResponse: PingResponse()));
        }
      } else if (request.hasStorageDeleteRequest()) {
        deletes.add(request.storageDeleteRequest.path);
        _answer(Main(commandId: id, empty: Empty()));
      }
    }
  }

  void _answer(Main answer) => addBytes(RpcProtocol.encode(answer));
}

final _device = FlipperDevice(
  id: 'usb:1',
  name: 'Flipper Test',
  link: FlipperLink.usb,
  source: DesktopUsbDiscoveredDevice('usb:1', 'Flipper Test'),
);

const _path = '/ext/update/f7/resources.ths';

/// 40 frames of 512 bytes, so two pings in between.
final _file = List.filled(40 * 512, 1);

Main _write({required bool hasNext}) => Main(
  hasNext: hasNext,
  storageWriteRequest: WriteRequest()
    ..path = _path
    ..ensureFile().data = const [1, 2, 3],
);

void main() {
  late List<String> said;

  setUp(() {
    said = [];
    final previous = Log.sink;
    Log.sink = (level, message) => said.add('${level.name}: $message');
    addTearDown(() => Log.sink = previous);
  });

  Future<_Client> connected(Transport link) async {
    final client = _Client(link);
    await client.connect(_device);
    addTearDown(client.disconnect);
    return client;
  }

  test('stops at the refusal and fails with it', () async {
    final link = _RefusingLink();
    final client = await connected(link);

    await expectLater(
      client.storageWriteChunked(_path, _file),
      throwsA(isA<FlipperRpcStorageInternalException>()),
    );

    // The refusal is read after the frame it answers went out, and by then
    // one more can be on its way.
    expect(link.writes.length, inInclusiveRange(3, 4));
    // No empty frame to close the write: it would open the file again.
    expect(link.writes.every((frame) => frame.hasNext), isTrue);
    expect(client.waits, 0, reason: 'a refusal is not a lost link');
    expect(link.deletes, isEmpty);
  });

  test(
    'says which file, how far it got and what the Flipper answered',
    () async {
      final link = _RefusingLink();
      final client = await connected(link);

      await expectLater(
        client.storageWriteChunked(_path, _file),
        throwsA(anything),
      );

      expect(
        said,
        contains(
          allOf(
            startsWith('error: [Storage] write "$_path" failed, '),
            contains(' of 40 frames sent: '),
            contains('ERROR_STORAGE_INTERNAL'),
          ),
        ),
      );
    },
  );

  test('stops at a refusal read while it waited for a ping', () async {
    final link = _RefusingLink(refuseFrom: 16, refusalWaitsForPing: true);
    final client = await connected(link);

    await expectLater(
      client.storageWriteChunked(_path, _file),
      throwsA(isA<FlipperRpcStorageInternalException>()),
    );

    expect(link.pings, 1);
    expect(link.writes, hasLength(16));
  });

  test('fails with the refusal, not with the ping that got no answer after '
      'it', () {
    fakeAsync((async) {
      final link = _RefusingLink(
        refuseFrom: 16,
        refusalWaitsForPing: true,
        answersPings: false,
      );
      Object? failure;
      final client = _Client(link);
      unawaited(
        client
            .connect(_device)
            .then((_) => client.storageWriteChunked(_path, _file))
            .catchError((Object e) {
              failure = e;
            }),
      );
      async.elapse(const Duration(minutes: 1));

      expect(failure, isA<FlipperRpcStorageInternalException>());
      expect(link.writes, hasLength(16));
      unawaited(client.disconnect());
      async.elapse(const Duration(minutes: 1));
    });
  });

  test('a cancel after the refusal sends nothing more', () async {
    var cancelled = false;
    final link = _RefusingLink(onRefused: () => cancelled = true);
    final client = await connected(link);

    await expectLater(
      client.storageWriteChunked(_path, _file, isCancelled: () => cancelled),
      throwsA(isA<FlipperWriteCancelledException>()),
    );

    expect(link.writes.every((frame) => frame.hasNext), isTrue);
    expect(link.deletes, isEmpty);
  });

  test(
    'a frame still in the queue when the refusal comes is not sent',
    () async {
      final link = _HeldLink();
      final session = FlipperSession(_Client(link), _device);
      await session.establishLocked();
      addTearDown(() => session.teardownLocked('test over'));

      // The first frame is held on the wire, and the second waits behind it.
      final upload = session.callRpcFramesMulti(
        (send) => Future.wait([
          send(_write(hasNext: true)),
          send(_write(hasNext: false)),
        ], eagerError: true),
      );
      await pumpEventQueue();
      expect(link.writes, hasLength(1));

      link.refuse(link.writes.single.commandId);
      await expectLater(
        upload,
        throwsA(isA<FlipperRpcStorageInternalException>()),
      );
      link.gate.complete();
      await pumpEventQueue();

      expect(link.writes, hasLength(1));
    },
  );
}

/// Holds every write until [gate] opens.
class _HeldLink extends PlainLink {
  final gate = Completer<void>();
  final writes = <Main>[];
  final _requests = FrameBuffer();

  @override
  Future<void> rawWrite(Uint8List bytes) async {
    writes.addAll(_requests.push(bytes).frames);
    await gate.future;
  }

  void refuse(int commandId) => addBytes(
    RpcProtocol.encode(
      Main(
        commandId: commandId,
        commandStatus: CommandStatus.ERROR_STORAGE_INTERNAL,
        empty: Empty(),
      ),
    ),
  );
}
