/// What was being done with a USB link when it failed.
enum FlipperUsbOperation {
  /// Getting the port from the driver, and opening it.
  open,

  /// Setting the port's parameters.
  configure,

  /// Raising or lowering DTR, which starts and ends the Flipper's shell.
  dtr,

  /// Sending bytes.
  write,

  /// Listening for them. The link ended, and nothing here had asked for it.
  read,
}

/// How it failed.
enum FlipperUsbFaultKind {
  /// The driver gave up at its own time limit.
  timeout,

  /// The driver never answered the call.
  unanswered,

  /// The driver answered with an error, [FlipperUsbFault.detail].
  error,

  /// The driver said no and gave no reason.
  refused,

  /// The driver stopped reading and gave no reason.
  ended,
}

/// One failure of a USB link whose cable is still in.
///
/// Made to be sent off the device, so it holds sizes and times and never the
/// bytes themselves, nor a name or a serial.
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

  /// The plugin and the driver in it that held the port.
  final String driver;

  /// How long the failed call took. For [FlipperUsbOperation.read] that is
  /// [linkAge]: the reading starts with the link.
  final Duration elapsed;

  /// The driver's own sentence, or null when it gave none.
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
    return 'USB ${operation.name} failed (${facts.join(', ')})$reason';
  }
}

/// Reads a [FlipperUsbFault]. Must not throw.
typedef FlipperUsbFaultSink = void Function(FlipperUsbFault fault);

/// Where a USB failure goes besides the log, or nowhere. Only Android fills it.
///
/// Not called for a cable that was pulled out: see `AndroidUsbTransport`.
///
/// Settable for the process, like `Log.sink`, and for its reason: whoever
/// reads it comes and goes with a switch, while links are open.
FlipperUsbFaultSink? flipperUsbFaultSink;
