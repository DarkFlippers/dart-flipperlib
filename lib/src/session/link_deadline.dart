import 'dart:async';

/// A limit on bringing a link up, counted from when this is made - at the
/// fault, for an automatic reconnect - and not from when the client's
/// lifecycle chain got to the attempt: time queued behind other work counts
/// against it.
///
/// The chain runs one operation at a time, and one of them - a connect to a
/// scanned Flipper, waiting on a person typing its PIN - has no limit of its
/// own. A limit that started only when the chain reached its attempt bounded
/// the attempt and not the wait in front of it.
///
/// One timer, started here. Whoever owns the attempt cancels it once the
/// attempt is over.
class LinkDeadline {
  LinkDeadline(this.limit, this.failure) {
    _timer = Timer(limit, _passed.complete);
  }

  /// How long, in all.
  final Duration limit;

  /// What an attempt that ran out of it fails with, and what is logged.
  final String failure;

  final _passed = Completer<void>();
  late final Timer _timer;

  bool get hasPassed => _passed.isCompleted;

  /// Completes when the limit passes; never, once [cancel]led before it. It
  /// never fails.
  Future<void> get passed => _passed.future;

  void cancel() => _timer.cancel();
}
