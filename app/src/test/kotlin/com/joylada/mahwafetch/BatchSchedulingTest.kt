package com.joylada.mahwafetch

import java.io.File
import java.io.FileDescriptor
import java.nio.file.Files
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardCopyOption.REPLACE_EXISTING
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class BatchSchedulingTest {
    @Rule @JvmField val temporaryFolder = TemporaryFolder()

    @Test
    fun childCancellationIsLocalAndSettlingUnregistersParentCallback() {
        val parent = BatchCancellation()
        val child = parent.child()
        val sibling = parent.child()
        assertEquals(2, registeredCancelCallbacks(parent))

        child.cancel(explicit = false)
        assertTrue(child.cancelled)
        assertFalse(parent.cancelled)
        assertFalse(sibling.cancelled)
        assertEquals(1, registeredCancelCallbacks(parent))

        sibling.settle()
        assertEquals(0, registeredCancelCallbacks(parent))
    }

    @Test
    fun parentCancellationIsVisibleBeforeAndAfterChildRegistration() {
        val alreadyCancelled = BatchCancellation().apply { cancel(explicit = false) }
        val lateChild = alreadyCancelled.child()
        assertTrue(lateChild.cancelled)

        val parent = BatchCancellation()
        val child = parent.child()
        val callbackRan = CountDownLatch(1)
        child.onCancel { callbackRan.countDown() }
        parent.cancel(explicit = true)
        assertTrue("child must observe parent synchronously", child.cancelled)
        assertTrue("child cancellation callback did not run", callbackRan.await(2, TimeUnit.SECONDS))
        assertTrue(child.explicitlyCancelled)
        assertEquals(0, registeredCancelCallbacks(parent))
    }

    @Test
    fun parentRecoverableInterruptionIsVisibleToChild() {
        val parent = BatchCancellation()
        val child = parent.child()
        parent.markRecoverableInterruption()
        assertTrue(child.recoverableInterruption)
    }

    private fun registeredCancelCallbacks(cancellation: BatchCancellation): Int {
        val field = BatchCancellation::class.java.getDeclaredField("cancelCallbacks").apply { isAccessible = true }
        return synchronized(cancellation) { (field.get(cancellation) as Map<*, *>).size }
    }

    @Test
    fun manifestRoundTripsAndReplacesAtomically() {
        val store = newStore()
        val first = manifest("one").copy(chapters = listOf(BatchChapterRecord(
            "Chapter 1", "https://up-manga.com/c1", "1",
            state = ChapterRunState.PACKAGING,
            workDirectory = "/private/work/chapter-1",
            packagePath = "/private/work/chapter-1.cbz",
            publicationStateJson = completePublication().encode(),
            publishedUri = "content://destination/document/1",
            publishedName = "001 - Chapter 1.cbz",
            publishedLength = 1L,
            publishedSha256 = "a".repeat(64),
            pagesCompleted = 3,
            totalPages = 6,
        )), chapterConcurrency = 4)
        val updated = first.copy(state = BatchState.SCHEDULED, scheduleAttempts = 2)

        store.save(first)
        store.save(updated)

        assertEquals(updated, store.read("one"))
        assertEquals(listOf(updated), store.readAll())
        assertFalse(File(temporaryFolder.root, "batches/one/manifest.json.tmp").exists())
    }

    @Test
    fun schemasOneThroughFiveMigrateWithSingleChapterConcurrency() {
        (1..5).forEach { schema ->
            val store = newStore("legacy-$schema")
            val source = manifest("legacy-$schema")
            store.save(source)
            val file = File(temporaryFolder.root, "legacy-$schema/legacy-$schema/manifest.json")
            file.writeText(file.readText()
                .replace("\"schemaVersion\":8", "\"schemaVersion\":$schema")
                .replace(",\"chapterConcurrency\":2", ""))

            val migrated = store.read("legacy-$schema")
            assertEquals(8, migrated?.schemaVersion)
            assertEquals(1, migrated?.chapterConcurrency)
        }
    }

    @Test
    fun schemaSixConcurrencyMigratesAndSchemaSevenRequiresValidConcurrency() {
        val validStore = newStore("schema-six-valid")
        val valid = manifest("schema-six-valid").copy(chapterConcurrency = 4)
        validStore.save(valid)
        val file = File(temporaryFolder.root, "schema-six-valid/schema-six-valid/manifest.json")
        file.writeText(file.readText().replace("\"schemaVersion\":8", "\"schemaVersion\":6"))
        assertEquals(4, validStore.read("schema-six-valid")?.chapterConcurrency)

        listOf("missing", "null", "\"2\"", "2.5", "0", "5", "\"bad\"").forEachIndexed { index, invalidValue ->
            val id = "schema-six-invalid-$index"
            val store = newStore(id)
            store.save(manifest(id))
            val manifestFile = File(temporaryFolder.root, "$id/$id/manifest.json")
            val json = manifestFile.readText()
            manifestFile.writeText(when (invalidValue) {
                "missing" -> json.replace(",\"chapterConcurrency\":2", "")
                "null" -> json.replace("\"chapterConcurrency\":2", "\"chapterConcurrency\":null")
                else -> json.replace("\"chapterConcurrency\":2", "\"chapterConcurrency\":$invalidValue")
            })

            assertTrue("$invalidValue should fail with IOException", runCatching { store.read(id) }
                .exceptionOrNull() is java.io.IOException)
        }
    }

    @Test
    fun schemaSixFailedAndCancelledRecordsGetSafeFailureKindsWithoutParsingErrors() {
        val id = "schema-six-failures"
        val store = newStore(id)
        store.save(manifest(id).copy(chapters = listOf(
            BatchChapterRecord("failed", "url1", null, ChapterRunState.FAILED, error = "access revoked"),
            BatchChapterRecord("cancelled", "url2", null, ChapterRunState.CANCELLED, error = "network error"),
            BatchChapterRecord("queued", "url3", null),
        )))
        val file = File(temporaryFolder.root, "$id/$id/manifest.json")
        file.writeText(file.readText().replace("\"schemaVersion\":8", "\"schemaVersion\":6")
            .replace(Regex(",\\\"failureKind\\\":(?:null|\\\"[A-Z_]+\\\")"), ""))

        val chapters = store.read(id)!!.chapters
        assertEquals(BatchFailureKind.RETRYABLE, chapters[0].failureKind)
        assertEquals(BatchFailureKind.CANCELLED, chapters[1].failureKind)
        assertEquals(null, chapters[2].failureKind)
    }

    @Test
    fun coordinatorRejectsConcurrencyOutsideSupportedRange() = runBlocking {
        val coordinator = coordinator(newStore(), FakeBackend(34))
        listOf(0, 5).forEach { value ->
            assertTrue(runCatching { coordinator.startBatch(request().copy(chapterConcurrency = value)) }
                .exceptionOrNull() is IllegalArgumentException)
        }
    }

    @Test
    fun finalManifestWinsAndStaleTempIsRemoved() {
        val store = newStore()
        val expected = manifest("one")
        store.save(expected)
        val stale = File(temporaryFolder.root, "batches/one/manifest.json.tmp").apply { writeText("not-json") }

        assertEquals(expected, store.read("one"))
        assertFalse(stale.exists())
    }

    @Test
    fun runnerProgressIsDurableAndBatchCannotCompleteBeforePublication() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(34)
        val runner = BatchRunner { accepted, _, progress ->
            assertEquals(BatchState.RUNNING, accepted.state)
            assertEquals(ChapterRunState.QUEUED, progress.chapter(0)?.state)
            progress.updateChapter(0) { it.copy(state = ChapterRunState.DOWNLOADING, workDirectory = "/private/pages") }
            assertEquals(ChapterRunState.DOWNLOADING, store.read(accepted.batchId)?.chapters?.single()?.state)
            progress.updateChapter(0) { it.copy(state = ChapterRunState.PACKAGING) }
            progress.updateChapter(0) { it.copy(state = ChapterRunState.PUBLISHING) }
            val publication = completePublication()
            progress.updateChapter(0) { it.copy(
                state = ChapterRunState.COMPLETE,
                publicationStateJson = publication.encode(),
                publishedUri = publication.finalUri,
                publishedName = publication.expectedName,
                publishedLength = publication.expectedLength,
                publishedSha256 = publication.expectedSha256,
            ) }
            BatchRunResult.Complete
        }
        val coordinator = SchedulingCoordinator(store, backend, FolderAccessCheck { true }, runner)
        val scheduled = coordinator.startBatch(request())
        val accepted = coordinator.enterAdapter(scheduled.schedulerBranch, scheduled.batchId, scheduled.schedulerIdentity)!!

        assertEquals(BatchRunResult.Complete, coordinator.runAcceptedBatch(accepted, BatchCancellation()))
        val finished = coordinator.finishBatch(scheduled.batchId, BatchRunResult.Complete)
        assertEquals(BatchState.COMPLETE, finished?.state)
        assertEquals(ChapterRunState.COMPLETE, finished?.chapters?.single()?.state)
    }

    @Test
    fun runnerCannotCompleteBatchWithUnpublishedChapters() = runBlocking {
        val store = newStore("incomplete")
        val backend = FakeBackend(34)
        val coordinator = SchedulingCoordinator(
            store,
            backend,
            FolderAccessCheck { true },
            BatchRunner { _, _, _ -> BatchRunResult.Complete },
        )
        val scheduled = coordinator.startBatch(request())
        val accepted = coordinator.enterAdapter(scheduled.schedulerBranch, scheduled.batchId, scheduled.schedulerIdentity)!!
        assertTrue(runCatching { coordinator.runAcceptedBatch(accepted, BatchCancellation()) }
            .exceptionOrNull() is IllegalStateException)
        assertEquals(BatchState.RUNNING, store.read(scheduled.batchId)?.state)
    }

    @Test
    fun queuedAcceptedInvocationRevalidatesAfterFirstRunnerUnwinds() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(34)
        val firstEntered = CountDownLatch(1)
        val releaseFirst = CountDownLatch(1)
        val secondEntered = CountDownLatch(1)
        val calls = AtomicInteger()
        val runner = BatchRunner { _, _, _ ->
            if (calls.incrementAndGet() == 1) {
                firstEntered.countDown()
                check(releaseFirst.await(2, TimeUnit.SECONDS))
            } else secondEntered.countDown()
            BatchRunResult.Failure("done", BatchFailureKind.PERMANENT)
        }
        val coordinator = SchedulingCoordinator(store, backend, FolderAccessCheck { true }, runner)
        val scheduled = coordinator.startBatch(request())
        val accepted = coordinator.enterAdapter(scheduled.schedulerBranch, scheduled.batchId, scheduled.schedulerIdentity)!!
        val first = async(Dispatchers.IO) { coordinator.runAcceptedBatch(accepted, BatchCancellation()) }
        assertTrue(firstEntered.await(2, TimeUnit.SECONDS))
        val secondAttempting = CountDownLatch(1)
        val second = async(Dispatchers.IO) {
            secondAttempting.countDown()
            coordinator.runAcceptedBatch(accepted, BatchCancellation())
        }
        try {
            assertTrue(secondAttempting.await(2, TimeUnit.SECONDS))
            assertFalse("second runner entered before first invocation unwound", secondEntered.await(100, TimeUnit.MILLISECONDS))
        } finally {
            releaseFirst.countDown()
        }
        assertEquals(BatchRunResult.Failure("done", BatchFailureKind.PERMANENT), first.await())
        assertEquals(BatchRunResult.Failure("Batch is no longer active.", BatchFailureKind.PERMANENT), second.await())
        assertEquals(1, calls.get())
        assertEquals(BatchState.FAILED, store.read(scheduled.batchId)?.state)
    }

    @Test
    fun retryPreparationWaitsForCancelledRunnerToUnwind() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(34)
        val firstEntered = CountDownLatch(1)
        val releaseFirst = CountDownLatch(1)
        val retryEntered = CountDownLatch(1)
        val runner = object : BatchRunner {
            override suspend fun run(
                manifest: BatchManifest,
                cancellation: BatchCancellation,
                progress: BatchProgress,
            ): BatchRunResult {
                firstEntered.countDown()
                check(releaseFirst.await(2, TimeUnit.SECONDS))
                return BatchRunResult.Failure("cancelled")
            }

            override suspend fun prepareRetry(manifest: BatchManifest): List<BatchChapterRecord> {
                retryEntered.countDown()
                return super<BatchRunner>.prepareRetry(manifest)
            }
        }
        val coordinator = SchedulingCoordinator(store, backend, FolderAccessCheck { true }, runner)
        val scheduled = coordinator.startBatch(request())
        val accepted = coordinator.enterAdapter(scheduled.schedulerBranch, scheduled.batchId, scheduled.schedulerIdentity)!!
        val cancellation = BatchExecutionRegistry.signal(scheduled.batchId)
        val first = async(Dispatchers.IO) { coordinator.runAcceptedBatch(accepted, cancellation) }
        assertTrue(firstEntered.await(2, TimeUnit.SECONDS))
        try {
            assertEquals(BatchState.CANCELLED, coordinator.cancelBatch(scheduled.batchId)?.state)
            val retry = async(Dispatchers.IO) { coordinator.retryBatch(scheduled.batchId) }
            assertFalse("retry preparation entered while old runner was still active", retryEntered.await(100, TimeUnit.MILLISECONDS))
            releaseFirst.countDown()
            assertEquals(BatchRunResult.Failure("cancelled"), first.await())
            assertEquals(BatchState.SCHEDULED, retry.await().state)
            assertTrue(retryEntered.await(1, TimeUnit.SECONDS))
        } finally {
            releaseFirst.countDown()
            BatchExecutionRegistry.clear(scheduled.batchId)
        }
    }

    @Test
    fun uidtStopSeesRunnerResultBeforeTerminalPersistenceUnblocks() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(34)
        val queryEntered = CountDownLatch(1)
        val releaseQuery = CountDownLatch(1)
        val runnerEntered = CountDownLatch(1)
        val releaseRunner = CountDownLatch(1)
        backend.beforeQuery = {
            queryEntered.countDown()
            check(releaseQuery.await(2, TimeUnit.SECONDS))
        }
        val runner = BatchRunner { _, _, _ ->
            runnerEntered.countDown()
            check(releaseRunner.await(2, TimeUnit.SECONDS))
            BatchRunResult.Failure("permanent", BatchFailureKind.PERMANENT)
        }
        val coordinator = SchedulingCoordinator(store, backend, FolderAccessCheck { true }, runner)
        val scheduled = coordinator.startBatch(request())
        val accepted = coordinator.enterAdapter(scheduled.schedulerBranch, scheduled.batchId, scheduled.schedulerIdentity)!!
        val cancellation = BatchCancellation()
        val state = UidtInvocationState(cancellation).apply { markValidatedActiveBatch() }
        val resultRecorded = CountDownLatch(1)
        val run = async(Dispatchers.IO) {
            coordinator.runAcceptedBatch(accepted, cancellation) { result ->
                state.recordRunnerResult(result)
                resultRecorded.countDown()
            }
        }
        assertTrue(runnerEntered.await(2, TimeUnit.SECONDS))
        val reconciliation = async(Dispatchers.IO) { coordinator.reconcile() }
        try {
            assertTrue(queryEntered.await(2, TimeUnit.SECONDS))
            releaseRunner.countDown()
            assertTrue("runner result was not recorded before terminal persistence", resultRecorded.await(1, TimeUnit.SECONDS))
            assertFalse("UIDT stop incorrectly requested rescheduling", state.stopAndWantsReschedule())
        } finally {
            releaseRunner.countDown()
            releaseQuery.countDown()
        }
        assertEquals(BatchRunResult.Failure("permanent", BatchFailureKind.PERMANENT), run.await())
        assertEquals(BatchState.FAILED, store.read(scheduled.batchId)?.state)
        assertEquals(BatchState.RUNNING, reconciliation.await()?.state)
    }

    @Test
    fun adapterEntryWaitsForReconciliationLockAndSeesItsCommittedState() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(33)
        val queryEntered = CountDownLatch(1)
        val releaseQuery = CountDownLatch(1)
        backend.beforeQuery = {
            queryEntered.countDown()
            check(releaseQuery.await(2, TimeUnit.SECONDS))
        }
        val scheduled = manifest("adapter-race").copy(state = BatchState.SCHEDULE_PENDING)
        store.save(scheduled)
        val coordinator = coordinator(store, backend)
        val reconciliation = async(Dispatchers.IO) { coordinator.reconcile() }
        assertTrue(queryEntered.await(2, TimeUnit.SECONDS))
        val adapterStarted = CountDownLatch(1)
        val adapter = async(Dispatchers.IO) {
            adapterStarted.countDown()
            coordinator.enterAdapter(scheduled.schedulerBranch, scheduled.batchId, scheduled.schedulerIdentity)
        }
        try {
            assertTrue(adapterStarted.await(2, TimeUnit.SECONDS))
            assertFalse("adapter bypassed reconciliation while its lock was held", adapter.isCompleted)
        } finally {
            releaseQuery.countDown()
        }
        assertEquals(BatchState.SCHEDULED, reconciliation.await()?.state)
        assertEquals(BatchState.SCHEDULED, adapter.await()?.state)
        assertEquals(BatchState.SCHEDULED, store.read(scheduled.batchId)?.state)
    }

    @Test
    fun startSelectsSchedulerBySdkAndKeepsOneActiveOwner() = runBlocking {
        listOf(
            26 to SchedulerBranch.WORK_MANAGER,
            33 to SchedulerBranch.WORK_MANAGER,
            34 to SchedulerBranch.UIDT,
            37 to SchedulerBranch.UIDT,
        ).forEach { (sdk, branch) ->
            val store = newStore("sdk-$sdk")
            val backend = FakeBackend(sdk)
            val coordinator = coordinator(store, backend)
            val started = coordinator.startBatch(request())

            assertEquals(branch, started.schedulerBranch)
            assertEquals(BatchState.SCHEDULED, started.state)
            assertEquals(3, started.chapterConcurrency)
            assertTrue(started.ownsActiveSlot)
            assertEquals(started, store.read(started.batchId))
            assertTrue(runCatching { coordinator.startBatch(request()) }.exceptionOrNull() is IllegalStateException)
            assertEquals(1, backend.submissions)
        }
    }

    @Test
    fun revokedFolderPermissionPreventsWritingOrScheduling() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(33)
        val coordinator = coordinator(store, backend, hasFolderAccess = false)

        assertTrue(runCatching { coordinator.startBatch(request()) }.exceptionOrNull() is SecurityException)
        assertTrue(store.readAll().isEmpty())
        assertEquals(0, backend.submissions)
    }

    @Test
    fun absentSchedulerWorkRollsBackReservationAndRecoveryCanRetryOnce() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(33, accepted = false, observation = SchedulerObservation.Absent)
        val coordinator = coordinator(store, backend)
        val pending = manifest("pending").copy(schedulerBranch = SchedulerBranch.WORK_MANAGER)
        store.save(pending)

        val recovered = coordinator.reconcile()

        assertEquals(BatchState.SCHEDULE_FAILED, recovered?.state)
        assertFalse(recovered!!.ownsActiveSlot)
        assertEquals(2, recovered.scheduleAttempts)
        assertEquals(1, backend.submissions)
    }

    @Test
    fun explicitRetryAfterScheduleFailureCreatesFreshBatchAndRequestIdentity() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(33)
        val coordinator = coordinator(store, backend)
        val failed = manifest("old-batch").copy(
            state = BatchState.SCHEDULE_FAILED,
            ownsActiveSlot = false,
            schedulerBranch = SchedulerBranch.WORK_MANAGER,
            schedulerIdentity = "old-request",
        )
        store.save(failed)

        val retry = coordinator.startBatch(request())

        assertTrue(retry.batchId != failed.batchId)
        assertTrue(retry.schedulerIdentity != failed.schedulerIdentity)
        assertEquals(BatchState.SCHEDULED, retry.state)
    }

    @Test
    fun explicitRetryUsesPriorIdentityPreservesCompletedProofAndGetsFreshSchedulerIdentity() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(33)
        val coordinator = coordinator(store, backend)
        val complete = completeChapter()
        val failed = manifest("old-batch").copy(
            state = BatchState.FAILED,
            ownsActiveSlot = false,
            chapterConcurrency = 4,
            chapters = listOf(complete, BatchChapterRecord("Chapter 2", "https://up-manga.com/c2", "2",
                state = ChapterRunState.FAILED, error = "download failed")),
        )
        store.save(failed)

        val retry = coordinator.retryBatch(failed.batchId)

        assertTrue(retry.batchId != failed.batchId)
        assertTrue(retry.schedulerIdentity != failed.schedulerIdentity)
        assertEquals(BatchState.SCHEDULED, retry.state)
        assertEquals(4, retry.chapterConcurrency)
        assertEquals(null, retry.sourceWorkBatchId)
        assertEquals(ChapterRunState.COMPLETE, retry.chapters[0].state)
        assertEquals(complete.publishedUri, retry.chapters[0].publishedUri)
        assertTrue(retry.chapters[0].hasVerifiedPublication())
        assertEquals(ChapterRunState.QUEUED, retry.chapters[1].state)
    }

    @Test
    fun lostScheduledWorkReleasesActiveSlotAsInterrupted() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(33)
        val coordinator = coordinator(store, backend)
        coordinator.startBatch(request())
        backend.observation = SchedulerObservation.Absent

        val recovered = coordinator.reconcile()

        assertEquals(BatchState.INTERRUPTED, recovered?.state)
        assertFalse(recovered!!.ownsActiveSlot)
        assertEquals("Scheduled work stopped before completion. Retry from the app.", recovered.error)
    }

    @Test
    fun crashedRetryPreparationIsRecoverableWithoutSubmittingUnpreparedChapters() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(33)
        val prior = manifest("old").copy(state = BatchState.CANCELLED, ownsActiveSlot = false,
            chapters = listOf(BatchChapterRecord("Chapter 1", "url", null, state = ChapterRunState.CANCELLED)))
        store.save(prior)
        val preparing = manifest("preparing").copy(state = BatchState.RETRY_PREPARING,
            schedulerIdentity = "fresh-retry", ownsActiveSlot = true, chapters = prior.chapters)
        store.save(preparing)

        val recovered = coordinator(store, backend).reconcile()

        assertEquals(BatchState.RETRY_PREPARING, recovered?.state)
        assertTrue(recovered!!.ownsActiveSlot)
        assertEquals(0, backend.submissions)
    }

    @Test fun retrySchedulerQueryFailurePreservesPendingOwnerForRecovery() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(33).apply { queryFailure = true }
        val previous = manifest("previous").copy(
            state = BatchState.FAILED,
            ownsActiveSlot = false,
            chapters = listOf(BatchChapterRecord("Chapter 1", "url", null, state = ChapterRunState.FAILED)),
        )
        store.save(previous)
        val coordinator = coordinator(store, backend)

        assertTrue(runCatching { coordinator.retryBatch(previous.batchId) }.isFailure)

        val reservation = store.readAll().single { it.batchId != previous.batchId }
        assertEquals(BatchState.SCHEDULE_PENDING, reservation.state)
        assertTrue(reservation.ownsActiveSlot)
        assertEquals(1, backend.submissions)
    }

    @Test fun retryPreparationFailureReturnsPersistedFailedAttemptForUiRetry() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(33)
        val previous = manifest("previous").copy(
            state = BatchState.FAILED,
            ownsActiveSlot = false,
            chapters = listOf(completeChapter().copy(
                state = ChapterRunState.FAILED,
                publicationStateJson = null,
                publishedUri = null,
                publishedName = null,
                publishedLength = null,
                publishedSha256 = null,
            )),
        )
        store.save(previous)
        val runner = object : BatchRunner {
            override suspend fun run(manifest: BatchManifest, cancellation: BatchCancellation, progress: BatchProgress) = BatchRunResult.Complete
            override suspend fun prepareRetry(manifest: BatchManifest, cancellation: BatchCancellation,
                checkpoint: suspend (Int, BatchChapterRecord) -> Unit): List<BatchChapterRecord> {
                checkpoint(0, completeChapter())
                error("Provider qualification failed.")
            }
        }
        val coordinator = SchedulingCoordinator(store, backend, FolderAccessCheck { true }, runner)

        val failedAttempt = coordinator.retryBatch(previous.batchId)

        assertEquals(BatchState.FAILED, failedAttempt.state)
        assertFalse(failedAttempt.ownsActiveSlot)
        assertEquals("Provider qualification failed.", failedAttempt.error)
        assertTrue(failedAttempt.chapters.single().hasVerifiedPublication())
        assertEquals(ChapterRunState.COMPLETE, failedAttempt.chapters.single().state)
        assertEquals(failedAttempt, store.read(failedAttempt.batchId))
        assertEquals(BatchState.FAILED, store.read(previous.batchId)?.state)
        assertEquals(0, backend.submissions)
    }

    @Test fun cancellationDuringRetryPreparationCannotResurrectOrSubmitReservation() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(33)
        val previous = manifest("previous").copy(
            state = BatchState.FAILED,
            ownsActiveSlot = false,
            chapters = listOf(BatchChapterRecord("Chapter 1", "url", null, state = ChapterRunState.FAILED)),
        )
        store.save(previous)
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val runner = object : BatchRunner {
            override suspend fun run(manifest: BatchManifest, cancellation: BatchCancellation, progress: BatchProgress) = BatchRunResult.Complete
            override suspend fun prepareRetry(manifest: BatchManifest, cancellation: BatchCancellation,
                checkpoint: suspend (Int, BatchChapterRecord) -> Unit): List<BatchChapterRecord> {
                entered.countDown()
                check(release.await(2, TimeUnit.SECONDS))
                return manifest.chapters
            }
        }
        val coordinator = SchedulingCoordinator(store, backend, FolderAccessCheck { true }, runner)
        val retry = async(Dispatchers.IO) { runCatching { coordinator.retryBatch(previous.batchId) } }
        assertTrue(entered.await(2, TimeUnit.SECONDS))
        val reservation = store.readAll().single { it.batchId != previous.batchId }
        assertEquals(BatchState.CANCELLED, coordinator.cancelBatch(reservation.batchId)?.state)
        release.countDown()

        assertTrue(retry.await().isFailure)
        assertEquals(BatchState.CANCELLED, store.read(reservation.batchId)?.state)
        assertEquals(0, backend.submissions)
    }

    @Test fun competingReconciliationsResubmitOnePendingIdentityOnlyOnce() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(33, observation = SchedulerObservation.Absent)
        val firstQueryEntered = CountDownLatch(1)
        val releaseFirstQuery = CountDownLatch(1)
        val secondStarted = CountDownLatch(1)
        var blockFirstQuery = true
        backend.beforeQuery = {
            if (blockFirstQuery) {
                blockFirstQuery = false
                firstQueryEntered.countDown()
                check(releaseFirstQuery.await(2, TimeUnit.SECONDS))
            }
        }
        backend.onSubmit = { backend.observation = SchedulerObservation.ExactUnfinished }
        store.save(manifest("pending").copy(scheduleAttempts = 1))
        val coordinator = coordinator(store, backend)

        val first = async(Dispatchers.IO) { coordinator.reconcile() }
        assertTrue(firstQueryEntered.await(2, TimeUnit.SECONDS))
        val second = async(Dispatchers.IO) {
            secondStarted.countDown()
            coordinator.reconcile()
        }
        assertTrue(secondStarted.await(2, TimeUnit.SECONDS))
        releaseFirstQuery.countDown()
        first.await()
        second.await()

        val recovered = store.read("pending")!!
        assertEquals(BatchState.SCHEDULED, recovered.state)
        assertEquals(2, recovered.scheduleAttempts)
        assertEquals(1, backend.submissions)
    }

    @Test
    fun cancelPersistsTerminalStateAndCancelsTheSelectedScheduler() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(34)
        val coordinator = coordinator(store, backend)
        val scheduled = coordinator.startBatch(request())

        val cancelled = coordinator.cancelBatch(scheduled.batchId)

        assertEquals(BatchState.CANCELLED, cancelled?.state)
        assertFalse(cancelled!!.ownsActiveSlot)
        assertEquals(cancelled, store.read(scheduled.batchId))
        assertEquals(ChapterRunState.CANCELLED, cancelled.chapters.single().state)
        assertEquals(Triple(SchedulerBranch.UIDT, scheduled.schedulerIdentity, scheduled.batchId), backend.cancelled)
        assertFalse(BatchExecutionRegistry.wasExplicitlyCancelled(scheduled.batchId))
        val freshSignal = BatchExecutionRegistry.signal(scheduled.batchId)
        assertFalse(freshSignal.cancelled)
        BatchExecutionRegistry.clear(scheduled.batchId, freshSignal)
    }

    @Test
    fun cancelReturnsAndMarksStateBeforeBlockedTeardownFinishes() {
        val cancellation = BatchCancellation()
        val callbackStarted = CountDownLatch(1)
        val releaseCallback = CountDownLatch(1)
        val cancelReturned = CountDownLatch(1)
        cancellation.onCancel {
            callbackStarted.countDown()
            releaseCallback.await()
        }

        val caller = Thread {
            cancellation.cancel(explicit = false)
            cancelReturned.countDown()
        }.apply { start() }
        try {
            assertTrue("cancel did not return while teardown was blocked", cancelReturned.await(1, TimeUnit.SECONDS))
            assertTrue(cancellation.cancelled)
            assertFalse(cancellation.explicitlyCancelled)
            assertTrue("teardown callback did not start", callbackStarted.await(1, TimeUnit.SECONDS))
        } finally {
            releaseCallback.countDown()
            caller.join(1_000)
        }
    }

    @Test
    fun cancellationSkipsSchedulerWorkWithDifferentIdentity() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(34, observation = SchedulerObservation.DifferentIdentity("job:other"))
        val coordinator = coordinator(store, backend)
        val scheduled = coordinator.startBatch(request())
        backend.observation = SchedulerObservation.DifferentIdentity("job:other")

        val cancelled = coordinator.cancelBatch(scheduled.batchId)

        assertEquals(BatchState.CANCELLED, cancelled?.state)
        assertEquals(null, backend.cancelled)
    }

    @Test
    fun schedulerCancellationRequiresExactUidtAndWorkManagerIdentity() {
        val batchId = "batch-uuid"
        val uidtIdentity = "job:19782:$batchId"
        assertTrue(uidtIdentityMatches(uidtIdentity, 0x4D46, batchId, batchId))
        assertFalse(uidtIdentityMatches(uidtIdentity, 7, batchId, batchId))
        assertFalse(uidtIdentityMatches(uidtIdentity, 0x4D46, "other", batchId))

        val workId = "request-uuid"
        val batchTag = "up-manga-batch:$batchId"
        assertTrue(workManagerIdentityMatches(workId, batchId, workId, setOf(batchTag)))
        assertFalse(workManagerIdentityMatches("other-request", batchId, workId, setOf(batchTag)))
        assertFalse(workManagerIdentityMatches(workId, batchId, workId, setOf("up-manga-batch:other")))
    }

    @Test
    fun explicitStopWinsRaceWithRunnerFailureAndStaysCancelled() = runBlocking {
        val store = newStore()
        val backend = FakeBackend(34)
        val coordinator = coordinator(store, backend)
        val scheduled = coordinator.startBatch(request())
        val cancellation = BatchExecutionRegistry.signal(scheduled.batchId)
        cancellation.cancel(explicit = true)

        val finished = coordinator.finishBatch(scheduled.batchId, BatchRunResult.Failure("Batch cancelled."))

        assertEquals(BatchState.CANCELLED, finished?.state)
        assertEquals(ChapterRunState.CANCELLED, finished?.chapters?.single()?.state)
        BatchExecutionRegistry.clear(scheduled.batchId, cancellation)
    }

    private fun newStore(name: String = "batches") = BatchStore(
        File(temporaryFolder.root, name),
        object : ManifestIo {
            override fun sync(fd: FileDescriptor) = Unit
            override fun rename(source: String, destination: String) {
                Files.move(File(source).toPath(), File(destination).toPath(), ATOMIC_MOVE, REPLACE_EXISTING)
            }
            override fun delete(file: File) = file.delete()
        },
    )

    private fun coordinator(
        store: BatchStore,
        backend: FakeBackend,
        hasFolderAccess: Boolean = true,
    ) = SchedulingCoordinator(
        store,
        backend,
        FolderAccessCheck { hasFolderAccess },
        BatchRunner { _, _, _ -> BatchRunResult.Failure("Test runner not configured.") },
    )

    private fun request() = BatchRequest(
        "https://up-manga.com/story",
        ChapterOutputFormat.CBZ,
        "content://destination/tree",
        listOf(UpMangaChapter("Chapter 1", "https://up-manga.com/chapter-1", null)),
        chapterConcurrency = 3,
    )

    private fun manifest(id: String) = BatchManifest(
        batchId = id,
        storyUrl = "https://up-manga.com/story",
        outputFormat = "CBZ",
        destinationUri = "content://destination/tree",
        chapters = emptyList(),
        storyName = ChapterFileNames.storyNameFromUrl("https://up-manga.com/story"),
        state = BatchState.SCHEDULE_PENDING,
        ownsActiveSlot = true,
        schedulerBranch = SchedulerBranch.WORK_MANAGER,
        schedulerIdentity = "identity-$id",
        scheduleAttempts = 1,
    )

    private fun completeChapter(): BatchChapterRecord {
        val publication = completePublication()
        return BatchChapterRecord("Chapter 1", "https://up-manga.com/c1", "1",
            state = ChapterRunState.COMPLETE, publicationStateJson = publication.encode(),
            publishedUri = publication.finalUri, publishedName = publication.expectedName,
            publishedLength = publication.expectedLength, publishedSha256 = publication.expectedSha256)
    }

    private fun completePublication() = PublicationRecord(
        token = "publication-token",
        state = PublicationState.COMPLETE,
        snapshot = emptyList(),
        partialName = ".partial",
        createdUri = "content://destination/document/1",
        createdId = "1",
        expectedName = "001 - Chapter 1.cbz",
        expectedLength = 1L,
        expectedSha256 = "a".repeat(64),
        finalUri = "content://destination/document/1",
    )

    private class FakeBackend(
        override val sdkInt: Int,
        private val accepted: Boolean = true,
        var observation: SchedulerObservation = SchedulerObservation.ExactUnfinished,
    ) : SchedulingBackend {
        var submissions = 0
        var cancelled: Triple<SchedulerBranch, String, String>? = null
        var queryFailure = false
        var beforeQuery: (() -> Unit)? = null
        var onSubmit: (() -> Unit)? = null

        override fun newIdentity(branch: SchedulerBranch, batchId: String) = "${branch.name}:$batchId"
        override suspend fun submit(branch: SchedulerBranch, identity: String, batchId: String): Boolean {
            submissions++
            onSubmit?.invoke()
            return accepted
        }
        override suspend fun query(branch: SchedulerBranch, identity: String, batchId: String): SchedulerObservation {
            beforeQuery?.invoke()
            if (queryFailure) error("query unavailable")
            return observation
        }
        override suspend fun cancel(branch: SchedulerBranch, identity: String, batchId: String) {
            cancelled = Triple(branch, identity, batchId)
        }
    }
}
