package com.joylada.mahwafetch

import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.security.MessageDigest
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.InternalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.launch
import java.util.concurrent.atomic.AtomicInteger
import java.util.Collections
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.util.concurrent.atomic.AtomicReference

/** Bounded concurrent chapter lanes shared by WorkManager and UIDT. */
internal class UpMangaBatchRunner(
    private val batchRoot: File,
    private val folderAccess: FolderAccessCheck,
    private val fetcher: UpMangaChapterFetcher = UpMangaChapterFetcher(),
    private val parseImages: (String, String) -> List<String> = MangaParser()::parseImages,
    private val transfer: PageTransfer = PageTransfer(),
    private val packager: ChapterPackager = ChapterPackager(),
    private val openTree: (String) -> SafDocumentTree,
    private val reportProgress: (String, String) -> Unit = { _, _ -> },
    private val mangaDexResolver: MangaDexChapterResolver = MangaDexChapterResolver(transfer),
) : BatchRunner {
    override suspend fun prepareRetry(manifest: BatchManifest): List<BatchChapterRecord> =
        prepareRetry(manifest.copy(state = BatchState.RETRY_PREPARING, ownsActiveSlot = true), BatchCancellation()) { _, _ -> }

    override suspend fun prepareRetry(
        manifest: BatchManifest,
        cancellation: BatchCancellation,
        checkpoint: suspend (Int, BatchChapterRecord) -> Unit,
    ): List<BatchChapterRecord> = withContext(Dispatchers.IO) {
        check(manifest.ownsActiveSlot && manifest.state == BatchState.RETRY_PREPARING) { "Retry reservation is not active." }
        val format = runCatching { ChapterOutputFormat.valueOf(manifest.outputFormat) }
            .getOrElse { throw IOException("Batch output format is invalid.", it) }
        checkActive(cancellation)
        val batchDirectory = batchDirectory(manifest.sourceWorkBatchId ?: manifest.batchId)
        checkActive(cancellation)
        val tree = openTree(manifest.destinationUri)

        val prepared = manifest.chapters.mapIndexed { index, chapter ->
            checkActive(cancellation)
            val journal = chapter.publicationStateJson?.let(PublicationRecord::decode)
            val recovery = journal?.let { recoverPublication(tree, it, cancellation, checkpoint, index, chapter) }
            if (chapter.retryCleanupPending) {
                if (chapter.state == ChapterRunState.COMPLETE) {
                    check(chapter.hasVerifiedPublication()) { "Completed chapter has no verified publication record." }
                    if (journal != null) {
                        val recovered = checkNotNull(recovery?.first) { "Completed chapter publication journal is invalid." }
                        check(recovered.uri == chapter.publishedUri && recovered.name == chapter.publishedName &&
                            recovered.length == chapter.publishedLength && recovered.sha256.equals(chapter.publishedSha256, true)) {
                            "Completed chapter does not match its durable publication proof."
                        }
                    }
                }
                cleanupChapterPaths(batchDirectory, index, format, chapter, cancellation)
                val recovered = chapter.copy(
                    retryCleanupPending = false,
                    workDirectory = null,
                    packagePath = null,
                    publicationStateJson = recovery?.second?.encode(),
                )
                checkpoint(index, recovered)
                return@mapIndexed recovered
            }
            if (chapter.state == ChapterRunState.COMPLETE) {
                check(chapter.hasVerifiedPublication()) { "Completed chapter has no verified publication record." }
                if (journal != null) {
                    val recovered = checkNotNull(recovery?.first) { "Completed chapter publication journal is invalid." }
                    check(recovered.uri == chapter.publishedUri && recovered.name == chapter.publishedName &&
                        recovered.length == chapter.publishedLength && recovered.sha256.equals(chapter.publishedSha256, true)) {
                        "Completed chapter does not match its durable publication proof."
                    }
                }
                val prepared = chapter.copy(
                    workDirectory = null,
                    packagePath = null,
                    publicationStateJson = recovery?.second?.encode() ?: chapter.publicationStateJson,
                )
                checkpoint(index, prepared.copy(retryCleanupPending = true))
                cleanupChapterPaths(batchDirectory, index, format, chapter, cancellation)
                return@mapIndexed prepared.also { checkpoint(index, it) }
            }

            val completedRecord = if (journal != null) {
                check(chapter.state in setOf(ChapterRunState.PUBLISHING, ChapterRunState.FAILED, ChapterRunState.CANCELLED)) {
                    "Publication journal is outside a retryable terminal stage."
                }
                val (recovered, currentValue) = checkNotNull(recovery)
                if (recovered != null) {
                    val current = checkNotNull(currentValue)
                    check(current.state == PublicationState.COMPLETE && current.token == recovered.token &&
                        current.finalUri == recovered.uri) { "Recovered publication proof is inconsistent." }
                    chapter.copy(
                        state = ChapterRunState.COMPLETE,
                        workDirectory = null,
                        packagePath = null,
                        publicationStateJson = current.encode(),
                        publishedUri = recovered.uri,
                        publishedName = recovered.name,
                        publishedLength = recovered.length,
                        publishedSha256 = recovered.sha256,
                        error = null,
                        failureKind = null,
                    )
                } else null
            } else null

            val prepared = completedRecord ?: chapter.copy(
                state = ChapterRunState.QUEUED,
                failureKind = null,
                workDirectory = null,
                packagePath = null,
                publicationStateJson = null,
                error = null,
                publishedUri = null,
                publishedName = null,
                publishedLength = null,
                publishedSha256 = null,
                pagesCompleted = 0,
                totalPages = null,
            )
            checkpoint(index, prepared.copy(retryCleanupPending = true))
            cleanupChapterPaths(batchDirectory, index, format, chapter, cancellation)
            prepared.also { checkpoint(index, it) }
        }
        SafChapterPublisher(tree, NoopPublicationJournal, cancellation).qualify()
        prepared
    }

    private suspend fun recoverPublication(
        tree: SafDocumentTree,
        initial: PublicationRecord,
        cancellation: BatchCancellation,
        checkpoint: suspend (Int, BatchChapterRecord) -> Unit,
        index: Int,
        base: BatchChapterRecord,
    ): Pair<PublishedChapter?, PublicationRecord?> {
        var current: PublicationRecord? = initial
        val journal = object : PublicationJournal {
            override suspend fun save(record: PublicationRecord) {
                checkActive(cancellation)
                current = record
                checkpoint(index, base.copy(publicationStateJson = record.encode()))
            }
            override suspend fun read(): PublicationRecord? = current
            override suspend fun clear(token: String) {
                check(current?.token == token) { "Publication journal token changed." }
                current = null
                checkpoint(index, base.copy(publicationStateJson = null))
            }
        }
        return SafChapterPublisher(tree, journal, cancellation).recover() to current
    }

    @OptIn(InternalCoroutinesApi::class)
    override suspend fun run(
        manifest: BatchManifest,
        cancellation: BatchCancellation,
        progress: BatchProgress,
    ): BatchRunResult = withContext(Dispatchers.IO) {
        try {
            checkActive(cancellation)
            if (!folderAccess.hasPersistedReadWriteAccess(manifest.destinationUri)) {
                throw SecurityException("Destination folder access was revoked. Choose it again.")
            }
            val format = runCatching { ChapterOutputFormat.valueOf(manifest.outputFormat) }
                .getOrElse { throw IOException("Batch output format is invalid.", it) }
            val batchDirectory = batchDirectory(manifest.batchId)
            if (!batchDirectory.exists() && !batchDirectory.mkdirs()) throw IOException("Cannot create batch work directory.")
            val tree = openTree(manifest.destinationUri)
            val probePublisher = SafChapterPublisher(tree, NoopPublicationJournal, cancellation)
            val safLifecycle = Mutex()
            val safFailure = AtomicReference<Throwable?>()
            val retryAfterGate = PageTransfer.RetryAfterGate()

            // Resolve every durable provider journal before any chapter can create a new document.
            safLocked(safLifecycle, safFailure) {
                manifest.chapters.indices.forEach { index ->
                    checkActive(cancellation)
                    val current = chapter(progress, index)
                    if (current.publicationStateJson == null) return@forEach
                    val journal = ProgressPublicationJournal(progress, index)
                    val publisher = SafChapterPublisher(tree, journal, cancellation)
                    val recovered = publisher.recover()
                    if (recovered != null) {
                        if (current.state == ChapterRunState.COMPLETE) {
                            check(current.hasVerifiedPublication() && current.publishedUri == recovered.uri &&
                                current.publishedName == recovered.name && current.publishedLength == recovered.length &&
                                current.publishedSha256.equals(recovered.sha256, true)) {
                                "Completed chapter does not match its durable publication proof."
                            }
                        } else {
                            markComplete(progress, index, cancellation, recovered)
                        }
                        journal.clear(recovered.token)
                    } else {
                        check(journal.read() == null) { "Prior publication ownership could not be resolved." }
                    }
                }
                probePublisher.qualify()
            }

            val (failures, failureKinds) = coroutineScope {
                val pipelineJob = checkNotNull(currentCoroutineContext()[Job])
                val cancellationBridge = cancellation.onCancel {
                    pipelineJob.cancel(CancellationException("Batch cancellation requested."))
                }
                try {
                val failureByChapter = arrayOfNulls<String>(manifest.chapters.size)
                val failureKinds = arrayOfNulls<BatchFailureKind>(manifest.chapters.size)
                val nextChapter = AtomicInteger()
                val fatalFailure = AtomicReference<Throwable?>()
                val children = Collections.synchronizedSet(mutableSetOf<BatchCancellation>())
                data class Ready(val index: Int, val chapter: BatchChapterRecord, val cancellation: BatchCancellation, val file: File, val pages: List<File>?)
                val ready = Channel<Ready>(1)
                fun stopSiblings(failure: Throwable) {
                    if (fatalFailure.compareAndSet(null, failure)) synchronized(children) {
                        children.forEach { it.cancel(explicit = false) }
                    }
                }
                val workers = List(minOf(manifest.chapterConcurrency, manifest.chapters.size)) {
                    launch {
                        chapterLoop@ while (isActive && fatalFailure.get() == null) {
                            val index = nextChapter.getAndIncrement()
                            if (index >= manifest.chapters.size) break
                            val selected = manifest.chapters[index]
                            val existing = try {
                                chapter(progress, index)
                            } catch (failure: ProgressFailure) {
                                stopSiblings(failure)
                                throw failure
                            } catch (failure: LostBatchOwnership) {
                                stopSiblings(failure)
                                throw failure
                            }
                            if (existing.state == ChapterRunState.FAILED) {
                                failureByChapter[index] = "${selected.title}: ${existing.error?.takeIf(String::isNotBlank) ?: "Chapter failed previously."}"
                                failureKinds[index] = existing.failureKind ?: BatchFailureKind.RETRYABLE
                                continue@chapterLoop
                            }
                            val child = cancellation.child()
                            children.add(child)
                            if (fatalFailure.get() != null) child.cancel(explicit = false)
                            val workerJob = currentCoroutineContext()[Job]
                            val jobCancellation = workerJob?.invokeOnCompletion(
                                onCancelling = true,
                                invokeImmediately = true,
                            ) { cause -> if (cause is CancellationException) child.cancel(explicit = false) }
                            var chapterFailure: String? = null
                            var handedOff = false
                            try {
                                checkActive(cancellation)
                                val journal = ProgressPublicationJournal(progress, index)
                                val publisher = SafChapterPublisher(tree, journal, child)
                                val current = chapter(progress, index)
                                if (current.state == ChapterRunState.COMPLETE) {
                                    if (!current.hasVerifiedPublication()) throw IOException("Completed chapter has no verified publication record.")
                                    if (current.publicationStateJson != null) {
                                        safLocked(safLifecycle, safFailure) {
                                            val recovered = checkNotNull(publisher.recover()) { "Completed chapter publication journal is invalid." }
                                            check(recovered.uri == current.publishedUri && recovered.name == current.publishedName &&
                                                recovered.length == current.publishedLength && recovered.sha256.equals(current.publishedSha256, true)
                                            ) { "Completed chapter does not match its durable publication proof." }
                                            journal.clear(recovered.token)
                                        }
                                    }
                                    cleanupChapterPaths(batchDirectory, index, format, current)
                                    clearChapterPaths(progress, index, cancellation)
                                    continue@chapterLoop
                                }
                                if (current.state in setOf(ChapterRunState.FAILED, ChapterRunState.CANCELLED)) {
                                    throw IOException("Chapter ${index + 1} is ${current.state.name.lowercase()} and cannot be resumed.")
                                }
    
                                var resumablePackage: File? = null
                                var readyPages: List<File>? = null
                                if (current.state == ChapterRunState.PUBLISHING) {
                                    val recovered = safLocked(safLifecycle, safFailure) { publisher.recover() }
                                    if (recovered != null) {
                                        safLocked(safLifecycle, safFailure) {
                                            markComplete(progress, index, cancellation, recovered)
                                            journal.clear(recovered.token)
                                        }
                                        cleanupChapterPaths(batchDirectory, index, format, current)
                                        clearChapterPaths(progress, index, cancellation)
                                        continue@chapterLoop
                                    }
                                    val path = packageFile(batchDirectory, index, format)
                                    requireExpectedPath(current.packagePath, path)
                                    if (path.isFile && path.length() > 0L) resumablePackage = path
                                }
    
                                val work = workDirectory(batchDirectory, index)
                                requireExpectedPath(current.workDirectory, work)
                                if (resumablePackage == null) {
                                    cleanup(work)
                                    if (current.state != ChapterRunState.QUEUED) {
                                        update(progress, index, cancellation) {
                                            it.copy(
                                                state = ChapterRunState.QUEUED,
                                                workDirectory = null,
                                                packagePath = null,
                                                publicationStateJson = null,
                                                error = null,
                                            )
                                        }
                                    }
                                    val downloadRecord = update(progress, index, cancellation) {
                                        it.copy(
                                            state = ChapterRunState.DOWNLOADING,
                                            workDirectory = work.absolutePath,
                                            packagePath = null,
                                            publicationStateJson = null,
                                            error = null,
                                            pagesCompleted = 0,
                                            totalPages = null,
                                        )
                                    }
                                    if (!folderAccess.hasPersistedReadWriteAccess(manifest.destinationUri)) {
                                        throw SecurityException("Destination folder access was revoked before chapter download.")
                                    }
                                    reportProgress(manifest.batchId, "Downloading chapter ${index + 1} of ${manifest.chapters.size}")
                                    val pageDirectory = File(work, "pages")
                                    val onPageComplete: suspend (Int, Int) -> Unit = { completed, total ->
                                        if (completed % 4 == 0 || completed == total) {
                                            val chapter = update(progress, index, cancellation) {
                                                it.copy(pagesCompleted = if (completed == 0) 0 else maxOf(it.pagesCompleted, completed), totalPages = total)
                                            }
                                            reportProgress(manifest.batchId,
                                                "Downloading chapter ${index + 1} of ${manifest.chapters.size}: ${chapter.pagesCompleted} of $total pages")
                                        }
                                    }
                                    val pages = if (selected.mangaDexChapterId != null) {
                                        mangaDexResolver.download(selected.mangaDexChapterId, pageDirectory, child, retryAfterGate, onPageComplete)
                                    } else {
                                        val fetched = fetcher.fetch(selected.url, child)
                                        val imageUrls = withContext(Dispatchers.Default) { parseImages(fetched.html, fetched.finalUrl) }
                                        checkActive(child)
                                        update(progress, index, cancellation) { it.copy(totalPages = imageUrls.size, pagesCompleted = 0) }
                                        transfer.downloadChapter(imageUrls, pageDirectory, child, retryAfterGate,
                                            onPageComplete = onPageComplete,
                                            sourceUrl = selected.url.takeIf { MangaUrlPolicy.sourceForDocumentOrNull(it) != null })
                                    }
                                    checkActive(cancellation)
                                    val output = packageFile(batchDirectory, index, format)
                                    requireExpectedPath(downloadRecord.workDirectory, work)
                                    update(progress, index, cancellation) {
                                        it.copy(state = ChapterRunState.PACKAGING, packagePath = output.absolutePath)
                                    }
                                    resumablePackage = output
                                    readyPages = pages.files
                                }
                                val output = checkNotNull(resumablePackage)
                                checkActive(cancellation)
                                ready.send(Ready(index, selected, child, output, readyPages))
                                handedOff = true
                            } catch (failure: BatchPublicationSafetyFailure) {
                                stopSiblings(failure)
                                throw failure
                            } catch (failure: ProgressFailure) {
                                stopSiblings(failure)
                                throw failure
                            } catch (failure: CancellationException) {
                                if (fatalFailure.get() != null) break@chapterLoop
                                if (cancellation.cancelled || Thread.currentThread().isInterrupted ||
                                    !currentCoroutineContext().isActive
                                ) throw failure
                                if (failure is LostBatchOwnership) {
                                    stopSiblings(failure)
                                    break@chapterLoop
                                }
                                try {
                                    settlePublicationFailure(tree, batchDirectory, index, format, progress, cancellation, safLifecycle, safFailure)
                                } catch (recoveryFailure: Exception) {
                                    failure.addSuppressed(recoveryFailure)
                                    stopSiblings(recoveryFailure)
                                    throw recoveryFailure
                                }
                                child.cancel(explicit = false)
                                val message = failure.message?.takeIf(String::isNotBlank) ?: "Chapter processing failed."
                                try {
                                    update(progress, index, cancellation) { it.copy(state = ChapterRunState.FAILED, error = message) }
                                } catch (progressFailure: ProgressFailure) {
                                    stopSiblings(progressFailure)
                                    throw progressFailure
                                } catch (ownershipFailure: LostBatchOwnership) {
                                    stopSiblings(ownershipFailure)
                                    throw ownershipFailure
                                }
                                chapterFailure = "${selected.title}: $message"
                            } catch (failure: Exception) {
                                if (fatalFailure.get() != null) break@chapterLoop
                                if (failure is ProgressFailure || failure is BatchPublicationSafetyFailure) {
                                    stopSiblings(failure)
                                    break@chapterLoop
                                }
                                try {
                                    settlePublicationFailure(tree, batchDirectory, index, format, progress, cancellation, safLifecycle, safFailure)
                                } catch (recoveryFailure: Exception) {
                                    failure.addSuppressed(recoveryFailure)
                                    stopSiblings(recoveryFailure)
                                    throw recoveryFailure
                                }
                                child.cancel(explicit = false)
                                val message = failure.message?.takeIf(String::isNotBlank) ?: "Chapter processing failed."
                                val failureKind = failure.batchFailureKind()
                                val record = try {
                                    update(progress, index, cancellation) {
                                        if (it.state == ChapterRunState.COMPLETE) it
                                        else it.copy(state = ChapterRunState.FAILED, error = message, failureKind = failureKind)
                                    }
                                } catch (progressFailure: ProgressFailure) {
                                    stopSiblings(progressFailure)
                                    throw progressFailure
                                } catch (ownershipFailure: LostBatchOwnership) {
                                    stopSiblings(ownershipFailure)
                                    throw ownershipFailure
                                }
                                if (record.state == ChapterRunState.COMPLETE) {
                                    if (!record.hasVerifiedPublication()) {
                                        val safetyFailure = BatchPublicationSafetyFailure(IOException(
                                            "Completed chapter has no verified publication record."
                                        ))
                                        stopSiblings(safetyFailure)
                                        throw safetyFailure
                                    }
                                    chapterFailure = "${selected.title}: published, but cleanup failed: $message"
                                } else {
                                    failureKinds[index] = failureKind
                                    chapterFailure = "${selected.title}: $message"
                                }
                            } finally {
                                jobCancellation?.dispose()
                                if (!handedOff) {
                                    children.remove(child)
                                    child.settle()
                                    failureByChapter[index] = chapterFailure
                                }
                            }
                        }
                    }
                }
                val finalizer = launch {
                    try {
                        for (item in ready) {
                            val index = item.index
                            val child = item.cancellation
                            val finalizerJob = currentCoroutineContext()[Job]
                            val jobCancellation = finalizerJob?.invokeOnCompletion(
                                onCancelling = true,
                                invokeImmediately = true,
                            ) { cause -> if (cause is CancellationException) child.cancel(explicit = false) }
                            try {
                                checkActive(cancellation)
                                val journal = ProgressPublicationJournal(progress, index)
                                val publisher = SafChapterPublisher(tree, journal, child)
                                if (item.pages != null) {
                                    reportProgress(manifest.batchId, "Packaging chapter ${index + 1} of ${manifest.chapters.size}")
                                    packager.packageChapter(item.pages, format, item.file, child, item.chapter.scanlationGroupCredits)
                                }
                                update(progress, index, cancellation) { it.copy(state = ChapterRunState.PUBLISHING, packagePath = item.file.absolutePath, error = null) }
                                val candidate = ChapterFileNames.candidate(index + 1,
                                    manifest.storyName ?: ChapterFileNames.storyNameFromUrl(manifest.storyUrl), format,
                                    item.chapter.number, item.chapter.scanlationGroupCredits)
                                val (length, sha256) = digest(item.file)
                                safLocked(safLifecycle, safFailure) {
                                    try {
                                        val published = publisher.publish(FileInputStream(item.file), candidate, length, sha256)
                                        markComplete(progress, index, cancellation, published)
                                        journal.clear(published.token)
                                    } catch (failure: Exception) {
                                        if (failure is CancellationException && cancellation.cancelled) throw failure
                                        try { settlePublicationFailureLocked(tree, batchDirectory, index, format, progress, cancellation) }
                                        catch (recoveryFailure: Exception) {
                                            safFailure.compareAndSet(null, recoveryFailure)
                                            failure.addSuppressed(recoveryFailure)
                                            throw BatchPublicationSafetyFailure(failure)
                                        }
                                        throw failure
                                    }
                                }
                                cleanupChapterPaths(batchDirectory, index, format, chapter(progress, index))
                                clearChapterPaths(progress, index, cancellation)
                            } catch (failure: Exception) {
                                if (failure is CancellationException && cancellation.cancelled) throw failure
                                val message = failure.message?.takeIf(String::isNotBlank) ?: "Chapter processing failed."
                                if (failure is ProgressFailure || failure is BatchPublicationSafetyFailure || failure is LostBatchOwnership) {
                                    stopSiblings(failure)
                                    throw failure
                                }
                                try { settlePublicationFailure(tree, batchDirectory, index, format, progress, cancellation, safLifecycle, safFailure) }
                                catch (recoveryFailure: Exception) { failure.addSuppressed(recoveryFailure); stopSiblings(recoveryFailure); throw recoveryFailure }
                                val failureKind = failure.batchFailureKind()
                                try { update(progress, index, cancellation) { if (it.state == ChapterRunState.COMPLETE) it else it.copy(state = ChapterRunState.FAILED, error = message, failureKind = failureKind) } }
                                catch (fatal: Exception) { stopSiblings(fatal); throw fatal }
                                failureByChapter[index] = "${item.chapter.title}: $message"
                                failureKinds[index] = failureKind
                            } finally {
                                jobCancellation?.dispose()
                                children.remove(child)
                                child.settle()
                            }
                        }
                    } catch (failure: Exception) {
                        stopSiblings(failure)
                        workers.forEach { it.cancel() }
                        throw failure
                    }
                }
                workers.joinAll()
                ready.close()
                finalizer.join()
                fatalFailure.get()?.let { throw it }
                failureByChapter.filterNotNull() to failureKinds.toList()
                } finally {
                    cancellationBridge.close()
                }
            }
            if (failures.isEmpty()) BatchRunResult.Complete else BatchRunResult.Failure(
                failures.joinToString("\n"),
                if (failureKinds.any { it == BatchFailureKind.PERMANENT }) BatchFailureKind.PERMANENT else BatchFailureKind.RETRYABLE,
            )
        } catch (cancelled: CancellationException) {
            if (cancellation.explicitlyCancelled) BatchRunResult.Failure("Batch cancelled.", BatchFailureKind.CANCELLED)
            else BatchRunResult.Failure("Batch stopped and can resume.", BatchFailureKind.RETRYABLE)
        } catch (failure: ProgressFailure) {
            BatchRunResult.Failure(failure.message ?: "Batch progress could not be saved.", BatchFailureKind.RETRYABLE)
        } catch (failure: Exception) {
            val message = failure.message?.takeIf(String::isNotBlank) ?: "Chapter processing failed."
            BatchRunResult.Failure(message, failure.batchFailureKind())
        }
    }

    private fun batchDirectory(batchId: String): File {
        require(batchId.isNotBlank() && File(batchId).name == batchId && batchId != "." && batchId != "..") {
            "Batch identity is invalid."
        }
        val root = batchRoot.canonicalFile
        val directory = File(root, batchId).canonicalFile
        require(directory.parentFile == root) { "Batch work directory is outside app-private storage." }
        return directory
    }

    private fun workDirectory(batchDirectory: File, index: Int) = File(batchDirectory, "chapter-${index + 1}").canonicalFile

    private fun packageFile(batchDirectory: File, index: Int, format: ChapterOutputFormat): File =
        File(workDirectory(batchDirectory, index), "chapter.${format.name.lowercase()}").canonicalFile

    private fun cleanupChapterPaths(batchDirectory: File, index: Int, format: ChapterOutputFormat, record: BatchChapterRecord,
        cancellation: BatchCancellation = BatchCancellation()) {
        checkActive(cancellation)
        val work = workDirectory(batchDirectory, index)
        requireExpectedPath(record.workDirectory, work)
        val packaged = packageFile(batchDirectory, index, format)
        requireExpectedPath(record.packagePath, packaged)
        cleanup(work)
    }

    private fun cleanup(file: File) {
        if (file.exists() && !file.deleteRecursively()) throw IOException("Could not clean chapter work files.")
    }

    private suspend fun settlePublicationFailure(
        tree: SafDocumentTree,
        batchDirectory: File,
        index: Int,
        format: ChapterOutputFormat,
        progress: BatchProgress,
        cancellation: BatchCancellation,
        safLifecycle: Mutex,
        safFailure: AtomicReference<Throwable?>,
    ) = safLocked(safLifecycle, safFailure) {
        try {
            settlePublicationFailureLocked(tree, batchDirectory, index, format, progress, cancellation)
        } catch (failure: Exception) {
            safFailure.compareAndSet(null, failure)
            throw BatchPublicationSafetyFailure(failure)
        }
    }

    private suspend fun <T> safLocked(
        mutex: Mutex,
        safFailure: AtomicReference<Throwable?>,
        action: suspend () -> T,
    ): T = mutex.withLock {
        safFailure.get()?.let { throw BatchPublicationSafetyFailure(it) }
        action()
    }

    private suspend fun settlePublicationFailureLocked(
        tree: SafDocumentTree,
        batchDirectory: File,
        index: Int,
        format: ChapterOutputFormat,
        progress: BatchProgress,
        cancellation: BatchCancellation,
    ) {
        val journal = ProgressPublicationJournal(progress, index)
        if (journal.read() == null) return
        val recovered = SafChapterPublisher(tree, journal, cancellation).recover()
        if (recovered != null) {
            markComplete(progress, index, cancellation, recovered)
            journal.clear(recovered.token)
            val completed = chapter(progress, index)
            cleanupChapterPaths(batchDirectory, index, format, completed, cancellation)
            clearChapterPaths(progress, index, cancellation)
        } else {
            check(journal.read() == null) { "Prior publication ownership could not be resolved." }
        }
    }

    private class BatchPublicationSafetyFailure(cause: Throwable) : IOException(
        "Could not resolve failed chapter publication; stopping batch.", cause,
    )

    private fun requireExpectedPath(recorded: String?, expected: File) {
        if (recorded != null) require(File(recorded).canonicalFile == expected.canonicalFile) {
            "Persisted chapter path is outside its batch work directory."
        }
    }

    private suspend fun markComplete(
        progress: BatchProgress,
        index: Int,
        cancellation: BatchCancellation,
        result: PublishedChapter,
    ) {
        val journal = chapter(progress, index).publicationStateJson?.let(PublicationRecord::decode)
        require(journal?.state == PublicationState.COMPLETE && journal.token == result.token &&
            journal.finalUri == result.uri && journal.expectedName == result.name &&
            journal.expectedLength == result.length && journal.expectedSha256.equals(result.sha256, true)
        ) { "Published chapter has no matching durable verification record." }
        update(progress, index, cancellation) {
            it.copy(
                state = ChapterRunState.COMPLETE,
                publishedUri = result.uri,
                publishedName = result.name,
                publishedLength = result.length,
                publishedSha256 = result.sha256,
                error = null,
            )
        }
    }

    private suspend fun clearChapterPaths(progress: BatchProgress, index: Int, cancellation: BatchCancellation) {
        update(progress, index, cancellation) { it.copy(workDirectory = null, packagePath = null, error = null) }
    }

    private suspend fun chapter(progress: BatchProgress, index: Int): BatchChapterRecord =
        try { progress.chapter(index) ?: throw LostBatchOwnership() }
        catch (failure: CancellationException) { throw failure }
        catch (failure: Exception) { throw ProgressFailure(failure) }

    private suspend fun update(
        progress: BatchProgress,
        index: Int,
        cancellation: BatchCancellation,
        change: (BatchChapterRecord) -> BatchChapterRecord,
    ): BatchChapterRecord {
        checkActive(cancellation)
        try { return progress.updateChapter(index, change) ?: throw LostBatchOwnership() }
        catch (failure: CancellationException) { throw failure }
        catch (failure: Exception) { throw ProgressFailure(failure) }
    }

    private fun checkActive(cancellation: BatchCancellation) {
        if (cancellation.cancelled || Thread.currentThread().isInterrupted) throw CancellationException("Batch cancelled.")
    }

    private fun digest(file: File): Pair<Long, String> {
        val digest = MessageDigest.getInstance("SHA-256")
        var length = 0L
        file.inputStream().use { input ->
            val buffer = ByteArray(COPY_BUFFER_SIZE)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                length += count
                digest.update(buffer, 0, count)
            }
        }
        return length to digest.digest().toHex()
    }

    private fun ByteArray.toHex() = joinToString("") { "%02x".format(it) }

    private inner class ProgressPublicationJournal(
        private val progress: BatchProgress,
        private val index: Int,
    ) : PublicationJournal {
        override suspend fun save(record: PublicationRecord) {
            val saved = try { progress.updateChapter(index) {
                require(it.state == ChapterRunState.PUBLISHING) { "Publication journal is outside the publishing stage." }
                it.copy(publicationStateJson = record.encode())
            } } catch (failure: CancellationException) { throw failure }
            catch (failure: Exception) { throw ProgressFailure(failure) }
            if (saved == null) throw LostBatchOwnership()
        }

        override suspend fun read(): PublicationRecord? =
            try { (progress.chapter(index) ?: throw LostBatchOwnership())
                .publicationStateJson?.let(PublicationRecord::decode) }
            catch (failure: CancellationException) { throw failure }
            catch (failure: Exception) { throw ProgressFailure(failure) }

        override suspend fun clear(token: String) {
            val current = read() ?: return
            check(current.token == token) { "Publication journal token changed." }
            val saved = try { progress.updateChapter(index) {
                check(it.publicationStateJson?.let(PublicationRecord::decode)?.token == token) {
                    "Publication journal token changed."
                }
                it.copy(publicationStateJson = null)
            } } catch (failure: CancellationException) { throw failure }
            catch (failure: Exception) { throw ProgressFailure(failure) }
            if (saved == null) throw LostBatchOwnership()
        }
    }

    private object NoopPublicationJournal : PublicationJournal {
        override suspend fun save(record: PublicationRecord) = Unit
        override suspend fun read(): PublicationRecord? = null
        override suspend fun clear(token: String) = Unit
    }

    private companion object {
        const val COPY_BUFFER_SIZE = 32 * 1024
    }

    private class LostBatchOwnership : CancellationException("Batch was cancelled or is no longer active.")

    private class ProgressFailure(cause: Exception) : IOException("Batch progress could not be saved.", cause)
}
