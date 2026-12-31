import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier, internal, visibleForTesting;
import 'package:protobuf/protobuf.dart' as $pb;
import 'package:universal_ble/universal_ble.dart' as uble;

import '../../protobuf.dart';
import '../common/log.dart';
import '../model/connect_error.dart';
import '../model/device.dart';
import '../model/device_id.dart';
import '../model/discovered.dart';
import '../model/enums.dart';
import '../model/exceptions.dart';
import '../session/link_deadline.dart';
import '../session/session.dart';
import '../transport/ble/ble.dart';
import '../transport/transport.dart';
import '../transport/usb/usb.dart';

// Zone key for the session the running task is bound to.
final Object _taskBindingKey = Object();

class _TaskBinding {
  const _TaskBinding(this.session);

  // Null when a task unbound itself on purpose: work the user drives follows
  // the device on screen even when it started from inside a bound task.
  final FlipperSession? session;
}

/// A pass's claim on the Flipper that was in scope when it started.
///
/// Work outlives devices. A walk, an upload, a firmware transfer or a
/// catalogue request runs for as long as it runs, and warm sessions let the
/// user swap Flippers without the link ever dropping - `isConnected` stays true
/// right across the switch, so it cannot be the test. Take a token before the
/// work and check [isStale] after each await, before writing anything the
/// switch invalidated.
///
/// This answers what to keep, not where to send. Which Flipper a request
/// reaches is [FlipperClient.runTask]'s job, and the two are not
/// interchangeable: a transfer that finishes on the previous device is correct
/// and complete *there*, while what the app records about it is still dropped,
/// because the screen describes a different one now.
class DeviceToken {
  const DeviceToken._(this._client, this._revision) : _fixed = null;

  /// A token that answers [isCurrent] with [current], whatever happens.
  ///
  /// For a consumer's test. [FlipperClient.deviceToken] is not nullable and
  /// the real token is built from the client's own revision counter, so a
  /// fake client cannot answer the getter at all - which makes every caller
  /// of it untestable from outside this package, not only the branch that
  /// reads a stale one.
  ///
  /// The two cases are the whole of what a caller does with a token: this is
  /// still the Flipper I was working with, or it is not.
  @visibleForTesting
  const DeviceToken.fixed({required bool current})
    : _client = null,
      _revision = 0,
      _fixed = current;

  final FlipperClient? _client;
  final int _revision;
  final bool? _fixed;

  bool get isCurrent =>
      _fixed ?? (_client != null && _revision == _client._deviceRevision);

  bool get isStale => !isCurrent;

  @override
  bool operator ==(Object other) =>
      other is DeviceToken &&
      identical(other._client, _client) &&
      other._revision == _revision &&
      other._fixed == _fixed;

  @override
  int get hashCode => Object.hash(identityHashCode(_client), _revision, _fixed);
}

/// The session a task talks to, held so it can go on talking to it after the
/// user has switched devices.
///
/// [FlipperClient.runTask] covers work that fits in one async body. This is for
/// work that outlives one - a screen stream, a virtual display - where the stop
/// command has to reach the Flipper the stream runs on rather than the one that
/// happens to be on screen when the page closes.
class FlipperSessionBinding {
  const FlipperSessionBinding._(this._session)
    : _device = null,
      _alive = null,
      _connecting = null;

  /// A binding to no session.
  ///
  /// The state [FlipperClient.bindCurrentSession] already returns when nothing
  /// is connected, named so that it can be constructed. A consumer's fake
  /// client has no session to bind and no way to reach the private
  /// constructor, which left every caller of `bindCurrentSession` untestable
  /// from outside this package.
  ///
  /// [isAlive] is false and [run] binds requests to nothing - the same shape a
  /// caller reaches when the link goes away between binding and running.
  const FlipperSessionBinding.unbound()
    : _session = null,
      _device = null,
      _alive = null,
      _connecting = null;

  /// A binding that names [device] without holding a session to it.
  ///
  /// For a consumer's test. [FlipperClient.bindCurrentSession] is on the path
  /// of anything that has to go on reaching the Flipper it started against -
  /// a firmware install, an emulation - and those callers read [device] and
  /// [isAlive] to decide what to do. A fake client can return
  /// [FlipperSessionBinding.unbound], but that names no device, so the branch
  /// where there *is* one cannot be reached at all.
  ///
  /// [run] still binds requests to nothing, because there is nothing to bind
  /// them to. This describes a device; it does not stand in for a session.
  ///
  /// [isAlive] unless [connecting], which describes the link being brought
  /// back - an automatic reconnect - and reads [isConnecting] instead. A
  /// binding whose link went away for good is a different shape again, and
  /// [FlipperSessionBinding.unbound] answers its two flags - neither alive
  /// nor connecting - though it names no device, where a real one still
  /// would.
  @visibleForTesting
  const FlipperSessionBinding.to(
    FlipperDevice device, {
    bool connecting = false,
  }) : _session = null,
       _device = device,
       _alive = !connecting,
       _connecting = connecting;

  final FlipperSession? _session;
  final FlipperDevice? _device;
  final bool? _alive;
  final bool? _connecting;

  FlipperDevice? get device => _device ?? _session?.device;

  /// False once the bound link is gone. Requests made under a dead binding
  /// fail; they never retarget the device that is active now.
  ///
  /// False during an automatic reconnect as well, which [isConnecting] tells
  /// apart from a link that is gone for good.
  bool get isAlive => _alive ?? _session?.isConnected ?? false;

  /// The bound link is being brought up - after a drop, the automatic
  /// reconnect, from the moment its recovery starts until the link is back or
  /// the attempt has failed. Until the recovery starts it still reads
  /// [isAlive].
  ///
  /// Neither alive nor gone: work bound here may yet succeed. A caller that
  /// gave up on a binding that is not [isAlive] would give up on every
  /// reconnect too - a whole upload stopped over a BLE drop the reconnect
  /// repaired a second later. qUnleashed#615.
  bool get isConnecting => _connecting ?? _session?.isConnecting ?? false;

  /// Runs [body] with every request it makes bound to this session.
  T run<T>(T Function() body) =>
      runZoned(body, zoneValues: {_taskBindingKey: _TaskBinding(_session)});
}

/// This package's own. An extension, so that a consumer's fake binding does not
/// have to declare it. It cannot be called on one, which has no session.
@internal
extension FlipperSessionLeaving on FlipperSessionBinding {
  /// Notes that the Flipper was told to restart, so that closing its link does
  /// not wait for it to answer, or with false that it refused. See
  /// [Transport.deviceLeaving].
  void markDeviceLeaving(bool leaving) =>
      _session?.transport?.deviceLeaving = leaving;
}

// Facade over N FlipperSession objects (one per physical link) plus device
// discovery. Exactly one session is "active": the public streams and the
// device-state getters route to it, and so does any request that is not part
// of a bound task. The other sessions stay connected and warm — activate()
// swaps the routing instantly, with zero radio work, which is exactly why work
// that spans a switch has to hold the session it started against instead of
// asking for the active one again.
class FlipperClient {
  static const String bleServiceUuid = flipperBleServiceUuid;
  static const String bleRxUuid = flipperBleRxUuid;
  static const String bleTxUuid = flipperBleTxUuid;
  static const String cliPrompt = '\r\n\r\n>: ';

  /// Ends both the banner's prompt ([cliPrompt], with a blank line before it)
  /// and the bare one an empty Enter gets, so whichever comes after a CLI
  /// nudge answers it.
  static const String cliPromptLine = '\r\n>: ';
  static const String startRpcSession = 'start_rpc_session\r';
  static const int maxRxParseErrorStreak = 3;
  static const Duration quickDropWindow = Duration(seconds: 30);
  static const int maxQuickDropStreak = 2;
  static const Duration reconnectSettle = Duration(milliseconds: 600);
  // Gap between tearing a scan down and claiming the link. The platform frees
  // the radio asynchronously, and a connect issued in the same instant loses
  // slots to the still-winding-down scan — on Apple that surfaces as
  // CBErrorEncryptionTimedOut mid-pairing.
  static const Duration radioSettle = Duration(milliseconds: 300);
  // How long connectBleAddress waits before giving the radio back. Matches
  // flipper-android's own bound for a connect to a remembered device.
  static const Duration bleAddressConnectTimeout = Duration(seconds: 30);
  // How long a USB open may stay outstanding before the session gives up on
  // it. Longer than the BLE bound above, because this one can have a person
  // in it: on Android the open does not complete until the app holds the USB
  // permission or a refusal stands (`UsbPermissionGate` answers whichever
  // dialog gave it), and a user who is not looking at the phone when the
  // dialog appears needs more than 30s to find it. Short enough that an
  // answer which never comes does not cost the session - see
  // `FlipperUsbOpenUnansweredError` for what that used to mean.
  static const Duration usbOpenTimeout = Duration(seconds: 90);

  // How long connectBleAddress waits for the platform's BLE stack to come up
  // before dialling. A scan checks the adapter state itself and simply reports
  // nothing while it is down; a direct connect has no such step, and a cold
  // CoreBluetooth central answers every address with "unknown deviceId" until
  // it reaches poweredOn - which is exactly the first second after launch. An
  // adapter still poweredOff when the wait ends is not dialled at all: see
  // [FlipperBluetoothOffError].
  static const Duration bleAvailabilityWait = Duration(seconds: 5);

  // [BlePendingConnect.autoConnect] and [BlePendingConnect.unbounded]: how
  // long [waitForBleAddress] leaves one pending connect with the platform
  // before calling it off and asking again. Not a deadline on the wait: a
  // safety net for a pending connect the platform dropped without saying so,
  // which would otherwise be waited on forever. Radio power changes are
  // watched separately and end it at once.
  static const Duration bleWaitRearm = Duration(hours: 1);

  // [BlePendingConnect.poll] only: one attempt is this long, the same bound
  // as a dial to a remembered device, and then [bleWaitGap] of nothing.
  static const Duration bleWaitAttempt = Duration(seconds: 30);

  // The pause between polled attempts, after a platform error anywhere, and
  // between reads of an adapter that is not on and has not said it came on.
  // A wait cannot fail, so an error is retried, and this is what keeps that
  // from being a hot loop.
  static const Duration bleWaitGap = Duration(seconds: 60);

  // How long a connect, a new wait for the same address, or [dispose] waits
  // for a wait it called off to let go of the address. Letting go can hang
  // twice over: the plugin's disconnect has been seen to, and an adapter read
  // queued behind other commands waits for all of them first. Past this the
  // caller goes ahead rather than holding the lifecycle chain - and every
  // cable behind it - for as long as the plugin does.
  static const Duration bleWaitLetGo = Duration(seconds: 5);

  FlipperClient() : _usb = usbPlatform, _ble = blePlatform;

  /// A client over [usb], [ble] or both; either one left null is the host's
  /// own.
  @visibleForTesting
  FlipperClient.withPlatforms({UsbPlatform? usb, BlePlatform? ble})
    : _usb = usb ?? usbPlatform,
      _ble = ble ?? blePlatform;

  final UsbPlatform _usb;
  final BlePlatform _ble;

  final _devicesCtrl = StreamController<List<FlipperDevice>>.broadcast();
  final connectionCtrl = StreamController<FlipperConnectionState>.broadcast();
  final rawCtrl = StreamController<List<int>>.broadcast();
  final textCtrl = StreamController<String>.broadcast();
  final messageCtrl = StreamController<Main>.broadcast();
  final broadcastCtrl = StreamController<Main>.broadcast();
  final errorCtrl = StreamController<FlipperRpcException>.broadcast();
  final deviceInfoCompleteCtrl =
      StreamController<Map<String, String>>.broadcast();
  final deviceInfoWatchCtrl = StreamController<Map<String, String>>.broadcast();
  final storageMutationCtrl = StreamController<void>.broadcast();
  final _sessionsCtrl = StreamController<List<FlipperSessionInfo>>.broadcast();
  final _heardCtrl = StreamController<FlipperDevice>.broadcast();

  final Map<String, FlipperDevice> _devices = {};
  final Map<String, FlipperSession> _sessions = {};

  /// The waits in flight, by canonical BLE id. See [waitForBleAddress].
  final Map<String, FlipperBleWait> _bleWaits = {};

  /// BLE ids whose session the client stopped reconnecting because the link
  /// kept dropping ([maxQuickDropStreak]). A wait for one ends without
  /// dialling, until a connect to it succeeds.
  final Set<String> _unstableBle = {};
  final Map<FlipperSession, StreamSubscription<FlipperConnectionState>>
  _sessionWatches = {};
  final List<StreamSubscription<dynamic>> _activePipes = [];
  FlipperSession? _active;
  int _activationSeq = 0;

  String? _scopedDeviceId;
  int _deviceRevision = 0;
  // What the last state put on connectionCtrl said the scope was. The one piece
  // of "have I noticed yet" bookkeeping in the app, kept here so that no
  // listener has to keep its own.
  int _announcedRevision = 0;
  FlipperMode _announcedMode = FlipperMode.disconnected;

  Future<void> _lifecycleChain = Future.value();
  bool autoReconnect = true;

  /// How long an automatic reconnect may take before the session gives up on
  /// it and ends.
  ///
  /// One platform dial and the setup after it: universal_ble bounds a dial at
  /// 60 s, and the rest is for the scan stop and [radioSettle] before it and
  /// the GATT setup on the new link. It runs from the fault, and the deadline
  /// is [reconnectSettle] longer than this: the settle does not eat into it,
  /// but time the reconnect spends queued behind other work on the lifecycle
  /// chain does. A reconnect still queued when it passes is not tried: the
  /// session is torn down where it stands, with a terminal disconnect, and
  /// leaves [sessions] once the chain gets to its recovery. One under way
  /// fails - for BLE the pending connect is aborted, as a user's cancel would
  /// abort it, and a step the abort does not reach (a dial that began after the
  /// deadline, a discovery, a step after the PIN-entry loop) fails once it
  /// returns; a USB open cannot be cancelled, so the attempt fails once the
  /// open returns, or gives up at [usbOpenTimeout]. Either way the session ends
  /// with a terminal disconnect, as for any reconnect that fails.
  ///
  /// Only the automatic reconnect gets this deadline. A connect somebody
  /// started can be sitting in a PIN prompt, and that person can cancel it;
  /// nobody started this one, and nobody is watching it to cancel it. Without
  /// it, a link that dropped again during the encrypted setup sent the
  /// transport into its PIN-entry loop, which dials until the link is back -
  /// for as long as the app runs, with the session reading `connecting` and
  /// the client's lifecycle chain held the whole time. dart-flipperlib#41.
  ///
  /// [reconnectWindow] is the deadline's whole length.
  Duration reconnectTimeout = const Duration(seconds: 90);

  static const int maxSessions = 2;

  /// What `_connectLocked` throws once [maxSessions] links are held.
  ///
  /// A constant rather than a literal at the throw site because
  /// `classifyConnectError` matches substrings of it, and a test there reads
  /// this - so rewording it fails that test instead of silently falling
  /// through to `unknown`, which is what it did until qUnleashed#120.
  static const String sessionLimitMessage =
      'Only $maxSessions links can be held at once; disconnect one first';

  StreamSubscription<void>? _usbPresenceSub;

  bool _scanning = false;
  // Bumped by stopScan: a scan already queued on the lifecycle chain but not
  // yet started sees a stale epoch and turns into a no-op instead of grabbing
  // the radio right after the connect that cancelled it.
  int _scanEpoch = 0;
  // The running scan phase, awaited by stopScan so callers observe the radio
  // as free only once the platform scan is actually torn down.
  Future<void>? _scanInFlight;
  // Runs from the moment the last scan released the radio. awaitRadioSettled
  // measures the settle from here, so the pause applies whether the scan ended
  // on its own timeout or was preempted by the connect claiming the link.
  final Stopwatch _radioFreedAt = Stopwatch();
  Completer<void>? _scanPhaseInterrupt;
  static const Duration _scanGraceWindow = Duration(seconds: 5);
  Timer? _scanGraceTimer;
  static const Duration _devicesEmitWindow = Duration(milliseconds: 200);
  Timer? _devicesEmitTimer;
  bool _devicesEmitDirty = false;

  static const Set<Main_Content> heavyStorageContent = {
    Main_Content.storageWriteRequest,
    Main_Content.storageReadRequest,
    Main_Content.storageDeleteRequest,
  };

  static const Set<Main_Content> mutatingStorageContent = {
    Main_Content.storageWriteRequest,
    Main_Content.storageDeleteRequest,
  };

  // ── Public streams (piped from the active session) ────────────────────────

  Stream<List<FlipperDevice>> get devicesStream => _devicesCtrl.stream;

  Stream<FlipperConnectionState> get connectionStream => connectionCtrl.stream;

  Stream<List<int>> get rawBytesStream => rawCtrl.stream;

  Stream<String> get textStream => textCtrl.stream;

  Stream<Main> get messageStream => messageCtrl.stream;

  Stream<Main> get broadcastStream => broadcastCtrl.stream;

  Stream<Main> get notificationStream => broadcastCtrl.stream;

  Stream<FlipperRpcException> get errorStream => errorCtrl.stream;

  Stream<void> get storageMutations => storageMutationCtrl.stream;

  Stream<void> get usbEvents => _usb.usbEvents;

  Stream<Map<String, String>> get deviceInfoStream =>
      deviceInfoCompleteCtrl.stream;

  /// Broadcast stream of device-info patches.
  ///
  /// Each event is a partial [Map<String, String>] — subscribers merge it into
  /// their own state. Subscribing has no side-effects.
  Stream<Map<String, String>> get deviceInfoUpdates =>
      deviceInfoWatchCtrl.stream;

  /// Snapshot stream of every held link (active and warm). Emits on connect,
  /// disconnect, activation swap and any session state change.
  Stream<List<FlipperSessionInfo>> get sessionsStream => _sessionsCtrl.stream;

  /// Every BLE device the radio actually heard from: an advertisement during
  /// a scan, or a device the system reported as connected. Unlike
  /// [devicesStream], which carries the accumulated list, each event here is
  /// fresh evidence that the device is reachable right now.
  Stream<FlipperDevice> get bleHeard => _heardCtrl.stream;

  // ── Facade state ───────────────────────────────────────────────────────────

  List<FlipperDevice> get devices =>
      List.unmodifiable(_devices.values.toList());

  List<FlipperSessionInfo> get sessions => List.unmodifiable([
    for (final session in _sessions.values)
      FlipperSessionInfo(
        device: session.device,
        connected: session.isConnected,
        connecting: session.isConnecting,
        active: identical(session, _active),
      ),
  ]);

  bool isDeviceConnected(String id, {FlipperLink? link}) =>
      _findSession(id, link: link)?.isConnected ?? false;

  FlipperDevice? get connectedDevice {
    final session = _active;
    return (session != null && session.isConnected) ? session.device : null;
  }

  FlipperSession? get _connectingSession {
    final active = _active;
    if (active != null && active.isConnecting) return active;
    for (final session in _sessions.values) {
      if (session.isConnecting) return session;
    }
    return null;
  }

  bool get isConnecting => _connectingSession != null;

  FlipperDevice? get connectingDevice => _connectingSession?.device;

  FlipperDevice? get activeDevice => connectedDevice ?? connectingDevice;

  FlipperMode get mode => _active?.mode ?? FlipperMode.disconnected;

  bool get isConnected => _active?.isConnected ?? false;

  /// The link is up and speaking RPC - the precondition for every device call
  /// the app makes that is not raw CLI text.
  ///
  /// Here rather than assembled by each caller: a session in CLI mode is still
  /// connected and still refuses every RPC, so `isConnected` alone is the wrong
  /// question and open-coding the right one in each place is how some callers
  /// end up asking the wrong one.
  bool get isRpcReady => isConnected && mode == FlipperMode.rpc;

  /// The link is up and in CLI mode, ready for raw text.
  bool get isCliReady => isConnected && mode == FlipperMode.cli;

  bool get isScanning => _scanning;

  Transport? get transport => _currentSession?.transport;

  bool get storageBusy => _currentSession?.storageBusy ?? false;

  /// True while an open CLI channel holds the session requests would reach:
  /// RPC is refused until the channel closes.
  bool get cliHeld => _currentSession?.cliHeld ?? false;

  Map<String, String> get deviceInfoCache =>
      _currentSession?.deviceInfoCache ?? const {};

  bool get deviceInfoFetched => _currentSession?.deviceInfoFetched ?? false;

  void publishDeviceInfoPatch(Map<String, String> patch) {
    _currentSession?.publishDeviceInfoPatch(patch);
  }

  Map<String, String> get deviceInfoWatchSnapshot =>
      _currentSession?.deviceInfoWatchSnapshot ?? const {};

  String? getName() => _currentSession?.getName();

  String? getNameOf(FlipperDevice device) =>
      _findSession(device.id, link: device.link)?.getName();

  Future<String> awaitName() {
    final session = _currentSession;
    if (session == null) {
      return Future.error(
        StateError('Cannot fetch device info: no active transport'),
      );
    }
    return session.awaitName();
  }

  Future<Map<String, String>> awaitDeviceInfo() {
    final session = _currentSession;
    if (session == null) {
      return Future.error(
        StateError('Cannot fetch device info: no active transport'),
      );
    }
    return session.awaitDeviceInfo();
  }

  int nextCommandId() => _requireCurrentSession().nextCommandId();

  // The task's binding, or nothing when the caller is not running inside one.
  /// Which Flipper the app's device-scoped state describes right now.
  ///
  /// Everything an app keeps about a device - what is installed on it, what its
  /// firmware is, what a page is showing - belongs to one Flipper, and a token
  /// taken from here says whether it still does. See [DeviceToken].
  DeviceToken get deviceToken => DeviceToken._(this, _deviceRevision);

  String? get scopedDeviceId => _scopedDeviceId;

  // Moving to a different Flipper stales every token handed out so far.
  //
  // Losing the link is not a move: the same device coming back leaves the work
  // that was in flight valid, and so does a swap between two links to one
  // Flipper - same storage, same apps, same firmware. Only the identity counts.
  // Attaches the client's verdict to a state on its way out: what happened, and
  // which Flipper it is about. A session cannot work the first out - it does not
  // know what the previous event said - so every state is stamped here, whether
  // it was raised by the facade or piped up from a session.
  FlipperConnectionState _stampEvent(FlipperConnectionState state) {
    final deviceMoved = _deviceRevision != _announcedRevision;
    final previousMode = _announcedMode;
    _announcedRevision = _deviceRevision;
    _announcedMode = state.mode;

    final FlipperConnectionEvent event;
    if (!state.connected) {
      event = state.connecting
          ? FlipperConnectionEvent.connecting
          : FlipperConnectionEvent.disconnected;
    } else if (deviceMoved) {
      // Ranked above a mode change because it is the larger statement: a
      // listener told the Flipper changed has nothing left to salvage from what
      // it knew, whichever protocol the new one came up in.
      event = FlipperConnectionEvent.deviceChanged;
    } else if (state.mode != previousMode &&
        previousMode != FlipperMode.disconnected) {
      // Between working modes only. Coming up out of nothing is a connect, not
      // a protocol switch, and calling it one would hide the connect from every
      // listener waiting for it.
      event = FlipperConnectionEvent.modeChanged;
    } else {
      event = FlipperConnectionEvent.connected;
    }
    return state.stamp(event, _deviceRevision);
  }

  void _moveScope(FlipperSession? session) {
    final id = session?.device.id;
    if (id == null || id == _scopedDeviceId) return;
    _scopedDeviceId = id;
    _deviceRevision++;
  }

  FlipperSession? get _boundSession {
    final binding = Zone.current[_taskBindingKey];
    return binding is _TaskBinding ? binding.session : null;
  }

  /// The session a request of [priority] issued right here should reach.
  ///
  /// [FlipperRequestPriority.foreground] always means the active session. Those
  /// are the readings that exist to be shown - voltage, current, device info -
  /// and they follow whichever Flipper the user is looking at, because being
  /// looked at is their whole purpose. They are never part of a task, so this
  /// takes nothing away from one.
  ///
  /// Everything else goes to the running task's binding, falling back to the
  /// active session when there is no task. A task keeps the link it bound for
  /// the work itself and for the `rightNow` control that belongs to it - the
  /// ping pacing an upload, the delete of its half-written file, the stop that
  /// puts a screen stream out. A binding whose link is gone fails the request
  /// rather than falling back: retargeting is the bug this exists to stop.
  FlipperSession? _sessionFor(FlipperRequestPriority priority) {
    if (priority == FlipperRequestPriority.foreground) return _active;
    return _boundSession ?? _active;
  }

  FlipperSession? get _currentSession => _boundSession ?? _active;

  FlipperSession _requireSessionFor(FlipperRequestPriority priority) {
    final session = _sessionFor(priority);
    if (session == null) {
      throw StateError(noActiveTransportMessage);
    }
    return session;
  }

  FlipperSession _requireCurrentSession() {
    final session = _currentSession;
    if (session == null) {
      throw StateError(noActiveTransportMessage);
    }
    return session;
  }

  /// Binds the session this task is talking to, for work that outlives one
  /// async body and has to go on reaching the same Flipper.
  FlipperSessionBinding bindCurrentSession() =>
      FlipperSessionBinding._(_currentSession);

  /// Runs [body] as one task.
  ///
  /// [FlipperRequestPriority.background] binds the session in play right now:
  /// a scan, an install or a manifest refresh goes on talking to the Flipper it
  /// started against, whatever the user plugs in meanwhile. Every other
  /// priority unbinds, so work the user drives follows the device on screen,
  /// which is what a tap means.
  ///
  /// Requests inside [body] inherit the binding whatever their own priority is:
  /// the priority orders the queue, the task picks the device. Nesting follows
  /// the same rule, so a background task started inside another one stays on
  /// the outer task's link rather than jumping to the active session.
  Future<T> runTask<T>(
    FlipperRequestPriority priority,
    Future<T> Function() body,
  ) {
    final binding = priority == FlipperRequestPriority.background
        ? FlipperSessionBinding._(_currentSession)
        : const FlipperSessionBinding._(null);
    return binding.run(body);
  }

  // ── Discovery ──────────────────────────────────────────────────────────────

  /// Asks for Bluetooth access and answers what the platform granted.
  ///
  /// Returns the answer rather than swallowing it: the picker needs to tell a
  /// denial from an empty room, and those read identically from the device
  /// list. #351.
  Future<BleAccess> initialize() => _ble.requestPermissions();

  /// Re-reads [initialize]'s answer without raising a prompt.
  ///
  /// For the caller that has to notice the user came back from system settings
  /// having granted it.
  Future<BleAccess> readBleAccess() => _ble.readAccess();

  Future<List<FlipperDevice>> refreshDevices({
    Duration bleTimeout = const Duration(seconds: 10),
  }) {
    final epoch = _scanEpoch;
    return _enqueue(() => _refreshDevicesLocked(epoch, bleTimeout));
  }

  Future<List<FlipperDevice>> _refreshDevicesLocked(
    int epoch,
    Duration bleTimeout,
  ) async {
    _devices.clear();
    for (final session in _sessions.values) {
      if (session.isConnected || session.isConnecting) {
        _rememberDevice(session.device);
      }
    }
    await _loadUsbDevices();
    _emitDevices(immediate: true);
    await _scanPhase(epoch, bleTimeout);
    return devices;
  }

  Future<void> scanBle({Duration timeout = const Duration(seconds: 10)}) {
    final epoch = _scanEpoch;
    return _enqueue(() => _scanPhase(epoch, timeout));
  }

  // Publishes the running phase for stopScan and drops a scan whose epoch was
  // cancelled while it waited its turn on the chain.
  Future<void> _scanPhase(int epoch, Duration timeout) {
    if (epoch != _scanEpoch) {
      Log.info('[BLE] scan cancelled before start');
      return Future<void>.value();
    }
    final phase = _scanBleLocked(_scanEpoch, timeout);
    _scanInFlight = phase;
    return phase.whenComplete(() {
      if (identical(_scanInFlight, phase)) _scanInFlight = null;
    });
  }

  Future<void> _scanBleLocked(int epoch, Duration timeout) async {
    _scanning = true;
    var heldRadio = false;

    try {
      if (_scanBlocked) {
        Log.info('[BLE] scan skipped: a connection is in progress');
        return;
      }

      // Through the platform, not the plugin: see [BlePlatform.availabilityState].
      final state = await _ble.availabilityState();
      if (state != uble.AvailabilityState.poweredOn) {
        Log.info('[FlipperClient] BLE adapter state: $state');
        return;
      }

      uble.UniversalBle.onScanResult = (device) {
        final discovered = BleDiscoveredDevice(device);
        if (Log.debugOn) {
          Log.debug(
            '[BLE] scan result id=${discovered.id} name=${discovered.name} '
            'rssi=${discovered.rssi} services=${device.services}',
          );
        }
        final heard = _fromDiscovered(discovered);
        _rememberDevice(heard);
        _heard(heard);
        if (_hasFilteredBleDevice()) _armScanGrace();
      };

      // Single phase scanning every advertising device: Flipper identification
      // is name/service based (includeDevice), so the UI filter can also
      // reveal non-Flipper devices on demand.
      Log.info('[BLE] scan started');
      await uble.UniversalBle.startScan(
        platformConfig: uble.PlatformConfig(
          android: uble.AndroidOptions(
            scanMode: uble.AndroidScanMode.lowLatency,
            matchMode: uble.AndroidScanMatchMode.aggressive,
            numOfMatches: uble.AndroidScanNumOfMatches.max,
          ),
        ),
      );
      heldRadio = true;
      await _loadKnownBleDevices();
      try {
        final interrupt = _scanPhaseInterrupt = Completer<void>();
        // stopScan may have landed while the radio was still starting up, with
        // no completer to fire yet: the epoch carries that cancellation here so
        // the phase does not sit out its full timeout.
        if (epoch != _scanEpoch) fireOnce(interrupt);
        await Future.any([Future.delayed(timeout), interrupt.future]);
        if (identical(_scanPhaseInterrupt, interrupt)) {
          _scanPhaseInterrupt = null;
        }
      } finally {
        _scanGraceTimer?.cancel();
        _scanGraceTimer = null;
        await uble.UniversalBle.stopScan();
        uble.UniversalBle.onScanResult = null;
      }
    } finally {
      _scanning = false;
      if (heldRadio) {
        _radioFreedAt
          ..reset()
          ..start();
      }
      _emitDevices(immediate: true);
    }
  }

  void _heard(FlipperDevice device) {
    if (!_heardCtrl.isClosed) _heardCtrl.add(device);
  }

  /// Ends scanning: cancels scans still queued behind the lifecycle chain and
  /// waits for a running phase to actually release the radio.
  Future<void> stopScan() async {
    _preemptScans();
    await _scanInFlight;
  }

  /// Waits out [radioSettle] from the moment the last scan released the radio.
  /// Returns immediately when no scan has run since the last settle.
  Future<void> awaitRadioSettled() async {
    if (!_radioFreedAt.isRunning) return;
    final remaining = radioSettle - _radioFreedAt.elapsed;
    _radioFreedAt
      ..stop()
      ..reset();
    if (remaining > Duration.zero) await Future<void>.delayed(remaining);
  }

  // Collapses the waiting part of a running scan and invalidates any scan still
  // queued on the chain, so whoever asked for the radio next gets it instead of
  // sitting through a scan timeout.
  void _preemptScans() {
    _scanEpoch++;
    _interruptScanPhase();
  }

  void _armScanGrace() {
    if (_scanGraceTimer != null || _scanPhaseInterrupt == null) return;
    Log.info(
      '[BLE] Flipper found; scanning '
      '${_scanGraceWindow.inSeconds}s more for additional units',
    );
    _scanGraceTimer = Timer(_scanGraceWindow, _interruptScanPhase);
  }

  void _interruptScanPhase() {
    _scanGraceTimer?.cancel();
    _scanGraceTimer = null;
    final interrupt = _scanPhaseInterrupt;
    _scanPhaseInterrupt = null;
    fireOnce(interrupt);
  }

  // Scanning is refused only while a connect attempt is in flight (the radio
  // is busy establishing a link). Live sessions do not block scans: finding a
  // second device while one is connected is the point of multi-session.
  bool get _scanBlocked => isConnecting;

  // Already-bonded / system-connected BLE devices: an instant platform lookup,
  // no radio scan. Lets callers reconnect to a remembered device without
  // paying the full scan timeout.
  Future<List<FlipperDevice>> refreshBleKnown() async {
    await _loadKnownBleDevices();
    _emitDevices(immediate: true);
    return devices;
  }

  Future<void> _loadKnownBleDevices() async {
    for (final device in await _ble.loadKnownDevices()) {
      final known = _fromDiscovered(device);
      _rememberDevice(known);
      _heard(known);
    }
  }

  Future<List<FlipperDevice>> refreshUsbOnly() async {
    final usbKeyPrefix = '${FlipperLink.usb.name}:';
    final held = <FlipperDevice>{
      for (final session in _sessions.values)
        if (session.isConnected || session.isConnecting) session.device,
    };
    _devices.removeWhere(
      (key, device) => key.startsWith(usbKeyPrefix) && !held.contains(device),
    );
    await _loadUsbDevices();
    _emitDevices(immediate: true);
    return devices;
  }

  /// What the scan and [refreshUsbOnly] list over USB. A platform that could
  /// not ask adds nothing rather than throwing, so a scan still reaches its
  /// BLE phase (QUNLEASHED-41).
  Future<void> _loadUsbDevices() async {
    try {
      for (final device in await _usb.loadDevices()) {
        _rememberDevice(device);
      }
    } on FlipperUsbListError catch (e) {
      // Once per code: every scan asks again. See `AndroidUsbPlatform` for
      // the two codes.
      Log.warnOnce(
        'usb/list-failed',
        '[USB] cannot list USB devices ($e); scanning without USB',
        cause: e.code,
        causes: 2,
      );
    }
  }

  bool _hasFilteredBleDevice() {
    return _devices.values.any(
      (device) => device.isBle && isFlipperDevice(device),
    );
  }

  bool isFlipperDevice(FlipperDevice device) {
    final source = device.source;
    if (source is BleDiscoveredDevice) {
      return _ble.includeDevice(source);
    }
    if (source is UsbDiscoveredDevice) {
      return _usb.includeDevice(device);
    }
    return false;
  }

  FlipperDevice _fromDiscovered(DiscoveredDevice device) {
    if (device is BleDiscoveredDevice) {
      return FlipperDevice(
        id: device.id,
        name: device.name,
        link: FlipperLink.ble,
        source: device,
        rssi: device.rssi,
      );
    }
    if (device is DesktopUsbDiscoveredDevice) {
      return FlipperDevice(
        id: device.id,
        name: device.name,
        link: FlipperLink.usb,
        source: device,
        vendorId: device.vendorId,
        productId: device.productId,
        serialNumber: device.serialNumber,
      );
    }
    if (device is AndroidUsbDiscoveredDevice) {
      return FlipperDevice(
        id: device.id,
        name: device.name,
        link: FlipperLink.usb,
        source: device,
        vendorId: device.usbDevice.vid,
        productId: device.usbDevice.pid,
      );
    }
    throw UnsupportedError('Unsupported device: ${device.runtimeType}');
  }

  Future<Transport> openTransport(FlipperDevice device) {
    if (device.source is BleDiscoveredDevice) {
      return _ble.openTransport(device.source as BleDiscoveredDevice);
    }
    if (device.source is UsbDiscoveredDevice) {
      return _usb.openTransport(device.source as UsbDiscoveredDevice);
    }
    throw UnsupportedError(
      'Unsupported device source: ${device.source.runtimeType}',
    );
  }

  void _rememberDevice(FlipperDevice device) {
    _devices['${device.link.name}:${device.id}'] = device;
    _emitDevices();
  }

  // Throttled: at most one event per window, plus a trailing event so the
  // final state always reaches listeners. `immediate` flushes right away
  // (scan finished, explicit refresh).
  void _emitDevices({bool immediate = false}) {
    if (immediate) {
      _devicesEmitTimer?.cancel();
      _devicesEmitTimer = null;
      _devicesEmitDirty = false;
      _emitDevicesNow();
      return;
    }
    if (_devicesEmitTimer != null) {
      _devicesEmitDirty = true;
      return;
    }
    _emitDevicesNow();
    _devicesEmitTimer = Timer(_devicesEmitWindow, () {
      _devicesEmitTimer = null;
      if (_devicesEmitDirty) {
        _devicesEmitDirty = false;
        _emitDevices();
      }
    });
  }

  void _emitDevicesNow() {
    if (_devicesCtrl.isClosed) return;
    final list = _devices.values.toList()
      ..sort((a, b) {
        final byLink = a.link.index.compareTo(b.link.index);
        if (byLink != 0) return byLink;
        return a.name.compareTo(b.name);
      });
    _devicesCtrl.add(List.unmodifiable(list));
  }

  // ── Session lifecycle ──────────────────────────────────────────────────────

  /// Connects straight to a BLE device by its platform address, with no scan.
  ///
  /// Discovery is pure overhead for an address the caller already knows: every
  /// platform resolves it on its own (Android `getRemoteDevice`, Apple
  /// `retrievePeripherals`), so the link opens from the address alone. The
  /// address is whatever the platform used as an id at discovery time - a MAC
  /// on Android / Linux / Windows, an opaque peer UUID on iOS / macOS. [name]
  /// is cosmetic, carried only until the device reports its own.
  ///
  /// A device already in [devices] is reused as-is, so an address that holds a
  /// live session swaps to it instantly instead of reconnecting.
  ///
  /// An adapter that is still off when the wait for it ends - at most
  /// [bleAvailabilityWait] - is not dialled: this throws
  /// [FlipperBluetoothOffError] instead.
  ///
  /// Unlike a connect to a scanned device, this one is bounded by [timeout]:
  /// a remembered device is already bonded, so the attempt cannot be sitting
  /// in a PIN prompt, and an address that is out of range would otherwise hold
  /// the client in its connecting state for the platform's own 60 s.
  ///
  /// The bound is counted from the end of the wait for the adapter above, not
  /// from this call, and time queued behind other work on the lifecycle chain
  /// counts against it. Still queued when it passes, the call throws then,
  /// and the attempt is not made. Under way, the attempt is aborted - as
  /// [reconnectTimeout] aborts a reconnect - and the call answers with its
  /// outcome once it has unwound, so it never reports a failure for a link
  /// that came up. A timeout throws a [FlipperTransportError] saying
  /// `timed out after`.
  Future<FlipperDevice> connectBleAddress(
    String address, {
    String? name,
    Duration timeout = bleAddressConnectTimeout,
  }) async {
    // Canonical before anything keys or compares on it. Unlike a scanned
    // device, this id did not come from the plugin: it came out of the
    // caller's own store, and in qUnleashed's case out of one written by a
    // build that ran universal_ble 2.x - which upper-cased MACs on Android
    // and reported Apple's peer UUID as its upper-case `uuidString`, so this
    // is not an Android-only migration.
    //
    // From 3.0.0 the plugin emits lower-case on every native platform, and
    // the connect itself would still work - the native side converts back at
    // its boundary - so what an uncanonical id breaks is everything that
    // compares afterwards: the device cache keyed below, and then the
    // transport registering its callback dispatch under one spelling while
    // every connection and value event for the link arrives under the other
    // and matches nothing. See [canonicalBleDeviceId].
    //
    // This is the only entry here that canonicalises, not the only one that
    // could want to: `isDeviceConnected`, `activateById` and
    // `disconnectDevice` all compare a caller's id with `!=` through
    // `_findSession`, and `disconnectDevice` answers a miss by returning
    // normally. Nothing reaches them with an uncanonical id today - the host
    // canonicalises what it stores - and making that boundary uniform is its
    // own change.
    final id = canonicalBleDeviceId(address);
    final known = _devices['${FlipperLink.ble.name}:$id'];
    final device =
        known ??
        _fromDiscovered(
          BleDiscoveredDevice(uble.BleDevice(deviceId: id, name: name)),
        );
    await _awaitBleAvailable(bleAvailabilityWait);
    final deadline = LinkDeadline(
      timeout,
      'BLE connect to $id timed out after ${timeout.inSeconds}s',
    );
    var started = false;
    final attempt = serialized(() async {
      started = true;
      // First, before [_openLocked] acts on the attempt: a bound that passed
      // while this was queued means no attempt - the caller has heard - and
      // the wait it calls off would be the host's own, for a connect that is
      // then never made.
      if (deadline.hasPassed) throw FlipperTransportError(deadline.failure);
      return (await _openLocked(device, deadline: deadline)).device;
    });
    try {
      final connected = await Future.any([
        attempt,
        deadline.passed.then(
          (_) =>
              started ? attempt : throw FlipperTransportError(deadline.failure),
        ),
      ]);
      _rememberDevice(connected);
      return connected;
    } finally {
      deadline.cancel();
    }
  }

  Future<void> _awaitBleAvailable(Duration timeout) async {
    try {
      // Through the platform, not the plugin: see [BlePlatform.availabilityState].
      final state = await _ble.availabilityState();
      if (state == uble.AvailabilityState.poweredOn) return;
      if (state == uble.AvailabilityState.unsupported) {
        // Nothing to wait for. Waiting spends the whole
        // [bleAvailabilityWait] on a radio that is not going to appear, and
        // then falls through to connect anyway - which is right for a reason
        // that might be wrong, but not after five silent seconds of it.
        Log.info('[BLE] no adapter on this machine; not waiting');
        return;
      }
      Log.info('[BLE] adapter is $state; waiting for it to power on');
      await uble.UniversalBle.availabilityStream
          .firstWhere((s) => s == uble.AvailabilityState.poweredOn)
          .timeout(timeout);
      Log.info('[BLE] adapter powered on');
      return;
    } catch (e) {
      Log.info('[BLE] adapter did not report ready: $e');
    }

    // Every state left over goes on to the connect in [connectBleAddress],
    // which reports it with the platform's own error for the UI to classify -
    // unauthorised, still coming up, or a read that fails. Except `poweredOff`,
    // which is refused here: on Android `connectGatt` answers null with the
    // radio off, universal_ble passes that null to `GattRegistry.put`, whose
    // parameter is non-null, and the connect failed with a bare
    // NullPointerException that read as a fault in the phone's stack
    // (qUnleashed#436). Read again rather than trusted from before the wait,
    // so an adapter that came on without the stream saying so is dialled.
    final uble.AvailabilityState now;
    try {
      now = await _ble.availabilityState();
    } catch (e) {
      Log.info('[BLE] adapter state unreadable after the wait: $e');
      return;
    }
    if (now == uble.AvailabilityState.poweredOff) {
      throw const FlipperBluetoothOffError();
    }
  }

  /// Waits for the Flipper at [address] to come in range, for as long as it
  /// takes, without holding anything else up.
  ///
  /// The wait finds the Flipper; it does not connect it. When the platform's
  /// pending connect completes, that link is closed again at once,
  /// [FlipperBleWait.found] completes with true after [reconnectSettle], and
  /// the host then dials the address the usual way, with [connectBleAddress].
  /// Two reasons, both in qUnleashed#529:
  ///
  /// - [connect] holds the client's lifecycle chain for the whole platform
  ///   connect. A cable's open, its switch to CLI and fault recovery all
  ///   queue behind it, so a connect with no end would freeze them. The wait
  ///   takes no part in that chain and makes no session.
  /// - With universal_ble's `autoConnect`, Android keeps its GATT client open
  ///   after a drop and reconnects it by itself, which would race the
  ///   session's own reconnect. The probe is the only link ever opened that
  ///   way, and closing it also takes the address off the plugin's
  ///   auto-reconnect list, before any session exists.
  ///
  /// Closing the probe costs little: the firmware restarts fast advertising,
  /// every 80-100 ms, on each disconnect (`gap.c` in the firmware), so the
  /// dial that follows finds it at once.
  ///
  /// How it waits is [BlePlatform.pendingConnect]. It never dials with the
  /// radio off - on Android that is qUnleashed#436's null GATT - and a radio
  /// switched off while waiting ends the pending connect, which is armed
  /// again when the radio comes back. [FlipperBleWait.radioOn] says which of
  /// the two it is doing, for a host that tells its user.
  ///
  /// One wait per address: a second call returns the one in flight, with the
  /// timings it was started with, unless that one has been cancelled. A
  /// connect to the same Flipper calls the wait off first, or Android would
  /// hold two GATT clients for one device - for [bleWaitLetGo] at most, after
  /// which it goes ahead anyway.
  ///
  /// [rearm], [attempt] and [gap] default to [bleWaitRearm], [bleWaitAttempt]
  /// and [bleWaitGap], which say what each one is.
  FlipperBleWait waitForBleAddress(
    String address, {
    Duration rearm = bleWaitRearm,
    Duration attempt = bleWaitAttempt,
    Duration gap = bleWaitGap,
  }) {
    final id = canonicalBleDeviceId(address);
    final running = _bleWaits[id];
    if (running != null && !running.isCancelled) return running;
    final wait = FlipperBleWait._(id, rearm: rearm, attempt: attempt, gap: gap);
    _bleWaits[id] = wait;
    // A cancelled one still letting go of the address is waited out first:
    // its release reaching the platform after this one's connect would call
    // that connect off too. For [bleWaitLetGo] at most, as a connect does: a
    // release that hangs would otherwise hold this one forever, with its host
    // saying it waits while nothing listens.
    unawaited(_runBleWait(wait, after: running));
    return wait;
  }

  Future<void> _runBleWait(FlipperBleWait wait, {FlipperBleWait? after}) async {
    var found = false;
    try {
      if (after != null) await _letGo(after);
      found = await _waitForBleAddress(wait);
    } catch (e, st) {
      // Nothing in the wait throws by design, so this is for one that does:
      // a wait that died has to say so and still end, or its host waits on
      // it forever.
      Log.error('[BLE] wait for ${wait.id} failed: $e\n$st');
    } finally {
      // Out of the map before it completes, so a host that dials on `true`
      // does not find its own finished wait and call it off.
      if (identical(_bleWaits[wait.id], wait)) _bleWaits.remove(wait.id);
      wait._finish(found);
    }
  }

  Future<bool> _waitForBleAddress(FlipperBleWait wait) async {
    final id = wait.id;
    if (_unstableBle.contains(id)) {
      Log.info(
        '[BLE] not waiting for $id: its link kept dropping, so the client '
        'stopped reconnecting it',
      );
      return false;
    }
    final pending = _ble.pendingConnect;
    Log.info('[BLE] waiting for $id to come in range (${pending.name})');
    while (!wait.isCancelled) {
      // Through the platform, not the plugin, and before both subscriptions
      // below: see [BlePlatform.availabilityState] and
      // `plugin_reach_guard_test.dart`. Not raced against the cancel: the
      // plugin's command queue is global, so a connect would queue behind a
      // slow read whatever this did. It bounds the read at ten seconds once
      // it runs, after whatever is queued ahead of it.
      final uble.AvailabilityState state;
      var denied = false;
      try {
        state = await _ble.availabilityState();
        // Android's adapter read cannot see a refused permission - see
        // `AndroidBlePlatform.readAccess` - so every pending connect would fail
        // while the host said it listens. Elsewhere this reads the same state
        // again and says granted.
        if (state == uble.AvailabilityState.poweredOn) {
          denied = await _ble.readAccess() == BleAccess.denied;
        }
      } catch (e) {
        // Said once per kind: it is read again after every gap for as long
        // as the host waits, and the host's row says only that it waits.
        Log.warnOnce(
          'ble-wait-adapter',
          '[BLE] wait for $id: adapter state unreadable: $e',
          cause: '${e.runtimeType}',
          causes: 3,
        );
        await wait._pause(wait._gap);
        continue;
      }
      // The reads wait on the plugin's queue: a wait called off meanwhile
      // does not go on to dial.
      if (wait.isCancelled) break;
      if (state == uble.AvailabilityState.unsupported) {
        Log.info('[BLE] wait for $id: no adapter on this machine');
        return false;
      }
      // Unavailable only for an adapter known to be off or refused: not for
      // `unknown` or `resetting`, which pass on their own, and CoreBluetooth
      // says `unknown` for a moment at every launch.
      wait._radioOn.value =
          !denied &&
          state != uble.AvailabilityState.poweredOff &&
          state != uble.AvailabilityState.unauthorized;
      if (denied) {
        // A grant in the system settings raises no event: read again after
        // the gap.
        Log.info('[BLE] wait for $id: not allowed to use Bluetooth');
        await wait._pause(wait._gap);
        continue;
      }
      if (state != uble.AvailabilityState.poweredOn) {
        // Never dialled with the radio off (qUnleashed#436). Read again after
        // the gap even without an event, so an adapter that came on
        // without the stream saying so is not missed.
        Log.info('[BLE] wait for $id: the adapter is ${state.name}');
        final on = Completer<void>();
        final watch = uble.UniversalBle.availabilityStream.listen((s) {
          if (s == uble.AvailabilityState.poweredOn) fireOnce(on);
        });
        try {
          await wait._race(on.future, wait._gap);
        } finally {
          await watch.cancel();
        }
        continue;
      }

      final off = Completer<void>();
      final watch = uble.UniversalBle.availabilityStream.listen((s) {
        // `unknown` is what some stacks say in passing. Only a state that
        // means the radio is gone ends the pending connect.
        if (s != uble.AvailabilityState.poweredOn &&
            s != uble.AvailabilityState.unknown) {
          fireOnce(off);
        }
      });
      final _BleProbe outcome;
      Object? error;
      try {
        final attempt = switch (pending) {
          BlePendingConnect.autoConnect => uble.UniversalBle.connect(
            id,
            autoConnect: true,
            timeout: wait._rearm,
          ),
          BlePendingConnect.unbounded => uble.UniversalBle.connect(
            id,
            timeout: wait._rearm,
          ),
          BlePendingConnect.poll => uble.UniversalBle.connect(
            id,
            timeout: wait._attempt,
          ),
        };
        outcome =
            await wait._unlessCancelled([
              attempt.then(
                (_) => _BleProbe.connected,
                onError: (Object e) {
                  error = e;
                  return _BleProbe.failed;
                },
              ),
              off.future.then((_) => _BleProbe.radioOff),
            ]) ??
            _BleProbe.cancelled;
      } finally {
        await watch.cancel();
        // Whatever ended it - a throw included - the platform lets go of the
        // address before anything else happens. A found Flipper is dialled by
        // a session; a pending connect left behind would answer a later one;
        // and on Android the address stays on the plugin's auto-reconnect
        // list until this runs.
        await _releaseBleProbe(id);
      }
      switch (outcome) {
        case _BleProbe.connected:
          Log.info('[BLE] $id is in range');
          // The settle the session's own reconnect makes, for the same
          // reason: CoreBluetooth still tearing the probe down wedges the
          // connect that follows.
          await Future<void>.delayed(reconnectSettle);
          return !wait.isCancelled;
        case _BleProbe.cancelled:
          return false;
        case _BleProbe.radioOff:
          // [radioOn] is the next read's to set, which comes at once.
          Log.info('[BLE] wait for $id: the radio went away');
          continue;
        case _BleProbe.failed:
          final failure = error;
          if (pending == BlePendingConnect.poll) {
            // Out of range is what an attempt here usually ends in.
            Log.info('[BLE] wait for $id: not in range ($failure)');
          } else if (failure is TimeoutException) {
            // The rearm period ran out: armed again at once. It is the only
            // timeout that reaches here - universal_ble wraps every failure
            // of the platform's connect in a `ConnectionException`, and
            // throws a `TimeoutException` only for the timeout passed to it.
            continue;
          } else {
            // A pending connect should not fail. Said once per kind of
            // failure, and no more than three kinds, for the whole client:
            // it is retried after every gap for as long as the host waits,
            // and warnings reach the host's crash reporting. The kind is
            // [classifyConnectError]'s, because the plugin wraps nearly
            // every platform failure in one exception type.
            Log.warnOnce(
              'ble-wait',
              '[BLE] wait for $id: the pending connect failed: $failure',
              cause: failure == null
                  ? 'none'
                  : classifyConnectError(failure).name,
              causes: 3,
            );
          }
          await wait._pause(wait._gap);
      }
    }
    return false;
  }

  /// Calls [wait] off and waits for it to let go, for [bleWaitLetGo] at most.
  Future<void> _letGo(FlipperBleWait wait) => wait.cancel().timeout(
    bleWaitLetGo,
    onTimeout: () {
      Log.warn(
        '[BLE] the wait for ${wait.id} did not let go within '
        '${bleWaitLetGo.inSeconds} s; going ahead',
      );
    },
  );

  Future<void> _releaseBleProbe(String id) async {
    try {
      // Always reaches the platform, connected or still pending: the plugin
      // calls its native disconnect either way, which is what cancels a
      // pending connect.
      await uble.UniversalBle.disconnect(id);
    } catch (e) {
      // Kept: an address left pending stays on Android's auto-reconnect list
      // and answers a later connect. Once per kind, as the failures above.
      Log.warnOnce(
        'ble-wait-release',
        '[BLE] wait for $id: releasing the probe failed: $e',
        cause: classifyConnectError(e).name,
        causes: 3,
      );
    }
  }

  /// Called by a session whose link kept dropping, when it stops reconnecting
  /// ([maxQuickDropStreak]). A wait for that Flipper ends without dialling
  /// until a connect to it succeeds, or the client stopping would be undone by
  /// the host's next wait.
  void onReconnectWithheld(FlipperSession session) {
    if (session.device.isBle) _unstableBle.add(session.device.id);
  }

  /// Opens the link to [device] and makes its session the active one. An
  /// already connected session is reused (an instant swap); other live
  /// sessions are kept connected and warm.
  ///
  /// The link alone: the session comes up in the transport's own mode (USB in
  /// CLI, BLE in RPC) and nothing is switched here. [switchToRpcMode] and
  /// [switchToCliMode] are the two moves, each a no-op when already there, and
  /// every RPC sender makes the first one on its own before its request.
  Future<FlipperDevice> connect(FlipperDevice device) =>
      serialized(() async => (await _openLocked(device)).device);

  Future<FlipperSession> _openLocked(
    FlipperDevice device, {
    bool activate = true,
    LinkDeadline? deadline,
  }) async {
    final key = _deviceKey(device);
    final existing = _sessions[key];
    if (existing != null) {
      if (existing.isConnected || existing.isConnecting) {
        if (activate) _activateLocked(existing);
        return existing;
      }
      _dropSessionLocked(existing);
    }
    if (_sessions.length >= maxSessions) {
      throw StateError(sessionLimitMessage);
    }
    // A wait for this Flipper is called off first, and waited out: its
    // pending connect and this one would be two GATT clients for one device
    // on Android. The wait takes no part in the chain this runs on, so it
    // cannot be waiting for it in turn.
    //
    // Every wait, not the one there when this began: a host can ask for
    // another while this lets go of the first, and that one starts as soon
    // as the first has let go. One still there after [_letGo] gave up on it
    // is left, or this would never end.
    for (
      var wait = device.isBle ? _bleWaits[device.id] : null;
      wait != null;
      wait = _bleWaits[device.id]
    ) {
      Log.info('[BLE] connecting to ${device.id}; calling its wait off');
      await _letGo(wait);
      if (identical(_bleWaits[device.id], wait)) break;
    }
    final previous = _active;
    final session = FlipperSession(this, device);
    _sessions[key] = session;
    _sessionWatches[session] = session.connectionCtrl.stream.listen(
      (_) => _emitSessions(),
    );
    // Active from the first moment of the attempt so the connecting phase is
    // visible on the public streams (and cancellable from the UI). A caller
    // that asked to keep the current session in front only gets that while it
    // is actually connected; with nothing in front, the new link takes it.
    final takesFront = activate || previous == null || !previous.isConnected;
    if (takesFront) _activateLocked(session);
    try {
      await session.establishLocked(deadline: deadline);
    } catch (error) {
      _dropSessionLocked(session);
      if (takesFront) {
        _activateLocked(
          (previous != null && previous.isConnected)
              ? previous
              : _mostRecentConnected(),
        );
      }
      rethrow;
    }
    // A link that came up answers the client having stopped reconnecting it.
    _unstableBle.remove(device.id);
    if (device.isUsb) _ensureUsbPresenceWatch();
    _emitSessions();
    return session;
  }

  /// The one way into the firmware CLI of [device] (USB only).
  ///
  /// Whatever state the link is in, the channel comes back on a session that
  /// is in CLI mode and held there: no link yet opens one; a session speaking
  /// RPC is switched (the firmware has no RPC-to-CLI move, so that re-opens
  /// the link); a session already in CLI is left exactly as it is. While the
  /// channel is open, RPC on that session is refused with
  /// [FlipperCliBusyError]; closing it hands the session back, to RPC by
  /// default.
  ///
  /// A session that is already active stays active. When another device is
  /// active and connected, it keeps the front and the CLI session runs warm
  /// beside it, so the rest of the app carries on over the other link.
  Future<FlipperCliChannel> openCli(FlipperDevice device) {
    if (!device.isUsb) {
      return Future.error(
        FlipperUnsupportedModeError('CLI mode is only available over USB'),
      );
    }
    return serialized(() async {
      final held = _sessions[_deviceKey(device)];
      final fresh = held == null || !(held.isConnected || held.isConnecting);
      final session = await _openLocked(device, activate: false);
      final backlog = StringBuffer();
      final tap = session.textCtrl.stream.listen(backlog.write);
      session.cliHeld = true;
      try {
        if (fresh) {
          await session.ensureCliPromptLocked();
        } else if (session.mode != FlipperMode.cli) {
          await session.switchToCliLocked();
        }
      } catch (error) {
        session.cliHeld = false;
        await tap.cancel();
        rethrow;
      }
      final channel = FlipperCliChannel._(this, session, backlog.toString());
      await tap.cancel();
      _emitSessions();
      return channel;
    });
  }

  bool isCliOpen(FlipperDevice device) =>
      _sessions[_deviceKey(device)]?.mode == FlipperMode.cli;

  /// Instantly reroutes all API calls and public streams to the live session
  /// of the device — no radio work. Throws when it holds no session.
  Future<void> activateById(String id, {FlipperLink? link}) {
    return serialized(() async {
      final session = _findSession(id, link: link);
      if (session == null || !(session.isConnected || session.isConnecting)) {
        throw StateError('Device not connected: $id');
      }
      _activateLocked(session);
    });
  }

  /// Disconnects the active session. When another session is still connected,
  /// the most recently used one becomes active.
  Future<void> disconnect() {
    // A connect attempt in flight holds the platform link and sits ahead of
    // this teardown in the lifecycle chain. Abort the platform connect up
    // front so the attempt unwinds now instead of blocking the user's
    // disconnect for the full connect timeout. Harmless when nothing is
    // connecting.
    _active?.abortConnectInFlight();
    return serialized(() async {
      final session = _active;
      if (session == null) return;
      await session.teardownLocked('disconnect requested');
      _dropSessionLocked(session);
      _activateLocked(_mostRecentConnected());
    });
  }

  /// Disconnects one held session by device identity, active or warm.
  Future<void> disconnectDevice(String id, {FlipperLink? link}) {
    _findSession(id, link: link)?.abortConnectInFlight();
    return serialized(() async {
      final session = _findSession(id, link: link);
      if (session == null) return;
      final wasActive = identical(_active, session);
      await session.teardownLocked('disconnect requested');
      _dropSessionLocked(session);
      if (wasActive) _activateLocked(_mostRecentConnected());
    });
  }

  Future<void> disconnectAll() {
    for (final session in _sessions.values) {
      session.abortConnectInFlight();
    }
    return serialized(() async {
      final sessions = List<FlipperSession>.from(_sessions.values);
      for (final session in sessions) {
        await session.teardownLocked('disconnect requested');
        _dropSessionLocked(session);
      }
      _activateLocked(null);
    });
  }

  String _deviceKey(FlipperDevice device) => '${device.link.name}:${device.id}';

  FlipperSession? _findSession(String id, {FlipperLink? link}) {
    for (final session in _sessions.values) {
      if (session.device.id != id) continue;
      if (link != null && session.device.link != link) continue;
      return session;
    }
    return null;
  }

  FlipperSession? _mostRecentConnected() {
    FlipperSession? best;
    for (final session in _sessions.values) {
      if (!session.isConnected) continue;
      if (best == null || session.activationStamp > best.activationStamp) {
        best = session;
      }
    }
    return best;
  }

  // Reroutes the public streams to [session] and re-announces its state.
  // Events of the previously piped session that were still queued for
  // delivery are dropped with the old pipes; the announced snapshot is the
  // authoritative truth consumers resync from.
  void _activateLocked(FlipperSession? session) {
    if (identical(_active, session)) {
      _emitSessions();
      return;
    }
    _detachPipes();
    _active = session;
    _moveScope(session);
    if (session != null) {
      session.activationStamp = ++_activationSeq;
      _activePipes.addAll([
        session.connectionCtrl.stream.listen((event) {
          if (!connectionCtrl.isClosed) {
            connectionCtrl.add(_stampEvent(event));
          }
        }),
        session.rawCtrl.stream.listen((event) {
          if (!rawCtrl.isClosed) rawCtrl.add(event);
        }),
        session.textCtrl.stream.listen((event) {
          if (!textCtrl.isClosed) textCtrl.add(event);
        }),
        session.messageCtrl.stream.listen((event) {
          if (!messageCtrl.isClosed) messageCtrl.add(event);
        }),
        session.broadcastCtrl.stream.listen((event) {
          if (!broadcastCtrl.isClosed) broadcastCtrl.add(event);
        }),
        session.errorCtrl.stream.listen((event) {
          if (!errorCtrl.isClosed) errorCtrl.add(event);
        }),
        session.deviceInfoCompleteCtrl.stream.listen((event) {
          if (!deviceInfoCompleteCtrl.isClosed) {
            deviceInfoCompleteCtrl.add(event);
          }
        }),
        session.deviceInfoWatchCtrl.stream.listen((event) {
          if (!deviceInfoWatchCtrl.isClosed) deviceInfoWatchCtrl.add(event);
        }),
        session.storageMutationCtrl.stream.listen((event) {
          if (!storageMutationCtrl.isClosed) storageMutationCtrl.add(event);
        }),
      ]);
    }
    _announceActiveState();
    _emitSessions();
  }

  void _detachPipes() {
    for (final pipe in _activePipes) {
      unawaited(pipe.cancel());
    }
    _activePipes.clear();
  }

  void _announceActiveState() {
    final session = _active;
    final mode = session?.mode ?? FlipperMode.disconnected;
    if (connectionCtrl.isClosed) return;
    final connected = session?.isConnected ?? false;
    final connecting = session?.isConnecting ?? false;
    connectionCtrl.add(
      _stampEvent(
        FlipperConnectionState(
          mode: mode,
          device: (connected || connecting) ? session!.device : null,
          connected: connected,
          connecting: connecting,
        ),
      ),
    );
  }

  void _dropSessionLocked(FlipperSession session) {
    unawaited(_sessionWatches.remove(session)?.cancel());
    final key = _deviceKey(session.device);
    if (identical(_sessions[key], session)) {
      _sessions.remove(key);
    }
    if (identical(_active, session)) {
      _detachPipes();
      _active = null;
    }
    unawaited(session.dispose());
    _emitSessions();
  }

  // A session died terminally on its own (fault with reconnect exhausted or
  // disallowed). Runs off the session's recovery path; the microtask hop lets
  // the terminal disconnect event drain through the pipes before they are
  // detached.
  void onSessionEnded(FlipperSession session) {
    scheduleMicrotask(() {
      final key = _deviceKey(session.device);
      if (!identical(_sessions[key], session)) return;
      final wasActive = identical(_active, session);
      _dropSessionLocked(session);
      if (wasActive) _activateLocked(_mostRecentConnected());
    });
  }

  void _emitSessions() {
    if (_sessionsCtrl.isClosed) return;
    _sessionsCtrl.add(sessions);
  }

  // ── USB presence watch ─────────────────────────────────────────────────────

  // A live USB session must drop the moment the OS reports the port gone,
  // not only when the transport's own read loop eventually errors out — the
  // latter can lag for seconds after the cable is pulled. Started on the first
  // USB connect and torn down once no USB session remains.
  void _ensureUsbPresenceWatch() {
    _usbPresenceSub ??= _usb.usbEvents.listen((_) => _pruneVanishedUsb());
  }

  void _maybeStopUsbPresenceWatch() {
    final hasUsb = _sessions.values.any(
      (s) => s.device.isUsb && (s.isConnected || s.isConnecting),
    );
    if (hasUsb) return;
    unawaited(_usbPresenceSub?.cancel());
    _usbPresenceSub = null;
  }

  Future<void> _pruneVanishedUsb() async {
    final usbSessions = [
      for (final s in _sessions.values)
        if (s.device.isUsb && (s.isConnected || s.isConnecting)) s,
    ];
    if (usbSessions.isEmpty) {
      _maybeStopUsbPresenceWatch();
      return;
    }

    // Not `_loadUsbDevices`: a failed listing must reach this catch and keep
    // the sessions - see [FlipperUsbListError].
    final Set<String> present;
    try {
      present = {for (final d in await _usb.loadDevices()) d.id};
    } catch (e) {
      Log.error('[FlipperClient] USB presence check failed: $e');
      return;
    }

    final vanished = [
      for (final s in usbSessions)
        if (!present.contains(s.device.id)) s,
    ];
    if (vanished.isEmpty) return;

    for (final session in vanished) {
      session.abortConnectInFlight();
    }
    await serialized(() async {
      for (final session in vanished) {
        if (!identical(_sessions[_deviceKey(session.device)], session)) {
          continue;
        }
        Log.info(
          '[FlipperClient] USB ${session.device.id} removed; disconnecting',
        );
        final wasActive = identical(_active, session);
        await session.teardownLocked('usb removed');
        _dropSessionLocked(session);
        if (wasActive) _activateLocked(_mostRecentConnected());
      }
    });
    _maybeStopUsbPresenceWatch();
  }

  // Appends a lifecycle operation to the chain. Scanning runs on the same
  // chain, so a scan phase and a connect can never overlap on the radio; the
  // waiting part of a scan is collapsed up front so the queued operation does
  // not sit behind the full scan timeout.
  Future<T> serialized<T>(Future<T> Function() op) {
    _preemptScans();
    return _enqueue(op);
  }

  // Chain append without the scan preemption — scans enqueue through this so
  // they do not cut their own phase short. The chain never breaks: a failed
  // operation surfaces its error to its own caller only.
  Future<T> _enqueue<T>(Future<T> Function() op) {
    final result = _lifecycleChain.then((_) => op());
    _lifecycleChain = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  // ── RPC / CLI delegation to the active session ─────────────────────────────

  Future<void> switchToRpcMode() {
    final session = _currentSession;
    if (session == null) {
      return Future.error(StateError(noActiveTransportMessage));
    }
    return session.switchToRpcMode();
  }

  Future<void> switchToCliMode() {
    final session = _currentSession;
    if (session == null) {
      return Future.error(StateError('No device connected'));
    }
    return session.switchToCliMode();
  }

  Future<String> executeCli(
    String command, {
    Duration timeout = const Duration(seconds: 5),
  }) {
    final session = _currentSession;
    if (session == null) {
      return Future.error(StateError(noActiveTransportMessage));
    }
    return session.executeCli(command, timeout: timeout);
  }

  Future<String> executeCliCommand(
    String command, {
    Duration timeout = const Duration(seconds: 5),
  }) {
    return executeCli(command, timeout: timeout);
  }

  Future<void> writeCliText(String text) =>
      _requireCurrentSession().writeCliText(text);

  Future<void> writeCliBytes(Uint8List bytes) =>
      _requireCurrentSession().writeCliBytes(bytes);

  Future<void> sendRpc(
    Main message, {
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
    Duration sendTimeout = const Duration(seconds: 30),
  }) {
    return _requireSessionFor(priority)
        .sendRpc(message, priority: priority, sendTimeout: sendTimeout);
  }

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
    return _requireSessionFor(priority).callRpcFrames(
      request,
      timeout: timeout,
      priority: priority,
      onFrame: onFrame,
      onSent: onSent,
      retainFrames: retainFrames,
      interleavable: interleavable,
      pipelined: pipelined,
    );
  }

  Future<List<Main>> callRpcFramesMulti(
    Future<void> Function(Future<void> Function(Main frame) sendFrame) body, {
    Duration timeout = const Duration(seconds: 60),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
  }) {
    return _requireSessionFor(priority)
        .callRpcFramesMulti(body, timeout: timeout, priority: priority);
  }

  Future<FlipperRpcBatch<T>> callRpc<T extends $pb.GeneratedMessage>(
    Main request,
    T? Function(Main frame) pick, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
    void Function(Main frame)? onFrame,
  }) async {
    final frames = await callRpcFrames(
      request,
      timeout: timeout,
      priority: priority,
      onFrame: onFrame,
    );
    final items = <T>[];
    for (final frame in frames) {
      final item = pick(frame);
      if (item != null) {
        items.add(item);
      }
    }
    return FlipperRpcBatch<T>(
      commandId: request.commandId,
      request: request,
      frames: frames,
      items: items,
    );
  }

  Stream<T> select<T extends $pb.GeneratedMessage>(
    T? Function(Main frame) pick,
  ) {
    return messageStream.transform(
      StreamTransformer<Main, T>.fromHandlers(
        handleData: (frame, sink) {
          final selected = pick(frame);
          if (selected != null) {
            sink.add(selected);
          }
        },
      ),
    );
  }

  // ── Link-drop retry support (used by storage transfers) ───────────────────

  /// True for failures caused by the link dying (as opposed to an RPC-level
  /// error from the firmware): these are the ones an automatic reconnect can
  /// make whole again. A timeout is not one - the Flipper stopped answering on
  /// a link that is still there.
  ///
  /// The error can arrive before the drop does: a request out on the link
  /// fails first, and the session reports the link gone after it. The drop
  /// always follows, because a transport whose write fails takes the link
  /// down - see [Transport.rawWrite]. A caller can wait for it.
  ///
  /// The transport sentences go through `namesLinkDrop`, which is also what
  /// `classifyConnectError` matches them with - so this and the user-facing
  /// reading of the same condition cannot drift apart again. They had:
  /// `BLE transport closed` and `Cannot fetch device info: no active
  /// transport` were a drop to the classifier and not to this, because this
  /// `contains` was case-sensitive where the classifier lowercases first.
  /// qUnleashed#366.
  ///
  /// The other is this library's own prefix, from a teardown or an in-place
  /// reconnect, and is lowered for the same reason - what a sentence is
  /// capitalised like is not a fact about the link. The lowering is per-check
  /// on purpose: `namesLinkDrop` does its own, so neither depends on the other
  /// having happened.
  bool isLinkDropError(Object error) {
    if (error is FlipperTransportError) return true;
    if (error is StateError) {
      return error.message.toLowerCase().startsWith('disconnected') ||
          namesLinkDrop(error.message);
    }
    return false;
  }

  // Waits until the session this caller talks to is back in RPC mode over a
  // live transport (e.g. after an automatic reconnect), up to [timeout]. The
  // transport check matters: right after a fault the mode still reads `rpc`
  // for a moment while the recovery operation is queued, and trusting it would
  // burn a retry on the dead session. A timeout is a result, not an exception.
  //
  // A task bound to a session waits on that session alone: its state and its
  // own events. Asking the facade instead - which answers for the active
  // session - left a task bound to the other Flipper deaf to its own
  // reconnect: it heard none of its events, and waited out the whole timeout
  // after its Flipper had come back. dart-flipperlib#39.
  //
  // A caller outside a task - or in one bound to no session - follows the
  // active session, through the facade, whose stream is re-piped when the
  // active session changes.
  Future<bool> waitForRpcSession(Duration timeout) {
    final bound = _boundSession;
    if (bound == null) {
      return _waitForRpc(
        timeout,
        healthy: () =>
            mode == FlipperMode.rpc && (transport?.isActive ?? false),
        // `isConnecting` asks every session; the rest is the active one's.
        over: () => !isConnected && !isConnecting,
        states: connectionStream,
      );
    }
    return _waitForRpc(
      timeout,
      healthy: () =>
          bound.mode == FlipperMode.rpc && (bound.transport?.isActive ?? false),
      // A retired session is neither connected nor connecting, so a task
      // whose Flipper has gone for good is answered here, without listening
      // to a stream that is closed. A wait already listening when its session
      // retires hears the terminal disconnect, which every way of retiring a
      // session announces before it closes the stream.
      over: () => !bound.isConnected && !bound.isConnecting,
      states: bound.connectionCtrl.stream,
    );
  }

  Future<bool> _waitForRpc(
    Duration timeout, {
    required bool Function() healthy,
    required bool Function() over,
    required Stream<FlipperConnectionState> states,
  }) async {
    if (healthy()) return true;
    // Already over before the wait began: not connected and not connecting,
    // so no event this wait could use is coming, and the stream below would
    // sit out the whole timeout. A caller that asks once per item after the
    // link has gone paid that timeout every time - thirty seconds per file
    // left in a file manager batch. qUnleashed#615.
    //
    // Right after a fault the session still reads connected until its
    // recovery runs - or until its deadline tears it down, still queued - and
    // an automatic reconnect reads connecting, so both still reach the wait
    // below.
    if (over()) return false;
    final restored = Completer<bool>();
    final timer = Timer(timeout, () {
      if (!restored.isCompleted) restored.complete(false);
    });
    // One subscription for both answers: every state carries the mode, and the
    // two are raised together, so a separate mode stream only meant two
    // subscriptions racing to settle the same completer.
    //
    // A terminal disconnect - no reconnect in progress - ends the wait early
    // rather than burning the whole timeout.
    //
    // `connecting` is not one. A reconnect raises two states on its way back:
    // `reconnecting` as the link drops, then - after the settle - the
    // `connecting` of the attempt itself, which does not repeat the flag. The
    // second used to end the wait with `false` about 600 ms in, so an upload
    // the link died under was never restarted: it failed while the reconnect
    // that would have carried it was still under way. A reconnect that fails
    // still ends it, with the plain disconnect it announces.
    final connSub = states.listen((state) {
      if (restored.isCompleted) return;
      if (state.mode == FlipperMode.rpc && healthy()) {
        restored.complete(true);
      } else if (!state.connected && !state.reconnecting && !state.connecting) {
        restored.complete(false);
      }
    });
    if (healthy() && !restored.isCompleted) {
      restored.complete(true);
    }
    final result = await restored.future;
    timer.cancel();
    await connSub.cancel();
    return result;
  }

  // ── Shutdown ───────────────────────────────────────────────────────────────

  Future<void> dispose() async {
    for (final wait in List.of(_bleWaits.values)) {
      await _letGo(wait);
    }
    await _usbPresenceSub?.cancel();
    _usbPresenceSub = null;
    await disconnectAll();
    await stopScan();
    _devicesEmitTimer?.cancel();
    _devicesEmitTimer = null;
    await _devicesCtrl.close();
    await connectionCtrl.close();
    await rawCtrl.close();
    await textCtrl.close();
    await messageCtrl.close();
    await broadcastCtrl.close();
    await errorCtrl.close();
    await deviceInfoCompleteCtrl.close();
    await deviceInfoWatchCtrl.close();
    await storageMutationCtrl.close();
    await _sessionsCtrl.close();
    await _heardCtrl.close();
  }
}

/// A wait for one Flipper to come in range: see
/// [FlipperClient.waitForBleAddress].
class FlipperBleWait {
  FlipperBleWait._(
    this.id, {
    required this._rearm,
    required this._attempt,
    required this._gap,
  });

  /// The address waited for, canonical.
  final String id;

  final Duration _rearm;
  final Duration _attempt;
  final Duration _gap;

  bool _cancelled = false;

  /// What [cancel] cuts short: one per race in flight, each gone when its race
  /// ends. Not listeners on one shared future, because a listener cannot be
  /// taken off a future again, and a wait that runs for days would keep one
  /// for every race it ever ran.
  final Set<void Function()> _onCancel = {};

  final Completer<bool> _found = Completer<bool>();

  final ValueNotifier<bool> _radioOn = ValueNotifier<bool>(true);

  /// True once the Flipper answered and its probe link is closed again: dial
  /// it now. False when the wait was called off, when this machine has no
  /// Bluetooth adapter, when the client stopped reconnecting this Flipper
  /// because its link kept dropping, or when the wait itself threw (logged
  /// as an error). The future itself never completes with an error.
  Future<bool> get found => _found.future;

  /// Whether Bluetooth is usable as far as the last read knows. False while
  /// the adapter is off or this app is not allowed to use it - Android's
  /// permission included, which its adapter state cannot show: the wait goes
  /// on, and listens again once it can. True otherwise, including through an
  /// adapter `unknown` or `resetting`, which pass on their own. Means
  /// something only while [found] is pending.
  ValueListenable<bool> get radioOn => _radioOn;

  bool get isCancelled => _cancelled;

  /// Calls the wait off. Completes once the platform has let go of the
  /// address, so a connect made after it does not meet the pending one.
  Future<void> cancel() {
    if (!_cancelled) {
      _cancelled = true;
      for (final cut in List.of(_onCancel)) {
        cut();
      }
    }
    return _found.future.then((_) {});
  }

  void _finish(bool found) => _found.complete(found);

  /// The first of [futures] to complete, or null when [cancel] comes first.
  Future<T?> _unlessCancelled<T>(List<Future<T>> futures) async {
    if (_cancelled) return null;
    final cut = Completer<T?>();
    void onCancel() => cut.complete(null);
    _onCancel.add(onCancel);
    try {
      return await Future.any<T?>([...futures, cut.future]);
    } finally {
      _onCancel.remove(onCancel);
    }
  }

  /// Until [event] or for [limit], whichever is first, cut short by [cancel].
  Future<void> _race(Future<void> event, Duration limit) async {
    final elapsed = Completer<void>();
    final timer = Timer(limit, elapsed.complete);
    try {
      await _unlessCancelled([event, elapsed.future]);
    } finally {
      timer.cancel();
    }
  }

  Future<void> _pause(Duration limit) => _race(Completer<void>().future, limit);
}

/// How one pending connect of a [FlipperBleWait] ended.
enum _BleProbe { connected, failed, cancelled, radioOff }

class FlipperCliChannel {
  FlipperCliChannel._(this._client, this._session, String backlog) {
    if (backlog.isNotEmpty) _pending.write(backlog);
    _textCtrl = StreamController<String>.broadcast(onListen: _flush);
    _tap = _session.textCtrl.stream.listen((chunk) {
      if (_textCtrl.hasListener) {
        _textCtrl.add(chunk);
      } else {
        _pending.write(chunk);
      }
    });
  }

  final FlipperClient _client;
  final FlipperSession _session;
  final StringBuffer _pending = StringBuffer();
  late final StreamController<String> _textCtrl;
  StreamSubscription<String>? _tap;
  bool _closed = false;

  FlipperDevice get device => _session.device;

  bool get isOpen =>
      !_closed && _session.isConnected && _session.mode == FlipperMode.cli;

  bool get pausesRpc => identical(_client._active, _session);

  Stream<String> get text => _textCtrl.stream;

  Stream<FlipperConnectionState> get connection =>
      _session.connectionCtrl.stream;

  Future<void> write(Uint8List bytes) => _session.writeCliBytes(bytes);

  Future<void> writeText(String text) => _session.writeCliText(text);

  Future<void> nudge() {
    final transport = _session.transport;
    if (transport == null) {
      return Future.error(StateError(noActiveTransportMessage));
    }
    return transport.nudgeCli();
  }

  void _flush() {
    if (_pending.isEmpty) return;
    final text = _pending.toString();
    _pending.clear();
    scheduleMicrotask(() {
      if (!_textCtrl.isClosed) _textCtrl.add(text);
    });
  }

  Future<void> close({bool backToRpc = true}) {
    if (_closed) return Future.value();
    _closed = true;
    unawaited(_tap?.cancel());
    _tap = null;
    unawaited(_textCtrl.close());
    return _client.serialized(() async {
      _session.cliHeld = false;
      final isActive = identical(_client._active, _session);
      if (!_session.isConnected) return;
      if (isActive) {
        if (backToRpc && _session.transport != null) {
          await _session.switchToRpcMode();
        }
      } else {
        await _session.teardownLocked('cli channel closed');
        _client._dropSessionLocked(_session);
        _client._emitSessions();
      }
    });
  }
}

/// The reconnect's deadline as a length: how long after a fault the automatic
/// reconnect may take, [FlipperClient.reconnectSettle] +
/// [FlipperClient.reconnectTimeout]. A wait for the session that is this long
/// does not give up on a reconnect still allowed to succeed.
///
/// An extension, so that a stand-in that implements [FlipperClient] and
/// answers [FlipperClient.reconnectTimeout] answers this too.
extension FlipperReconnectWindow on FlipperClient {
  Duration get reconnectWindow =>
      FlipperClient.reconnectSettle + reconnectTimeout;
}

// Coarse per-session connection lifecycle. `connecting` covers the whole
// connect window (transport not yet committed); `connected` mirrors
// `transport != null`. See FlipperSession._linkPhase.
