package com.joylada.mahwafetch

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

class UidtLifecyclePolicyTest {
    @Test
    fun stopWinsAgainstQueuedTerminalAndCancelsOnlyOnce() {
        val queue = mutableListOf<() -> Unit>()
        val finished = AtomicInteger()
        val cancelled = AtomicInteger()
        val gate = UidtInvocationArbitration({ block -> queue.add(block) }) { finished.incrementAndGet() }

        gate.postTerminal()
        assertTrue(gate.stop { cancelled.incrementAndGet() })
        assertFalse(gate.stop { cancelled.incrementAndGet() })
        queue.single().invoke()

        assertTrue(finished.get() == 0)
        assertTrue(cancelled.get() == 1)
    }

    @Test
    fun terminalRunnableWinsAndStopDoesNotCancel() {
        val queue = mutableListOf<() -> Unit>()
        val finished = AtomicInteger()
        val cancelled = AtomicInteger()
        val gate = UidtInvocationArbitration({ block -> queue.add(block) }) { finished.incrementAndGet() }

        gate.postTerminal()
        queue.single().invoke()

        assertFalse(gate.stop { cancelled.incrementAndGet() })
        assertTrue(finished.get() == 1)
        assertTrue(cancelled.get() == 0)
    }

    @Test
    fun stopReturnsWhileCancellationIoCallbackIsBlocked() {
        val callbackStarted = CountDownLatch(1)
        val releaseCallback = CountDownLatch(1)
        val stopReturned = CountDownLatch(1)
        val cancellation = BatchCancellation()
        cancellation.onCancel {
            callbackStarted.countDown()
            releaseCallback.await()
        }
        val gate = UidtInvocationArbitration({ it() }) {}

        Thread {
            gate.stop { cancellation.cancel(explicit = false) }
            stopReturned.countDown()
        }.start()

        assertTrue(callbackStarted.await(1, TimeUnit.SECONDS))
        assertTrue("stop waited on cancellation callback", stopReturned.await(1, TimeUnit.SECONDS))
        releaseCallback.countDown()
    }

    @Test
    fun terminalRunnerResultClosesStopRescheduleGateBeforeDurableCommitSuspends() {
        listOf(BatchRunResult.Complete, BatchRunResult.Failure("permanent", recoverable = false)).forEach { result ->
            val cancellation = BatchCancellation()
            val state = UidtInvocationState(cancellation).apply { markValidatedActiveBatch() }
            val finishEntered = CountDownLatch(1)
            val releaseFinish = CountDownLatch(1)
            val worker = Thread {
                state.recordRunnerResult(result)
                finishEntered.countDown()
                releaseFinish.await()
            }.apply { start() }

            assertTrue(finishEntered.await(1, TimeUnit.SECONDS))
            assertFalse(state.stopAndWantsReschedule())
            releaseFinish.countDown()
            worker.join(1000)
            assertFalse(worker.isAlive)
        }
    }

    @Test
    fun queuedRecoverableCompletionRechecksExplicitCancelBeforeJobFinished() {
        val batchId = "queued-recoverable"
        val cancellation = BatchExecutionRegistry.signal(batchId)
        val state = UidtInvocationState(cancellation).apply {
            markValidatedActiveBatch()
            recordRunnerResult(BatchRunResult.Failure("temporary", recoverable = true))
        }
        val queue = mutableListOf<() -> Unit>()
        var finishedWith: Boolean? = null
        val gate = UidtInvocationArbitration({ queue.add(it) }) {
            finishedWith = state.wantsReschedule()
        }

        gate.postTerminal()
        BatchExecutionRegistry.requestExplicitCancel(batchId)
        queue.single().invoke()

        assertFalse(finishedWith!!)
        assertTrue(cancellation.explicitlyCancelled)
        BatchExecutionRegistry.clear(batchId, cancellation)

        val stopBatchId = "queued-recoverable-stop"
        val stopCancellation = BatchExecutionRegistry.signal(stopBatchId)
        val stopState = UidtInvocationState(stopCancellation).apply {
            markValidatedActiveBatch()
            recordRunnerResult(BatchRunResult.Failure("temporary", recoverable = true))
        }
        val stopQueue = mutableListOf<() -> Unit>()
        var stopFinished = false
        val stopGate = UidtInvocationArbitration({ stopQueue.add(it) }) { stopFinished = true }
        stopGate.postTerminal()
        BatchExecutionRegistry.requestExplicitCancel(stopBatchId)
        var stopWantsReschedule = true

        assertTrue(stopGate.stop { stopWantsReschedule = stopState.stopAndWantsReschedule() })
        stopQueue.single().invoke()
        assertFalse(stopWantsReschedule)
        assertFalse(stopFinished)
        BatchExecutionRegistry.clear(stopBatchId, stopCancellation)
    }

    @Test
    fun systemStopIsRecoverableOnlyForValidatedActiveNonterminalWork() {
        assertTrue(uidtStopIsRecoverable(true, true, false, false))
        assertFalse(uidtStopIsRecoverable(false, true, false, false))
        assertFalse(uidtStopIsRecoverable(true, false, false, false))
        assertFalse(uidtStopIsRecoverable(true, true, true, false))
        assertFalse(uidtStopIsRecoverable(true, true, false, true))
    }

    @Test
    fun rescheduleRequiresRecoverableValidatedNonterminalWorkAndNoExplicitCancel() {
        assertTrue(shouldRescheduleUidt(true, true, true, false, false))
        assertFalse(shouldRescheduleUidt(true, true, false, false, false))
        assertFalse(shouldRescheduleUidt(false, true, true, false, false))
        assertFalse(shouldRescheduleUidt(true, false, true, false, false))
        assertFalse(shouldRescheduleUidt(true, true, true, true, false))
        assertFalse(shouldRescheduleUidt(true, true, true, false, true))
    }
}
