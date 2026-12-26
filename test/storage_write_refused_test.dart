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

/// A Flipper that refuses the write frames from [refuseFrom] on, and keeps a
/// write open as the firmware does: from a frame it takes until the last one,
/// a refusal or another storage command.
class _RefusingLink extends PlainLink {
  _RefusingLink({
    this.refuseFrom = 3,
    this.refusals = 1000,
    this.refusalIsLate = false,
    this.answersPings = true,
    this.answersTimestamps = true,
    this.onRefused,
  });

  /// The first write frame refused, counted from 1.
  final int refuseFrom;

  /// How many frames it refuses. The ones after them it takes: a write opened
  /// again empties the file, which makes room on a full card.
  final int refusals;

  /// Keeps a refusal back until the next request is there, so the upload reads
  /// it with that one already sent.
  final bool refusalIsLate;

  final bool answersPings;

  final bool answersTimestamps;

  final void Function()? onRefused;

  final _requests = FrameBuffer();
  final _held = <Main>[];

  /// The write frames it was sent, in order.
  final writes = <Main>[];

  /// The files it was told to delete.
  final deletes = <String>[];

  int pings = 0;

  /// Whether a write is open.
  bool writing = false;

  @override
  Future<void> rawWrite(Uint8List bytes) async {
    for (final request in _requests.push(bytes).frames) {
      final id = request.commandId;
      _held
        ..forEach(_answer)
        ..clear();
      if (request.hasStorageWriteRequest()) {
        writes.add(request);
        writing = request.hasNext;
        if (writes.length < refuseFrom) continue;
        if (writes.length >= refuseFrom + refusals) continue;
        writing = false;
        final refusal = Main(
          commandId: id,
          commandStatus: CommandStatus.ERROR_STORAGE_INTERNAL,
          empty: Empty(),
        );
        if (refusalIsLate) {
          _held.add(refusal);
        } else {
          _answer(refusal);
        }
        onRefused?.call();
      } else if (request.hasSystemPingRequest()) {
        pings++;
        if (answersPings) {
          _answer(Main(commandId: id, systemPingResponse: PingResponse()));
        }
      } else if (request.hasStorageDeleteRequest()) {
        writing = false;
        deletes.add(request.storageDeleteRequest.path);
        _answer(Main(commandId: id, empty: Empty()));
      } else if (request.hasStorageTimestampRequest()) {
        writing = false;
        if (!answersTimestamps) continue;
        _answer(
          Main(
            commandId: id,
            commandStatus: CommandStatus.ERROR_STORAGE_NOT_EXIST,
            empty: Empty(),
          ),
        );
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

    expect(link.writes, hasLength(3));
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

  test('leaves no write open when a frame was on its way', () async {
    final link = _RefusingLink(refusals: 1, refusalIsLate: true);
    final client = await connected(link);

    await expectLater(
      client.storageWriteChunked(_path, _file),
      throwsA(isA<FlipperRpcStorageInternalException>()),
    );

    await pumpEventQueue();
    expect(link.writes, hasLength(4), reason: 'one frame was on its way');
    expect(link.writing, isFalse);
    expect(link.writes.every((frame) => frame.hasNext), isTrue);
  });

  test('a frame refused after the refusal is not another error', () async {
    final link = _RefusingLink(refusalIsLate: true);
    final client = await connected(link);

    await expectLater(
      client.storageWriteChunked(_path, _file),
      throwsA(isA<FlipperRpcStorageInternalException>()),
    );
    await pumpEventQueue();

    expect(link.writes, hasLength(4));
    expect(
      said,
      contains(
        allOf(
          startsWith('warning: [RPC] rx unmatched frame cmdId='),
          endsWith(' status=ERROR_STORAGE_INTERNAL'),
        ),
      ),
    );
    expect(said.where((line) => line.startsWith('error: ')), hasLength(1));
  });

  test(
    'a link that drops while the write is closed is not a warning',
    () async {
      late final _RefusingLink link;
      link = _RefusingLink(
        onRefused: () => scheduleMicrotask(
          () => link.onTransportFault(FlipperTransportError('USB port gone')),
        ),
        answersTimestamps: false,
      );
      final client = await connected(link);

      await expectLater(
        client.storageWriteChunked(_path, _file),
        throwsA(isA<FlipperRpcStorageInternalException>()),
      );
      await client.disconnect();
      await pumpEventQueue();

      expect(said.where((line) => line.contains('could not close')), isEmpty);
    },
  );

  test('stops at a refusal read while it waited for a ping', () async {
    final link = _RefusingLink(refuseFrom: 16, refusalIsLate: true);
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
        refusalIsLate: true,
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

  test('a frame still in the queue when the refusal comes is not sent, and '
      'the next command is', () async {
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

    unawaited(
      session
          .callRpcFrames(Main(systemPingRequest: PingRequest()))
          .then<void>((_) {}, onError: (Object _) {}),
    );
    await pumpEventQueue();
    expect(link.writes.last.hasSystemPingRequest(), isTrue);
  });

  test('a body that lets the refusal pass still fails with it', () async {
    final link = _RefusingLink(refuseFrom: 1);
    final client = await connected(link);

    await expectLater(
      client.callRpcFramesMulti((send) async {
        await send(_write(hasNext: true));
        await pumpEventQueue();
        await send(_write(hasNext: false)).catchError((Object _) {});
      }),
      throwsA(isA<FlipperRpcStorageInternalException>()),
    );
  });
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
