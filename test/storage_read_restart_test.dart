import 'dart:async';
import 'dart:math';

import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';

/// Going on with a read the link dropped under. dart-flipperlib#42.
///
/// `storageWriteChunked` waited for the automatic reconnect and sent the file
/// again; `storageReadChunked` rethrew. Every caller that needed a read to
/// survive a reconnect built its own wait and retry, and the copies in the app
/// disagreed on what a drop was, how long to wait and whether a cancel could
/// end the wait.
///
/// The seam is `callRpcFrames`, as in `storage_read_cancel_test.dart`: the
/// read is an extension, so the real body runs. The fake answers each window
/// in 512-byte frames and drops the link where a case says.
class _Flipper extends FlipperClient {
  _Flipper(
    this.file, {
    this.honoursRanges = true,
    this.dropAt = const {},
    this.dropWith,
    this.onDrop,
    this.everyErrorIsADrop = false,
  });

  final List<int> file;
  final bool honoursRanges;

  /// The requests, by their position in [requests], that the link drops
  /// under, and how many frames of each get through first.
  final Map<int, int> dropAt;

  /// What a drop throws. A transport error unless a case says otherwise.
  final Object? dropWith;

  /// Run as the link drops, for a case that cancels at that moment.
  final void Function()? onDrop;

  /// A drop test that takes every error for a drop. No cancel reads as one
  /// to the real test, but a cancel has to reach the caller as it is whatever
  /// that test answers - and a fake that answers yes to everything stands in
  /// for one that cannot answer at all, as one of the app's own fakes could
  /// not.
  final bool everyErrorIsADrop;

  /// The offset of every window asked for, in order.
  final requests = <int>[];

  /// How many times the read asked for the session back, and for how long.
  final waits = <Duration>[];

  /// What a wait answers. A wait that never answers is a reconnect still
  /// under way.
  Future<bool> Function() waitAnswer = () async => true;

  @override
  Future<bool> waitForRpcSession(Duration timeout) {
    waits.add(timeout);
    return waitAnswer();
  }

  @override
  bool isLinkDropError(Object error) =>
      everyErrorIsADrop || super.isLinkDropError(error);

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
    final req = request.storageReadRequest;
    final drop = dropAt[requests.length];
    requests.add(req.offset);
    final start = honoursRanges ? min(req.offset, file.length) : 0;
    final end = honoursRanges
        ? min(start + req.size, file.length)
        : file.length;
    var pos = start;
    var frames = 0;
    do {
      await Future<void>.delayed(Duration.zero);
      if (frames == drop) {
        onDrop?.call();
        throw dropWith ?? FlipperTransportError('BLE link lost');
      }
      final chunkEnd = min(pos + 512, end);
      onFrame?.call(
        Main()
          ..hasNext = chunkEnd < end
          ..storageReadResponse = (ReadResponse()
            ..ranged = honoursRanges
            ..file = (File()..data = file.sublist(pos, chunkEnd))),
      );
      frames++;
      pos = chunkEnd;
    } while (pos < end);
    return const [];
  }
}

List<int> _bytes(int length) =>
    List<int>.generate(length, (i) => (i * 7 + i ~/ 256) & 0xff);

void main() {
  // Four windows: 0, 8192, 16384, 24576.
  final file = _bytes(30000);

  group('a read the link drops under', () {
    test('goes on from the window it lost, and the file is whole', () async {
      // Three frames of the second window arrive before the drop. They are
      // asked for again, so keeping them would put 1536 bytes in twice.
      final client = _Flipper(file, dropAt: {1: 3});

      final bytes = await client.storageReadChunked('/ext/x');

      expect(bytes, file);
      expect(client.requests, [0, 8192, 8192, 16384, 24576]);
      expect(client.waits, hasLength(1));
    });

    test('waits as long as the reconnect may take, and the settle', () async {
      final client = _Flipper(file, dropAt: {1: 0})
        ..reconnectTimeout = const Duration(seconds: 42);

      await client.storageReadChunked('/ext/x');

      expect(client.waits, [
        FlipperClient.reconnectSettle + const Duration(seconds: 42),
      ]);
    });

    test('from firmware without ranges, starts again from the beginning', () {
      final client = _Flipper(file, honoursRanges: false, dropAt: {0: 20});

      expect(client.storageReadChunked('/ext/x'), completion(file));
    });

    // Once, as the write does: a link that keeps dropping would otherwise
    // read the same file forever.
    test('goes on once, then gives the second drop to the caller', () async {
      final client = _Flipper(file, dropAt: {1: 2, 3: 1});

      await expectLater(
        client.storageReadChunked('/ext/x'),
        throwsA(isA<FlipperTransportError>()),
      );
      expect(client.requests, [0, 8192, 8192, 16384]);
      expect(client.waits, hasLength(1));
    });

    test('hands the drop over when the session does not come back', () async {
      final client = _Flipper(file, dropAt: {1: 2})
        ..waitAnswer = () async => false;

      await expectLater(
        client.storageReadChunked('/ext/x'),
        throwsA(isA<FlipperTransportError>()),
      );
      expect(client.requests, [0, 8192]);
    });

    // A cancel pressed while the read waits for its Flipper. The wait below
    // never answers, which is a reconnect still under way: only the cancel
    // can end it.
    test('ends at a cancel during the wait', () async {
      var cancelled = false;
      final client = _Flipper(file, dropAt: {1: 2})
        ..waitAnswer = () {
          Timer.run(() => cancelled = true);
          return Completer<bool>().future;
        };

      await expectLater(
        client
            .storageReadChunked('/ext/x', isCancelled: () => cancelled)
            .timeout(const Duration(seconds: 3)),
        throwsA(isA<FlipperReadCancelledException>()),
      );
      expect(client.requests, [0, 8192]);
    });

    test('asks for no more windows after a cancel during a wait that the '
        'session came back from', () async {
      var cancelled = false;
      final client = _Flipper(file, dropAt: {1: 2})
        ..waitAnswer = () async {
          cancelled = true;
          return true;
        };

      await expectLater(
        client.storageReadChunked('/ext/x', isCancelled: () => cancelled),
        throwsA(isA<FlipperReadCancelledException>()),
      );
      expect(client.requests, [0, 8192]);
    });

    // As the write does: a read its caller had given up on by the time the
    // link went has nobody to go on for.
    test(
      'is not waited for when it was cancelled as the link dropped',
      () async {
        var cancelled = false;
        final client = _Flipper(
          file,
          dropAt: {1: 2},
          onDrop: () => cancelled = true,
        );

        await expectLater(
          client.storageReadChunked('/ext/x', isCancelled: () => cancelled),
          throwsA(isA<FlipperReadCancelledException>()),
        );
        expect(client.waits, isEmpty);
        expect(client.requests, [0, 8192]);
      },
    );

    // The cancel poll belongs to the wait. A read that went on and finished
    // must not leave it asking, five times a second, for as long as the app
    // runs.
    test('stops asking whether it is cancelled once it has gone on', () async {
      var asks = 0;
      final client = _Flipper(file, dropAt: {1: 2})
        ..waitAnswer = () async {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          return true;
        };

      final bytes = await client.storageReadChunked(
        '/ext/x',
        isCancelled: () {
          asks++;
          return false;
        },
      );
      expect(bytes, file);

      final atReturn = asks;
      await Future<void>.delayed(const Duration(milliseconds: 450));
      expect(asks, atReturn);
    });
  });

  // A cancel at a frame is not a link drop, whatever the drop test says of
  // it. Taken for one, it would end as a fresh cancel whose `drained` has
  // nothing to wait for - while the window it left is still arriving, and
  // the caller that waits on `drained` for a quiet link starts its next
  // request into a busy one.
  group('a read cancelled at a frame', () {
    test('keeps the window still in flight in its drained', () async {
      var frames = 0;
      final client = _Flipper(file, everyErrorIsADrop: true);

      Object? caught;
      try {
        await client.storageReadChunked(
          '/ext/x',
          isCancelled: () => ++frames > 3,
        );
      } catch (e) {
        caught = e;
      }

      expect(caught, isA<FlipperReadCancelledException>());
      var drained = false;
      unawaited(
        (caught! as FlipperReadCancelledException).drained.then(
          (_) => drained = true,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(drained, isFalse, reason: 'twelve frames of the window to go');
      expect(client.waits, isEmpty);
      expect(client.requests, [0]);
    });
  });

  group('a read that fails for a reason a reconnect cannot fix', () {
    test('is not waited for when the Flipper stops answering', () async {
      final client = _Flipper(
        file,
        dropAt: {1: 2},
        dropWith: TimeoutException('RPC timeout'),
      );

      await expectLater(
        client.storageReadChunked('/ext/x'),
        throwsA(isA<TimeoutException>()),
      );
      expect(client.waits, isEmpty);
      expect(client.requests, [0, 8192]);
    });
  });
}
