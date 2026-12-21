import 'batch_cancellation.dart';
import 'batch_model.dart';
import 'download_queue.dart';
import 'failures.dart';
import 'scheduling.dart';
import 'uidt_state.dart';

enum WorkOutcome { success, retry, failure }

/// Entry points for the two Android schedulers.
class SchedulerAdapters {
  SchedulerAdapters(this._queue, this._gate, [this._onWaiting]);

  final DownloadQueue _queue;

  /// Limits how many series transfer at once; the rest wait inside their jobs.
  final Gate _gate;
  final Future<void> Function(int slot, String batchId)? _onWaiting;

  Future<void> _takeTurn(int slot, String batchId, BatchCancellation cancellation) async {
    if (_gate.full) await _onWaiting?.call(slot, batchId);
    await _gate.enter(cancellation);
  }

  /// One WorkManager attempt.
  Future<WorkOutcome> runWork(int slot, String batchId, String identity) async {
    final coordinator = _queue.slots[slot].coordinator;
    WorkOutcome onError(Object failure) =>
        batchFailureKind(failure) == BatchFailureKind.retryable ? WorkOutcome.retry : WorkOutcome.failure;
    final BatchManifest? manifest;
    try {
      manifest = await coordinator.enterAdapter(SchedulerBranch.workManager, batchId, identity);
    } on BatchAdapterRetryException {
      return WorkOutcome.retry;
    } catch (failure) {
      return onError(failure);
    }
    if (manifest == null || manifest.state == BatchState.failed) return WorkOutcome.failure;

    final cancellation = BatchExecutionRegistry.signal(batchId);
    try {
      await _takeTurn(slot, batchId, cancellation);
      try {
        return switch (await coordinator.runAcceptedBatch(manifest, cancellation)) {
          BatchRunComplete() => WorkOutcome.success,
          BatchRunFailure(:final recoverable) => recoverable ? WorkOutcome.retry : WorkOutcome.failure,
        };
      } finally {
        _gate.leave();
      }
    } on BatchCancelledException {
      return cancellation.explicitlyCancelled ? WorkOutcome.failure : WorkOutcome.retry;
    } catch (failure) {
      return onError(failure);
    } finally {
      BatchExecutionRegistry.clear(batchId, cancellation);
    }
  }

  /// One user-initiated data transfer job. Returns whether to reschedule it.
  Future<bool> runJob(int slot, String batchId, String? identity, {void Function(bool)? onRescheduleIfStopped}) async {
    final coordinator = _queue.slots[slot].coordinator;
    final cancellation = BatchExecutionRegistry.signal(batchId);
    final state = UidtInvocationState(cancellation, onChanged: onRescheduleIfStopped);
    try {
      if (batchId.isEmpty || identity == null) {
        state.markPermanentFailure();
      } else {
        final manifest = await coordinator.enterAdapter(
          SchedulerBranch.uidt,
          batchId,
          identity,
          onRetryQueryEligibility: state.markRetryQueryEligible,
        );
        if (manifest != null && !manifest.state.isTerminal) {
          state.markValidatedActiveBatch();
          await _takeTurn(slot, batchId, cancellation);
          try {
            await coordinator.runAcceptedBatch(manifest, cancellation, onRunnerResult: state.recordRunnerResult);
          } finally {
            _gate.leave();
          }
        } else {
          state.markPermanentFailure();
        }
      }
    } on BatchAdapterRetryException {
      // The durable reservation remains; this job asks the platform for backoff.
      state.markRetryQueryEligible();
    } on BatchCancelledException {
      state.recordCancellation();
    } catch (failure) {
      final result = BatchRunFailure(failureMessage(failure) ?? 'UIDT batch failed.', batchFailureKind(failure));
      state.recordRunnerResult(result);
      if (state.identityValidated) {
        try {
          await coordinator.finishBatch(batchId, result);
        } catch (_) {
          // Reconciliation resolves the batch on the next launch.
        }
      }
    } finally {
      BatchExecutionRegistry.clear(batchId, cancellation);
    }
    return state.wantsReschedule;
  }

  /// The system stopped the work; it may be resumed later.
  void stop(String batchId) => BatchExecutionRegistry.signal(batchId).cancel(explicit: false);

  Future<void> cancel(String batchId) async {
    await _queue.cancel(batchId);
  }
}
