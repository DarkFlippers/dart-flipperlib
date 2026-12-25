/// What was being done with a USB link when it failed.
enum FlipperUsbOperation {
  /// Getting the port from the driver, and opening it.
  open,

  /// Setting the port's parameters.
  configure,

  /// Raising or lowering DTR on a link that is wanted, which starts and ends
  /// the Flipper's shell.
  dtr,

  /// Sending bytes.
  write,

  /// Listening for them.
  read,

  /// Closing the port. The link was ending anyway, but the Flipper's shell may
  /// still be running.
  close,
}

/// How it failed.
enum FlipperUsbFaultKind {
  /// The call failed after as long as the driver gives it.
  timeout,

  /// The driver did not answer in the time this library waits. Writes only.
  unanswered,

  /// The driver answered with an error, [FlipperUsbFault.detail].
  error,

  /// The driver did not open the port and gave no reason. Not the user saying
  /// no to the permission, which is no failure.
  refused,

  /// The driver stopped reading and gave no reason, and nothing here had asked
  /// it to.
  ended,
}

/// One failure of a USB link that is not the cable being pulled out.
///
/// Made to be sent off the device: it holds sizes and times, and never the
/// bytes themselves, nor a name or a serial. [detail] is the driver's text as it
/// came, so whoever sends it should clean it first.
class FlipperUsbFault {
  const FlipperUsbFault({
    required this.operation,
    required this.kind,
    required this.driver,
    required this.elapsed,
    this.detail,
    this.writeBytes,
    this.linkAge,
  });

  final FlipperUsbOperation operation;
  final FlipperUsbFaultKind kind;

  /// The plugin, and the driver in it that a Flipper gets. The plugin does not
  /// say which one it took.
  final String driver;

  /// How long the failed call took. For [FlipperUsbOperation.read] that is
  /// [linkAge]: the reading starts with the link.
  final Duration elapsed;

  /// The driver's own sentence, or its error code, or null when it gave
  /// neither.
  final String? detail;

  /// How many bytes the failed write was given, or null for anything else.
  final int? writeBytes;

  /// How long the link had been up, or null when it never came up.
  final Duration? linkAge;

  @override
  String toString() {
    final facts = [
      kind.name,
      driver,
      if (writeBytes case final bytes?) '$bytes bytes',
      'after ${elapsed.inMilliseconds} ms',
      if (linkAge case final age?) 'link up ${age.inSeconds} s',
    ];
    final reason = detail == null ? '' : ': $detail';
    return '${operation.name} failed (${facts.join(', ')})$reason';
  }
}

/// Reads a [FlipperUsbFault]. Must not throw.
typedef FlipperUsbFaultSink = void Function(FlipperUsbFault fault);

/// Where a USB failure goes besides the log, or null for nowhere.
///
/// Called by the Android transport only: at once for a call that ran out of its
/// time, which a pulled cable never does, and otherwise about a second after the
/// failure, once the device list shows that the cable is still in. Not called
/// when it is out, nor when the list cannot be read.
///
/// One per isolate, like `Log.sink`: whoever reads it comes and goes with a
/// switch, while links are open.
FlipperUsbFaultSink? flipperUsbFaultSink;
