library;

/// What a session with no transport raises, and what a transport raises once
/// it is closed.
///
/// Constants rather than literals at the throw sites for the reason
/// `FlipperClient.sessionLimitMessage` is one, and qUnleashed#363 is what it
/// cost here. [namesLinkDrop] is what holds the two readings of a dropped link
/// to one answer - it lowercases these two rather than keeping a copy, so a
/// reword moves both readings together. It cannot make a reword *safe*: six
/// sites spell these sentences out as literals, and what catches a reword that
/// leaves them behind is `connect_error_test.dart` asserting on those literals
/// rather than on the constants.
///
/// They live here rather than on `FlipperClient` because the transports throw
/// the second one and sit below the client in the import graph.
const String noActiveTransportMessage = 'No active transport';

/// See [noActiveTransportMessage].
const String transportClosedMessage = 'Transport closed';

/// What the BLE link raises when a connected device presents no Flipper
/// service, or one without the characteristics the RPC runs over.
///
/// A constant for the same reason as the two above, and with a sharper edge:
/// this sentence is the *only* thing distinguishing a device whose GATT cache
/// is stale from any other failed connect, so a reword at the throw site that
/// did not move the needle with it would put the kind back to `unknown` - and
/// nothing would say so, because the dialog has a sentence for `unknown` too.
/// One case in `connect_error_test.dart` spells the literal out rather than
/// reading this constant, for exactly that reason - the others use the
/// constant, which is the right trade for everything except the reword.
/// QUNLEASHED-Y.
///
/// The thrown message appends the list of what was missing, so the needle is
/// this prefix and not the whole sentence.
const String missingCharacteristicsMessage =
    'Missing Flipper BLE characteristics';

/// What a USB open raises when the platform never answers it.
///
/// A constant for the same reason as the three above, though nothing matches
/// on it: [FlipperUsbOpenUnansweredError] carries the fact by type and this is
/// only the sentence a user-facing layer falls back to.
const String usbOpenUnansweredMessage = 'The USB port did not answer';

/// A USB open that was still outstanding when its deadline passed.
///
/// Typed, for the reason [FlipperServicesMissingError] is - the fact is read
/// rather than re-parsed out of a sentence this library wrote one frame
/// earlier - and because the alternative here is worse than usual: the
/// classifier matches a bare `timeout` and `timed out`, so a plain
/// `TimeoutException` would land under `deviceUnreachable` and tell somebody
/// holding a cable to move closer to their Flipper.
///
/// Why this can happen at all, on Android: the open waits on the USB
/// permission, and a user who answers neither dialog leaves it outstanding.
/// `UsbPermissionGate` gives up natively only after `FlipperClient.usbOpenTimeout`,
/// so this deadline is what ends it. Before the gate, `usb_serial`'s
/// `openDevice` completed its platform result only from its own
/// `ACTION_USB_PERMISSION` broadcast. A dismissed dialog does send a denial on
/// AOSP, which is the common case and throws on its own - but nothing on the
/// path put a deadline on an answer that never arrives, and `FlipperSession.abortConnectInFlight`
/// cannot cancel a USB connect, so the session, the client's lifecycle chain
/// and any consumer's reconcile loop were all held for as long as the app
/// lived. qUnleashed made this reachable with no gesture behind it by
/// auto-connecting to a cable at launch.
///
/// [device] is what was being opened and [limit] is the deadline that passed,
/// both so a caller does not have to read them back out of the message.
class FlipperUsbOpenUnansweredError implements Exception {
  const FlipperUsbOpenUnansweredError(this.device, this.limit);

  final String device;
  final Duration limit;

  @override
  String toString() =>
      '$usbOpenUnansweredMessage: $device did not open within '
      '${limit.inSeconds}s';
}

/// A USB open for a device that is not plugged in any more.
///
/// Typed because nothing is wrong then: the session says it as information and
/// not as an error, which is how a reconnect after a pulled cable ends.
class FlipperUsbGoneError implements Exception {
  const FlipperUsbGoneError(this.device);

  final String device;

  @override
  String toString() => '$device is not plugged in';
}

/// The user refused this app the USB permission for a Flipper.
///
/// Typed so that a caller which opens a port again after a failure can leave
/// this one alone: another open would raise the dialog again. A [StateError],
/// which is what it was before it had a type.
base class FlipperUsbPermissionDeniedError extends StateError {
  FlipperUsbPermissionDeniedError()
    : super('USB permission denied or port unavailable');
}

/// A connected device that presented no Flipper service, or one without the
/// characteristics the RPC runs over.
///
/// Typed, so [classifyConnectError] reads the fact rather than re-parsing a
/// sentence this library wrote one frame earlier. That is the established
/// shape in this subsystem rather than a new one:
/// `FlipperClient.isLinkDropError` checks `FlipperTransportError` ahead of its
/// own needles, and `FlipperCancelledException`'s doc in `exceptions.dart`
/// already settles the question in as many words - "not a sealed failure
/// hierarchy - ADR 0008 rejects those and this is not one". ADR 0008 rejects
/// sealed hierarchies and result types; one named error for one's own throw
/// is neither.
///
/// [missing] is what was absent, which until now lived only inside a
/// sentence nothing parsed. Nothing reads it yet: the dialog shows one
/// sentence for every shape of this failure, and the field is here so that
/// the next reader of it does not have to re-parse the message.
///
/// It is deliberately *not* claimed that the list separates the causes. The
/// entries are pre-rendered `name(uuid)` strings, so telling one from another
/// means matching text again - the regex moved out of
/// [classifyConnectError] and into the caller. And the count is ambiguous at
/// the throw site: in `link.dart` the nulls arise both when no service
/// matched the Flipper UUID at all and when one matched without the
/// characteristics. All of them gone is *usually* a stale Android service
/// cache, but that is not decidable from this field. Typing the entries and
/// carrying service-presence from the throw site is what would make it so,
/// and is a task of its own.
///
/// `rpcStatus` is no longer among them, and the reason is worth keeping here
/// rather than only at the throw site: it used to be, and QUNLEASHED-14 was a
/// Flipper that had the other three and not it. That is old firmware, which no
/// sentence this error can produce would have helped with - and it did not
/// need one, because `link.dart` already degrades to ungated TX when the
/// characteristic cannot be subscribed. It is now simply not required. So a
/// list of three is the most this can carry, and `tx`/`rx` in it mean the
/// transport itself is absent.
///
/// The message still reads as [missingCharacteristicsMessage] and the needle
/// in [classifyConnectError] still matches it, so a plain `StateError`
/// carrying those words - from an older build of this library, or from
/// anything else that spells them out - classifies the same way.
/// `base`, because this is exported wholesale by the barrel and Dart lets a
/// subclass replace a field with a getter: one override of [missing] or of
/// `message` breaks the derived message, `toString()`, and the needle
/// fallback together. Nothing extends it.
base class FlipperServicesMissingError extends StateError {
  FlipperServicesMissingError(List<String> missing)
    : assert(missing.isNotEmpty, 'nothing missing is not this failure'),
      missing = List.unmodifiable(missing),
      super('$missingCharacteristicsMessage: ${missing.join(', ')}');

  /// What was absent, each as `tx(uuid)` or `overflow(uuid)`.
  final List<String> missing;
}

/// A direct connect that waited for the adapter and found it still off.
///
/// Thrown by `FlipperClient.connectBleAddress` instead of dialling, because
/// dialling an adapter that is off does not fail with an error that says so
/// on every platform. On Android `connectGatt` answers null with the radio
/// off, and universal_ble - 3.3.0 and 3.4.2 alike - hands that null to a
/// non-null parameter, so the connect failed with a bare
/// `NullPointerException`: [FlipperConnectErrorKind.platformFault], reported
/// as a fault in the phone's stack, for a setting the user can change.
/// qUnleashed#436, QUNLEASHED-21.
///
/// Read by type in [classifyConnectError]. [toString] keeps the words of its
/// `bluetooth is powered off` needle, so the same sentence arriving untyped
/// classifies the same way.
class FlipperBluetoothOffError implements Exception {
  const FlipperBluetoothOffError();

  @override
  String toString() => 'FlipperBluetoothOffError: Bluetooth is powered off';
}

/// True when [message] names the near end of the link going away.
///
/// The single reading of that condition, shared by [classifyConnectError]
/// below - which dresses it up for a user - and
/// `FlipperClient.isLinkDropError`, which decides whether an automatic
/// reconnect can make the failure whole again. They used to match the same two
/// sentences apart from each other and with different case policies: the
/// classifier lowercased its input, the predicate did a case-sensitive
/// `contains`. So the two sentences that embed a constant's words inside a
/// longer one - `Cannot fetch device info: no active transport` at three
/// sites, `BLE transport closed` at three more - were a drop to one reading
/// and not to the other. qUnleashed#366.
///
/// That divergence is the defect, and it was latent rather than something a
/// user hit: the callers in this library that act on the drop reading are
/// `storageWriteChunked` and `storageReadChunked`, and every failure that
/// reaches their catch today is either a `FlipperTransportError` (matched by
/// type) or carries a constant whole - a failed write and a frame the link
/// went under are both failed with a `FlipperTransportError`, and a teardown
/// or a reconnect prefixes `Disconnected:`. None of the six sites is on that
/// path. What the two readings disagreeing cost is the next caller, and a
/// reword of either sentence away from the constants' case.
///
/// Case-insensitive because the sentences are written for a person at the
/// throw site, and whether the words land mid-sentence or start one is not a
/// fact about the link. [message] may already be lowercased - both callers
/// hand over a lowered string today - and lowering twice costs nothing, so
/// neither has to know.
bool namesLinkDrop(String message) {
  final lower = message.toLowerCase();
  return lower.contains(_noActiveTransportNeedle) ||
      lower.contains(_transportClosedNeedle);
}

/// The needles [namesLinkDrop] matches, derived from the constants rather than
/// written out again - a hand-lowercased copy is what had to be kept in step
/// by hand, and was not.
final String _noActiveTransportNeedle = noActiveTransportMessage.toLowerCase();
final String _transportClosedNeedle = transportClosedMessage.toLowerCase();

enum FlipperConnectErrorKind {
  stalePairing,
  pairingIncomplete,
  bluetoothUnavailable,
  deviceUnreachable,

  /// The link came up and is useless: no Flipper service on it.
  ///
  /// Separate from [deviceUnreachable] because the device *did* answer, and
  /// separate from [stalePairing] because the bond is intact - what is stale
  /// is Android's cached GATT service list, which a reconnect or a Bluetooth
  /// toggle refreshes and forgetting the device forces. Telling somebody to
  /// move closer, which is what `deviceUnreachable` says, would be wrong
  /// advice for a device sitting next to them. QUNLEASHED-Y.
  ///
  /// Android's stale cache is where it started and no longer all it covers:
  /// bluez resolving nothing and the Windows service enumeration failing both
  /// land here too. The needles carry the per-platform detail.
  servicesMissing,
  tooManyDevices,

  /// This library's own cap on held links, not the platform's.
  ///
  /// [FlipperClient.maxSessions] links may be held at once, and the
  /// [StateError] saying so is the only one in this enum that comes from here
  /// rather than from a BLE stack. It is separate from [tooManyDevices]
  /// because the two have different fixes: the OS pairing limit wants devices
  /// unpaired in system settings, this one wants a link let go of in the
  /// picker. qUnleashed#120.
  sessionLimit,
  busy,

  /// The phone's own Bluetooth stack or its plugin fell over, and said nothing
  /// about the link.
  ///
  /// Separate from every kind above because the error carries no fact about
  /// the Flipper, the bond, the range or the user's settings - nothing it
  /// says gives them anything to go and change. And separate from [unknown] because
  /// [unknown]'s sentence is not nothing: it tells the user to turn Bluetooth
  /// off and on *in the device system menu*, which is the Flipper's, for a
  /// fault in the handset. That is the same kind of invention as telling
  /// somebody their Flipper is out of range, which is why
  /// `connect_error_test.dart` used to pin this string to [unknown].
  ///
  /// `java.lang.NullPointerException` out of `universal_ble`'s Android plugin
  /// is the observed one: qUnleashed QUNLEASHED-10 and ten siblings, about
  /// eleven users, every event an automatic attempt roughly six seconds after
  /// launch with identical obfuscated frames on Android 12 and Android 16.
  ///
  /// Those six seconds were the clue: five of them are `bleAvailabilityWait`.
  /// A retrace of QUNLEASHED-21 against 0.18.1's mapping put the NPE in the
  /// plugin's `connect`, on the null `connectGatt` answers with the radio off,
  /// and the breadcrumbs had the adapter `poweredOff` before the wait and no
  /// `poweredOn` in it. That case is [FlipperBluetoothOffError] now and never
  /// reaches the plugin. What still can, with the radio off, are the dials
  /// that do not go through that wait or get past it: an adapter mid-switch
  /// when it ends (Android reports turning on and off as `resetting`), one
  /// switched off between the read and the dial, a read after the wait that
  /// fails, a `connect` to a device already listed, and a session's own
  /// reconnect. Plus whatever else the plugin throws as an NPE.
  ///
  /// Still reported. qUnleashed's `_reportUnknownConnect` collects [unknown]
  /// so the classifier can be taught, and a kind that merely silenced a live
  /// plugin bug would be worse than the wrong sentence - so the app reports
  /// this one too, under its own name.
  platformFault,
  unknown,
}

FlipperConnectErrorKind classifyConnectError(Object error) {
  // Read before any string is, because these are ours and carry the fact
  // structurally. The needles further down stay as the fallback for the same
  // words arriving untyped.
  if (error is FlipperServicesMissingError) {
    return FlipperConnectErrorKind.servicesMissing;
  }
  if (error is FlipperBluetoothOffError) {
    return FlipperConnectErrorKind.bluetoothUnavailable;
  }
  // Joins the two USB strings the `bluetoothUnavailable` block below says it
  // deliberately leaves to `unknown`, and for the same reason: `unknown` is
  // the only kind carrying a USB sentence, and "unplug the device and plug it
  // back in" is the right advice for a cable that never answered - on Android
  // a replug is what raises the permission prompt again. A kind of its own was
  // considered and is not worth a consumer's exhaustive switch plus a new
  // translated string to say the same thing. Read by type, ahead of the
  // `timeout` needles further down that would have called this a range
  // problem. A Flipper that is gone gets the same sentence; no needle matches
  // its words, so the type only says so outright.
  if (error is FlipperUsbOpenUnansweredError || error is FlipperUsbGoneError) {
    return FlipperConnectErrorKind.unknown;
  }

  final e = error.toString().toLowerCase();
  bool has(List<String> needles) => needles.any(e.contains);

  if (has([
    'peer removed pairing',
    'removed pairing information',
    'peerremovedpairing',
    'stale-bond',
    'authentication failure',
    'authenticationfailure',
    'encryption/auth',
    'bonding keys mismatch',
  ])) {
    return FlipperConnectErrorKind.stalePairing;
  }
  // Before tooManyDevices, and deliberately: both are "no room for another
  // one", and only this one can be fixed from inside the app. The needles
  // come from FlipperClient.sessionLimitMessage, which is what
  // `_connectLocked` throws - `connect_error_test.dart` classifies that exact
  // string, so rewording it fails there rather than here.
  if (has(['links can be held', 'disconnect one first'])) {
    return FlipperConnectErrorKind.sessionLimit;
  }
  if (has([
    'connectionlimitexceeded',
    'le-device-limit',
    'too many',
    'toomanypaired',
    'paired devices',
  ])) {
    return FlipperConnectErrorKind.tooManyDevices;
  }

  if (has([
    'bluetoothnotenabled',
    'bluetoothnotavailable',
    'bluetoothunauthorized',
    'bluetoothnotallowed',
    'accessdenied',
    'bluetooth is not enabled',
    'bluetooth is powered off',
    'unauthorized',
    'not authorized',
    // A refused runtime permission, which on Android reaches us as the name
    // of the permission and not as anything about Bluetooth: a scan below
    // Android 12 needs `ACCESS_FINE_LOCATION`, and `universal_ble` reports
    // the refusal as `Permissions denied: android.permission.…`. It belongs
    // in this bucket because this bucket's sentence is already the right
    // one - "turn Bluetooth on and allow this app to use it in your system
    // settings" - and because the alternative was `unknown`, which told a
    // user with a revoked permission to toggle Bluetooth. QUNLEASHED-Z.
    //
    // The plural only, which is what was seen. The singular is deliberately
    // absent: as a bare substring it captures two strings on the *USB* path -
    // `USB permission denied or port unavailable` from
    // [FlipperUsbPermissionDeniedError] when somebody dismisses Android's USB
    // prompt, and `Permission denied (code 13)` from the desktop serial open,
    // which is `strerror(EACCES)` and the most common Linux serial failure
    // there is (a user not in `dialout`). Both would land in a kind named for
    // Bluetooth, and this kind has no USB sentence to fall back on, so the
    // dialog would tell a desktop user with a cable to turn Bluetooth on.
    // They reach `unknown` instead, whose USB body says to re-seat the cable.
    //
    // `telemetry.dart` names this hazard class: the needles generic enough to
    // catch a USB failure file it under a kind named for Bluetooth. This
    // would have been the first one matching a sentence flipperlib writes
    // itself rather than a platform string. The cases below pin both.
    'permissions denied',
    // The same refusal arriving from the other side of the same permission:
    // not `universal_ble` reporting a check it made first, but Android's own
    // `SecurityException` out of `BluetoothGatt.connect` when the grant is
    // gone by the time the connect runs - `Need
    // android.permission.BLUETOOTH_CONNECT permission for AttributionSource
    // {...}: GattService registerClient`. The plural needle above is not a
    // substring of it: "permission for", not "permissions denied". The one
    // word they do share is "permission", which is the near miss that makes
    // this worth a needle of its own rather than a widening of that one.
    //
    // QUNLEASHED-1C and -1D, 18 events between 13:21:37 and 13:24:09 on
    // 2026-10-21, every one of them `connect.attempt: "manual"` - a person
    // tapping connect again, not a retry loop. One install, not two: the two
    // issues share `uid = 10829`, build and locale and differ only in the
    // `BinderProxy@` identity hash the message carries, which is the same
    // per-event noise that split QUNLEASHED-X from -W. The app had been open
    // 1.3 seconds at the first event with `BLUETOOTH_CONNECT` already
    // `not_granted`, so this is a grant that was never given in that session
    // rather than one withdrawn under a running app - but the message is the
    // same either way, which is why the needle reads the refusal and not the
    // history.
    //
    // The permission's qualified name and not `securityexception`, which
    // Android throws for every refused capability - a missing `INTERNET` on a
    // socket open, a protected broadcast - and would file any of those that
    // reached a connect under Bluetooth. Not `permission denied` singular
    // either: the block above says why, and its two USB strings carry no
    // `android.permission.` prefix, so this needle does not reintroduce that
    // collision. The prefix with no suffix, so every `android.permission.
    // BLUETOOTH*` name lands here - `BLUETOOTH_CONNECT` for the dial,
    // `BLUETOOTH_SCAN` for the scan before it, and the legacy pair below
    // Android 12. All of them want the one sentence this kind has.
    'android.permission.bluetooth',
  ])) {
    return FlipperConnectErrorKind.bluetoothUnavailable;
  }

  if (has([
    'pairingfailed',
    'pairingcancelled',
    'pairingrejected',
    'pairingtimeout',
    'pairingnotallowed',
    'connectionrejected',
    'notpaired',
    'notpairable',
    'insufficientencryption',
    'encryption is insufficient',
    'insufficientauthentication',
    'insufficientauthorization',
    'insufficientkeysize',
    'protectionlevelnotmet',
    'pairing',
  ])) {
    return FlipperConnectErrorKind.pairingIncomplete;
  }

  if (has([
    'connectionalreadyexists',
    'connectioninprogress',
    'operationinprogress',
    'already connected',
    'already exists',
    'in progress',
  ])) {
    return FlipperConnectErrorKind.busy;
  }

  // The same condition as the type check at the top, for those words
  // arriving without the type. Lowered inline rather than hoisted into a
  // file-level needle: the two at the head of this file are hoisted because
  // `namesLinkDrop` is the one place that reads them and two predicates had
  // to agree on it, which is not the shape here - this is read once, from
  // inside `has`, like every other block.
  //
  // The first needle is this library's own sentence. The rest are the
  // platforms saying the same thing one layer lower: no service list arrived
  // at all, or - in the characteristics needle alone - it arrived and a
  // service's characteristics did not.
  //
  // This block's **position is now load-bearing**, which it was not when it
  // held only the sentence. Windows publishes a connect failure through
  // `link.dart`'s connection-change wrapper, which words it as
  // `... connectionChange disconnected: Failed to get services: ...` - so the
  // string carries `disconnected` as well, and the unreachable block below
  // claims it if this one does not run first. The characteristics needle has
  // the same problem from the other end: its string can end in `Unreachable`.
  // Do not move this block for reading order; `connect_error_test.dart` pins
  // it both ways.
  if (has([
    missingCharacteristicsMessage.toLowerCase(),
    // bluez, from `universal_ble_linux.dart`.
    //
    // It is thrown on `gattServices.isEmpty && !servicesResolved`, but the
    // wait above it finishes three different ways and none of them rethrows -
    // the services resolving, the link dropping mid-resolution, and a ten
    // second timeout all fall through to that one guard and raise this one
    // sentence. So the string does not separate "connected and offered
    // nothing" from "went away while we asked", and two of its three
    // conditions are really [FlipperConnectErrorKind.deviceUnreachable].
    //
    // Filed here anyway, because the one remedy that helps all three is the
    // one this kind leads with - reconnect after a Bluetooth toggle - and
    // because the alternative is the generic sentence all three had before.
    // If a report ever shows the range case dominating, this is the needle to
    // revisit. QUNLEASHED-1H.
    'failed to resolve services',
    // Android, from `UniversalBlePlugin.kt` - the third platform's wording of
    // the same condition, and the one this block was missing.
    //
    // Two sites emit this one sentence: `gatt.discoverServices()` returning
    // false, which means the request could not even be issued, and
    // `onServicesDiscovered` arriving with a status other than
    // `GATT_SUCCESS`. Neither the boolean nor the status is passed to
    // `createFlutterError`, so the string cannot separate them.
    //
    // Unlike the sentence above it, though, neither arm is misfiled here. A
    // link that drops mid-discovery does not produce this string: the
    // plugin's disconnect cleanup fails the pending discovery with its own
    // `Device Disconnected`. So both arms really are a link that came up with
    // no service list on it, which is this kind and nothing else.
    //
    // The whole sentence and no status prefix - there is no status to read,
    // and the near miss this needle has to clear is a word order rather than
    // a status. `configure` rewraps its own discovery timeout as `BLE service
    // discovery timed out after ...`, which has to stay out of this block and
    // reach the kind that clears `_heardBle`; "service discovery" is not
    // "discover services", and widening this needle to `discover` would take
    // it. `connect_error_test.dart` pins both sides of that.
    //
    // The other `_ops.discoverServices` call, in `link.dart`'s pairing
    // reconnect loop, does run after the characteristic map is built - but
    // its catch logs and continues instead of propagating, so this sentence
    // reaches the classifier only from the pre-map site. QUNLEASHED-1B, which
    // reached `unknown` before this needle.
    'failed to discover services',
    // Windows, from the connect-time service enumeration
    // (`universal_ble_plugin.cpp`). `GattCommunicationStatus` becomes one of
    // three strings (`windows/src/enum_parser.h`) - `Unreachable`,
    // `ProtocolError`, `AccessDenied` - and the enumeration prefixes whichever
    // it got.
    //
    // The prefix is the whole reason these are needled and the bare word is
    // not. Only this call site and the characteristic one below it mean the
    // service list did not arrive; the bare `ProtocolError` comes from
    // `ReadValue`, `WriteValue`, the descriptor pair and `SetNotifiableAsync`,
    // every one of which runs *after* the map is built - so the services were
    // found, and this kind's sentence would be false. QUNLEASHED-1G is the
    // bare form and is deliberately left `unknown`; what it needs is for the
    // link to say which operation failed, which nothing carries today.
    //
    // `Unreachable` is read below, into being out of range, and `AccessDenied`
    // by the `accessdenied` needle above - though that one was cut for the
    // pairing enum and catches this one by coincidence, so narrowing it there
    // would quietly drop this.
    'failed to get services: protocolerror',
    // The same enumeration, one level in: the service list arrived and a
    // service's characteristics did not. Unprefixed by status on purpose, so
    // it reads whichever of the three the query returned - but only
    // `ProtocolError` actually lands here. `AccessDenied` is taken by the
    // `accessdenied` needle in the Bluetooth block, which runs first, and
    // `Unreachable` by the needle below. Both of those are the right answers
    // for their string, so the needle is left wide rather than narrowed to a
    // status it would then have to keep in step.
    'failed to get characteristics for service',
  ])) {
    return FlipperConnectErrorKind.servicesMissing;
  }

  // The near end of the link rather than the peer: the transport was torn down
  // under an operation somebody was waiting on. That is the same event the
  // needles below describe, seen from this side, so it belongs in the same
  // bucket - a link that came up and died a second later is a device out of
  // range, and the dialog should say so. A caller that awaits `connect` and
  // then `switchToRpcMode` finds no transport in the gap between them when the
  // link dies there, and `No active transport` reaching this function fell
  // through to `unknown` - so a user at the edge of range was shown the generic
  // "connection failed" instead of the one about range. qUnleashed#363.
  if (namesLinkDrop(e)) {
    return FlipperConnectErrorKind.deviceUnreachable;
  }

  if (has([
    'devicenotfound',
    'connectiontimeout',
    'connectionfailed',
    'devicedisconnected',
    'connectionterminated',
    'operationtimeout',
    'supervision-timeout',
    'peer-initiated',
    'timed out',
    'timeout',
    'out of range',
    'no-reason',
    'not found',
    'disconnected',
    'session setup',
    // Android's GATT status codes, which carry no words of their own beyond
    // whatever the plugin wrapped them in.
    //
    // 133 is `GATT_ERROR` (0x85), the stack's catch-all: out of range, not
    // advertising, the stack out of GATT clients. 147 is not in Android's
    // published list and arrived from a vendor ROM behaving the same way -
    // which handset is not recoverable, because those events carry no
    // `device.family`. Both reached `unknown` and showed the generic
    // "connection failed" to people whose Flipper was simply not in range -
    // the same miss as qUnleashed#363 arriving by a different road.
    // QUNLEASHED-V holds both codes, over three users, and was most of the
    // unclassified reports on 0.17.0's first day.
    //
    // The numeric GATT status codes are read by [_namesGattUnreachable]
    // below, not spelled here: the word, and then the whole number, and then
    // the number has to be one we mean.
    //
    'gatt_error',
    // The handle the stack is holding no longer names anything, which is what
    // a read finds after the link went away under it rather than a condition
    // of its own - so it belongs with being out of range and not in its own
    // bucket. Seen during an automatic reconnect. QUNLEASHED-T.
    'invalidhandle',
    // The third `GattCommunicationStatus` value; the services block above
    // reads the other two. qUnleashed#386.
    //
    // The colon, not the bare word: both producers write the status after one
    // (`Message: Unreachable`, `Failed to get services: Unreachable`), while
    // `strerror`'s `Network is unreachable` has a space there and must stay
    // `unknown` - "move it closer" is wrong advice for a routing failure.
    //
    // This needle does more than pick a sentence: `LinkService` clears the
    // device from `_heardBle` on this kind alone, so the row in the picker
    // stops claiming the Flipper is in reach. That is the right answer for
    // this string and is the reason it is not filed with the services ones.
    ': unreachable',
  ])) {
    return FlipperConnectErrorKind.deviceUnreachable;
  }

  if (_namesGattUnreachable(e)) {
    return FlipperConnectErrorKind.deviceUnreachable;
  }

  // Last, and that is what makes it safe to be this broad. Every needle above
  // has already had its say, so a string that names both a cause somebody can
  // act on and a Java throwable is classified by the cause - a refused
  // `BLUETOOTH_CONNECT` arrives as a `SecurityException` and is picked up by
  // the permission needles far above, not here.
  //
  // The exception's own name and not `java.lang.`, which would swallow
  // whatever arrives next. `_gattUnreachableStatuses` is the lesson: matching
  // the shape instead of the value put two different Windows HRESULTs in one
  // issue, titled after whichever came first, and the second was never
  // learned. A throwable this does not name is better left `unknown`, which
  // is what the reporter collects and how this one was found.
  if (has(['nullpointerexception'])) {
    return FlipperConnectErrorKind.platformFault;
  }

  return FlipperConnectErrorKind.unknown;
}

/// Android GATT status codes that mean the device is not reachable.
///
/// 133 is `GATT_ERROR` (0x85), the stack's catch-all: out of range, not
/// advertising, the stack out of GATT clients. 147 is not in Android's
/// published list and arrived from a vendor ROM behaving the same way - which
/// handset is not recoverable, because those events carry no `device.family`.
/// QUNLEASHED-V holds both, over three users.
///
/// A set and not "any number", which is the whole lesson of this predicate's
/// two previous shapes. Matching any qualified number classified every Apple
/// BLE failure, because `universal_ble` forwards
/// `details: String(nsError.code)` for all of them
/// (`UniversalBleHelper.swift`, `createFlutterError`) - so
/// `Connection limit reached., Details: 11` became "move your Flipper closer"
/// and `_reportUnknownConnect` went empty for iOS and macOS. A code that is
/// not in here is better left `unknown`: that is what the reporter collects,
/// and collecting it is how 133 and 147 got here in the first place.
const Set<int> _gattUnreachableStatuses = {133, 147};

/// The qualifier a GATT status arrives behind, and the whole number after it.
///
/// Three spellings reached this function from the field - `Unknown Error 133`
/// from `universal_ble`, `status 133` from a `PlatformException`
/// (QUNLEASHED-V), and `Failed to read, Details: 133` from the Android plugin
/// (QUNLEASHED-13) - and a literal per spelling was the shape before this.
/// Three literals is not the cost; being a `contains` is: `details: 133`
/// matches `Details: 1337` and `Details: 1472` by prefix, so the literals were
/// *wider* than reading the number, not narrower. Measured, both ways.
///
/// `[\s:=]*` because the three differ only in punctuation, which is a
/// plugin's formatting. `allMatches` because a message can carry two numbers
/// and only the second be the status.
final RegExp _gattStatus = RegExp(r'(?:error|status|details)[\s:=]*(\d{1,5})');

/// Whether [lowercased] names a GATT status this kind is for.
///
/// Private, and exercised through [classifyConnectError] like every other
/// needle here - this file has no imports and no `@visibleForTesting`.
bool _namesGattUnreachable(String lowercased) => _gattStatus
    .allMatches(lowercased)
    .any((m) => _gattUnreachableStatuses.contains(int.parse(m.group(1)!)));
