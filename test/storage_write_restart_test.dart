import 'dart:async';
import 'dart:typed_data';

import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';

/// Restarting an upload the link died under.
///
/// `storageWriteChunked` acts on what `isLinkDropError` answers: a drop waits
/// for the automatic reconnect and sends the file again from offset 0,
/// anything else is rethrown. (`storageReadChunked` acts on it too since
/// dart-flipperlib#42, going on from the window it lost - see
/// `storage_read_restart_test.dart`.) So the
/// predicate's reading of a sentence is visible here as a second attempt,
/// which is what makes this the file the case-sensitivity bug belongs in: the
/// two sentences that embed a transport constant's words in a longer one, at
/// six sites between them, were not drops to it while the dialog for the same
/// event called them a device out of range. qUnleashed#366.
///
/// Those two sentences do not reach this catch today - every drop that does
/// is either a `FlipperTransportError`, which matches by type, or carries a
/// constant whole, because a failed write and a frame the link went under are
/// both failed with a `FlipperTransportError`, and a teardown or a reconnect
/// prefixes `Disconnected:`. What is pinned here is therefore the
/// predicate's contract through a path that acts on it, not a crash
/// anybody saw: if a sentence that names a dropped link arrives, the upload
/// restarts.
///
/// The seam is `callRpcFramesMulti`: `storageWriteChunked` is an extension on
/// `FlipperClient`, so a fake cannot override it - the real body runs, the
/// same way `storage_read_cancel_test.dart` works one layer down.
class _Flipper extends FlipperClient {
  _Flipper({
    this.failAttemptOneWith,
    this.failLaterWith,
    this.onDrop,
    this.dropAtFrame = 2,
    this.laterDropAtFrame,
    this.dropsAt = const [],
  });

  /// The frame each attempt in turn drops its link at, in place of the four
  /// below. An attempt past the end goes through.
  final List<int> dropsAt;

  /// What the link throws [dropAtFrame] frames into the first upload.
  final Object? failAttemptOneWith;

  /// The frame the link dies at, instead of sending it. At 1 no frame of the
  /// attempt went out.
  final int dropAtFrame;

  /// The same for every attempt after the first. Null is [dropAtFrame] again.
  final int? laterDropAtFrame;

  /// What it throws [laterDropAtFrame] frames into every attempt after the
  /// first.
  /// Null means the restart succeeds.
  final Object? failLaterWith;

  /// Run as the link dies, for a test that wants to cancel at that moment.
  final void Function()? onDrop;

  final _transport = _LiveTransport();

  /// The bytes each attempt managed to send, in order.
  final attempts = <List<int>>[];

  /// How long each wait for the session back was asked to last, in order.
  final waits = <Duration>[];

  /// What a wait answers, in place of the real one. Null is the real wait,
  /// which answers at once (see [mode]); a wait that never answers is a
  /// reconnect still under way.
  Future<bool> Function()? waitAnswer;

  /// Run for each pacing ping, with its number from 1. What it throws is what
  /// the ping fails with: a [TimeoutException] when the Flipper did not answer,
  /// a [FlipperTransportError] when the link dropped.
  void Function(int ping)? onPing;

  /// How many pacing pings went out.
  int pings = 0;

  /// How many deletes reached the Flipper - the cleanup of a cancelled write.
  int deletes = 0;

  /// Every write frame that went out, the empty one that closes a cancelled
  /// write included.
  int framesTaken = 0;

  /// A reconnect that has already happened by the time it is asked about: the
  /// client is in RPC mode over a live transport, so the real
  /// `waitForRpcSession` answers from `healthy()` without waiting on the
  /// connection stream. [waits] is what holds the wait in the path - a restart
  /// that stopped asking would pass every case below without it.
  @override
  FlipperMode get mode => FlipperMode.rpc;

  @override
  Transport? get transport => _transport;

  @override
  Future<bool> waitForRpcSession(Duration timeout) {
    waits.add(timeout);
    return waitAnswer?.call() ?? super.waitForRpcSession(timeout);
  }

  /// The partial file's delete after a cancel, counted in [deletes], and the
  /// pacing ping, which `storageWriteChunked` interleaves every 16 frames
  /// on a transport that is not BLE, answered by [onPing]. Only a file over
  /// 8192 bytes reaches one.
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
    if (request.hasStorageDeleteRequest()) deletes++;
    if (request.hasSystemPingRequest()) {
      pings++;
      onPing?.call(pings);
    }
    return const [];
  }

  @override
  Future<List<Main>> callRpcFramesMulti(
    Future<void> Function(Future<void> Function(Main frame) sendFrame) body, {
    Duration timeout = const Duration(seconds: 60),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
  }) async {
    final sent = <int>[];
    final attempt = attempts.length + 1;
    attempts.add(sent);
    var frames = 0;
    await body((frame) async {
      // An await per frame, because that is how they really go out - and the
      // restart has to survive the gap.
      await Future<void>.delayed(Duration.zero);
      frames++;
      if (attempt <= dropsAt.length && frames == dropsAt[attempt - 1]) {
        throw StateError('BLE transport closed');
      }
      final dies = attempt == 1 ? failAttemptOneWith : failLaterWith;
      final diesAt = attempt == 1
          ? dropAtFrame
          : laterDropAtFrame ?? dropAtFrame;
      if (dies != null && frames == diesAt) {
        onDrop?.call();
        throw dies;
      }
      framesTaken++;
      sent.addAll(frame.storageWriteRequest.file.data);
    });
    return const [];
  }
}

/// A transport that is up and does nothing: `isActive` is what the restart
/// waits on, and 512-byte frames are what the file is cut into.
class _LiveTransport extends Transport {
  @override
  bool get supportsCli => false;

  @override
  FlipperMode get initialMode => FlipperMode.rpc;

  @override
  Future<void> open() async {}

  @override
  Future<void> rawWrite(Uint8List bytes) async {}

  @override
  Future<void> nudgeCli() async {}

  @override
  Future<void> doClose() async {}
}

List<int> _bytes(int length) => List<int>.generate(length, (i) => i & 0xff);

void main() {
  late List<String> warnings;
  late List<String> errors;
  setUp(() {
    warnings = [];
    errors = [];
    Log.sink = (level, message) {
      if (level == FlipperLogLevel.warning) warnings.add(message);
      if (level == FlipperLogLevel.error) errors.add(message);
    };
  });
  tearDown(() => Log.sink = null);

  // The regression. Both sentences are raised verbatim by the library -
  // `client.dart` and `session/session.dart` for the first,
  // `transport/ble/link.dart` for the second - and neither matched the
  // case-sensitive `contains` that `isLinkDropError` used to do, while the
  // dialog for the same event said "out of range".
  //
  // Written out rather than built from the constants on purpose: these are the
  // strings the sites actually hold, so rewording a constant fails here
  // instead of quietly taking the restart away again.
  group('an upload the link dies under', () {
    for (final sentence in const [
      'Cannot fetch device info: no active transport',
      'BLE transport closed',
      noActiveTransportMessage,
      transportClosedMessage,
      'Disconnected: link lost',
    ]) {
      test('restarts after "$sentence"', () async {
        final file = _bytes(2000);
        final client = _Flipper(failAttemptOneWith: StateError(sentence));

        await client.storageWriteChunked('/ext/nfc/x.nfc', file);

        expect(client.attempts, hasLength(2), reason: 'it restarted once');
        expect(
          client.attempts.last,
          file,
          reason: 'and sent the whole file again, from offset 0',
        );
        expect(
          client.waits,
          hasLength(1),
          reason: 'after waiting for the session back',
        );
      });
    }

    // The reconnect's own deadline, not a guess at it: the 30 s this was
    // gave up on reconnects that were still allowed to succeed.
    test('waits as long as the reconnect may take, and the settle', () async {
      final client = _Flipper(
        failAttemptOneWith: FlipperTransportError('BLE write failed'),
      )..reconnectTimeout = const Duration(seconds: 42);

      await client.storageWriteChunked('/ext/nfc/x.nfc', _bytes(2000));

      expect(client.waits, [
        FlipperClient.reconnectSettle + const Duration(seconds: 42),
      ]);
    });

    test('restarts after a transport error', () async {
      final file = _bytes(2000);
      final client = _Flipper(
        failAttemptOneWith: FlipperTransportError('BLE write failed'),
      );

      await client.storageWriteChunked('/ext/nfc/x.nfc', file);

      expect(client.attempts, hasLength(2));
      expect(client.attempts.last, file);
    });

    // Once, not until it works: a link that keeps dying would otherwise upload
    // the same file forever. The second sentence differs from the first so the
    // failure the caller gets is identifiably the restart's own.
    test(
      'restarts once, then gives the second failure to the caller',
      () async {
        final client = _Flipper(
          failAttemptOneWith: StateError('BLE transport closed'),
          failLaterWith: StateError('BLE transport closed again'),
          laterDropAtFrame: 1,
        );

        await expectLater(
          client.storageWriteChunked('/ext/nfc/x.nfc', _bytes(2000)),
          throwsA(
            isStateError.having(
              (e) => e.message,
              'message',
              'BLE transport closed again',
            ),
          ),
        );

        expect(client.attempts, hasLength(2));
        expect(client.waits, hasLength(1));
        expect(errors, [
          '[Storage] write "/ext/nfc/x.nfc" failed after its restart, '
              '0 of 4 frames sent: Bad state: BLE transport closed again',
        ]);
      },
    );

    // The other half of the wait: a reconnect that does not finish must hand
    // the original failure over rather than send the file into a dead session.
    test('is not restarted when the session does not come back', () async {
      final client = _Flipper(
        failAttemptOneWith: StateError('BLE transport closed'),
      )..waitAnswer = () async => false;

      await expectLater(
        client.storageWriteChunked('/ext/nfc/x.nfc', _bytes(2000)),
        throwsA(
          isStateError.having(
            (e) => e.message,
            'message',
            'BLE transport closed',
          ),
        ),
      );

      expect(client.waits, hasLength(1), reason: 'it asked');
      expect(
        client.attempts,
        hasLength(1),
        reason: 'and took no for an answer',
      );
    });
  });

  // A firmware's resources take longer over Bluetooth than some links last,
  // and one restart was all they had. qUnleashed#750.
  group('a persistent upload', () {
    const path = '/ext/update/resources.ths';
    final file = _bytes(10 * 512);

    test('is sent again after every drop, and arrives whole', () async {
      // The last one drops before a frame is out.
      final client = _Flipper(dropsAt: [3, 5, 4, 6, 6, 1]);
      var restarts = 0;

      await client.storageWriteChunked(
        path,
        file,
        persistent: true,
        onRestart: () => restarts++,
      );

      expect(restarts, 6);
      expect(client.attempts, hasLength(7));
      expect(client.attempts.last, file);
      expect(client.waits, hasLength(6));
      expect(errors, isEmpty);
    });

    // The fourth attempt is the furthest, so the two that got no further before
    // it no longer count.
    test('ends once three restarts in a row got no further', () async {
      final client = _Flipper(dropsAt: [5, 4, 3, 7, 7, 2, 6, 9]);

      await expectLater(
        client.storageWriteChunked(path, file, persistent: true),
        throwsStateError,
      );

      expect(client.attempts, hasLength(7));
      expect(errors, [
        '[Storage] write "$path" failed after 6 restarts, '
            '5 of 10 frames sent: Bad state: BLE transport closed',
      ]);
    });

    test('ends too when no attempt gets a frame out', () async {
      final client = _Flipper(dropsAt: List.filled(9, 1));

      await expectLater(
        client.storageWriteChunked(path, file, persistent: true),
        throwsStateError,
      );

      expect(client.attempts, hasLength(4));
    });

    test('ends when the session does not come back', () async {
      final client = _Flipper(dropsAt: [3, 5])..waitAnswer = () async => false;
      var restarts = 0;

      await expectLater(
        client.storageWriteChunked(
          path,
          file,
          persistent: true,
          onRestart: () => restarts++,
        ),
        throwsStateError,
      );

      expect(client.attempts, hasLength(1));
      expect(restarts, 0);
    });

    test('is not sent again for anything but a drop', () async {
      final client = _Flipper(failAttemptOneWith: TimeoutException('rpc'));

      await expectLater(
        client.storageWriteChunked(path, file, persistent: true),
        throwsA(isA<TimeoutException>()),
      );

      expect(client.attempts, hasLength(1));
    });
  });

  group('an upload that fails for a reason a reconnect cannot fix', () {
    // What a frame that waited too long to go out fails with: the Flipper is
    // still there and still busy, and the session it would restart into is
    // the one waiting on it. queued_frame_error_test.dart covers the queue.
    test('is not restarted when the Flipper stops answering', () async {
      final client = _Flipper(
        failAttemptOneWith: TimeoutException('Multi-frame RPC timeout'),
      );

      await expectLater(
        client.storageWriteChunked('/ext/nfc/x.nfc', _bytes(2000)),
        throwsA(isA<TimeoutException>()),
      );

      expect(client.attempts, hasLength(1));
      expect(client.waits, isEmpty);
    });

    test('is not restarted and reaches the caller', () async {
      final client = _Flipper(
        failAttemptOneWith: FlipperRpcStorageNotExistException(
          Main()
            ..commandId = 1
            ..commandStatus = CommandStatus.ERROR_STORAGE_NOT_EXIST,
        ),
      );

      await expectLater(
        client.storageWriteChunked('/ext/nope/x.nfc', _bytes(2000)),
        throwsA(isA<FlipperRpcStorageNotExistException>()),
      );

      expect(client.attempts, hasLength(1));
      expect(client.waits, isEmpty);
    });

    // The near miss the shared reading has to keep out: a firmware error whose
    // text happens to be about storage, not about the link.
    test('a storage error naming no transport is not a drop', () async {
      final client = _Flipper(
        failAttemptOneWith: StateError('Storage error: ERROR_STORAGE_DENIED'),
      );

      await expectLater(
        client.storageWriteChunked('/ext/nfc/x.nfc', _bytes(2000)),
        throwsA(isStateError),
      );

      expect(client.attempts, hasLength(1));
      expect(client.waits, isEmpty);
    });
  });

  // Over USB an upload stops every 16 frames for a ping's answer. One that
  // went missing used to end the upload, and with it a firmware install, on a
  // link that was up and a Flipper that had taken every frame. qUnleashed#733.
  group('a pacing ping that gets no answer', () {
    TimeoutException unanswered(int ping) =>
        TimeoutException('RPC timeout for ping $ping');

    test('is sent once more, each time, and the upload goes on', () async {
      final file = _bytes(20000);
      final client = _Flipper()
        ..onPing = (ping) {
          if (ping.isOdd) throw unanswered(ping);
        };

      await client.storageWriteChunked('/ext/update/x.bin', file);

      expect(client.attempts, [file], reason: 'nothing was sent twice');
      expect(client.pings, 4);
      expect(warnings, [
        for (final frames in [16, 32])
          '[Storage] write "/ext/update/x.bin": no answer to a ping after '
              '$frames frames, asking once more',
      ]);
      expect(errors, isEmpty);
    });

    test('ends the upload when the second one gets none either', () async {
      final client = _Flipper()..onPing = (ping) => throw unanswered(ping);

      await expectLater(
        client.storageWriteChunked('/ext/update/x.bin', _bytes(20000)),
        throwsA(
          isA<TimeoutException>().having(
            (e) => e.message,
            'message',
            'RPC timeout for ping 2',
          ),
        ),
      );

      expect(client.pings, 2);
      expect(client.attempts, hasLength(1), reason: 'and is not restarted');
      expect(client.waits, isEmpty);
    });

    test('is not sent again for an upload cancelled meanwhile', () async {
      var cancelled = false;
      final client = _Flipper()
        ..onPing = (ping) {
          cancelled = true;
          throw unanswered(ping);
        };

      await expectLater(
        client.storageWriteChunked(
          '/ext/update/x.bin',
          _bytes(20000),
          isCancelled: () => cancelled,
        ),
        throwsA(isA<FlipperWriteCancelledException>()),
      );

      expect(client.pings, 1);
      expect(client.framesTaken, 16);
      expect(warnings, [contains('16 frame(s) of it were handed to the link')]);
    });

    // Only a missing answer is asked for again. A link that dropped is the
    // restart's to deal with.
    test('is not what a dropped link is', () async {
      final file = _bytes(20000);
      final client = _Flipper()
        ..onPing = (ping) {
          if (ping == 1) throw FlipperTransportError('USB stream closed');
        };

      await client.storageWriteChunked('/ext/update/x.bin', file);

      expect(client.attempts, [hasLength(8192), file]);
      expect(client.waits, hasLength(1));
      expect(client.pings, 3, reason: 'one lost, two in the restart');
    });
  });

  // A cancel pressed while the upload waits for its link. Nothing is sent and
  // nothing deleted then: from here it cannot be known whether the lost
  // attempt reached the Flipper. If it did not, the file being replaced is
  // whole, and deleting it would cost the user the file they had.
  // dart-flipperlib#40. If it did, a partial file is there, and the warning
  // is what says so: the caller hears only "cancelled".
  group('an upload cancelled while it waits for its link', () {
    test('leaves the file whole when no frame had gone out', () async {
      var cancelled = false;
      final client =
          _Flipper(
              failAttemptOneWith: StateError('BLE transport closed'),
              dropAtFrame: 1,
            )
            ..waitAnswer = () async {
              cancelled = true;
              return true;
            };

      await expectLater(
        client.storageWriteChunked(
          '/ext/nfc/x.nfc',
          _bytes(2000),
          isCancelled: () => cancelled,
        ),
        throwsA(isA<FlipperWriteCancelledException>()),
      );

      expect(client.attempts, [<int>[]], reason: 'nothing went out, ever');
      expect(client.deletes, 0, reason: 'and the file is left as it was');
      expect(warnings, isEmpty, reason: 'with no partial file to speak of');
    });

    test(
      'deletes nothing when frames had gone out, and says one may be left',
      () async {
        var cancelled = false;
        final client =
            _Flipper(failAttemptOneWith: StateError('BLE transport closed'))
              ..waitAnswer = () async {
                cancelled = true;
                return true;
              };

        await expectLater(
          client.storageWriteChunked(
            '/ext/nfc/x.nfc',
            _bytes(2000),
            isCancelled: () => cancelled,
          ),
          throwsA(isA<FlipperWriteCancelledException>()),
        );

        expect(client.attempts, hasLength(1), reason: 'no restart');
        expect(client.deletes, 0);
        expect(warnings, [
          '[Storage] write "/ext/nfc/x.nfc" cancelled without deleting its '
              'partial file (the write failed: Bad state: BLE transport '
              'closed); 1 frame(s) of it were handed to the link, so one may '
              'be left in its place',
        ]);
      },
    );

    test('ends a wait that has not answered', () async {
      var cancelled = false;
      final client =
          _Flipper(failAttemptOneWith: StateError('BLE transport closed'))
            ..waitAnswer = () {
              Timer.run(() => cancelled = true);
              return Completer<bool>().future;
            };

      await expectLater(
        client
            .storageWriteChunked(
              '/ext/nfc/x.nfc',
              _bytes(2000),
              isCancelled: () => cancelled,
            )
            .timeout(const Duration(seconds: 3)),
        throwsA(isA<FlipperWriteCancelledException>()),
      );

      expect(client.attempts, hasLength(1));
      expect(client.deletes, 0);
      expect(warnings, [contains('1 frame(s) of it were handed to the link')]);
    });
  });

  // A cancel the restart meets. It is the same cancel as any other: what the
  // restart's link failing under it leaves on the Flipper is said, and the
  // caller hears that it was cancelled, not how the link failed.
  group('a restart that is cancelled', () {
    test('as its link drops again says what it left', () async {
      var drops = 0;
      var cancelled = false;
      final client = _Flipper(
        failAttemptOneWith: StateError('BLE transport closed'),
        failLaterWith: StateError('BLE transport closed again'),
        onDrop: () => cancelled = ++drops == 2,
      );

      await expectLater(
        client.storageWriteChunked(
          '/ext/nfc/x.nfc',
          _bytes(2000),
          isCancelled: () => cancelled,
        ),
        throwsA(isA<FlipperWriteCancelledException>()),
      );

      expect(client.attempts, hasLength(2));
      expect(warnings, [
        '[Storage] write "/ext/nfc/x.nfc" cancelled without deleting its '
            'partial file (the write failed: Bad state: BLE transport closed '
            'again); 1 frame(s) of it were handed to the link, so one may be '
            'left in its place',
      ]);
    });

    // After the wait and before the restart's first frame: the restart sends
    // nothing, and what the lost attempt left is said - with no failure in
    // the sentence, because the cancel was not one.
    test('before its first frame says what the lost attempt left', () async {
      final client = _Flipper(
        failAttemptOneWith: StateError('BLE transport closed'),
      );

      await expectLater(
        client.storageWriteChunked(
          '/ext/nfc/x.nfc',
          _bytes(2000),
          isCancelled: () => client.attempts.length == 2,
        ),
        throwsA(isA<FlipperWriteCancelledException>()),
      );

      expect(client.attempts, [hasLength(512), isEmpty]);
      expect(client.framesTaken, 1, reason: 'the restart sent nothing');
      expect(warnings, [
        '[Storage] write "/ext/nfc/x.nfc" cancelled without deleting its '
            'partial file; 1 frame(s) of it were handed to the link, so one '
            'may be left in its place',
      ]);
    });
  });

  // A cancel with no link drop anywhere. Before the first frame nothing has
  // reached the Flipper, and the empty frame that closes a write would open
  // the file being replaced - truncating it - for the delete after it to
  // remove: an app update cancelled before it began would uninstall the app.
  group('an upload cancelled on a live link', () {
    test('before its first frame sends nothing and deletes nothing', () async {
      final client = _Flipper();

      await expectLater(
        client.storageWriteChunked(
          '/ext/apps/x.fap',
          _bytes(2000),
          isCancelled: () => true,
        ),
        throwsA(isA<FlipperWriteCancelledException>()),
      );

      expect(client.framesTaken, 0);
      expect(client.deletes, 0);
      expect(warnings, isEmpty);
    });

    test('after it closes the write and deletes what it wrote', () async {
      final client = _Flipper();

      await expectLater(
        client.storageWriteChunked(
          '/ext/apps/x.fap',
          _bytes(2000),
          isCancelled: () => client.framesTaken == 1,
        ),
        throwsA(isA<FlipperWriteCancelledException>()),
      );

      expect(client.framesTaken, 2, reason: 'a frame, then the empty one');
      expect(client.deletes, 1);
    });
  });

  // A cancel decided while the link was dying is a cancel, not a restart, and
  // nothing waits for the link on its behalf.
  group('an upload cancelled as the link died', () {
    test('is not restarted and says it was cancelled', () async {
      var dropped = false;
      final client = _Flipper(
        failAttemptOneWith: StateError('BLE transport closed'),
        onDrop: () => dropped = true,
      );

      await expectLater(
        client.storageWriteChunked(
          '/ext/nfc/x.nfc',
          _bytes(2000),
          isCancelled: () => dropped,
        ),
        throwsA(
          isA<FlipperWriteCancelledException>().having(
            (e) => e.path,
            'path',
            '/ext/nfc/x.nfc',
          ),
        ),
      );

      expect(client.attempts, hasLength(1));
      expect(client.waits, isEmpty, reason: 'a cancel never reaches the wait');
      expect(warnings, [
        '[Storage] write "/ext/nfc/x.nfc" cancelled without deleting its '
            'partial file (the write failed: Bad state: BLE transport '
            'closed); 1 frame(s) of it were handed to the link, so one may be '
            'left in its place',
      ], reason: 'and the partial file it may leave is said');
    });

    // Not only a drop: any failure the caller meets while cancelling is the
    // cancel it asked for, and the warning names what the write failed with.
    test('is a cancel whatever the write failed with', () async {
      var failed = false;
      final client = _Flipper(
        failAttemptOneWith: TimeoutException('Multi-frame RPC timeout'),
        onDrop: () => failed = true,
      );

      await expectLater(
        client.storageWriteChunked(
          '/ext/nfc/x.nfc',
          _bytes(2000),
          isCancelled: () => failed,
        ),
        throwsA(isA<FlipperWriteCancelledException>()),
      );

      expect(client.waits, isEmpty);
      expect(warnings, [
        contains('(the write failed: TimeoutException: Multi-frame RPC'),
      ]);
    });

    test('says nothing of a partial file when no frame went out', () async {
      var dropped = false;
      final client = _Flipper(
        failAttemptOneWith: StateError('BLE transport closed'),
        onDrop: () => dropped = true,
        dropAtFrame: 1,
      );

      await expectLater(
        client.storageWriteChunked(
          '/ext/nfc/x.nfc',
          _bytes(2000),
          isCancelled: () => dropped,
        ),
        throwsA(isA<FlipperWriteCancelledException>()),
      );

      expect(warnings, isEmpty);
    });
  });
}
