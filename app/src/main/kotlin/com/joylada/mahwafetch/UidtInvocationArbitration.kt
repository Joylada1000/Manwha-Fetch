package com.joylada.mahwafetch

import java.util.concurrent.atomic.AtomicInteger

/** Serializes a queued terminal callback against a synchronous JobService stop. */
internal class UidtInvocationArbitration(
    private val postToMain: (() -> Unit) -> Unit,
    private val onFinished: () -> Unit,
) {
    private val state = AtomicInteger(ACTIVE)

    fun postTerminal() {
        postToMain {
            if (state.compareAndSet(ACTIVE, FINISHED)) onFinished()
        }
    }

    /** Runs stop cleanup once, after closing the completion gate. */
    fun stop(onStopped: () -> Unit): Boolean {
        if (!state.compareAndSet(ACTIVE, STOPPED)) return false
        onStopped()
        return true
    }

    private companion object {
        const val ACTIVE = 0
        const val FINISHED = 1
        const val STOPPED = 2
    }
}

/** Result facts become stop-visible before the coordinator's durable terminal commit can suspend. */
internal class UidtInvocationState(private val cancellation: BatchCancellation) {
    @Volatile var identityValidated = false
        private set
    @Volatile var batchKnownNonterminal = false
        private set
    @Volatile private var recoverableInterruption = false
    @Volatile private var permanentFailure = false

    fun markValidatedActiveBatch() {
        identityValidated = true
        batchKnownNonterminal = true
    }

    fun recordRunnerResult(result: BatchRunResult) {
        when (result) {
            BatchRunResult.Complete -> {
                batchKnownNonterminal = false
                recoverableInterruption = false
                permanentFailure = false
            }
            is BatchRunResult.Failure -> {
                recoverableInterruption = result.kind == BatchFailureKind.RETRYABLE
                permanentFailure = result.kind == BatchFailureKind.PERMANENT
                if (result.recoverable) cancellation.markRecoverableInterruption()
                if (result.kind != BatchFailureKind.RETRYABLE) batchKnownNonterminal = false
            }
        }
    }

    fun markPermanentFailure() {
        permanentFailure = true
    }

    fun markRetryQueryEligible() {
        identityValidated = true
        batchKnownNonterminal = true
        recoverableInterruption = true
        permanentFailure = false
        cancellation.markRecoverableInterruption()
    }

    fun recordCancellation() {
        recoverableInterruption = cancellation.recoverableInterruption
    }

    fun stopAndWantsReschedule(): Boolean {
        val recoverableStop = uidtStopIsRecoverable(
            identityValidated = identityValidated,
            batchKnownNonterminal = batchKnownNonterminal,
            explicitlyCancelled = cancellation.explicitlyCancelled,
            permanentFailure = permanentFailure,
        )
        recoverableInterruption = recoverableStop || cancellation.recoverableInterruption
        if (recoverableStop) cancellation.markRecoverableInterruption()
        cancellation.cancel(explicit = false)
        return shouldRescheduleUidt(
            identityValidated = identityValidated,
            batchKnownNonterminal = batchKnownNonterminal,
            recoverableInterruption = recoverableInterruption,
            explicitlyCancelled = cancellation.explicitlyCancelled,
            permanentFailure = permanentFailure,
        )
    }

    fun wantsReschedule(): Boolean = shouldRescheduleUidt(
        identityValidated = identityValidated,
        batchKnownNonterminal = batchKnownNonterminal,
        recoverableInterruption = recoverableInterruption,
        explicitlyCancelled = cancellation.explicitlyCancelled,
        permanentFailure = permanentFailure,
    )
}
