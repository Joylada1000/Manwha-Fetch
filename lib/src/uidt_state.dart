import 'batch_cancellation.dart';
import 'batch_model.dart';
import 'scheduling.dart';

/// Facts that decide whether a stopped user-initiated job should be rescheduled.
///
/// Android demands the answer synchronously, so every change is pushed to the
/// native service through [onChanged] before it is needed.
class UidtInvocationState {
  UidtInvocationState(this._cancellation, {void Function(bool rescheduleIfStopped)? onChanged})
    : _onChanged = onChanged ?? ((_) {});

  final BatchCancellation _cancellation;
  final void Function(bool) _onChanged;
  var _identityValidated = false;
  var _knownNonterminal = false;
  var _recoverableInterruption = false;
  var _permanentFailure = false;

  bool get identityValidated => _identityValidated;

  /// Whether a system stop right now would be recoverable.
  bool get rescheduleIfStopped =>
      _identityValidated && _knownNonterminal && !_cancellation.explicitlyCancelled && !_permanentFailure;

  bool get wantsReschedule => rescheduleIfStopped && _recoverableInterruption;

  void markValidatedActiveBatch() {
    _identityValidated = true;
    _knownNonterminal = true;
    _changed();
  }

  void recordRunnerResult(BatchRunResult result) {
    switch (result) {
      case BatchRunComplete():
        _knownNonterminal = false;
        _recoverableInterruption = false;
        _permanentFailure = false;
      case BatchRunFailure(:final kind):
        _recoverableInterruption = kind == BatchFailureKind.retryable;
        _permanentFailure = kind == BatchFailureKind.permanent;
        if (result.recoverable) _cancellation.markRecoverableInterruption();
        if (kind != BatchFailureKind.retryable) _knownNonterminal = false;
    }
    _changed();
  }

  void markPermanentFailure() {
    _permanentFailure = true;
    _changed();
  }

  void markRetryQueryEligible() {
    _identityValidated = true;
    _knownNonterminal = true;
    _recoverableInterruption = true;
    _permanentFailure = false;
    _cancellation.markRecoverableInterruption();
    _changed();
  }

  void recordCancellation() => _recoverableInterruption = _cancellation.recoverableInterruption;

  void _changed() => _onChanged(rescheduleIfStopped);
}
