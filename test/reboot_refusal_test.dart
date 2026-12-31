import 'dart:async';
import 'dart:typed_data';

import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/session/protocol.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'plain_link.dart';

/// What a Flipper that refuses to reboot leaves behind.
///
/// `reboot` is fire-and-forget on purpose: a Flipper that obeys stops
/// answering mid-request, so awaiting the reply would mean waiting out the
/// five-second timeout on every *successful* reboot. The disconnect runs
/// either way.
///
/// That shape costs the caller any view of a refusal - firmware answers
/// ERROR_APP_SYSTEM_LOCKED while an app is running - and until qUnleashed#120
/// `.catchError((_) => <Main>[])` dropped it with nothing recorded anywhere.
/// The Device page went to disconnected while the Flipper sat there unchanged.
/// The warning below is the whole of what a consumer can see, so it is worth a
/// test.
class _RefusingClient extends FlipperClient {
  _RefusingClient(this.refusal);

  final Object refusal;
  bool disconnected = false;
  Main? sent;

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
    sent = request;
    throw refusal;
  }

  @override
  Future<void> disconnect() async {
    disconnected = true;
  }
}

/// Accepts, the way a Flipper that is about to reboot does: the reply never
/// arrives and the request times out. It goes out after [sentAfter].
class _ObeyingClient extends FlipperClient {
  _ObeyingClient([this.sentAfter = Duration.zero]);

  final Duration sentAfter;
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
  }) {
    Timer(sentAfter, () => onSent?.call());
    return Completer<List<Main>>().future;
  }

  @override
  Future<void> disconnect() async {
    disconnected = true;
  }
}

/// Records what it is asked for, and answers nothing, or refuses everything.
class _SilentLink extends PlainLink {
  _SilentLink({this.refuses = false});

  final bool refuses;
  bool? leavingAtClose;

  @override
  Future<void> doClose() async => leavingAtClose = deviceLeaving;

  final _requests = FrameBuffer();
  final asked = <Main_Content>[];

  @override
  Future<void> rawWrite(Uint8List bytes) async {
    for (final request in _requests.push(bytes).frames) {
      asked.add(request.whichContent());
      if (refuses) {
        final answer = Main(
          commandId: request.commandId,
          commandStatus: CommandStatus.ERROR_APP_SYSTEM_LOCKED,
        );
        Timer.run(() => addBytes(RpcProtocol.encode(answer)));
      }
    }
  }
}

class _LinkedClient extends FlipperClient {
  _LinkedClient(this._link);

  final Transport _link;

  @override
  Future<Transport> openTransport(FlipperDevice device) async => _link;
}

/// Sends the reboot, and has run out of time for the answer by the close.
class _TimedOutClient extends _LinkedClient {
  _TimedOutClient(super.link);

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
    onSent?.call();
    throw TimeoutException('no answer', timeout);
  }
}

final _device = FlipperDevice(
  id: 'usb:1',
  name: 'Flipper Test',
  link: FlipperLink.usb,
  source: DesktopUsbDiscoveredDevice('usb:1', 'Flipper Test'),
);

void main() {
  late List<(FlipperLogLevel, String)> lines;
  late FlipperLogSink? previousSink;
  late FlipperLogLevel previousLevel;

  setUp(() {
    lines = [];
    previousSink = Log.sink;
    previousLevel = Log.level;
    Log.sink = (level, message) => lines.add((level, message));
    Log.level = FlipperLogLevel.info;
  });

  tearDown(() {
    Log.sink = previousSink;
    Log.level = previousLevel;
  });

  final request = RebootRequest(mode: RebootRequest_RebootMode.OS);

  // What is still sent to it on a close would wait for an answer that cannot
  // come. One that refused stays, and is closed as usual.
  for (final refuses in [false, true]) {
    test('a Flipper that ${refuses ? 'refuses' : 'obeys'} is '
        '${refuses ? 'not ' : ''}closed as one that is leaving', () async {
      final link = _SilentLink(refuses: refuses);
      final client = _LinkedClient(link);
      await client.connect(_device);

      await client.reboot(request).timeout(const Duration(seconds: 2));

      expect(link.asked, [Main_Content.systemRebootRequest]);
      expect(link.leavingAtClose, !refuses);
    });
  }

  // The close can wait in line behind another Flipper's connect for longer
  // than the answer is waited for.
  test('a Flipper that has not answered by the close is still closed as one '
      'that is leaving', () async {
    final link = _SilentLink();
    final client = _TimedOutClient(link);
    await client.connect(_device);

    await client.reboot(request);

    expect(link.leavingAtClose, isTrue);
  });

  group('a Flipper that refuses to reboot', () {
    test('is reported at warning, not dropped', () async {
      final client = _RefusingClient(StateError('ERROR_APP_SYSTEM_LOCKED'));

      await client.reboot(request);

      expect(
        lines.where((l) => l.$1 == FlipperLogLevel.warning),
        isNotEmpty,
        reason: 'the only record that the device did not reboot',
      );
    });

    // The level is the behaviour a consumer routes on, and `info` is the one
    // it must not be: qUnleashed's own LogService drops info in release.
    test('says what the firmware answered', () async {
      final client = _RefusingClient(StateError('ERROR_APP_SYSTEM_LOCKED'));

      await client.reboot(request);

      expect(
        lines.single.$2,
        allOf(contains('reboot'), contains('ERROR_APP_SYSTEM_LOCKED')),
      );
    });

    // The refusal does not change the rest: this method's contract is that
    // the link goes, and a caller that stopped disconnecting on a refusal
    // would strand a session nobody can see.
    test('still lets the link go', () async {
      final client = _RefusingClient(StateError('ERROR_BUSY'));

      await client.reboot(request);

      expect(client.disconnected, isTrue);
    });

    test('still asks once', () async {
      final client = _RefusingClient(StateError('ERROR_BUSY'));

      await client.reboot(request);

      expect(client.sent?.hasSystemRebootRequest(), isTrue);
    });
  });

  group('a Flipper that obeys', () {
    // The success path never answers, so it must not wait for one - and it
    // must not log, or every reboot would carry a warning.
    test('is not waited for', () async {
      final client = _ObeyingClient();

      await client.reboot(request).timeout(const Duration(seconds: 2));

      expect(client.disconnected, isTrue);
    });

    test('keeps its link until the request has gone out', () async {
      final client = _ObeyingClient(const Duration(milliseconds: 600));

      final reboot = client.reboot(request);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(client.disconnected, isFalse);

      await reboot;
      expect(client.disconnected, isTrue);
    });

    // An upload holds the link to its end, and a firmware install can finish
    // while the file manager is sending something else. qUnleashed#751.
    test('is told in the middle of an upload', () async {
      final link = _SilentLink();
      final client = _LinkedClient(link);
      await client.connect(_device);
      final rebooted = Completer<void>();
      final upload = client.callRpcFramesMulti((send) async {
        await send(
          Main(
            hasNext: true,
            storageWriteRequest: WriteRequest(path: '/ext/nfc/a.nfc'),
          ),
        );
        await rebooted.future;
      });
      final ended = expectLater(upload, throwsA(anything));
      await pumpEventQueue();

      await client.reboot(request).timeout(const Duration(seconds: 2));

      expect(link.asked, [
        Main_Content.storageWriteRequest,
        Main_Content.systemRebootRequest,
      ]);
      rebooted.complete();
      await ended;
    });

    test('leaves nothing in the log', () async {
      final client = _ObeyingClient();

      await client.reboot(request);

      expect(lines, isEmpty);
    });
  });
}
