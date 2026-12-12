import '../proto/generated/system.pb.dart';
import 'exceptions.dart';

/// Why a Flipper would not stage an update, as the firmware means it.
///
/// The firmware does not translate its reason into the proto enum, it casts
/// its own `UpdatePrepareResult` to it (`rpc_system.c`), so the numbers are
/// the firmware's; `UpdateResponse_UpdateResultCode` agrees with them since
/// DarkFlippers/flipperzero-protobuf#2.
///
/// A firmware built before July 2023 had one pointer error where there are
/// now two, so from 7 on each of its codes reads here as the reason before
/// the one it meant.
/// Unleashed and upstream `dev` both number them as this enum does, as of
/// December 2026, and neither returns 1 or 11 from `update_operation_prepare`:
/// those two are here because the firmware's enum defines them.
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
/// Built by `exceptionFromResponse` for that status beside an update response,
/// so whoever sent the request - `runUpdate`, `update`, a raw call - gets it.
/// Still a [FlipperRpcInvalidParametersException], the type a refusal was
/// before, so a catch written for that keeps matching.
final class FlipperUpdateRefusedException
    extends FlipperRpcInvalidParametersException {
  FlipperUpdateRefusedException(super.response)
    : assert(response.hasSystemUpdateResponse(), 'not an update answer'),
      code = _wireCode(response.systemUpdateResponse);

  /// The number the firmware sent, kept as sent, for a report to quote; 0
  /// when the answer carried none, which reads as [FlipperUpdateRefusal.unspecified].
  final int code;

  FlipperUpdateRefusal get reason => FlipperUpdateRefusal.fromCode(code);

  @override
  String toString() =>
      'FlipperUpdateRefusedException(${reason.name}, code $code)';
}

/// The code as it was on the wire, including one newer than this library's
/// proto, which the generated decoder keeps among the unknown fields and
/// reads `code` as OK.
int _wireCode(UpdateResponse response) {
  if (response.hasCode()) return response.code.value;
  final unknown = response.unknownFields.getField(1)?.varints;
  return unknown == null || unknown.isEmpty ? 0 : unknown.last.toInt();
}
