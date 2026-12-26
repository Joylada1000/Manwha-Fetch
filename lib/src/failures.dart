/// Failure types shared by the download engine. Their class decides whether a
/// batch may retry; see `batchFailureKind` in `batch_model.dart`.
library;

/// Transport, storage or provider trouble. Retryable unless a subclass says otherwise.
class IoFailure implements Exception {
  const IoFailure(this.message, [this.cause]);

  final String message;
  final Object? cause;

  @override
  String toString() => message;
}

/// Retrying cannot help: rejected URL, refused access, corrupt page.
class PermanentBatchFailure extends IoFailure {
  const PermanentBatchFailure(super.message, [super.cause]);
}

class FatalFetchException extends IoFailure {
  const FatalFetchException(super.message, [super.cause]);
}

/// The user (or system) revoked access to the destination folder.
class FolderAccessException extends IoFailure {
  const FolderAccessException(super.message, [super.cause]);
}

class ParseException implements Exception {
  const ParseException(this.message, [this.cause]);

  final String message;
  final Object? cause;

  @override
  String toString() => message;
}

class BatchCancelledException implements Exception {
  const BatchCancelledException(this.message, [this.cause]);

  final String message;
  final Object? cause;

  @override
  String toString() => message;
}

/// Human-readable message for any thrown object, or null when it has none.
String? failureMessage(Object failure) {
  final message = switch (failure) {
    IoFailure(:final message) => message,
    ParseException(:final message) => message,
    BatchCancelledException(:final message) => message,
    StateError(:final message) => message,
    ArgumentError(:final message) => message?.toString(),
    FormatException(:final message) => message,
    _ => failure.toString(),
  };
  return message == null || message.trim().isEmpty ? null : message;
}

/// Throws [StateError] when an invariant does not hold.
void check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

/// Throws [ArgumentError] when a caller-supplied value is invalid.
void require(bool condition, String message) {
  if (!condition) throw ArgumentError(message);
}
