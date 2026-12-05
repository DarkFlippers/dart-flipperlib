// That the universal_ble calls which initialise the bluez backend are made
// only where something has decided it is safe to make them.
//
// A guard rather than a budget, in the sense `sentry_import_guard_test.dart`
// means in the parent repo: there is no legacy to drain here and no number to
// lower, so zero tolerance is both the current count and the target. ADR 0004
// is the reason it is a test and not a lint plugin; ADR 0012's scoreboard is a
// different instrument and this is not one.
//
// Why it is load-bearing rather than tidy: universal_ble's Linux backend
// initialises on its first call, and a failed initialisation orphans a
// rejection that reaches the root zone and is reported as a fatal crash
// (QUNLEASHED-Q, QUNLEASHED-C; `ble_access_linux_test.dart` has the
// mechanism). Nothing at a call site can catch it, so the only remedy is not
// to make the call on a machine where it will fail - and that remedy needs
// every such call to be somewhere that can be gated.
//
// What this can and cannot see. It matches text, because flipperlib has no
// `analyzer` dev dependency and ADR 0004 asks for a parser; it requires the
// `UniversalBle.` receiver and strips line comments, which are two independent
// reasons for a match to be real, and that is the whole of its rigour. It
// knows nothing about *when* a call runs - so the ordering group at the bottom
// exists because three of the four members flipperlib reaches are safe only by
// the order of statements inside one method.
//
// It also knows nothing about the *host*. QUNLEASHED-C came back on a machine
// with a radio and no BlueZ (#443) with every case here green, and that was
// not a regression of this guard: every call was still in its allowed file and
// still below its gate, and the gate itself was answering `delegate` for a
// machine where delegating crashes. Whether a gate's answer covers a host is a
// behavioural question and `ble_access_linux_test.dart` is where it is asked.
// What this file gained from #443 is the one part that is textual - that the
// Linux gate has both of its preconditions, in order, above the delegation.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The members of `UniversalBle` whose Linux implementation awaits
/// `_ensureInitialized()`, and so can be the first touch that orphans a
/// rejection. Read out of universal_ble 3.2.0's
/// `universal_ble_linux/universal_ble_linux.dart`.
///
/// All seven, not just the one that was reported: any of them reached first on
/// a machine where bluez cannot initialise produces the same crash, so the set
/// is what has to be guarded. `connect` is deliberately absent — the Linux
/// backend's `connect` resolves the device and does not initialise — and that
/// is a fact about the pinned plugin version, which is why the version is
/// named above.
///
/// Re-derived on the 2.3.0 → 3.2.0 bump (#444) and unchanged: the same seven
/// members await it, `connect` still only resolves the device, and
/// `availabilityStream`'s `onListen` still reads availability. The thing the
/// bump did *not* change is why any of this is here - 3.2.0's
/// `_ensureInitialized` still answers a failure by completing a completer
/// nobody listens to and never nulling it, so one failed touch is still one
/// orphaned rejection and a backend that is dead for the life of the process.
const _initialisingMembers = <String, List<String>>{
  'getBluetoothAvailabilityState': ['lib/src/transport/ble/platform.dart'],
  'enableBluetooth': [],
  'disableBluetooth': [],
  'isScanning': [],
  'getSystemDevices': [
    'lib/src/transport/ble/android.dart',
    'lib/src/transport/ble/ios.dart',
    'lib/src/transport/ble/macos.dart',
  ],
  // Reached from `_scanBleLocked`, after it has read availability through the
  // platform and returned early on anything but `poweredOn`. That ordering is
  // what makes these safe, and it is pinned below.
  'startScan': ['lib/src/client/client.dart'],
  'stopScan': ['lib/src/client/client.dart'],
  // Not a member but a getter, and it belongs in this list rather than in an
  // exemption: subscribing to it reaches `_ensureInitialized` too. The
  // backend's controller is a `UniversalBleStreamController` whose `onListen`
  // awaits `getBluetoothAvailabilityState`
  // (`utils/universal_ble_stream_controller.dart`,
  // `interfaces/universal_ble_platform_interface.dart`), and its
  // `catch (_) {}` swallows the rethrow but not the orphaned completer. An
  // earlier version of this file exempted it on the opposite belief.
  //
  // `onCancel: close` also re-arms `onListen`, so it is not one-shot.
  'availabilityStream': ['lib/src/client/client.dart'],
};

/// Source with line comments removed.
///
/// Needed, not fastidious: this file's first draft matched plain substrings and
/// failed on `android.dart`, which names `getBluetoothAvailabilityState` in a
/// comment explaining why Android must *not* use it. A guard that counts prose
/// is a guard people route around by rewording. `usb_release_test.dart` records
/// the same hazard from the other direction — a source assertion that passed
/// because the span it searched included a comment naming the call.
///
/// Crude on purpose: it cuts from the first `//` on a line, so a `//` inside a
/// string literal takes the rest of that line with it. That can only hide a
/// call, never invent one.
String _withoutComments(String source) => source
    .split('\n')
    .map((line) {
      final at = line.indexOf('//');
      return at == -1 ? line : line.substring(0, at);
    })
    .join('\n');

void main() {
  /// Comments stripped once, at load: every assertion below is a `contains`
  /// over the same text, and stripping per assertion grows with the guard.
  late Map<String, String> code;

  setUpAll(() {
    code = {
      for (final f
          in Directory('lib')
              .listSync(recursive: true)
              .whereType<File>()
              .where((f) => f.path.endsWith('.dart')))
        f.path.replaceAll(r'\', '/'): _withoutComments(f.readAsStringSync()),
    };
    // A guard on the guard: a walk that silently matched nothing would make
    // every expectation below pass.
    expect(
      code,
      contains('lib/src/transport/ble/platform.dart'),
      reason: 'the file walk did not pick up the one file that must be in it',
    );
  });

  List<String> callersOf(String member) => [
    for (final entry in code.entries)
      if (entry.value.contains('UniversalBle.$member')) entry.key,
  ];

  group('the calls that initialise bluez are made only where they are gated', () {
    for (final entry in _initialisingMembers.entries) {
      test('${entry.key} is called only where it is allowed', () {
        expect(
          callersOf(entry.key)..sort(),
          entry.value.toList()..sort(),
          reason:
              'UniversalBle.${entry.key} awaits _ensureInitialized on Linux, so '
              'calling it somewhere nothing has gated reopens QUNLEASHED-Q. '
              'Either route it through BlePlatform, or add the file here with '
              'the argument for why it is safe.',
        );
      });
    }
  });

  /// The text of one method body, brace-matched from its signature.
  ///
  /// Bounded on purpose. An earlier version of the group below searched from
  /// the signature to end of file, which meant "somewhere after this method
  /// starts" - so moving a plugin call out into any later ungated method kept
  /// it green, and the case claiming a call "left this method" could not fail
  /// for that reason.
  ///
  /// In `main`'s scope rather than one group's because two groups now read a
  /// method body. One copy, deliberately: #337 is the issue about this file's
  /// kind of helper existing in four and eleven copies.
  String bodyOf(String source, String signature) {
    final at = source.indexOf(signature);
    expect(at, isNot(-1), reason: '$signature was renamed or reshaped');

    // The *body's* brace, which is not simply the first one after the
    // signature: a named or optional parameter group opens a brace of its own
    // inside the parameter list. This read `source.indexOf('{', at)` until
    // #444 added a case on `connectBleAddress`, whose parameters are named -
    // so the "body" was the parameter list, and an assertion about what the
    // method does failed for a reason that had nothing to do with the method.
    // The three signatures that were here already take positional parameters,
    // which is why it held.
    var open = at;
    var parens = 0;
    var entered = false;
    for (; open < source.length; open++) {
      final c = source[open];
      if (c == '(') {
        parens++;
        entered = true;
      } else if (c == ')') {
        parens--;
      } else if (c == '{' && entered && parens == 0) {
        break;
      }
    }
    expect(
      open,
      lessThan(source.length),
      reason: '$signature has no body brace',
    );

    var depth = 0;
    for (var i = open; i < source.length; i++) {
      if (source[i] == '{') depth++;
      if (source[i] == '}') {
        depth--;
        if (depth == 0) return source.substring(open, i + 1);
      }
    }
    fail('$signature has no matching closing brace');
  }

  group('the gated calls sit after their gate, in the same method', () {
    /// The gate, then the calls it protects.
    void expectGatedBy(String method, List<String> members) {
      final body = bodyOf(code['lib/src/client/client.dart']!, method);

      // `_ble` is the client's `blePlatform` unless a test handed it another.
      final gate = body.indexOf('_ble.availabilityState()');
      expect(
        gate,
        isNot(-1),
        reason:
            '$method no longer reads availability through the platform, so the '
            'plugin calls in it are ungated.',
      );

      for (final member in members) {
        final call = body.indexOf('UniversalBle.$member');
        expect(
          call,
          isNot(-1),
          reason:
              'UniversalBle.$member is no longer in $method. It is allowed in '
              'this file only because that method gates it, so it needs a new '
              'argument wherever it went.',
        );
        expect(
          call,
          greaterThan(gate),
          reason:
              'UniversalBle.$member now runs before the availability gate in '
              '$method, so it can be the first touch of the bluez backend on '
              'a machine that has no controller - which is QUNLEASHED-Q.',
        );
      }
    }

    test('the Linux gate asks both questions before it delegates', () {
      // `LinuxBlePlatform.availabilityState` is the one gate that answers for
      // a host rather than reading an adapter, and it has two preconditions
      // because one of them was not enough: the kernel read cannot see a
      // machine whose radio is listed and whose `org.bluez` does not exist,
      // which is what QUNLEASHED-C was for three weeks after the first fix.
      //
      // Textual and in this file for the same reason the group's other cases
      // are: the behavioural versions - that each precondition answers, and
      // that neither reaches the plugin - are in
      // `ble_access_linux_test.dart`. What is left over for text is the
      // ordering, which no behavioural case can state without asserting that
      // the cheaper read runs first for its own sake.
      final body = bodyOf(
        code['lib/src/transport/ble/linux.dart']!,
        'Future<uble.AvailabilityState> availabilityState(',
      );

      final kernel = body.indexOf('hasAdapter()');
      final bus = body.indexOf('canReachBlueZ()');
      final delegate = body.indexOf('askPluginForAvailability()');

      expect(
        kernel,
        isNot(-1),
        reason: 'the kernel read is gone from the Linux availability gate',
      );
      expect(
        bus,
        isNot(-1),
        reason:
            'the Linux availability gate no longer asks the bus whether it can '
            'produce org.bluez, so a host with a radio and no BlueZ delegates '
            'and the backend orphans a rejection - which is QUNLEASHED-C.',
      );
      expect(
        delegate,
        isNot(-1),
        reason: 'the Linux gate no longer delegates to the plugin at all',
      );

      expect(
        kernel,
        lessThan(bus),
        reason:
            'the bus read now runs before the kernel read, so a machine with '
            'no radio pays for a socket, an auth handshake and a round trip to '
            'be told what a stat already said.',
      );
      expect(
        bus,
        lessThan(delegate),
        reason:
            'the bus read no longer precedes the delegation, so it cannot be '
            'what stops it. That is QUNLEASHED-C by the same door it came in.',
      );
    });

    test('the scan gates startScan and stopScan', () {
      // Neither is safe by construction. Move the read below the scan wiring,
      // or add a plugin call above it, and the crash is back with every other
      // case in this suite still green. This is what notices.
      expectGatedBy('Future<void> _scanBleLocked(', ['startScan', 'stopScan']);
    });

    test('the connect wait gates its own subscription', () {
      // `availabilityStream`'s `onListen` reaches `_ensureInitialized`, so
      // subscribing is a first touch like any call. What keeps it safe is that
      // `_awaitBleAvailable` returns on `poweredOn` and on `unsupported`
      // before it subscribes.
      expectGatedBy('Future<void> _awaitBleAvailable(', ['availabilityStream']);
    });

    test('and returns on unsupported rather than subscribing', () {
      // The gate being *above* the subscription is not enough on its own:
      // reading the adapter and then subscribing anyway is what a machine with
      // no controller cannot survive, and that is one deleted `if` away. This
      // is the arm that has to exist, not just precede.
      //
      // Textual, and that is this guard's limit - though a narrower
      // behavioural version turns out to be reachable: `UniversalBle` exposes
      // `setInstance`, so a fake platform answering `unsupported` with a
      // counting `availabilityStream` can assert that nothing subscribed.
      // `ble_connect_address_test.dart` uses that seam for the id. Writing
      // this one is worth doing and is not part of the bump that found the
      // seam.
      final body = bodyOf(
        code['lib/src/client/client.dart']!,
        'Future<void> _awaitBleAvailable(',
      );

      final arm = body.indexOf('AvailabilityState.unsupported');
      expect(
        arm,
        isNot(-1),
        reason:
            '_awaitBleAvailable no longer returns early on `unsupported`, so on '
            'a machine with no controller it falls through and subscribes to '
            'availabilityStream - whose onListen is a first touch of the bluez '
            'backend. That is QUNLEASHED-Q by a different door.',
      );
      expect(
        arm,
        lessThan(body.indexOf('UniversalBle.availabilityStream')),
        reason: 'the `unsupported` arm no longer precedes the subscription',
      );
    });

    test('the wait for a remembered Flipper gates both of its '
        'subscriptions', () {
      // Two subscriptions in one loop - one for the radio coming on, one for
      // it going away under a pending connect - and one read above both.
      // `expectGatedBy` finds the first; the second is the one a refactor
      // would hoist above the read to subscribe once.
      expectGatedBy('Future<bool> _waitForBleAddress(', ['availabilityStream']);
      final body = bodyOf(
        code['lib/src/client/client.dart']!,
        'Future<bool> _waitForBleAddress(',
      );
      final gate = body.indexOf('_ble.availabilityState()');
      expect(
        body.lastIndexOf('UniversalBle.availabilityStream'),
        greaterThan(gate),
        reason:
            'a subscription in the wait now runs before its availability '
            'read, so it can be the first touch of the bluez backend.',
      );
      // Behavioural as well, in `ble_wait_test.dart`: a machine with no
      // adapter ends the wait without subscribing. This is the half that is
      // ordering.
      final arm = body.indexOf('AvailabilityState.unsupported');
      expect(
        arm,
        allOf(
          greaterThan(gate),
          lessThan(body.indexOf('UniversalBle.availabilityStream')),
        ),
        reason:
            'the wait no longer returns on `unsupported` between its read and '
            'its first subscription.',
      );
    });
  });

  // Not about initialisation, and here for the one property this file's
  // instrument has. The plugin's command queue is configured by a setter with
  // no getter, and `BleCommandQueue` is not exported, so there is nothing a
  // behavioural case can read back - which is the whole of why this one is
  // text.
  //
  // The canonicalisation that arrived with the same bump is deliberately
  // *not* here, and that is the distinction worth recording: it was, as a
  // source assertion over `connectBleAddress`, and the assertion could not
  // see a mutant that canonicalised and then built the `BleDevice` from the
  // raw address anyway - #444 restored with the fix visibly present in the
  // diff. `ble_connect_address_test.dart` asserts the id that comes out
  // instead, through the real method, with the plugin replaced by
  // `UniversalBle.setInstance`.
  group('what universal_ble 3.x asks of the caller', () {
    test('the callback dispatch is keyed by the canonical id', () {
      // `_liveByDevice` is keyed at registration and looked up with the id
      // universal_ble emits. Key it off `_device.device.deviceId` - the
      // plugin's own spelling, which `BleDiscoveredDevice` deliberately does
      // not fold - and a transport built from a caller's id is registered
      // under a string no event will ever carry: #444 exactly, a link that
      // connects, discovers, subscribes and receives nothing.
      //
      // Textual because there is no behavioural reach: `_registerDispatch` is
      // called from `open()`, which no case in this suite drives (the one
      // fake that gets that far discards both callback setters), and the map
      // is a private static. The fold it depends on is behavioural, in
      // `ble_device_id_test.dart`.
      final body = bodyOf(
        code['lib/src/transport/ble/link.dart']!,
        'void _registerDispatch(',
      );

      expect(
        body,
        contains('_liveByDevice[_device.id]'),
        reason:
            'the callback dispatch is no longer keyed by the canonical id, so '
            'an event for this link can arrive under a spelling the map does '
            'not hold - and a miss there is a silent no-op.',
      );
    });

    // What makes the gate above read `blePlatform` at all: the client reads
    // availability through `_ble`, and only the unnamed constructor ties that
    // to the configured platform. Built from `createBlePlatform()` instead it
    // would pass every behavioural case and skip the initialiser below, so
    // the plugin would run on its own default queue.
    test('the client the app builds takes the configured platform', () {
      expect(
        code['lib/src/client/client.dart']!,
        matches(RegExp(r'FlipperClient\(\)\s*:[^;]*\b_ble = blePlatform\b')),
        reason:
            '`FlipperClient()` no longer takes `blePlatform`, so nothing on the '
            "app's path runs `_configuredBlePlatform` before the plugin is "
            'touched - and the command queue is whatever universal_ble defaults '
            'to.',
      );
    });

    test('the plugin command queue is pinned, not inherited', () {
      // 3.0.0 changed the default from `global` to `auto`, which is parallel
      // on Apple and Windows. Nothing in this library switches on QueueType,
      // so deleting the line costs no compile error and no test - it just
      // changes what the plugin does with two GATT operations in flight on
      // one link. `ble.dart` says why we are not taking that in a bump.
      // In the initialiser's own body, not anywhere in the file: the
      // setting and the fact that it runs are one assertion only because the
      // statement is where it is. It was a one-line `_serialiseBleCommands()`
      // helper, which took two expectations - one for the queue type, one for
      // the call - because deleting the call left the setting behind, still
      // matching a `contains` over the whole file.
      expect(
        bodyOf(
          code['lib/src/transport/ble/ble.dart']!,
          'BlePlatform _configuredBlePlatform(',
        ),
        contains('QueueType.global'),
        reason:
            'nothing on the way to `blePlatform` pins the command queue any '
            'more, so it is whatever the pinned universal_ble defaults to - '
            '`auto` since 3.0.0, which runs commands in parallel on Apple and '
            'Windows.',
      );
    });
  });
}
