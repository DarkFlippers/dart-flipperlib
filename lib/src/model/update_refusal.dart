import '../proto/generated/system.pb.dart';
import 'exceptions.dart';

/// Why a Flipper would not stage an update, as the firmware means it.
///
/// Read a code with [fromCode], never through `UpdateResponse_UpdateResultCode`:
/// the two disagree from 7 on. The firmware does not translate its reason
/// into the proto enum, it casts its own `UpdatePrepareResult` to it
/// (`rpc_system.c`), and since flipperzero-firmware#2875 (July 2023) that C
/// enum has two pointer errors where the proto has one. So from 7 on, the
/// proto's name for a number is the firmware's reason for the number above
/// it: 8 is a target mismatch on the Flipper and OutdatedManifestVersion in
/// the proto. The firmware's last reason, 11, is not in the proto at all; the
/// generated decoder files it under the message's unknown fields and reads
/// `code` as OK.
///
/// A firmware built before that change numbers them the proto's way, so from
/// 7 on each of its codes reads here as the reason before the one it meant.
/// Unleashed and upstream `dev` both number them this way as of December
/// 2026, and neither returns 1 or 11 from `update_operation_prepare`: those
/// two are here because the firmware's enum defines them.
enum FlipperUpdateRefusal {
  /// 1: the manifest's name or location is not one the updater accepts.
  manifestPathInvalid,

  /// 2: nothing at the manifest's path.
  manifestNotFound,

  /// 3: the manifest could not be read as one.
  manifestInvalid,

  /// 4: the stage loader the manifest names is not beside it.
  stageMissing,

  /// 5: the stage loader's checksum is not the one the manifest gives.
  stageCorrupted,

  /// 6: the pointer file that tells the updater where the package is could
  /// not be written to the SD card.
  pointerNotWritten,

  /// 7: the pointer file, read back, does not name this package. The firmware
  /// itself suspects a corrupted file system.
  pointerMismatch,

  /// 8: the package is built for another hardware target.
  targetMismatch,

  /// 9: the manifest's format is older than the updater accepts.
  manifestOutdated,

  /// 10: internal storage has less than the 8 KiB free the updater needs, or
  /// its free space could not be read.
  internalStorageFull,

  /// 11, the firmware's own "unknown error", and any number this library does
  /// not know.
  unspecified;

  /// The reason the firmware means by [code].
  static FlipperUpdateRefusal fromCode(int code) => switch (code) {
    1 => manifestPathInvalid,
    2 => manifestNotFound,
    3 => manifestInvalid,
    4 => stageMissing,
    5 => stageCorrupted,
    6 => pointerNotWritten,
    7 => pointerMismatch,
    8 => targetMismatch,
    9 => manifestOutdated,
    10 => internalStorageFull,
    _ => unspecified,
  };
}

/// The Flipper checked an update package and would not stage it.
///
/// The firmware answers a refused `SystemUpdateRequest` with
/// `ERROR_INVALID_PARAMETERS` and puts the reason in `UpdateResponse.code`.
/// Thrown as the plain status, the refusal said only "invalid parameters" and
/// the reason went nowhere. qUnleashed#617.
///
/// Still a [FlipperRpcInvalidParametersException], the type `runUpdate` threw
/// for a refusal before, so a catch written for that keeps matching.
final class FlipperUpdateRefusedException
    extends FlipperRpcInvalidParametersException {
  FlipperUpdateRefusedException._(super.response, this.code)
    : reason = FlipperUpdateRefusal.fromCode(code);

  /// The refusal [e] carries, or null when [e] is not one: another request's
  /// failure, or an update request failed with another status, such as
  /// ERROR_BUSY, before the package was checked.
  static FlipperUpdateRefusedException? from(FlipperRpcException e) {
    final response = e.response;
    if (e is! FlipperRpcInvalidParametersException ||
        !response.hasSystemUpdateResponse()) {
      return null;
    }
    return FlipperUpdateRefusedException._(
      response,
      _wireCode(response.systemUpdateResponse),
    );
  }

  /// The number the firmware sent, kept as sent, for a report to quote.
  final int code;

  final FlipperUpdateRefusal reason;

  @override
  String toString() =>
      'FlipperUpdateRefusedException(${reason.name}, code $code)';
}

/// The code as it was on the wire, including one the generated enum does not
/// list and so kept among the unknown fields instead of in `code`.
int _wireCode(UpdateResponse response) {
  if (response.hasCode()) return response.code.value;
  final unknown = response.unknownFields.getField(1)?.varints;
  return unknown == null || unknown.isEmpty ? 0 : unknown.last.toInt();
}
