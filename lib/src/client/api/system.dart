import 'dart:async';

import '../../../protobuf.dart';
import '../../common/log.dart';
import '../../model/device.dart';
import '../../model/enums.dart';
import '../../model/exceptions.dart';
import '../../model/update_refusal.dart';
import '../client.dart';

extension FlipperSystemApi on FlipperClient {
  Future<FlipperRpcBatch<PingResponse>> ping(
    PingRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.rightNow,
  }) {
    return callRpc(
      Main(systemPingRequest: request),
      (frame) =>
          frame.hasSystemPingResponse() ? frame.systemPingResponse : null,
      timeout: timeout,
      priority: priority,
    );
  }

  Future<FlipperRpcBatch<ProtobufVersionResponse>> protobufVersion({
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.foreground,
  }) {
    return callRpc(
      Main(systemProtobufVersionRequest: ProtobufVersionRequest()),
      (frame) => frame.hasSystemProtobufVersionResponse()
          ? frame.systemProtobufVersionResponse
          : null,
      timeout: timeout,
      priority: priority,
    );
  }

  Future<FlipperRpcBatch<DeviceInfoResponse>> deviceInfo({
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.foreground,
  }) {
    return callRpc(
      Main(systemDeviceInfoRequest: DeviceInfoRequest()),
      (frame) => frame.hasSystemDeviceInfoResponse()
          ? frame.systemDeviceInfoResponse
          : null,
      timeout: timeout,
      priority: priority,
    );
  }

  Future<FlipperRpcBatch<PowerInfoResponse>> powerInfo({
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.background,
  }) {
    return callRpc(
      Main(systemPowerInfoRequest: PowerInfoRequest()),
      (frame) => frame.hasSystemPowerInfoResponse()
          ? frame.systemPowerInfoResponse
          : null,
      timeout: timeout,
      priority: priority,
    );
  }

  Future<FlipperRpcBatch<GetDateTimeResponse>> getDateTime({
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.foreground,
  }) {
    return callRpc(
      Main(systemGetDatetimeRequest: GetDateTimeRequest()),
      (frame) => frame.hasSystemGetDatetimeResponse()
          ? frame.systemGetDatetimeResponse
          : null,
      timeout: timeout,
      priority: priority,
    );
  }

  Future<List<Main>> setDateTime(
    SetDateTimeRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
  }) {
    return callRpcFrames(
      Main(systemSetDatetimeRequest: request),
      timeout: timeout,
      priority: priority,
    );
  }

  Future<List<Main>> update(
    UpdateRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
  }) {
    return callRpcFrames(
      Main(systemUpdateRequest: request),
      timeout: timeout,
      priority: priority,
    );
  }

  Future<List<Main>> factoryReset(
    FactoryResetRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
  }) {
    return callRpcFrames(
      Main(systemFactoryResetRequest: request),
      timeout: timeout,
      priority: priority,
    );
  }

  /// Asks the Flipper to reboot, then lets the link go.
  ///
  /// Deliberately fire-and-forget: a Flipper that obeys stops answering
  /// mid-request, so awaiting the reply means waiting out the timeout on
  /// every successful reboot. The disconnect follows either way.
  ///
  /// The cost is that a *refused* reboot looks the same as an obeyed one from
  /// outside - firmware answers ERROR_APP_SYSTEM_LOCKED while an app is
  /// running, or ERROR_BUSY, and the caller still sees its link go away. This
  /// line is the only record that the device did not reboot; nothing above
  /// can report it without changing this method's shape. qUnleashed#120.
  ///
  /// It goes out between two pieces of a file being uploaded, because the
  /// Flipper reboots at once whatever it is writing. The link is kept until it
  /// has gone out: behind that upload it used to be dropped with the link, and
  /// the Flipper never rebooted. qUnleashed#751.
  Future<void> reboot(RebootRequest request) async {
    final sent = Completer<void>();
    void settle() {
      if (!sent.isCompleted) sent.complete();
    }

    // Bound now: another Flipper may be the active one by the time the
    // request has gone out.
    final session = bindCurrentSession();
    unawaited(
      callRpcFrames(
            Main(systemRebootRequest: request),
            timeout: const Duration(seconds: 5),
            priority: FlipperRequestPriority.rightNow,
            interleavable: true,
            onSent: () {
              settle();
              session.markDeviceLeaving(true);
            },
          )
          .catchError((Object e) {
            // One that refused stays, and its RPC session has to be ended. No
            // answer at all is what a restart looks like.
            if (e is FlipperRpcException) session.markDeviceLeaving(false);
            Log.warn('[System] reboot was not accepted: $e');
            return <Main>[];
          })
          .whenComplete(settle),
    );
    await sent.future;
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await disconnect();
  }

  /// Has the Flipper stage the package at [request]'s manifest, then reboots
  /// it into the updater and lets the link go.
  ///
  /// Throws [FlipperUpdateRefusedException] when the Flipper checks the
  /// package and will not stage it, and then asks for no reboot.
  Future<void> runUpdate(UpdateRequest request) async {
    await update(request);
    await reboot(RebootRequest(mode: RebootRequest_RebootMode.UPDATE));
  }

  Future<List<Main>> playAudiovisualAlert(
    PlayAudiovisualAlertRequest request, {
    Duration timeout = const Duration(seconds: 8),
    FlipperRequestPriority priority = FlipperRequestPriority.unattended,
  }) {
    return callRpcFrames(
      Main(systemPlayAudiovisualAlertRequest: request),
      timeout: timeout,
      priority: priority,
    );
  }
}
