// What counts as the CLI prompt while the nudge restarts the shell.
//
// Over USB the nudge drops DTR, which ends the Flipper's shell, and raises it
// again, which starts another. The prompt the old shell printed is often
// still on its way in as DTR drops. Taken for the answer, it sent
// `start_rpc_session` while there was no shell: firmware before the fix
// leaves a byte that comes then unread, and its USB link takes nothing more
// until a replug - every write timed out and the client reconnected in a loop.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/session/session.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';

class _Client extends FlipperClient {
  _Client(this._link);

  final Transport _link;

  @override
  Future<Transport> openTransport(FlipperDevice device) async => _link;
}

/// A Flipper in CLI mode whose nudge is held at [gate] between the old
/// shell's prompt and the Enter for the new one.
class _ShellLink extends Transport {
  final gate = Completer<void>();
  final rpcStarted = Completer<void>();

  /// Whether the new shell is up.
  var nudged = false;

  /// Writes sent before it was.
  final early = <String>[];

  /// The nudge throws, as over a port that went.
  var nudgeFails = false;

  @override
  bool get supportsCli => true;

  @override
  FlipperMode get initialMode => FlipperMode.cli;

  @override
  Future<void> open() async {}

  @override
  Future<void> rawWrite(Uint8List bytes) async {
    final text = ascii.decode(bytes);
    if (!nudged) early.add(text);
    // The shell answers once the bytes have crossed, not within the write:
    // an empty line with a prompt alone, no blank line before it.
    if (text == '\r') {
      Timer.run(() => addBytes(ascii.encode(FlipperClient.cliPromptLine)));
    } else if (text == FlipperClient.startRpcSession) {
      rpcStarted.complete();
      Timer.run(() => addBytes(ascii.encode('start_rpc_session\r\n')));
    }
  }

  @override
  Future<void> nudgeCli() async {
    if (nudgeFails) throw StateError('port gone');
    // DTR down: the shell it ends has its banner and prompt in flight.
    addBytes(ascii.encode('Welcome${FlipperClient.cliPrompt}'));
    await gate.future;
    // DTR up: a new shell, whose banner is out before the Enter for it.
    nudged = true;
    addBytes(ascii.encode('Welcome${FlipperClient.cliPrompt}'));
    await Future<void>.delayed(Duration.zero);
    await writeAscii('\r');
  }

  @override
  Future<void> doClose() async {}
}

final _device = FlipperDevice(
  id: 'usb:1',
  name: 'Flipper Test',
  link: FlipperLink.usb,
  source: DesktopUsbDiscoveredDevice('usb:1', 'Flipper Test'),
);

Future<FlipperSession> _session(_ShellLink link) async {
  final session = FlipperSession(_Client(link), _device);
  await session.establishLocked();
  addTearDown(() => session.teardownLocked('test over'));
  return session;
}

void main() {
  test('the switch to RPC waits for the new shell, not the old one\'s '
      'prompt', () async {
    final link = _ShellLink();
    final session = await _session(link);

    final switching = session.switchToRpcMode();
    await pumpEventQueue();
    expect(link.early, isEmpty, reason: 'nothing sent while no shell is up');

    link.gate.complete();
    // At once: the new shell's prompt is the answer, not the 5 s timeout.
    await link.rpcStarted.future.timeout(const Duration(seconds: 1));
    await switching;

    expect(session.mode, FlipperMode.rpc);
    expect(link.early, isEmpty);
  });

  test('a prompt check waits for the new shell too', () async {
    final link = _ShellLink();
    final session = await _session(link);

    var answered = false;
    final checking = session.ensureCliPromptLocked().whenComplete(
      () => answered = true,
    );
    await pumpEventQueue();
    expect(answered, isFalse, reason: 'the old shell\'s prompt is no answer');

    link.gate.complete();
    await checking.timeout(const Duration(seconds: 1));
  });

  test('a nudge that fails ends the prompt check at once', () async {
    final link = _ShellLink()..nudgeFails = true;
    final session = await _session(link);

    await expectLater(
      session.ensureCliPromptLocked().timeout(const Duration(seconds: 1)),
      throwsA(
        isA<TimeoutException>().having(
          (e) => e.message,
          'message',
          'CLI prompt timeout',
        ),
      ),
    );
  });
}
