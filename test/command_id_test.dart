import 'dart:typed_data';

import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/session/protocol.dart';
import 'package:flipperlib/src/session/session.dart';
import 'package:flipperlib/src/transport/transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'plain_link.dart';

class _Client extends FlipperClient {
  _Client(this._link);

  final Transport _link;

  @override
  Future<Transport> openTransport(FlipperDevice device) async => _link;
}

/// A Flipper that answers every command, on a serial port that hands each 0xFF
/// over twice - what some Macs do. qUnleashed#733.
class _DoublingLink extends PlainLink {
  final _requests = FrameBuffer();

  /// The ids of the pings it was sent, in order.
  final pings = <int>[];

  @override
  Future<void> rawWrite(Uint8List bytes) async {
    for (final request in _requests.push(bytes).frames) {
      // A write is answered once, after its last frame.
      if (request.hasNext) continue;
      if (request.hasSystemPingRequest()) pings.add(request.commandId);
      final answer = RpcProtocol.encode(
        Main(commandId: request.commandId, systemPingResponse: PingResponse()),
      );
      addBytes([
        for (final byte in answer) ...[byte, if (byte == 0xFF) byte],
      ]);
    }
  }
}

final _device = FlipperDevice(
  id: 'usb:1',
  name: 'Flipper Test',
  link: FlipperLink.usb,
  source: DesktopUsbDiscoveredDevice('usb:1', 'Flipper Test'),
);

void main() {
  // The upload itself, through the session's own queue: its pings have to get
  // past the write they belong to, which holds the queue until it is answered.
  test('an upload gets past the id it used to stop at', () async {
    final link = _DoublingLink();
    final client = _Client(link);
    await client.connect(_device);
    addTearDown(client.disconnect);
    while (client.nextCommandId() < 253) {}

    await client
        .storageWriteChunked('/ext/update/x.bin', List.filled(20000, 0xFF))
        .timeout(const Duration(seconds: 5));

    // The write is 254, so its first ping would have been 255.
    expect(link.pings, [256, 257]);
  });

  test('an id is skipped only for a 0xFF in its bytes', () {
    final session = FlipperSession(_Client(PlainLink()), _device);

    final used = {for (var i = 0; i < 40000; i++) session.nextCommandId()};

    final skipped = [
      for (var id = 2; id <= 40000; id++)
        if (!used.contains(id)) id,
    ];
    final withFf = [
      for (var id = 2; id <= 40000; id++)
        if ((Main()..commandId = id).writeToBuffer().contains(0xFF)) id,
    ];
    expect(skipped, withFf);
    expect(skipped.take(3), [255, 383, 511]);
  });
}
