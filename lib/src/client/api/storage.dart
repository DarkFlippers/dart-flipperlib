import 'dart:async';
import 'dart:typed_data';

import '../../../protobuf.dart';
import '../../common/log.dart';
import '../../model/device.dart';
import '../../model/enums.dart';
import '../../model/exceptions.dart';
import '../../transport/ble/ble.dart';
import '../../transport/transport.dart';
import '../client.dart';

const storageReadWindow = 8192;

/// How often a transfer waiting for its link to come back asks whether it was
/// cancelled meanwhile.
const _cancelPoll = Duration(milliseconds: 200);

/// How many restarts in a row a persistent upload may make without getting
/// further into the file than an attempt before them.
const _maxFruitlessRestarts = 3;

extension FlipperStorageApi on FlipperClient {
  Future<FlipperRpcBatch<ListResponse>> storageList(
    ListRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
  }) {
    return callRpc(
      Main(storageListRequest: request),
      (frame) =>
          frame.hasStorageListResponse() ? frame.storageListResponse : null,
      timeout: timeout,
      priority: priority,
    );
  }

  Future<FlipperRpcBatch<ReadResponse>> storageRead(
    ReadRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
  }) {
    return callRpc(
      Main(storageReadRequest: request),
      (frame) =>
          frame.hasStorageReadResponse() ? frame.storageReadResponse : null,
      timeout: timeout,
      priority: priority,
    );
  }

  /// Reads [path], reporting incremental progress as response frames arrive.
  /// When [expectedSize] is > 0 (e.g. the size from a prior directory listing),
  /// [onProgress] is called with a 0..1 ratio of bytes received; it always
  /// fires once with 1.0 on completion. Returns the assembled file bytes.
  ///
  /// The file is pulled in windows of [storageReadWindow] bytes, each an
  /// ordinary read request with an offset and a size, one at a time. Nothing
  /// stays open on the firmware between windows, and any other request simply
  /// runs in between. Firmware that does not know offsets answers the first
  /// window with the whole file and without the `ranged` flag; that reply is
  /// taken as the file.
  ///
  /// Background by default because that is what it is: a file belongs to one
  /// Flipper and pulling it takes as long as it takes. Nothing on screen is
  /// blocked on an individual frame, and jumping the queue ahead of the
  /// readings the UI does need buys nothing.
  ///
  /// [isCancelled] is asked once per received frame, and while the read waits
  /// for a link that dropped (see below). When it answers true at a frame this
  /// throws [FlipperReadCancelledException] at that frame, releases the bytes
  /// gathered so far and sends no further windows. The window in flight
  /// finishes on its own - counted, no longer kept - and stays registered
  /// until then, which is what keeps the session's own bookkeeping honest:
  /// [FlipperClient.storageBusy] still reports the link as busy and everything
  /// that defers to a busy link keeps deferring. The exception's `drained`
  /// completes when that window has arrived, and [onProgress] goes on counting
  /// its frames until then: the bytes are still crossing the link, and a bar
  /// that froze at the cancel would look like an app that hung - the more so
  /// on firmware that answers a window with the whole file.
  ///
  /// The limit worth knowing: while a window is in flight, the question is
  /// only asked when a frame arrives. A transfer that has stalled consults
  /// nothing, so the caller waits out [timeout] as it would have anyway. This
  /// cancels a read that is moving, or one waiting for its link.
  ///
  /// A link that drops under the read is waited for, as it is for
  /// [storageWriteChunked], and the read goes on from the start of the window
  /// it lost, once: a second drop reaches the caller. Each window is a request
  /// of its own, so the windows already in hand stay. Firmware that sends the
  /// whole file in one reply starts again from the beginning. A cancel during
  /// the wait ends the read there, with no window in flight, and a read
  /// already cancelled when its link dropped is not waited for at all.
  Future<List<int>> storageReadChunked(
    String path, {
    int expectedSize = 0,
    void Function(double progress)? onProgress,
    Duration timeout = const Duration(minutes: 5),
    FlipperRequestPriority priority = FlipperRequestPriority.background,
    bool Function()? isCancelled,
  }) async {
    // Data is collected per frame into a byte builder and the frames are not
    // retained: holding every protobuf frame plus a growable List<int> copy
    // multiplied a large file's footprint by an order of magnitude.
    final bytes = BytesBuilder(copy: true);
    // Completed from inside onFrame, which is the only per-frame hook there is:
    // a throw from there is caught and logged by PendingRpc and would never
    // reach this caller.
    final cancelled = Completer<Never>();
    var abandoned = false;
    var framesSeen = 0;
    var total = 0;
    var ranged = true;
    Future<int>? inFlight;

    Future<int> readWindow(int offset) {
      var received = 0;
      final request = ReadRequest(
        path: path,
        offset: offset,
        size: storageReadWindow,
      );
      return callRpcFrames(
        Main(storageReadRequest: request),
        timeout: timeout,
        priority: priority,
        retainFrames: false,
        onFrame: (frame) {
          framesSeen++;
          // Latched: every later frame of the drain would otherwise ask the
          // predicate again, get the same answer, and complete an already
          // completed Completer - which throws, inside a callback PendingRpc
          // catches and logs, so it would surface as a mystery rather than as
          // this.
          if (!abandoned && (isCancelled?.call() ?? false)) {
            abandoned = true;
            // Released now, not at the end of the drain: a read nobody is
            // waiting for must not go on holding a partial file - which for a
            // nonce log is megabytes.
            bytes.clear();
            Log.info(
              '[Storage] read "$path" cancelled after $framesSeen frames; '
              'the window in flight is still draining',
            );
            cancelled.completeError(
              FlipperReadCancelledException(
                path,
                drained: inFlight?.then((_) {}, onError: (_) {}),
              ),
            );
          }
          if (!frame.hasStorageReadResponse()) return;
          final resp = frame.storageReadResponse;
          if (!resp.ranged) ranged = false;
          if (!resp.hasFile()) return;
          if (offset + received != total) return;
          received += resp.file.data.length;
          total += resp.file.data.length;
          if (!abandoned) bytes.add(resp.file.data);
          if (expectedSize > 0) {
            onProgress?.call((total / expectedSize).clamp(0.0, 1.0));
          }
        },
      ).then((_) => received);
    }

    try {
      var offset = 0;
      var restarted = false;
      while (true) {
        // Future.any attaches an error handler to both, so whichever loses -
        // the abandoned window failing on a link drop mid-drain, most likely -
        // is handled rather than reaching the zone as [uncaught].
        inFlight = readWindow(offset);
        final int got;
        try {
          got = await Future.any([inFlight, cancelled.future]);
        } catch (e) {
          // The cancel goes to the caller as it is: its `drained` is the
          // window still in flight.
          if (e is FlipperReadCancelledException) rethrow;
          if (restarted || !isLinkDropError(e)) rethrow;
          restarted = true;
          Log.info(
            '[Storage] read "$path" interrupted by link drop at $offset: $e',
          );
          final restored = await _restoredForRestart(isCancelled);
          if (isCancelled?.call() ?? false) {
            throw FlipperReadCancelledException(path);
          }
          if (!restored) rethrow;
          // The window that was lost may have delivered part of itself. It is
          // asked for again from its start, so that part goes.
          if (total > offset) {
            final kept = bytes.takeBytes();
            bytes.add(Uint8List.sublistView(kept, 0, offset));
            total = offset;
          }
          Log.info('[Storage] link restored, reading "$path" from $offset');
          continue;
        }
        offset += got;
        if (!ranged || got < storageReadWindow) break;
      }
    } catch (_) {
      abandoned = true;
      rethrow;
    }
    onProgress?.call(1.0);
    return bytes.takeBytes();
  }

  Future<List<Main>> storageWrite(
    WriteRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.background,
  }) {
    return callRpcFrames(
      Main(storageWriteRequest: request),
      timeout: timeout,
      priority: priority,
    );
  }

  /// Ordinary priority, not foreground: removing a file acts on one Flipper's
  /// storage, so it belongs to whatever task is doing that - foreground would
  /// send it to whichever device is on screen when it goes out.
  Future<List<Main>> storageDelete(
    DeleteRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
  }) {
    return callRpcFrames(
      Main(storageDeleteRequest: request),
      timeout: timeout,
      priority: priority,
    );
  }

  /// Ordinary priority, for the same reason as [storageDelete]: the directory
  /// is made on the Flipper the task is writing to, not on the one on screen.
  Future<List<Main>> storageMkdir(
    MkdirRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
  }) {
    return callRpcFrames(
      Main(storageMkdirRequest: request),
      timeout: timeout,
      priority: priority,
    );
  }

  Future<FlipperRpcBatch<Md5sumResponse>> storageMd5sum(
    Md5sumRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
  }) {
    return callRpc(
      Main(storageMd5sumRequest: request),
      (frame) =>
          frame.hasStorageMd5sumResponse() ? frame.storageMd5sumResponse : null,
      timeout: timeout,
      priority: priority,
    );
  }

  Future<FlipperRpcBatch<StatResponse>> storageStat(
    StatRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
  }) {
    return callRpc(
      Main(storageStatRequest: request),
      (frame) =>
          frame.hasStorageStatResponse() ? frame.storageStatResponse : null,
      timeout: timeout,
      priority: priority,
    );
  }

  Future<FlipperRpcBatch<InfoResponse>> storageInfo(
    InfoRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.foreground,
  }) {
    return callRpc(
      Main(storageInfoRequest: request),
      (frame) =>
          frame.hasStorageInfoResponse() ? frame.storageInfoResponse : null,
      timeout: timeout,
      priority: priority,
    );
  }

  Future<List<Main>> storageRename(
    RenameRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
  }) {
    return callRpcFrames(
      Main(storageRenameRequest: request),
      timeout: timeout,
      priority: priority,
    );
  }

  Future<List<Main>> storageBackupCreate(
    BackupCreateRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.background,
  }) {
    return callRpcFrames(
      Main(storageBackupCreateRequest: request),
      timeout: timeout,
      priority: priority,
    );
  }

  Future<List<Main>> storageBackupRestore(
    BackupRestoreRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.background,
  }) {
    return callRpcFrames(
      Main(storageBackupRestoreRequest: request),
      timeout: timeout,
      priority: priority,
    );
  }

  // On modern Flipper firmware, `/int` is aliased onto the SD card, so
  // `storageInfo("/int")` returns the SD card's total/free — not the actual
  // footprint of files in the internal namespace. Use this instead to get the
  // real used-bytes count via recursive directory walk.
  Future<int> storageDu(
    String path, {
    Duration timeout = const Duration(seconds: 30),
    FlipperRequestPriority priority = FlipperRequestPriority.background,
  }) async {
    var total = 0;
    final queue = <String>[path];
    while (queue.isNotEmpty) {
      final dir = queue.removeLast();
      FlipperRpcBatch<ListResponse> batch;
      try {
        batch = await storageList(
          ListRequest(path: dir),
          timeout: timeout,
          priority: priority,
        );
      } catch (e) {
        Log.error('[StorageDu] list "$dir" failed: $e');
        continue;
      }
      for (final response in batch.items) {
        for (final entry in response.file) {
          if (entry.type == File_FileType.DIR) {
            final sub = dir.endsWith('/')
                ? '$dir${entry.name}'
                : '$dir/${entry.name}';
            queue.add(sub);
          } else {
            if (Log.debugOn) {
              Log.debug(
                '[StorageDu] file "$dir/${entry.name}" size=${entry.size}',
              );
            }
            total += entry.size;
          }
        }
      }
    }
    Log.info('[StorageDu] "$path" total=$total');
    return total;
  }

  Future<FlipperRpcBatch<TimestampResponse>> storageTimestamp(
    TimestampRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
  }) {
    return callRpc(
      Main(storageTimestampRequest: request),
      (frame) => frame.hasStorageTimestampResponse()
          ? frame.storageTimestampResponse
          : null,
      timeout: timeout,
      priority: priority,
    );
  }

  /// Streams [data] to [path], in frames.
  ///
  /// Background by default: an upload belongs to one Flipper and runs for as
  /// long as the file is big. It used to be foreground, which put a firmware
  /// write ahead of everything the screen was waiting on and described the
  /// heaviest thing the app does as the most urgent.
  ///
  /// The firmware opens the target with CREATE_ALWAYS, so an existing file is
  /// truncated by the first frame — deleting it beforehand is pointless.
  /// [isCancelled] is checked before every chunk, and a cancel throws
  /// [FlipperWriteCancelledException]. Before the first frame nothing is
  /// sent, and the file being replaced is left whole. After it the
  /// firmware's write stream is closed cleanly with an empty final frame and
  /// the partial file is deleted (best effort).
  ///
  /// A link that drops mid-upload is waited for, and the upload sent again
  /// from the start, once - or, when [persistent], after every drop, until
  /// three restarts in a row have got no further into the file than an attempt
  /// before them. That is for a file big enough to take longer than the link
  /// usually lasts. A link that does not come back still ends it, and so does
  /// a session that gives up on one that keeps dropping at once. [onRestart]
  /// is called before each attempt after the first, with the link back.
  ///
  /// A cancel during that wait, or one already made when an attempt failed,
  /// sends and deletes nothing more (dart-flipperlib#40). From here it cannot
  /// be known whether a frame reached the Flipper, and so whether the file
  /// being replaced is whole or a partial one is in its place: deleting would
  /// lose the first. When frames had been handed to the link, a warning says a
  /// partial file may be left.
  ///
  /// An error the Flipper answers with, such as a full card, ends the upload
  /// there and then, and is what this throws unless [isCancelled] already
  /// answers true. The file is not sent again. What is at [path] is not
  /// deleted: when it is the open that was refused, the file that was to be
  /// replaced is still whole. dart-flipperlib#52.
  Future<void> storageWriteChunked(
    String path,
    List<int> data, {
    void Function(double progress)? onProgress,
    Duration timeout = const Duration(seconds: 300),
    FlipperRequestPriority priority = FlipperRequestPriority.background,
    bool Function()? isCancelled,
    bool persistent = false,
    void Function()? onRestart,
  }) async {
    final total = data.length;
    final rpcChunkSize = transport?.storageChunkSize ?? Transport.bleChunkSize;
    final totalFrames = total == 0
        ? 1
        : ((total + rpcChunkSize - 1) ~/ rpcChunkSize);
    Log.info(
      '[Storage] write "$path": ${total}B, $totalFrames frames, '
      'rpcChunk=$rpcChunkSize',
    );

    final pingPace = transport is! UniversalBleTransportBase;

    // Frames handed to the link, by the latest attempt that handed any. Not
    // the frames the Flipper has: BLE takes a frame into its TX window before
    // it is on the air, and a fault drops the window. With none handed over
    // the file this write replaces is whole. With some it may not be - the
    // firmware opens the target with CREATE_ALWAYS at the first frame it
    // decodes, and a session that dies closes the file and keeps what reached
    // it (rpc_storage.c, `rpc_system_storage_free`).
    var framesSent = 0;

    // The same for the attempt under way, none handed over included.
    var attemptFrames = 0;

    Future<void> ping() => callRpcFrames(
      Main(systemPingRequest: PingRequest()),
      timeout: const Duration(seconds: 15),
      priority: FlipperRequestPriority.rightNow,
      interleavable: true,
    );

    // Holds the upload until the Flipper has taken what was sent so far.
    Future<void> pace() async {
      try {
        await ping();
      } on TimeoutException {
        // The answer can be late, or lost on a link that is up, and the next
        // one says the same. It does not help when the answer came damaged:
        // what is left of it in the frame buffer spoils the next one as well.
        // qUnleashed#733.
        if (isCancelled?.call() ?? false) rethrow;
        Log.warn(
          '[Storage] write "$path": no answer to a ping after $framesSent '
          'frames, asking once more',
        );
        await ping();
      }
    }

    // Returns true when the upload was cancelled mid-stream (the firmware
    // still received a valid final frame and replied with its ACK).
    Future<bool> upload() async {
      attemptFrames = 0;
      var cancelled = false;
      await callRpcFramesMulti(
        (sendFrame) async {
          var offset = 0;
          var frameIndex = 0;
          while (true) {
            if (isCancelled?.call() ?? false) {
              // This attempt has sent nothing. The empty frame below would
              // open the target with CREATE_ALWAYS - truncating whatever is
              // there, the file being replaced or a lost attempt's partial
              // one - for the delete after it to remove: a cancel before the
              // upload began would cost the file that was there.
              if (frameIndex == 0) throw FlipperWriteCancelledException(path);
              cancelled = true;
              // Close the firmware's write stream: without a hasNext=false
              // frame its storage handler would stay in the writing state
              // until an unrelated command resets it.
              final req = WriteRequest()
                ..path = path
                ..ensureFile().data = const <int>[];
              await sendFrame(Main(hasNext: false, storageWriteRequest: req));
              Log.info(
                '[Storage] write "$path" cancelled after $frameIndex frames',
              );
              return;
            }

            final end = (offset + rpcChunkSize) > total
                ? total
                : (offset + rpcChunkSize);
            final chunk = offset == end
                ? const <int>[]
                : data.sublist(offset, end);
            final hasNext = end < total;

            final req = WriteRequest()
              ..path = path
              ..ensureFile().data = chunk;

            await sendFrame(Main(hasNext: hasNext, storageWriteRequest: req));

            offset = end;
            frameIndex++;
            framesSent = attemptFrames = frameIndex;
            if (total > 0) onProgress?.call(offset / total);
            if (!hasNext) break;

            if (pingPace && frameIndex % 16 == 0) {
              await pace();
            }
          }
          Log.info('[Storage] $frameIndex frames sent, awaiting ACK');
        },
        timeout: timeout,
        priority: priority,
      );
      return cancelled;
    }

    // An attempt that failed while the caller was cancelling anyway is a
    // cancel, and so is one cancelled during the wait for its link. Whatever
    // reached the Flipper stays there - the firmware closes a write it loses
    // and does not delete it - and nothing is deleted from here either, for
    // the reason the doc gives.
    //
    // The caller hears only that it was cancelled, so the warning is the one
    // place a partial file is mentioned - with the failure the attempt ended
    // in, when that was not the cancel itself. In a release build of the app
    // it is also the only line that ties the failure to this write: the lines
    // the transport and the session have for the drop do not name it, and
    // storage's own line that does is info.
    void throwIfCancelled(Object failure) {
      if (!(isCancelled?.call() ?? false)) return;
      if (framesSent > 0) {
        final after = failure is FlipperCancelledException
            ? ''
            : ' (the write failed: $failure)';
        Log.warn(
          '[Storage] write "$path" cancelled without deleting its partial '
          'file$after; $framesSent frame(s) of it were handed to the link, so '
          'one may be left in its place',
        );
      }
      throw FlipperWriteCancelledException(path);
    }

    // Restarted after a link drop: once, as the read is, or for as long as it
    // gets anywhere when [persistent]. The read goes on from the window it
    // lost; the write starts again from offset 0, because the firmware opens
    // the file with CREATE_ALWAYS, which replaces whatever partial file the
    // lost attempt left.
    bool cancelled;
    var furthest = -1; // Below any attempt, so the first is never fruitless.
    var fruitless = 0;
    for (var restarts = 0; ; restarts++) {
      try {
        cancelled = await upload();
        break;
      } catch (e) {
        // Not waited for: the frames before it can take the Flipper seconds,
        // and the caller has its answer.
        if (e is FlipperRpcException) unawaited(_closeRefusedWrite(path));
        throwIfCancelled(e);
        if (attemptFrames > furthest) {
          furthest = attemptFrames;
          fruitless = 0;
        } else {
          fruitless++;
        }
        final spent = persistent
            ? fruitless == _maxFruitlessRestarts
            : restarts > 0;
        if (spent || !isLinkDropError(e)) {
          final after = switch (restarts) {
            0 => '',
            1 => ' after its restart',
            _ => ' after $restarts restarts',
          };
          Log.error(
            '[Storage] write "$path" failed$after, $attemptFrames of '
            '$totalFrames frames sent: $e',
          );
          rethrow;
        }
        Log.info('[Storage] write "$path" interrupted by link drop: $e');
        final restored = await _restoredForRestart(isCancelled);
        // A cancel during the wait is a cancel, even when the wait ended
        // without the link, and no restart is started for it.
        // dart-flipperlib#40.
        throwIfCancelled(e);
        if (!restored) rethrow;
        Log.info('[Storage] link restored, restarting write "$path"');
        onRestart?.call();
      }
    }

    if (cancelled) {
      await _deletePartialWrite(path);
      throw FlipperWriteCancelledException(path);
    }

    onProgress?.call(1.0);
    Log.info('[Storage] write "$path" complete');
  }

  /// Waits for a transfer's session to come back - the task's own session
  /// inside a task, the active one outside - for the transfer to go on in.
  /// False when it does not, or when [isCancelled] answers true, before the
  /// wait or during it.
  ///
  /// The limit is the reconnect's own deadline, rather than a guess at how long
  /// a reconnect takes: the 30 s this replaced gave up on reconnects that were
  /// still allowed to succeed, when one dial alone can take 60 s. Both are
  /// [reconnectWindow]. The deadline runs from the fault, and no wait starts
  /// before it. A frame that fails starts one as the transport reports the
  /// drop. Anything else starts when the recovery fails it: once the lifecycle
  /// chain has got to it, or at the deadline if the recovery was still queued.
  /// So the wait does not give up before the reconnect's deadline, and a
  /// reconnect past its deadline can no longer commit; one that ends sooner
  /// ends the wait with its own outcome.
  ///
  /// A cancel is polled for, because [isCancelled] is a question and not an
  /// event. Without it a cancel pressed during the wait was seen only once
  /// the wait was over.
  Future<bool> _restoredForRestart(bool Function()? isCancelled) async {
    if (isCancelled?.call() ?? false) return false;
    final restored = waitForRpcSession(reconnectWindow);
    if (isCancelled == null) return restored;
    final cancelled = Completer<bool>();
    final poll = Timer.periodic(_cancelPoll, (_) {
      if (!cancelled.isCompleted && isCancelled()) cancelled.complete(false);
    });
    try {
      return await Future.any([restored, cancelled.future]);
    } finally {
      poll.cancel();
    }
  }

  // Best-effort end of a write the Flipper refused. A frame that was on its way
  // when the refusal came opens the file once more, and the firmware keeps it
  // open until the next storage command, which this is: every one of them ends
  // an open write first (rpc_storage.c, `rpc_system_storage_reset_state`). An
  // empty final frame would not do - with no write open it empties the file.
  // Never throws.
  Future<void> _closeRefusedWrite(String path) async {
    try {
      await storageTimestamp(
        TimestampRequest(path: path),
        priority: FlipperRequestPriority.rightNow,
      );
    } on FlipperRpcException {
      // No such file, say. The write is closed whatever the answer is.
    } catch (e) {
      // The firmware closes the file with the session.
      if (isLinkDropError(e)) return;
      Log.warn('[Storage] could not close the refused write "$path": $e');
    }
  }

  // Best-effort cleanup of an interrupted upload's partial file.
  Future<void> _deletePartialWrite(String path) async {
    try {
      await storageDelete(
        DeleteRequest(path: path),
        priority: FlipperRequestPriority.rightNow,
      );
      Log.info('[Storage] partial file "$path" deleted');
    } catch (e) {
      Log.error('[Storage] cleanup of partial write "$path" failed: $e');
    }
  }

  Future<List<Main>> storageTarExtract(
    TarExtractRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.background,
  }) {
    return callRpcFrames(
      Main(storageTarExtractRequest: request),
      timeout: timeout,
      priority: priority,
    );
  }
}
