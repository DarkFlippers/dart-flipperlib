import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../common/log.dart';
import '../../model/connect_error.dart';
import '../../model/discovered.dart';
import '../../model/enums.dart';
import '../../model/exceptions.dart';
import '../transport.dart';
import 'gatt.dart';
import 'ops.dart';

abstract class UniversalBleTransportBase extends Transport {
  static const String overflowCharUuid = '19ed82ae-ed21-4c9d-4145-228e63fe0000';
  static const String rpcStatusCharUuid =
      '19ed82ae-ed21-4c9d-4145-228e64fe0000';
  static const int _minBleMtuSize = 20;
  // Firmware RPC_BUFFER_SIZE (serial_service.c). The firmware resets this buffer
  // on a fresh connection and grants the full 1024-byte credit, so this is the
  // initial flow-control credit to assume when the first credit read races ahead
  // of that grant and returns 0.
  static const int _rpcBufferSize = 1024;
  // The firmware's ATT_MTU ceiling (CFG_BLE_MAX_ATT_MTU = 414, app_conf.h)
  // minus the 3-byte ATT write header. Never write more than this in a single
  // ATT operation: the platform would silently fall back to a long write
  // (prepare/execute), which this firmware handles far worse. The negotiated
  // MTU is therefore clamped here instead of being trusted.
  static const int maxBleMtuSize = 411;
  // The largest value Android's requestMtu accepts: a 512-byte maximum
  // attribute value plus the 5-byte prepare-write header. Not a spec ceiling -
  // the spec fixes only the 23-byte LE minimum. Asking for it concedes nothing,
  // since the peer answers with what it will carry and the clamp above bounds
  // that.
  static const int _requestedMtu = 517;
  // What every link starts at before anything is negotiated: the spec's LE
  // minimum. The floor a reading falls back to when none can be trusted.
  static const int _unnegotiatedMtu = 23;
  // Below this a link is working but slow enough to be worth saying out loud:
  // around a quarter of the cap, which costs about four times the writes for
  // the same bytes. Unrelated to the `< 100` macOS fallback this replaced -
  // that one raised the payload to the cap, this one only reports.
  static const int _slowMtuSize = 100;
  // Bound for the unencrypted GATT setup steps (MTU negotiation, service
  // discovery).
  static const Duration _gattOpTimeout = Duration(seconds: 15);
  // Per-attempt bound for the encrypted setup ops (subscribe/read) that trigger
  // pairing. universal_ble's command queue otherwise applies a 10 s default that
  // killed the read while the user was still typing the PIN. This is generous on
  // purpose (PIN entry is slow); on expiry _runPairingSensitive just retries, so
  // the wait has no bound of its own: it ends when the link drops or the
  // connect is aborted (abortPendingConnect).
  static const Duration _pairingOpTimeout = Duration(minutes: 5);
  // Bound for a single ATT write callback before it is treated as lost.
  static const Duration _writeCallbackTimeout = Duration(seconds: 15);
  // TX stall watchdog: with data pending, the firmware must grant credit /
  // activate the session well within this window; silence means the session
  // is dead and every queued task must settle instead of hanging.
  static const Duration _stallPoll = Duration(seconds: 5);
  static const int _stallPollLimit = 6;

  // The transport that took the platform link to each Flipper last, by its
  // canonical id. The platform keeps one link per device, so a transport that
  // a newer one for the same Flipper replaced must not disconnect it: that
  // would cut the newer one's link.
  //
  // Per device, because several Flippers can be connected at once.
  // dart-flipperlib#45.
  static final Map<String, UniversalBleTransportBase> _ownerByDevice = {};

  void _takeLink() => _ownerByDevice[_device.id] = this;

  void _letGoOfLink() {
    if (!_replaced) _ownerByDevice.remove(_device.id);
  }

  // Whether a newer transport for the same Flipper has the link. False when
  // nobody has it: a newer dial that failed has let go of it, and releasing it
  // is this transport's part again.
  bool get _replaced {
    final owner = _ownerByDevice[_device.id];
    return owner != null && !identical(owner, this);
  }

  // universal_ble exposes exactly one process-global slot per callback, but
  // multi-session holds several BLE links at once. This static dispatcher
  // owns the global slot and routes each event to the live transport of that
  // device; a transport registers when it opens, and again before each redial
  // of the PIN-entry loop, and unregisters when its link dies. The slot itself
  // is never nulled — with no registered transport the dispatch is a no-op.
  static final Map<String, UniversalBleTransportBase> _liveByDevice = {};

  void _registerDispatch() {
    _liveByDevice[_device.id] = this;
    _ops.onConnectionChange = _dispatchConnectionChange;
    _ops.onValueChange = _dispatchValueChange;
  }

  // A miss is a no-op, and that is now a statement about identity rather than
  // a shrug. Both sides of this lookup are canonical by construction - the key
  // is [BleDiscoveredDevice.id], the query is the id universal_ble emits, and
  // `canonicalBleDeviceId` is what makes those the same string - so the only
  // way to miss is an event for a transport that is no longer registered,
  // which is ordinary after a teardown and has nothing to report.
  //
  // It was not always a statement. #444 was a *live* transport registered
  // under one spelling of an id the plugin emits in another, and then this
  // silence was the whole of the failure: a link that connects, discovers,
  // subscribes and receives nothing, the log simply stopping after service
  // discovery with no `[BLE] disconnect diagnostics` line to say it dropped.
  // The first fix for that was a warning here. It was the wrong altitude - it
  // reported a mismatch instead of preventing one, and with two sessions the
  // trailing events of a link that just closed would have spent its latch on
  // false positives. Canonicalising the key is what makes the mismatch
  // unreachable; `ble_connect_address_test.dart` pins it.
  static void _dispatchConnectionChange(
    String deviceId,
    bool isConnected,
    String? error,
  ) {
    _liveByDevice[deviceId]?._onConnectionChange(isConnected, error);
  }

  static void _dispatchValueChange(
    String deviceId,
    String charId,
    Uint8List value,
    int? timestamp,
  ) {
    _liveByDevice[deviceId]?._onValueChange(charId, value, timestamp);
  }

  // Aborts the connect to [deviceId] when that device's transport holds the
  // platform link: a dial in flight stops at once, the PIN-entry loop ends,
  // an encrypted setup step in open() that is waiting on the link wakes, and
  // the platform is told to disconnect. The disconnect goes out whether or
  // not a connect is still in flight - asking only while one is, is the
  // caller's part ([FlipperSession.abortConnectInFlight]). Lets a disconnect
  // during the connect window unwind the attempt at once, and ends an
  // automatic reconnect or a connect by address that ran out of time.
  static void abortPendingConnect(String deviceId) =>
      _ownerByDevice[deviceId]?._abortConnect();

  final BleDiscoveredDevice _device;
  final BleOps _ops;

  late final String _txSvcId;
  late final String _txCharId;
  late final String _rxSvcId;
  late final String _rxCharId;
  late final bool _txWithResponse;
  late final bool _rxUsesIndicate;
  // Not `late`: a read before configureConnected - universal_ble swallows the
  // exception from its connection callback - would otherwise be an invisible
  // LateInitializationError rather than a conservative payload.
  int bleMtuSize = _minBleMtuSize;
  // Last reading, kept so a failed re-read falls back to it rather than to the
  // 23-byte default. 23 is the pre-negotiation ATT_MTU every link starts at.
  int _negotiatedMtu = _unnegotiatedMtu;

  /// The payload the slow-link warning last reported, process-wide.
  ///
  /// Static because auto-reconnect builds a *new* transport per cycle, so a
  /// per-instance latch would not see the repeat. The host keeps warnings in a
  /// capped buffer and folds only *consecutive* identical bodies - reconnect
  /// diagnostics sit between these - so a flapping link would otherwise spend
  /// the buffer restating one fact.
  static int? _lastWarnedPayload;

  /// Clears the slow-link latch. Process-wide state has to be resettable or it
  /// leaks between tests and the second one to run asserts on silence.
  @visibleForTesting
  static void resetSlowLinkLatch() => _lastWarnedPayload = null;

  String? _overflowSvcId;
  String? _overflowCharId;
  String? _rpcStatusSvcId;
  String? _rpcStatusCharId;

  late String _rxCharIdLower;
  late String _overflowCharIdLower;

  /// Null when the device has no `rpcStatus` characteristic, which is allowed
  /// - see the `missing` list in [configureConnected]. Nullable rather than
  /// `late` because the dispatch below compares against it on every
  /// notification, and a `late` field read before assignment throws.
  String? _rpcStatusCharIdLower;

  final List<BlePendingSend> _txQueue = [];
  Completer<void>? _txDataSignal;
  // Bytes accepted from the RPC layer that have not reached the air yet, and
  // the ceiling that back-pressures rawWrite. One firmware credit window is
  // exactly what the sender may coalesce in a single cycle, so queueing more
  // would buy nothing but memory.
  static const int _txWindowSize = _rpcBufferSize;
  int _txQueuedBytes = 0;
  Completer<void>? _txSpaceSignal;

  // Flow-control credit mirror. _budgetGen detects that a fresh authoritative
  // credit notification arrived while a write was in flight.
  int _budget = 0;
  int _budgetGen = 0;
  Completer<void>? _budgetSignal;

  // Firmware RPC session state mirrored from the rpcStatus characteristic.
  bool _rpcSessionActive = false;
  bool _rpcStatusAvailable = false;
  Completer<void>? _rpcActiveSignal;

  Completer<void>? _disconnectSignal;
  // Completes when abortPendingConnect aborts an in-flight connect, so the
  // platform connect await stops immediately. Live only for the duration
  // of a platform connect await.
  Completer<void>? _connectAbort;
  // Live for the whole pairing reconnect loop in open(). First-time pairing can
  // drop the link by supervision timeout before the user finishes typing the
  // PIN; the loop reconnects and retries until pairing succeeds. This completer
  // is fired by abortPendingConnect - a disconnect or dispose during the
  // connect window, `connectBleAddress` giving up on its dial, or an automatic
  // reconnect running out of time - so the loop stops reconnecting instead of
  // retrying forever.
  Completer<void>? _pairingAbort;
  // Completed the instant the link drops (or the transport is closed, or the
  // connect is aborted) while open() is in its encrypted setup steps, so
  // every one of them aborts immediately instead of each waiting out its own
  // multi-second timeout. Without this, a peer disconnect mid-setup
  // wedged connect for the full 15 s GATT window even though the platform
  // already reported the drop.
  Completer<void>? _setupGuard;
  bool _senderRunning = false;
  int _writeTimeoutStreak = 0;
  static const int _maxWriteTimeoutStreak = 2;
  BleLinkState _link = BleLinkState.disconnected;

  // Elapsed-time markers for precise disconnect diagnostics: how long the link
  // survived after the platform reported connected, and after the RPC session
  // (GATT setup) finished opening. A drop a few seconds after either is the
  // signature of a link-layer problem (stale bond / supervision timeout), not
  // anything the RPC layer did.
  final Stopwatch _platformConnectAt = Stopwatch();
  final Stopwatch _sessionOpenAt = Stopwatch();
  int _bytesWrittenSinceOpen = 0;

  UniversalBleTransportBase(this._device, this._ops);

  /// How long to wait after the subscriptions are in place before any RPC
  /// traffic starts.
  ///
  /// Apple opens a link at a conservative connection interval and shortens it
  /// only when the peripheral asks. The firmware does ask, with an L2CAP
  /// Connection Parameter Update Request, and the pause lets that land before
  /// RPC traffic competes with it.
  ///
  /// The figures behind it were measured on **macOS** - roughly 100 ms before,
  /// 15-30 ms after - and 300 ms is btleplug's settle for the same purpose
  /// rather than anything measured here. iOS inherits it on the grounds that it
  /// is the same CoreBluetooth; that has not been measured.
  ///
  /// Safe wherever it is not needed: it is far below the BLE supervision
  /// timeout and no GATT operation is in flight, which is why it is a duration
  /// a platform declares rather than a method it overrides.
  Duration get connectSettle => Duration.zero;

  /// Whether this platform's MTU is only knowable after service discovery.
  ///
  /// True where the platform does not answer from the connection itself:
  /// CoreBluetooth negotiates on the link's behalf and reports whatever it has
  /// so far, and BlueZ reads the figure off the resolved characteristics.
  /// False on Android and Windows, where the MTU is a property of the
  /// connection and is available immediately.
  ///
  /// It decides both reads in [configureConnected], and the second of those is
  /// newer than this doc. Asking *before* discovery on a platform that cannot
  /// answer yet was free until universal_ble 3.0.0; from 3.0.0 `requestMtu`
  /// discovers the services itself when they are not known, so the early ask
  /// on exactly these platforms buys the same useless figure as before and now
  /// pays a whole service discovery for it - which the library then repeats,
  /// because `UniversalBle.discoverServices` only short-circuits a discovery
  /// that is still in flight, not one that has finished. Two discoveries per
  /// connect, on every auto-reconnect cycle too. So: ask before discovery only
  /// where the answer is real, and after it only where it was not.
  ///
  /// Answered by the plugin through [BleOps.mtuNeedsDiscovery], because it is
  /// a fact about the plugin and not about this library. It was three
  /// hard-coded `=> true` overrides - iOS, macOS, Linux - which is the same
  /// set the plugin reports today and a copy that would go stale silently.
  ///
  /// Still a getter rather than a read at the call site: a transport that
  /// wants to answer for a platform it stands in for overrides this, which is
  /// what `ble_mtu_settle_test.dart` does.
  bool get mtuSettlesAfterDiscovery => _ops.mtuNeedsDiscovery;

  // Platform hook that runs after all subscriptions are in place.
  Future<void> openExtra() async {
    if (connectSettle <= Duration.zero) return;
    await Future<void>.delayed(connectSettle);
    Log.info('[BLE] connection parameter settle complete');
  }

  // Aborts this transport's in-flight platform connect: wakes the connect race
  // in configure and tells the platform to stop the pending connection so
  // CoreBluetooth/BlueZ does not keep it pending in the background.
  void _abortConnect() {
    fireOnce(_connectAbort);
    // Also stop the pairing reconnect loop so a cancel during PIN entry does not
    // immediately reconnect and retry.
    fireOnce(_pairingAbort);
    // And wake a setup step that is waiting on the link. The disconnect below
    // would wake it too, but only once the platform reports the link down, and
    // a link that is up and not answering can take its time over that - while
    // the step waits out a five-minute pairing timeout and then retries.
    fireOnce(_setupGuard);
    unawaited(
      _ops.disconnect(_device.id).catchError((Object e) {
        Log.error('[BLE] abort-connect cancel failed: $e');
      }),
    );
  }

  Future<void> configure() async {
    final deviceId = _device.id;
    _takeLink();
    var aborted = false;
    final abort = _connectAbort = Completer<void>();
    // This layer puts no timeout of its own on the platform connect;
    // universal_ble bounds one dial at 60 s. First-time bonding and bonded-link
    // re-encryption both happen inside this step and can take a long time (the
    // OS may show a PIN prompt the user types at their own pace). A fixed
    // timeout fired mid-bonding and the cleanup disconnect aborted it — on some
    // platforms also dismissing the PIN dialog. A stuck/unreachable attempt is
    // unwound by a disconnect during the connect window (dialog Cancel ->
    // abortPendingConnect), by an automatic reconnect's deadline or a
    // connect by address's bound (the same abort). A genuine platform connect
    // failure still throws out of the await below.
    final connectFuture = _ops.connect(deviceId);
    // If the abort wins the race, the connect future is left to settle on its
    // own (_abortConnect already cancelled it on the platform side); swallow its
    // late outcome so it does not surface as an unhandled async error.
    unawaited(connectFuture.catchError((_) {}));
    try {
      // Race the platform connect against a user abort: whichever resolves
      // first ends the wait.
      await Future.any<void>([
        connectFuture,
        abort.future.then((_) => aborted = true),
      ]);
      if (aborted) throw FlipperTransportError('BLE connect aborted');
    } catch (_) {
      // Nobody will close() a transport that was never handed over, so it lets
      // go here, or an older one for this Flipper would count as replaced.
      _letGoOfLink();
      rethrow;
    } finally {
      if (identical(_connectAbort, abort)) _connectAbort = null;
    }
    _link = BleLinkState.established;
    _platformConnectAt
      ..reset()
      ..start();
    if (_replaced) {
      // A newer attempt owns the platform link now; do not touch it.
      throw StateError('BLE connection attempt superseded');
    }
    try {
      await configureConnected(deviceId);
    } catch (_) {
      // The factory never returns this transport, so nobody will close() it:
      // the platform link must be released here or it leaks as a ghost
      // connection.
      if (!_replaced) {
        _markBleDisconnected();
        unawaited(
          _ops.disconnect(deviceId).catchError((Object e) {
            Log.error('[BLE] cleanup disconnect failed: $e');
          }),
        );
      }
      rethrow;
    }
  }

  // The outer bound matters more since universal_ble 3.0.0 than it did
  // before. On Apple and Linux `requestMtu` now discovers services on demand
  // before answering - where Apple used to report the unnegotiated 23 as if
  // it were settled and Linux used to fail outright with
  // `operationNotSupported` - and the plugin bounds each step separately, so
  // a call that has to discover first can take up to twice that inside the
  // plugin. Nothing here passes a `timeout`, so each of those steps gets
  // universal_ble 3.2.0's own default of 10 s, against the 15 s below: this
  // bound is reachable, and a timeout here is caught and falls back to the
  // figure already held (see [applyMtu]).
  Future<int> _requestMtu(String deviceId) =>
      _ops.requestMtu(deviceId, _requestedMtu).timeout(_gattOpTimeout);

  /// Sizes writes from the MTU, read after service discovery.
  ///
  /// It has to be read *after* discovery, and on Apple it has to be read
  /// again. `requestMtu` only requests on Android; CoreBluetooth negotiates on
  /// the link's behalf, asynchronously after connect, and universal_ble's
  /// Darwin plugin answers the call out of `maximumWriteValueLength`
  /// (`UniversalBlePlugin.swift`). Asked before that exchange settles it
  /// reports the 23-byte default, and the clamp turns that into a 20-byte
  /// write payload for the life of the link, with every message cut to it.
  /// Service discovery is ATT traffic that in practice takes long enough for
  /// the exchange to have settled by the time it returns. That is the premise
  /// of the re-read and it has not been confirmed on a device - CoreBluetooth
  /// gives no completion signal for the exchange, and a reconnect can be served
  /// from its service cache without fresh ATT traffic at all. If a link ever
  /// still reports 23 here, the slow-link warning below is what says so.
  ///
  /// universal_ble 3.0.0 weakened that premise rather than retiring it. On
  /// Apple `requestMtu` now discovers services on demand before answering,
  /// so the earlier read in [configureConnected] is no longer taken before
  /// any ATT traffic has happened. What has not changed is why the re-read
  /// cannot be dropped: CoreBluetooth still gives no completion signal for
  /// the MTU exchange, a reconnect can still be served from the service cache
  /// without fresh traffic, and this also runs after a pairing reconnect,
  /// where the figure held belongs to the previous link.
  ///
  /// Takes the new reading rather than the larger of the two, and drops the
  /// figure already held before it reads: both calls to this are the first
  /// read on the link in front of it - one after discovery, one after a
  /// pairing reconnect - so anything held is the *previous* link's, and that
  /// is not just stale but dangerous. A payload above the new link's ATT MTU
  /// is silently promoted to a long write, which this firmware handles far
  /// worse than more short ones; [maxBleMtuSize] bounds it from above for the
  /// same reason. So a failed read falls back to the 23-byte floor, never
  /// across links.
  ///
  /// It took a `sameLink` flag until #444, for the one caller that read the
  /// MTU twice on one link - the pre-discovery ask that platform now makes
  /// into a service discovery, and which [configureConnected] no longer makes
  /// where it cannot be answered.
  @visibleForTesting
  Future<void> applyMtu(String deviceId) async {
    _negotiatedMtu = _unnegotiatedMtu;
    try {
      _negotiatedMtu = await _requestMtu(deviceId);
    } catch (e) {
      Log.warn('[BLE] MTU read failed: $e (using $_negotiatedMtu)');
    }
    bleMtuSize = (_negotiatedMtu - 3).clamp(_minBleMtuSize, maxBleMtuSize);
    if (bleMtuSize < _slowMtuSize && bleMtuSize != _lastWarnedPayload) {
      _lastWarnedPayload = bleMtuSize;
      // Warned rather than noted, because this is the difference between a
      // transfer that takes a minute and one the user reports as frozen.
      // `warn` is the lowest level a consumer is expected to retain, so it is
      // the lowest at which "the link is slow" survives into a bug report - a
      // small MTU is not an error, the link works, but it is the answer to "why
      // was it slow" and is not recoverable from anything else in the log.
      // payload, not mtu: both figures here are ATT_MTU minus the 3-byte
      // header, and an ATT_MTU of 20 does not exist. Says that it is slow and
      // not how slow - throughput here is bounded by the connection interval as
      // much as by the payload, and a modelled multiplier in a log users paste
      // into public issues would read as a measurement.
      Log.warn(
        '[BLE] link carries only payload=$bleMtuSize of $maxBleMtuSize; '
        'transfers will be slow',
      );
    }
  }

  Future<void> configureConnected(String deviceId) async {
    // Android grants the MTU when asked, and wants asking before the traffic
    // that benefits - discovery included. Apple and Linux cannot answer yet,
    // and since universal_ble 3.0.0 being asked makes them discover the
    // services to find out: the figure is the same unnegotiated one as before
    // and the call costs a discovery the library is about to make itself. They
    // are read below instead. See [mtuSettlesAfterDiscovery].
    if (!mtuSettlesAfterDiscovery) {
      try {
        _negotiatedMtu = await _requestMtu(deviceId);
      } catch (e) {
        Log.error(
          '[BLE] requestMtu failed: $e (using default $_negotiatedMtu)',
        );
      }
    }

    // Every GATT step is bounded: a platform stack that never answers (a
    // classic CoreBluetooth/BlueZ failure mode) would otherwise wedge the
    // lifecycle chain forever — including the user's disconnect().
    final List<BleService> services;
    try {
      services = await _ops.discoverServices(deviceId).timeout(_gattOpTimeout);
    } on TimeoutException {
      throw FlipperTransportError(
        'BLE service discovery timed out after ${_gattOpTimeout.inSeconds}s',
      );
    }
    String? txSvc;
    String? txChar;
    String? rxSvc;
    String? rxChar;
    String? overflowSvc;
    String? overflowChar;
    String? rpcStatusSvc;
    String? rpcStatusChar;
    var txWithResponse = true;
    var rxUsesIndicate = false;

    for (final service in services) {
      final sid = service.uuid.toLowerCase();
      if (sid != flipperBleServiceUuid) continue;
      for (final char in service.characteristics) {
        final cid = char.uuid.toLowerCase();
        if (cid == flipperBleTxUuid) {
          txSvc = service.uuid;
          txChar = char.uuid;
          // Write WITH response: each ATT write is acknowledged by the
          // peripheral before the next one goes out. Empirically stable on
          // this firmware; do not switch to write-without-response.
          txWithResponse = char.canWrite;
        }
        if (cid == flipperBleRxUuid) {
          rxSvc = service.uuid;
          rxChar = char.uuid;
          rxUsesIndicate = char.canIndicate;
        }
        if (cid == overflowCharUuid) {
          overflowSvc = service.uuid;
          overflowChar = char.uuid;
        }
        if (cid == rpcStatusCharUuid) {
          rpcStatusSvc = service.uuid;
          rpcStatusChar = char.uuid;
        }
      }
    }

    // `rpcStatus` is deliberately not in here. It is the one characteristic
    // this link already knows how to work without: [_subscribeRpcStatus]
    // catches a failed subscribe, clears [_rpcStatusAvailable] and falls back
    // to ungated TX, and the only thing that reads the flag is one hold in the
    // pump. Requiring it here meant the same condition was survivable when the
    // subscribe failed and fatal when the characteristic was absent - and the
    // fatal arm is the one a real Flipper reached, six times in under two
    // minutes while auto-reconnect retried it (QUNLEASHED-14, where
    // `rpcStatus` alone was missing and the other three resolved).
    //
    // tx and rx are the transport; there is nothing to degrade to without
    // them. `overflow` stays required because three sites dereference it with
    // `!` - making it optional too is a separate change, not a comment.
    final missing = <String>[
      if (txSvc == null || txChar == null) 'tx($flipperBleTxUuid)',
      if (rxSvc == null || rxChar == null) 'rx($flipperBleRxUuid)',
      if (overflowSvc == null || overflowChar == null)
        'overflow($overflowCharUuid)',
    ];
    if (missing.isNotEmpty) {
      // Typed rather than a bare `StateError` carrying a sentence:
      // `classifyConnectError` reads the type, and `missing` is a fact a
      // caller can act on without parsing it back out of the message.
      throw FlipperServicesMissingError(missing);
    }

    _txSvcId = txSvc!;
    _txCharId = txChar!;
    _rxSvcId = rxSvc!;
    _rxCharId = rxChar!;
    _txWithResponse = txWithResponse;
    _rxUsesIndicate = rxUsesIndicate;
    // Only where the platform has a settled figure to give - which is also
    // the only place the read above was skipped, so every link is read exactly
    // once here. Asking twice is not free: on Android universal_ble's own note
    // is that the first GATT client drives the MTU and "subsequent requests
    // ignored", while its plugin parks the callback without checking the stack
    // accepted the repeat - so a second ask can sit on the *global* command
    // queue until it times out, holding this link's subscribes up behind it.
    if (mtuSettlesAfterDiscovery) {
      await applyMtu(deviceId);
    } else {
      bleMtuSize = (_negotiatedMtu - 3).clamp(_minBleMtuSize, maxBleMtuSize);
    }
    _overflowSvcId = overflowSvc;
    _overflowCharId = overflowChar;
    _rpcStatusSvcId = rpcStatusSvc;
    _rpcStatusCharId = rpcStatusChar;
    _rxCharIdLower = _rxCharId.toLowerCase();
    _overflowCharIdLower = _overflowCharId!.toLowerCase();
    _rpcStatusCharIdLower = _rpcStatusCharId?.toLowerCase();
    Log.info(
      '[BLE] configured: negotiatedMtu=$_negotiatedMtu mtu=$bleMtuSize '
      'txWithResponse=$_txWithResponse',
    );
  }

  @override
  bool get supportsCli => false;

  @override
  FlipperMode get initialMode => FlipperMode.rpc;

  @override
  Future<void> open() async {
    _takeLink();
    _registerDispatch();
    // The platform link is already up here (configure connected it).
    _link = BleLinkState.connected;

    final deviceId = _device.id;
    // First-time pairing reconnect loop. The encrypted setup below triggers the
    // system PIN prompt; on a never-bonded device the BLE link is frequently
    // dropped by the controller (supervision/pairing timeout, wasDisconnecting=
    // false) before the user finishes typing the PIN. Once the PIN is accepted
    // the OS stores the bond, so reconnecting and retrying eventually succeeds
    // over an encrypted link. Loop until setup completes or abortPendingConnect
    // fires _pairingAbort: a disconnect during the connect window - the user's
    // Cancel among them - or the limit the session puts on an automatic
    // reconnect (FlipperClient.reconnectTimeout) or a connect by address.
    final pairingAbort = _pairingAbort = Completer<void>();
    try {
      var attempt = 0;
      while (true) {
        _setupGuard = Completer<void>();
        try {
          await _openEncryptedSetup(deviceId);
          break;
        } catch (e) {
          if (pairingAbort.isCompleted) {
            throw FlipperTransportError('BLE connect aborted');
          }
          if (!_isPairingDrop(e)) rethrow;
          attempt++;
          Log.info(
            '[BLE] link dropped during first-time pairing (attempt $attempt); '
            'reconnecting so the user can finish entering the PIN',
          );
          final reconnected = await _reconnectForPairing(
            deviceId,
            pairingAbort,
          );
          if (!reconnected) {
            throw FlipperTransportError('BLE connect aborted');
          }
        }
      }
    } finally {
      if (identical(_pairingAbort, pairingAbort)) _pairingAbort = null;
    }

    await _subscribeRpcStatus(deviceId);
    await openExtra();
    // A drop during the rpcStatus subscribe (swallowed below) or the openExtra
    // settle must not commit a dead transport; fail the connect honestly.
    if (!isActive) {
      throw FlipperTransportError(
        'BLE link dropped during session setup '
        '(${closeReason ?? 'disconnected'})',
      );
    }
    _sessionOpenAt
      ..reset()
      ..start();
    _bytesWrittenSinceOpen = 0;
    _startSender();
    Log.info('[BLE] transport open (rpcSession=$_rpcSessionActive)');
  }

  // Awaits a setup GATT operation, but bails out the instant the link drops
  // mid-flight (_setupGuard) instead of waiting out the full [timeout]. The
  // underlying op is left to settle on its own and its result is ignored. A
  // null [timeout] waits indefinitely (used for the pairing-sensitive steps,
  // see _runPairingSensitive): the only things that end the wait are the op
  // settling and _setupGuard firing - the link dropping, or the connect being
  // aborted.
  Future<T> _awaitSetup<T>(Future<T> op, [Duration? timeout]) {
    final guard = _setupGuard;
    if (guard == null) return timeout == null ? op : op.timeout(timeout);
    final completer = Completer<T>();
    unawaited(
      op.then(
        (value) {
          if (!completer.isCompleted) completer.complete(value);
        },
        onError: (Object error, StackTrace stack) {
          if (!completer.isCompleted) completer.completeError(error, stack);
        },
      ),
    );
    unawaited(
      guard.future.then((_) {
        if (!completer.isCompleted) {
          completer.completeError(
            FlipperTransportError(
              'BLE link dropped during session setup '
              '(${closeReason ?? 'disconnected'})',
            ),
          );
        }
      }),
    );
    final future = completer.future;
    return timeout == null ? future : future.timeout(timeout);
  }

  // Runs a setup GATT operation that may trigger first-time BLE pairing.
  //
  // On Apple (macOS/iOS) there is no blocking system-pairing API: the first
  // access to an encrypted characteristic of an un-bonded device makes
  // CoreBluetooth kick off pairing IN THE BACKGROUND (showing the system PIN
  // prompt) and IMMEDIATELY return "Encryption is insufficient" (CBATTError 15)
  // instead of waiting. If that error is treated as fatal, open() throws and the
  // client closes the link (cancelPeripheralConnection) — which aborts the
  // in-flight pairing and makes the PIN prompt vanish the instant it appeared.
  //
  // So we never tear the link down on that error: we just retry the op while
  // pairing is still in progress, waiting as long as the user needs to type the
  // PIN. The loop ends only when the op finally succeeds (pairing done) or
  // _setupGuard fires: the link dropped, or the connect was aborted.
  Future<T> _runPairingSensitive<T>(Future<T> Function() op) async {
    var logged = false;
    while (true) {
      final guard = _setupGuard;
      if (guard == null || guard.isCompleted) {
        // No active setup (or the guard already fired): run once, no retry.
        return _awaitSetup(op());
      }
      try {
        return await _awaitSetup(op());
      } on FlipperTransportError {
        // _setupGuard fired: the link dropped or the connect was aborted —
        // propagate, do not loop.
        rethrow;
      } catch (e) {
        // Retry while pairing is in progress: either the device answered
        // "insufficient encryption" (pairing not done yet) or the op exceeded
        // _pairingOpTimeout while the user was still typing the PIN. Anything
        // else is a real error.
        if (!_isInsufficientEncryption(e) && e is! TimeoutException) rethrow;
        if (!logged) {
          Log.info(
            '[BLE] encrypted characteristic needs pairing; awaiting PIN entry '
            '(retrying without tearing the link down)',
          );
          logged = true;
        }
        // Pairing is running in the background; give the user time and retry.
        // Bail immediately if the link drops while we wait.
        await Future.any<void>([
          Future<void>.delayed(const Duration(milliseconds: 800)),
          guard.future,
        ]);
      }
    }
  }

  static bool _isInsufficientEncryption(Object e) {
    final s = e.toString().toLowerCase();
    return s.contains('insufficient encryption') ||
        s.contains('encryption is insufficient') ||
        s.contains('insufficient authentication') ||
        s.contains('authentication is insufficient');
  }

  // The encrypted GATT setup steps. _runPairingSensitive retries each on
  // "insufficient encryption" while the link is alive (pairing in progress); a
  // real link drop surfaces as a FlipperTransportError that open()'s reconnect
  // loop handles.
  //
  // ORDER MATTERS. Establish encryption FIRST (a read of an encrypted
  // characteristic triggers pairing and blocks until it completes), only THEN
  // subscribe: on Apple a notification subscribe (CCCD write) registered on an
  // UNencrypted link silently fails to activate, so the firmware's credit/RX
  // notifications never arrive and TX stalls forever with budget=0 ("waiting for
  // overflow credit").
  //
  // The pairing trigger reads the rpcStatus characteristic, NOT the overflow
  // one. The overflow characteristic must be read EXACTLY ONCE per session (for
  // the initial credit): reading it returns the stored credit rather than a
  // fresh grant, and an extra read desyncs the firmware's flow-control counter,
  // which later trips ERROR_DECODE and makes the firmware reset its BLE stack
  // (seen as a PEER-INITIATED drop minutes in). rpcStatus is a plain status read
  // with no such side effect.
  //
  // On a device that has no rpcStatus characteristic the pairing read has to be
  // the overflow one, and then it is the session's single read and step 4
  // reuses its value. "Exactly once" is the invariant; which step performs it
  // is not.
  /// The session's single overflow read. See this method's header for why
  /// there is only one: the read returns the stored credit rather than a fresh
  /// grant, and a second desyncs the firmware's flow-control counter.
  ///
  /// One body with two mutually exclusive callers below, rather than the same
  /// six lines written out at both - they are the two halves of one invariant,
  /// so they are exactly the pair that must not drift.
  /// `ble_overflow_single_read_test.dart` counts the calls.
  Future<Uint8List> _readOverflowCredit(String deviceId) =>
      _runPairingSensitive(
        () => _ops.read(
          deviceId,
          _overflowSvcId!,
          _overflowCharId!,
          timeout: _pairingOpTimeout,
        ),
      );

  Future<void> _openEncryptedSetup(String deviceId) async {
    // 1. Pair / establish encryption via a side-effect-free encrypted read.
    final rpcSvc = _rpcStatusSvcId;
    final rpcChr = _rpcStatusCharId;
    // A local boolean, so Dart promotes both locals inside the branch below -
    // the hoist costs no `!` and the two arms key off one expression rather
    // than deriving the same fact twice.
    final hasRpcStatus = rpcSvc != null && rpcChr != null;

    if (hasRpcStatus) {
      await _runPairingSensitive(
        () => _ops.read(deviceId, rpcSvc, rpcChr, timeout: _pairingOpTimeout),
      );
    } else {
      // A device with no rpcStatus characteristic, which `configureConnected`
      // now accepts: old firmware carrying the other three (QUNLEASHED-14).
      // This arm was written as unreachable while rpcStatus was required.
      //
      // Both rules in the header still hold and neither is restated here: the
      // pairing read cannot wait for the subscribes, and overflow is the only
      // readable characteristic left - so this *is* the session's one overflow
      // read, and step 4 does not take another. Applied here rather than
      // carried to step 4, so that a credit notification arriving during the
      // subscribes below is not overwritten by this older value.
      _applyOverflowValue(await _readOverflowCredit(deviceId));
    }

    // 2. RX notifications, now on the encrypted link.
    if (_rxUsesIndicate) {
      await _runPairingSensitive(
        () => _ops.subscribeIndications(
          deviceId,
          _rxSvcId,
          _rxCharId,
          timeout: _pairingOpTimeout,
        ),
      );
    } else {
      await _runPairingSensitive(
        () => _ops.subscribeNotifications(
          deviceId,
          _rxSvcId,
          _rxCharId,
          timeout: _pairingOpTimeout,
        ),
      );
    }

    // 3. Overflow (flow-control credit) notifications, on the encrypted link.
    await _runPairingSensitive(
      () => _ops.subscribeNotifications(
        deviceId,
        _overflowSvcId!,
        _overflowCharId!,
        timeout: _pairingOpTimeout,
      ),
    );

    // 4. Authoritative initial credit, after the subscribes so nothing is
    //    missed between the read and the notifications - and the session's
    //    only overflow read on this path. The no-rpcStatus arm above has
    //    already taken it.
    if (hasRpcStatus) {
      _applyOverflowValue(await _readOverflowCredit(deviceId));
    }

    // A fresh connection resets the firmware RPC buffer and grants the full
    // 1024-byte credit. If the read above raced ahead of that grant and saw 0,
    // seed the standard buffer size so the first TX cycle is not stalled waiting
    // for a credit notification that effectively already happened.
    if (_budget <= 0) {
      _budget = _rpcBufferSize;
      _budgetGen += 1;
      Log.info(
        '[BLE] initial overflow credit was 0; seeding RPC_BUFFER_SIZE '
        '($_rpcBufferSize) on fresh connection',
      );
    }
  }

  // True when [e] signals the link dropped mid-setup (the _setupGuard error).
  // During first-time pairing that drop is the controller giving up before the
  // PIN was entered, not a fatal error — open() reconnects and retries.
  static bool _isPairingDrop(Object e) {
    if (e is! FlipperTransportError) return false;
    return e.toString().toLowerCase().contains(
      'link dropped during session setup',
    );
  }

  // Re-establishes the platform link after it dropped mid-pairing, retrying
  // until the link is back up (services rediscovered) or the attempt is
  // aborted. Returns true when the link is ready for another setup attempt,
  // false if it was aborted. Ownership and the dispatch registration are set
  // again before each connect rather than assumed to have survived the drop.
  Future<bool> _reconnectForPairing(
    String deviceId,
    Completer<void> pairingAbort,
  ) async {
    while (!pairingAbort.isCompleted) {
      // Let the platform finish tearing the old link down before reconnecting;
      // an instant re-connect races CoreBluetooth/BlueZ cleanup.
      await Future.any<void>([
        Future<void>.delayed(const Duration(milliseconds: 600)),
        pairingAbort.future,
      ]);
      if (pairingAbort.isCompleted) return false;

      _takeLink();
      _registerDispatch();

      var aborted = false;
      final abort = _connectAbort = Completer<void>();
      final connectFuture = _ops.connect(deviceId);
      unawaited(connectFuture.catchError((_) {}));
      try {
        await Future.any<void>([
          // Settle on success OR failure without rethrowing — a failed connect
          // is just retried below, not propagated.
          connectFuture.then((_) {}, onError: (_) {}),
          abort.future.then((_) => aborted = true),
          pairingAbort.future.then((_) => aborted = true),
        ]);
      } finally {
        if (identical(_connectAbort, abort)) _connectAbort = null;
      }
      if (aborted || pairingAbort.isCompleted) return false;

      // connectFuture may have failed; confirm the link is actually up.
      final state = await _ops.getConnectionState(deviceId);
      if (state != BleConnState.connected) {
        Log.info('[BLE] pairing reconnect: link not up yet, retrying');
        continue;
      }
      _link = BleLinkState.established;
      // universal_ble requires a fresh discovery after each connect before GATT
      // ops; the char IDs parsed in configure stay valid.
      try {
        await _ops.discoverServices(deviceId).timeout(_gattOpTimeout);
      } catch (e) {
        Log.error('[BLE] pairing reconnect: discoverServices failed: $e');
        continue;
      }
      // This is a different link from the one configure measured, so its MTU is
      // measured again. Keeping the old figure is not merely stale: if the new
      // link settles lower, every write sits above its ATT MTU and is promoted
      // to a long write.
      await applyMtu(deviceId);
      // An abort that landed during the steps since the connect fired the
      // guard of the setup attempt that already failed. The next attempt would
      // get a guard of its own that no abort fires, and wait for a PIN that
      // nobody is asked for.
      if (pairingAbort.isCompleted) return false;
      _link = BleLinkState.connected;
      return true;
    }
    return false;
  }

  Future<void> _subscribeRpcStatus(String deviceId) async {
    final svc = _rpcStatusSvcId;
    final chr = _rpcStatusCharId;
    if (svc == null || chr == null) {
      // Reachable on a real device now that the characteristic is optional,
      // and worth a line: it is the explanation for TX running ungated on this
      // link, which is what somebody would be looking for if throughput or a
      // stall ever needed diagnosing. `warn` and not `info` because the app
      // pins this library at `LogService._keptFrom`, which is `warning` - an
      // `info` would not survive a release build. Once per link setup, so
      // there is nothing to latch.
      Log.warn(
        '[BLE] no rpcStatus characteristic on this device; '
        'TX gating disabled',
      );
      return;
    }
    try {
      await _ops
          .subscribeNotifications(deviceId, svc, chr)
          .timeout(const Duration(seconds: 4));
      final initial = await _ops.read(deviceId, svc, chr);
      _rpcStatusAvailable = true;
      _applyRpcStatusValue(initial);
    } catch (e) {
      // Without rpcStatus, session readiness cannot be observed; fall back to
      // ungated TX instead of holding the queue forever.
      _rpcStatusAvailable = false;
      Log.error('[BLE] rpcStatus unavailable, TX gating disabled: $e');
    }
  }

  // No id check: the dispatcher above selects by map key, so an instance
  // that was reached is an instance whose id matched. The check that used to
  // be here could not fire, and reading as though it could is what made #444
  // look handled - the drop was the map miss, one level up.
  void _onConnectionChange(bool isConnected, String? error) {
    if (isConnected) return;
    final wasDisconnecting = _link == BleLinkState.disconnecting;
    final platformError = error?.trim();
    final cause = _classifyBleDisconnect(platformError);
    final reason = platformError == null || platformError.isEmpty
        ? 'backend connectionChange disconnected without platform reason '
              '(likely supervision timeout / peer reset / out of range)'
        : 'backend connectionChange disconnected: $platformError';
    final diagnostics =
        'link=${_link.name} budget=$_budget txPending=${_txQueue.length} '
        'rpcSession=${_rpcStatusAvailable ? _rpcSessionActive : 'unknown'}';

    // Precise, single-line disconnect record. linkUpMs/sessionUpMs pin down the
    // failure to the link layer: a drop within a few seconds of either, with
    // little or no TX, cannot be the RPC layer's doing. cause= decodes the
    // CoreBluetooth localizedDescription (the only field universal_ble forwards)
    // into the concrete CBError meaning and what to do about it.
    final linkUpMs = _platformConnectAt.isRunning
        ? '${_platformConnectAt.elapsedMilliseconds}'
        : 'n/a';
    final sessionUpMs = _sessionOpenAt.isRunning
        ? '${_sessionOpenAt.elapsedMilliseconds}'
        : 'setup-incomplete';
    Log.info(
      '[BLE] disconnect diagnostics: cause=$cause '
      'linkUpMs=$linkUpMs sessionUpMs=$sessionUpMs '
      'bytesWrittenSinceOpen=$_bytesWrittenSinceOpen mtu=$bleMtuSize '
      'txWithResponse=$_txWithResponse rxIndicate=$_rxUsesIndicate '
      '$diagnostics wasDisconnecting=$wasDisconnecting '
      'rawError="${platformError ?? 'none'}"',
    );

    // During the first-time pairing reconnect loop a link drop is expected (the
    // controller gives up before the PIN is entered). onTransportFault would
    // close the transport IRREVERSIBLY (bytesStream closed, isActive=false), so
    // it must not run here: just mark the link down and wake the setup awaits so
    // open() can reconnect and retry. Keep the link's ownership, so a user
    // Cancel before the redial still reaches _abortConnect.
    if (_inPairingLoop && !wasDisconnecting) {
      _link = BleLinkState.disconnected;
      _rpcSessionActive = false;
      final signal = _disconnectSignal;
      _disconnectSignal = null;
      fireOnce(signal);
      fireOnce(_setupGuard);
      Log.info(
        '[BLE] pairing-phase link drop; reconnecting (transport kept alive)',
      );
      return;
    }

    _markBleDisconnected();
    if (!wasDisconnecting) {
      onTransportFault(
        FlipperTransportError('BLE $reason [$cause] ($diagnostics)'),
      );
    }
  }

  // True while open()'s first-time pairing reconnect loop is running. A link
  // drop in this window is recoverable (reconnect + retry), not a fatal fault.
  bool get _inPairingLoop {
    final p = _pairingAbort;
    return p != null && !p.isCompleted;
  }

  // Decodes the CoreBluetooth localizedDescription (CBErrorDomain /
  // CBATTErrorDomain) into the concrete failure class. universal_ble only
  // forwards the localized string, but each string maps 1:1 to a CBError code,
  // so this is exact — not a guess. The labels call out the actionable cases
  // (stale bond / encryption) so they are unmistakable in the log.
  static String _classifyBleDisconnect(String? platformError) {
    final e = platformError?.toLowerCase() ?? '';
    if (e.isEmpty) {
      return 'NO-REASON (supervision timeout / peer reset / out of range)';
    }
    if (e.contains('pairing') || e.contains('bond')) {
      return 'STALE-BOND CBError.peerRemovedPairingInformation — '
          'forget device on BOTH Mac BT settings and Flipper, then re-pair';
    }
    if (e.contains('encryption') || e.contains('authentication')) {
      return 'ENCRYPTION/AUTH failure — bonding keys mismatch; re-pair both sides';
    }
    if (e.contains('timed out') || e.contains('timeout')) {
      return 'SUPERVISION-TIMEOUT CBError.connectionTimeout — link lost packets '
          '(conn params / RF / coexistence), not an RPC issue';
    }
    if (e.contains('disconnected from us') ||
        e.contains('peripheral disconnected') ||
        e.contains('peripheral is disconnected')) {
      return 'PEER-INITIATED CBError.peripheralDisconnected — firmware closed '
          'the link (decode error / its BLE stack reset)';
    }
    if (e.contains('connection failed')) {
      return 'CONNECTION-FAILED CBError.connectionFailed';
    }
    if (e.contains('too many') || e.contains('limit')) {
      return 'LE-DEVICE-LIMIT CBError.tooManyLEPairedDevices — forget some bonds';
    }
    return 'UNCLASSIFIED (see rawError)';
  }

  // See [_onConnectionChange] on the id check that is not here.
  void _onValueChange(String charId, Uint8List value, int? timestamp) {
    final lower = charId.toLowerCase();
    if (lower == _rxCharIdLower) {
      addBytes(value);
      return;
    }
    if (lower == _overflowCharIdLower) {
      _applyOverflowValue(value);
      return;
    }
    if (lower == _rpcStatusCharIdLower) {
      _applyRpcStatusValue(value);
    }
  }

  void _applyOverflowValue(List<int> value) {
    final bytes = value is Uint8List ? value : Uint8List.fromList(value);
    final view = ByteData.view(
      bytes.buffer,
      bytes.offsetInBytes,
      bytes.lengthInBytes,
    );
    // serial_service.c stores the credit big-endian (REVERSE_BYTES_U32).
    int remaining;
    if (bytes.length >= 4) {
      remaining = view.getUint32(0, Endian.big);
    } else if (bytes.length >= 2) {
      remaining = view.getUint16(0, Endian.big);
    } else {
      Log.error('[BLE] overflow value too short (${bytes.length} bytes)');
      return;
    }
    _budget = remaining;
    _budgetGen += 1;
    if (Log.debugOn) {
      Log.debug('[BLE] credit granted: $remaining bytes (gen $_budgetGen)');
    }
    final signal = _budgetSignal;
    _budgetSignal = null;
    fireOnce(signal);
  }

  void _applyRpcStatusValue(List<int> value) {
    final active = value.any((b) => b != 0);
    if (active == _rpcSessionActive) return;
    _rpcSessionActive = active;
    Log.info('[BLE] rpcSession=${active ? 'active' : 'inactive'}');
    if (active) {
      final signal = _rpcActiveSignal;
      _rpcActiveSignal = null;
      fireOnce(signal);
      return;
    }
    if (!isActive || _link != BleLinkState.connected) return;
    // The firmware deactivates the session right before tearing the link down
    // (e.g. after a decode error); report the real cause now.
    onTransportFault(
      FlipperTransportError('Flipper closed the RPC session (rpcStatus=0)'),
    );
  }

  @override
  Future<void> rawWrite(Uint8List bytes) async {
    if (!isActive) {
      throw StateError('BLE transport closed');
    }
    if (bytes.isEmpty) return;

    // Resolves once the frame is accepted into the TX window, not once it is
    // on the air: the sender then has several frames queued and can coalesce
    // them into full-MTU ATT writes instead of trailing a short write per
    // frame. The window itself is the back-pressure — a full one parks the
    // caller here until the sender drains it. A write that fails after this
    // point takes the whole link down (onTransportFault), which fails every
    // pending RPC anyway, so no caller loses an error by returning early.
    while (isActive && _txQueuedBytes >= _txWindowSize) {
      final signal = _txSpaceSignal ??= Completer<void>();
      await signal.future;
    }
    if (!isActive) {
      throw StateError('BLE transport closed');
    }

    _txQueue.add(BlePendingSend(bytes));
    _txQueuedBytes += bytes.length;
    final signal = _txDataSignal;
    _txDataSignal = null;
    fireOnce(signal);
    _startSender();
  }

  // Marks [count] queued bytes as gone from the window and wakes a rawWrite
  // parked on it.
  void _releaseTxBytes(int count) {
    _txQueuedBytes -= count;
    if (_txQueuedBytes < 0) _txQueuedBytes = 0;
    final signal = _txSpaceSignal;
    _txSpaceSignal = null;
    fireOnce(signal);
  }

  void _startSender() {
    if (_senderRunning) return;
    _senderRunning = true;
    unawaited(_runSender());
  }

  Future<void> _runSender() async {
    var sessionPolls = 0;
    var budgetPolls = 0;
    while (isActive) {
      if (_txQueue.isEmpty) {
        sessionPolls = 0;
        budgetPolls = 0;
        final signal = _txDataSignal = Completer<void>();
        await signal.future;
        continue;
      }

      if (_rpcStatusAvailable && !_rpcSessionActive) {
        final signal = _rpcActiveSignal = Completer<void>();
        if (await _awaitSignal(signal, _stallPoll)) {
          sessionPolls = 0;
          continue;
        }
        sessionPolls++;
        if (sessionPolls == 1) {
          Log.info('[BLE] TX held: firmware RPC session not active');
        }
        if (sessionPolls >= _stallPollLimit && isActive) {
          onTransportFault(
            FlipperTransportError(
              'Firmware RPC session did not become active within '
              '${_stallPoll.inSeconds * _stallPollLimit}s with TX pending',
            ),
          );
          break;
        }
        continue;
      }
      sessionPolls = 0;

      if (_budget <= 0) {
        final signal = _budgetSignal = Completer<void>();
        if (await _awaitSignal(signal, _stallPoll)) {
          budgetPolls = 0;
          continue;
        }
        if (identical(_budgetSignal, signal)) _budgetSignal = null;
        budgetPolls++;
        if (budgetPolls == 1) {
          // Reading the characteristic would return its stored value, not a
          // fresh credit, and could overrun the firmware's 1024-byte buffer.
          Log.info('[BLE] TX held: waiting for overflow credit');
        }
        if (budgetPolls >= _stallPollLimit && isActive) {
          onTransportFault(
            FlipperTransportError(
              'No flow-control credit for '
              '${_stallPoll.inSeconds * _stallPollLimit}s with TX pending',
            ),
          );
          break;
        }
        continue;
      }
      budgetPolls = 0;

      await _drainBudgetCycle();
    }
    _senderRunning = false;
  }

  // Sends queued frames within one credit cycle; never sends a single byte
  // beyond the credit the firmware granted.
  Future<void> _drainBudgetCycle() async {
    var cycleRemaining = _budget;
    final cycleGen = _budgetGen;
    _budget = 0;

    while (isActive && cycleRemaining > 0) {
      if (_txQueue.isEmpty) {
        final signal = _txDataSignal = Completer<void>();
        final arrived = await _awaitSignal(
          signal,
          const Duration(milliseconds: 100),
        );
        if (!arrived || _txQueue.isEmpty) break;
      }

      // Coalesce as many queued frames as the remaining credit allows into one
      // buffer: a frame boundary must not cost an ATT write of its own, which
      // is what made every 512-byte RPC chunk end in a short round trip.
      final chunks = <Uint8List>[];
      var sendLength = 0;
      for (final pending in _txQueue) {
        final room = cycleRemaining - sendLength;
        if (room <= 0) break;
        final take = pending.remainingLength < room
            ? pending.remainingLength
            : room;
        chunks.add(
          Uint8List.sublistView(
            pending.bytes,
            pending.offset,
            pending.offset + take,
          ),
        );
        sendLength += take;
      }
      if (chunks.isEmpty) break;

      final Uint8List batch;
      if (chunks.length == 1) {
        batch = chunks.first;
      } else {
        batch = Uint8List(sendLength);
        var at = 0;
        for (final chunk in chunks) {
          batch.setRange(at, at + chunk.length, chunk);
          at += chunk.length;
        }
      }

      try {
        await _sendMessage(batch);
      } catch (e) {
        if (isActive) {
          onTransportFault(FlipperTransportError('BLE write failed: $e'));
        }
        return;
      }

      // _failAllPending (called from onFaultExtra during the await above) may
      // have cleared _txQueue; advance only over what is still queued.
      var consumed = sendLength;
      while (consumed > 0 && _txQueue.isNotEmpty) {
        final pending = _txQueue.first;
        final take = pending.remainingLength < consumed
            ? pending.remainingLength
            : consumed;
        pending.offset += take;
        consumed -= take;
        if (pending.remainingLength == 0) _txQueue.removeAt(0);
      }
      _releaseTxBytes(sendLength);
      cycleRemaining -= sendLength;
      // A fresh credit notification is authoritative: it already accounts for
      // everything sent so far, so the old cycle's remainder must be dropped.
      if (_budgetGen != cycleGen) return;
    }

    // The firmware re-grants only after the whole credit is consumed; keep the
    // unused remainder for later frames.
    if (cycleRemaining > 0 && _budgetGen == cycleGen) {
      _budget = cycleRemaining;
    }
  }

  Future<void> _sendMessage(Uint8List data) async {
    var offset = 0;
    while (offset < data.length) {
      if (!isActive) {
        throw StateError('BLE transport closed');
      }
      final chunkEnd = (offset + bleMtuSize).clamp(0, data.length);
      try {
        // The explicit timeout also covers platform stacks whose write future
        // silently never completes — without it the sender (and its stall
        // watchdog, which runs in this same loop) would hang forever.
        await _ops
            .write(
              _device.id,
              _txSvcId,
              _txCharId,
              Uint8List.sublistView(data, offset, chunkEnd),
              withoutResponse: !_txWithResponse,
            )
            .timeout(_writeCallbackTimeout);
        _writeTimeoutStreak = 0;
      } on TimeoutException {
        // The platform callback can be lost after an acknowledged ATT write.
        // Retrying is unsafe: the peripheral may already have consumed the
        // bytes. Continue once; overflow control and the RPC ACK verify the
        // stream without duplicating this chunk or dropping the BLE link.
        // Two in a row mean the link itself is gone — if the write truly
        // vanished, the byte stream now has a hole and the firmware will
        // declare ERROR_DECODE anyway; fault with the honest reason instead.
        if (!_txWithResponse) rethrow;
        _writeTimeoutStreak++;
        if (_writeTimeoutStreak >= _maxWriteTimeoutStreak) {
          throw FlipperTransportError(
            '$_writeTimeoutStreak consecutive BLE write callbacks lost; '
            'link presumed dead',
          );
        }
        Log.info('[BLE] write callback timed out; continuing without retry');
      }
      _bytesWrittenSinceOpen += chunkEnd - offset;
      offset = chunkEnd;
    }
  }

  Future<bool> _awaitSignal(Completer<void> signal, Duration timeout) {
    final result = Completer<bool>();
    final timer = Timer(timeout, () {
      if (!result.isCompleted) result.complete(false);
    });
    unawaited(
      signal.future.whenComplete(() {
        timer.cancel();
        if (!result.isCompleted) result.complete(true);
      }),
    );
    return result.future;
  }

  void _releaseSenderSignals() {
    final signals = [
      _budgetSignal,
      _txDataSignal,
      _rpcActiveSignal,
      _txSpaceSignal,
    ];
    _budgetSignal = null;
    _txDataSignal = null;
    _rpcActiveSignal = null;
    _txSpaceSignal = null;
    for (final signal in signals) {
      fireOnce(signal);
    }
  }

  // Drops everything still waiting in the TX window. The frames are not failed
  // individually: rawWrite already handed them back to the RPC layer, and the
  // fault that got us here fails every pending RPC.
  void _dropQueuedWrites() {
    _txQueue.clear();
    _txQueuedBytes = 0;
  }

  @override
  void onFaultExtra(Object error) {
    fireOnce(_setupGuard);
    _dropQueuedWrites();
    _releaseSenderSignals();
    _markBleDisconnected();
    _clearBleCallbacks();
  }

  @override
  Future<void> nudgeCli() async {
    throw FlipperUnsupportedModeError(
      'CLI mode is not available over BLE connections',
    );
  }

  @override
  Future<void> doClose() async {
    // A close() racing an in-flight open() (e.g. a superseded attempt) must
    // unblock its setup awaits too, not just fault-driven teardown.
    fireOnce(_setupGuard);
    _dropQueuedWrites();
    _releaseSenderSignals();
    if (_replaced) {
      Log.info(
        '[BLE] stale transport closed without platform disconnect '
        '(newer transport owns ${_device.id})',
      );
      _markBleDisconnected();
      _clearBleCallbacks();
      return;
    }
    if (_link == BleLinkState.disconnected) {
      // Never reached the platform, or already fully torn down by a fault:
      // nothing to release.
      _letGoOfLink();
      _clearBleCallbacks();
      return;
    }
    if (_link == BleLinkState.established) {
      // Platform link is up but the GATT session never finished opening (or
      // open() failed mid-setup): release it without the graceful confirmation
      // wait — there is no live session to drain.
      try {
        await _ops.disconnect(_device.id);
      } catch (e) {
        Log.error('[BLE] disconnect failed: $e');
      }
      _markBleDisconnected();
      _clearBleCallbacks();
      return;
    }
    _link = BleLinkState.disconnecting;
    final disconnectSignal = _disconnectSignal = Completer<void>();
    final state = await _ops.getConnectionState(_device.id);
    // Asked again after the wait: a session that ended off the client's chain
    // closes this while the chain may already be dialling the same Flipper.
    if (_replaced || state == BleConnState.disconnected) {
      _markBleDisconnected();
      _clearBleCallbacks();
      return;
    }
    try {
      await _ops.disconnect(_device.id);
    } catch (e) {
      Log.error('[BLE] disconnect failed: $e');
      _markBleDisconnected();
      _clearBleCallbacks();
      return;
    }
    final confirmed = await _awaitSignal(
      disconnectSignal,
      const Duration(seconds: 5),
    );
    if (confirmed) {
      Log.info('[BLE] disconnected');
    } else {
      // Kept, unlike the line above: the app shows this Flipper as gone, and
      // nothing else says that the system may not have let go of it.
      Log.warn('[BLE] disconnect not confirmed; the system may hold the link');
    }
    _markBleDisconnected();
    _clearBleCallbacks();
  }

  void _markBleDisconnected() {
    _link = BleLinkState.disconnected;
    _rpcSessionActive = false;
    _letGoOfLink();
    final signal = _disconnectSignal;
    _disconnectSignal = null;
    fireOnce(signal);
  }

  void _clearBleCallbacks() {
    final deviceId = _device.id;
    if (identical(_liveByDevice[deviceId], this)) {
      _liveByDevice.remove(deviceId);
    }
  }
}

// Ordered platform-link (GAP) lifecycle, the single source of truth for "how
// alive is the BLE link". States advance monotonically:
//   disconnected -> established -> connected -> disconnecting -> disconnected
//   * established  : platform connect() succeeded, GATT session setup (open())
//                    not finished yet — what the old `_platformConnection
//                    Established` bool tracked. Folding that bool in here
//                    removes a second field that had to be hand-synced with
//                    `_link` on every disconnect path.
//   * connected    : subscriptions are up, the RPC session is usable.
//   * disconnecting: close() is draining the link.
//
// This is a *different layer* from `Transport._lifecycle` (active/closing/
// closed), which tracks the logical transport, not the platform link. Invariant
// the two layers must preserve together: a faulted/closed transport is always
// `disconnected` here (onFaultExtra/doClose -> _markBleDisconnected), and the
// transport never reports `isActive` while `_link == disconnected`.
enum BleLinkState { disconnected, established, connected, disconnecting }

class BlePendingSend {
  BlePendingSend(this.bytes);
  final Uint8List bytes;
  int offset = 0;

  int get remainingLength => bytes.length - offset;
}
