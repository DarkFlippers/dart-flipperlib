import 'dart:typed_data';

import 'package:flipperlib/flipperlib.dart';
import 'package:flipperlib/src/transport/transport.dart';

/// A link that opens at once, is in RPC mode, and does nothing: for a test
/// whose subject is above the transport - what the client opens, when, and
/// how often - with `openTransport` as the seam.
///
/// Older tests each carry their own copy of this; new ones use this one.
class PlainLink extends Transport {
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
