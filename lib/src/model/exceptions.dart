import 'dart:async' show TimeoutException;

import '../proto/generated/flipper.pb.dart';
import 'update_refusal.dart';

class FlipperUnsupportedModeError extends StateError {
  FlipperUnsupportedModeError(super.message);
}

/// The session is held by an open CLI channel: RPC cannot be switched to until
/// the channel closes.
class FlipperCliBusyError extends StateError {
  FlipperCliBusyError() : super('RPC switch blocked: CLI session is active');
}

/// A request that ran out of time before any of it was sent, because it waited
/// behind others: a file being uploaded holds the link for as long as it takes.
///
/// The Flipper has not seen it, so this says nothing about whether the Flipper
/// answers, and the request can be made again without doing anything twice.
class FlipperUnsentTimeoutException extends TimeoutException {
  FlipperUnsentTimeoutException(String super.message);
}

/// Thrown by storageWriteChunked when the caller cancels the upload.
///
/// A cancel before the first frame sends nothing, and the file the upload
/// would have replaced is left whole. A cancel while the upload is moving
/// closes the firmware's write stream cleanly with an empty final frame and
/// deletes the partial file (best effort). A cancel while the upload waits for
/// a link that dropped, or one already made when an attempt failed, sends and
/// deletes nothing more: whether any of the file reached the Flipper cannot be
/// known, and when frames had been handed to the link a warning in the log
/// says a partial file may be left.
class FlipperWriteCancelledException extends FlipperCancelledException {
  FlipperWriteCancelledException(super.path);

  @override
  String toString() => 'Write cancelled: $path';
}

/// A chunked transfer the caller asked to stop.
///
/// A base over the two so a caller driving both from one flag can catch them
/// together: the companion app's MIFARE recovery does exactly that, and two
/// clauses that have to stay in sync is how one of them gets forgotten. Two
/// cases and a shared field, not a sealed failure hierarchy - ADR 0008 rejects
/// those and this is not one.
abstract class FlipperCancelledException implements Exception {
  final String path;

  FlipperCancelledException(this.path);
}

/// Thrown by storageReadChunked when the caller cancels the download.
///
/// Unlike the write, nothing is left half-done on the device - a read changes
/// nothing there. What it does leave is the window in flight: a request once
/// sent is answered to its end, so it stays registered and its frames keep
/// arriving. The caller is freed at the frame where it asked, which is the
/// point; [drained] is for a caller that wants to know when the link is quiet
/// again. A cancel seen while the read waits for a link that dropped has no
/// window in flight, and its [drained] is already complete.
class FlipperReadCancelledException extends FlipperCancelledException {
  FlipperReadCancelledException(super.path, {Future<void>? drained})
    : drained = drained ?? Future<void>.value();

  /// Completes once the window that was in flight at the cancel has arrived
  /// in full, or failed. Never rejects.
  final Future<void> drained;

  @override
  String toString() => 'Read cancelled: $path';
}

class FlipperRpcException implements Exception {
  final CommandStatus status;
  final int statusValue;
  final String statusName;
  final Main response;

  FlipperRpcException(this.response)
    : status = response.commandStatus,
      statusValue = response.commandStatus.value,
      statusName = response.commandStatus.name;

  @override
  String toString() => 'FlipperRpcException($statusName=$statusValue)';
}

class FlipperRpcGeneralException extends FlipperRpcException {
  FlipperRpcGeneralException(super.response);
}

class FlipperRpcDecodeException extends FlipperRpcException {
  FlipperRpcDecodeException(super.response);
}

class FlipperRpcNotImplementedException extends FlipperRpcException {
  FlipperRpcNotImplementedException(super.response);
}

class FlipperRpcBusyException extends FlipperRpcException {
  FlipperRpcBusyException(super.response);
}

class FlipperRpcContinuousCommandInterruptedException
    extends FlipperRpcException {
  FlipperRpcContinuousCommandInterruptedException(super.response);
}

class FlipperRpcInvalidParametersException extends FlipperRpcException {
  FlipperRpcInvalidParametersException(super.response);
}

class FlipperRpcStorageNotReadyException extends FlipperRpcException {
  FlipperRpcStorageNotReadyException(super.response);
}

class FlipperRpcStorageExistException extends FlipperRpcException {
  FlipperRpcStorageExistException(super.response);
}

class FlipperRpcStorageNotExistException extends FlipperRpcException {
  FlipperRpcStorageNotExistException(super.response);
}

class FlipperRpcStorageInvalidParameterException extends FlipperRpcException {
  FlipperRpcStorageInvalidParameterException(super.response);
}

class FlipperRpcStorageDeniedException extends FlipperRpcException {
  FlipperRpcStorageDeniedException(super.response);
}

class FlipperRpcStorageInvalidNameException extends FlipperRpcException {
  FlipperRpcStorageInvalidNameException(super.response);
}

class FlipperRpcStorageInternalException extends FlipperRpcException {
  FlipperRpcStorageInternalException(super.response);
}

class FlipperRpcStorageNotImplementedException extends FlipperRpcException {
  FlipperRpcStorageNotImplementedException(super.response);
}

class FlipperRpcStorageAlreadyOpenException extends FlipperRpcException {
  FlipperRpcStorageAlreadyOpenException(super.response);
}

class FlipperRpcStorageDirNotEmptyException extends FlipperRpcException {
  FlipperRpcStorageDirNotEmptyException(super.response);
}

class FlipperRpcAppCantStartException extends FlipperRpcException {
  FlipperRpcAppCantStartException(super.response);
}

class FlipperRpcAppSystemLockedException extends FlipperRpcException {
  FlipperRpcAppSystemLockedException(super.response);
}

class FlipperRpcAppNotRunningException extends FlipperRpcException {
  FlipperRpcAppNotRunningException(super.response);
}

class FlipperRpcAppCmdErrorException extends FlipperRpcException {
  FlipperRpcAppCmdErrorException(super.response);
}

class FlipperRpcVirtualDisplayAlreadyStartedException
    extends FlipperRpcException {
  FlipperRpcVirtualDisplayAlreadyStartedException(super.response);
}

class FlipperRpcVirtualDisplayNotStartedException extends FlipperRpcException {
  FlipperRpcVirtualDisplayNotStartedException(super.response);
}

class FlipperRpcGpioModeIncorrectException extends FlipperRpcException {
  FlipperRpcGpioModeIncorrectException(super.response);
}

class FlipperRpcGpioUnknownPinModeException extends FlipperRpcException {
  FlipperRpcGpioUnknownPinModeException(super.response);
}

FlipperRpcException? exceptionFromResponse(Main response) {
  final status = response.commandStatus;
  if (status == CommandStatus.OK) return null;
  if (status == CommandStatus.ERROR_DECODE) {
    return FlipperRpcDecodeException(response);
  }
  if (status == CommandStatus.ERROR_NOT_IMPLEMENTED) {
    return FlipperRpcNotImplementedException(response);
  }
  if (status == CommandStatus.ERROR_BUSY) {
    return FlipperRpcBusyException(response);
  }
  if (status == CommandStatus.ERROR_CONTINUOUS_COMMAND_INTERRUPTED) {
    return FlipperRpcContinuousCommandInterruptedException(response);
  }
  if (status == CommandStatus.ERROR_INVALID_PARAMETERS) {
    return response.hasSystemUpdateResponse()
        ? FlipperUpdateRefusedException(response)
        : FlipperRpcInvalidParametersException(response);
  }
  if (status == CommandStatus.ERROR_STORAGE_NOT_READY) {
    return FlipperRpcStorageNotReadyException(response);
  }
  if (status == CommandStatus.ERROR_STORAGE_EXIST) {
    return FlipperRpcStorageExistException(response);
  }
  if (status == CommandStatus.ERROR_STORAGE_NOT_EXIST) {
    return FlipperRpcStorageNotExistException(response);
  }
  if (status == CommandStatus.ERROR_STORAGE_INVALID_PARAMETER) {
    return FlipperRpcStorageInvalidParameterException(response);
  }
  if (status == CommandStatus.ERROR_STORAGE_DENIED) {
    return FlipperRpcStorageDeniedException(response);
  }
  if (status == CommandStatus.ERROR_STORAGE_INVALID_NAME) {
    return FlipperRpcStorageInvalidNameException(response);
  }
  if (status == CommandStatus.ERROR_STORAGE_INTERNAL) {
    return FlipperRpcStorageInternalException(response);
  }
  if (status == CommandStatus.ERROR_STORAGE_NOT_IMPLEMENTED) {
    return FlipperRpcStorageNotImplementedException(response);
  }
  if (status == CommandStatus.ERROR_STORAGE_ALREADY_OPEN) {
    return FlipperRpcStorageAlreadyOpenException(response);
  }
  if (status == CommandStatus.ERROR_STORAGE_DIR_NOT_EMPTY) {
    return FlipperRpcStorageDirNotEmptyException(response);
  }
  if (status == CommandStatus.ERROR_APP_CANT_START) {
    return FlipperRpcAppCantStartException(response);
  }
  if (status == CommandStatus.ERROR_APP_SYSTEM_LOCKED) {
    return FlipperRpcAppSystemLockedException(response);
  }
  if (status == CommandStatus.ERROR_APP_NOT_RUNNING) {
    return FlipperRpcAppNotRunningException(response);
  }
  if (status == CommandStatus.ERROR_APP_CMD_ERROR) {
    return FlipperRpcAppCmdErrorException(response);
  }
  if (status == CommandStatus.ERROR_VIRTUAL_DISPLAY_ALREADY_STARTED) {
    return FlipperRpcVirtualDisplayAlreadyStartedException(response);
  }
  if (status == CommandStatus.ERROR_VIRTUAL_DISPLAY_NOT_STARTED) {
    return FlipperRpcVirtualDisplayNotStartedException(response);
  }
  if (status == CommandStatus.ERROR_GPIO_MODE_INCORRECT) {
    return FlipperRpcGpioModeIncorrectException(response);
  }
  if (status == CommandStatus.ERROR_GPIO_UNKNOWN_PIN_MODE) {
    return FlipperRpcGpioUnknownPinModeException(response);
  }
  return FlipperRpcGeneralException(response);
}
