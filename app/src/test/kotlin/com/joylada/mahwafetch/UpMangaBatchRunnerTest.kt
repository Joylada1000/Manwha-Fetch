package com.joylada.mahwafetch

import com.sun.net.httpserver.HttpServer
import java.awt.image.BufferedImage
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.URI
import java.nio.file.Files
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.util.zip.ZipInputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.ExecutorService
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.TimeUnit
import javax.imageio.ImageIO
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class UpMangaBatchRunnerTest {
    @Rule @JvmField val temporaryFolder = TemporaryFolder()
    private lateinit var server: HttpServer
    private lateinit var serverExecutor: ExecutorService
    private lateinit var base: String
    private lateinit var imageBytes: ByteArray
    private val requests = mutableListOf<String>()

    @Before fun startServer() {
        val image = BufferedImage(2, 2, BufferedImage.TYPE_INT_RGB)
        imageBytes = ByteArrayOutputStream().also { ImageIO.write(image, "png", it) }.toByteArray()
        server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        serverExecutor = Executors.newCachedThreadPool()
        server.executor = serverExecutor
        server.createContext("/chapter") { exchange ->
            requests += "/chapter"
            exchange.respond("text/html", "<html>chapter</html>".toByteArray())
        }
        server.createContext("/chapter2") { exchange ->
            requests += "/chapter2"
            exchange.respond("text/html", "<html>chapter 2</html>".toByteArray())
        }
        server.createContext("/image.png") { exchange ->
            requests += "/image.png"
            exchange.respond("image/png", imageBytes)
        }
        server.createContext("/corrupt.png") { exchange ->
            requests += "/corrupt.png"
            exchange.respond("image/png", byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4))
        }
        server.start()
        base = "http://127.0.0.1:${server.address.port}"
    }

    @After fun stopServer() {
        server.stop(0)
        serverExecutor.shutdownNow()
    }

    @Test fun fetchesPackagesPublishesAndPersistsVerifiedChapterProof() = runBlocking {
        val tree = FakeTree()
        val progress = MutableProgress()
        val result = runner(tree).run(manifest(), BatchCancellation(), progress)

        assertEquals(BatchRunResult.Complete, result)
        val chapter = progress.record
        assertEquals(ChapterRunState.COMPLETE, chapter.state)
        assertTrue(chapter.hasVerifiedPublication())
        assertEquals(1, chapter.pagesCompleted)
        assertEquals(1, chapter.totalPages)
        assertEquals(null, chapter.publicationStateJson)
        assertEquals(null, chapter.workDirectory)
        assertEquals(null, chapter.packagePath)
        assertEquals(listOf("/chapter", "/image.png"), requests)
        assertEquals(1, tree.list().size)
        val zip = ZipInputStream(ByteArrayInputStream(tree.list().single().let(tree::bytes)))
        val page = zip.use { input -> input.nextEntry!!.name.also { assertArrayEquals(imageBytes, input.readBytes()) } }
        assertEquals("00001.png", page)
    }

    @Test fun chaptersOverlapUpToSavedConcurrencyAndFailuresDoNotStopPeers() = runBlocking {
        val active = AtomicInteger()
        val maximum = AtomicInteger()
        server.createContext("/slow") { exchange ->
            val now = active.incrementAndGet()
            maximum.updateAndGet { maxOf(it, now) }
            Thread.sleep(150)
            exchange.respond("text/html", "<html>slow</html>".toByteArray())
            active.decrementAndGet()
        }
        server.createContext("/bad") { exchange -> exchange.respond("text/html", "<html>bad</html>".toByteArray()) }
        val records = mutableListOf(
            BatchChapterRecord("Broken Chapter", "$base/bad", "1"),
            BatchChapterRecord("Good Chapter 2", "$base/slow", "2"),
            BatchChapterRecord("Good Chapter 3", "$base/slow", "3"),
        )
        val progress = ListProgress(records)
        val result = runner(FakeTree(), parseImages = { html, _ ->
            if (html.contains("bad")) throw IOException("bad chapter parse")
            throw IOException("peer parse failure")
        }).run(manifest().copy(chapters = records.toList(), chapterConcurrency = 2), BatchCancellation(), progress)

        assertTrue(maximum.get() in 2..2)
        assertTrue(result is BatchRunResult.Failure)
        assertTrue(result.toString(), (result as BatchRunResult.Failure).message.contains("Broken Chapter: bad chapter parse"))
        assertEquals(ChapterRunState.FAILED, records[0].state)
        assertEquals("bad chapter parse", records[0].error)
        assertTrue((result as BatchRunResult.Failure).message.contains("Good Chapter 2: peer parse failure"))
        assertTrue(result.message.contains("Good Chapter 3: peer parse failure"))
        assertEquals(ChapterRunState.FAILED, records[1].state)
        assertEquals(ChapterRunState.FAILED, records[2].state)
    }

    @Test fun permanentParserFailureKindPersistsBeforeFinalizerHandoff() = runBlocking {
        server.createContext("/permanent") { exchange -> exchange.respond("text/html", "chapter".toByteArray()) }
        val chapter = BatchChapterRecord("Invalid chapter", "$base/permanent", "1")
        val progress = ListProgress(mutableListOf(chapter))
        val result = runner(FakeTree(), parseImages = { _, _ -> throw ParseException("No complete reader data") })
            .run(manifest().copy(chapters = listOf(chapter)), BatchCancellation(), progress)

        assertEquals(BatchFailureKind.PERMANENT, (result as BatchRunResult.Failure).kind)
        assertEquals(BatchFailureKind.PERMANENT, progress.chapter(0)?.failureKind)
        assertEquals(ChapterRunState.FAILED, progress.chapter(0)?.state)
    }

    @Test fun fatalProgressFailureCancelsBlockedSiblingBeforePublication() = runBlocking {
        val blocked = CountDownLatch(1)
        val release = CountDownLatch(1)
        server.createContext("/blocked") { exchange ->
            blocked.countDown()
            release.await(3, TimeUnit.SECONDS)
            exchange.respond("text/html", "<html>chapter</html>".toByteArray())
        }
        val records = mutableListOf(
            BatchChapterRecord("Blocked", "$base/blocked", "1"),
            BatchChapterRecord("Broken progress", "$base/chapter2", "2"),
        )
        val progress = object : BatchProgress {
            override suspend fun chapter(index: Int): BatchChapterRecord? = records.getOrNull(index)
            override suspend fun updateChapter(index: Int, update: (BatchChapterRecord) -> BatchChapterRecord): BatchChapterRecord? {
                if (index == 1) {
                    check(blocked.await(2, TimeUnit.SECONDS)) { "blocked sibling did not start" }
                    throw IOException("simulated progress storage failure")
                }
                return update(records[index]).also { records[index] = it }
            }
        }
        val tree = FakeTree()
        val task = async(Dispatchers.IO) {
            runner(tree).run(manifest().copy(chapters = records.toList(), chapterConcurrency = 2), BatchCancellation(), progress)
        }

        assertTrue("sibling did not enter blocked fetch", blocked.await(2, TimeUnit.SECONDS))
        val result = task.await()
        release.countDown()

        assertTrue(result is BatchRunResult.Failure)
        assertTrue((result as BatchRunResult.Failure).message.contains("Batch progress could not be saved"))
        assertTrue("fatal progress failure must prevent publication", tree.list().none { it.name.endsWith(".cbz") })
    }

    @Test fun lostOwnershipDuringFailedRecordPreflightCancelsBlockedSibling() = runBlocking {
        val blocked = CountDownLatch(1)
        val release = CountDownLatch(1)
        server.createContext("/blocked-preflight") { exchange ->
            blocked.countDown()
            release.await(3, TimeUnit.SECONDS)
            exchange.respond("text/html", "<html>chapter</html>".toByteArray())
        }
        val records = mutableListOf(
            BatchChapterRecord("Lost record", "$base/chapter", "1", state = ChapterRunState.FAILED, error = "Saved error"),
            BatchChapterRecord("Blocked peer", "$base/blocked-preflight", "2"),
        )
        val lostRecordReads = AtomicInteger()
        val progress = object : BatchProgress {
            override suspend fun chapter(index: Int): BatchChapterRecord? {
                if (index == 0 && lostRecordReads.incrementAndGet() > 1) {
                    repeat(200) {
                        if (blocked.count == 0L) return null
                        delay(10)
                    }
                    error("peer did not enter blocked fetch")
                }
                return records.getOrNull(index)
            }
            override suspend fun updateChapter(index: Int, update: (BatchChapterRecord) -> BatchChapterRecord): BatchChapterRecord? =
                update(records[index]).also { records[index] = it }
        }
        val tree = FakeTree()
        val task = async(Dispatchers.IO) {
            runner(tree).run(manifest().copy(chapters = records.toList(), chapterConcurrency = 2), BatchCancellation(), progress)
        }

        assertTrue("peer did not enter blocked fetch", blocked.await(2, TimeUnit.SECONDS))
        val result = task.await()
        release.countDown()

        assertTrue(result is BatchRunResult.Failure)
        assertTrue((result as BatchRunResult.Failure).message.contains("Batch stopped and can resume"))
        assertTrue("ownership loss must prevent publication", tree.list().none { it.name.endsWith(".cbz") })
        assertTrue("cancelled peer must not finish fetching", "/image.png" !in requests)
    }

    @Test fun parallelSuccessfulPublicationsFinishAlongsideFailedPeer() = runBlocking {
        server.createContext("/bad") { exchange -> exchange.respond("text/html", "<html>bad</html>".toByteArray()) }
        val tree = FakeTree()
        val records = mutableListOf(
            BatchChapterRecord("Broken Chapter", "$base/bad", "1"),
            BatchChapterRecord("Good Chapter 2", "$base/chapter", "2"),
            BatchChapterRecord("Good Chapter 3", "$base/chapter2", "3"),
        )
        val progress = ListProgress(records)
        val result = runner(tree, parseImages = { html, _ ->
            if (html.contains("bad")) throw IOException("bad chapter parse")
            listOf("$base/image.png")
        }).run(manifest().copy(chapters = records.toList(), chapterConcurrency = 3), BatchCancellation(), progress)

        assertTrue(result is BatchRunResult.Failure)
        assertTrue(result.toString(), (result as BatchRunResult.Failure).message.contains("Broken Chapter: bad chapter parse"))
        assertEquals(listOf(ChapterRunState.FAILED, ChapterRunState.COMPLETE, ChapterRunState.COMPLETE), records.map { it.state })
        assertEquals(2, tree.list().count { it.name.endsWith(".cbz") })
        assertTrue(records.drop(1).all { it.hasVerifiedPublication() && it.publicationStateJson == null })
    }

    @Test fun outOfOrderTransferKeepsDuplicateCandidateNamesAndProofMatchedToSourceRecord() = runBlocking {
        val chapterTwoPackageStarted = CountDownLatch(1)
        val firstImage = pngBytes(0xCC0000)
        val secondImage = pngBytes(0x0000CC)
        server.createContext("/image-one.png") { exchange -> exchange.respond("image/png", firstImage) }
        server.createContext("/image-two.png") { exchange -> exchange.respond("image/png", secondImage) }
        server.createContext("/first-chapter") { exchange ->
            check(chapterTwoPackageStarted.await(3, TimeUnit.SECONDS)) { "chapter 2 did not reach finalizer first" }
            exchange.respond("text/html", "<html>chapter 1</html>".toByteArray())
        }
        val records = mutableListOf(
            BatchChapterRecord("Chapter one", "$base/first-chapter", "2"),
            BatchChapterRecord("Chapter two", "$base/chapter2", "02"),
        )
        val progress = ListProgress(records)
        val backend = object : ChapterPackagerBackend {
            override fun bounds(file: File): ChapterImageBounds {
                if (file.path.contains("chapter-2")) chapterTwoPackageStarted.countDown()
                return PngPackagerBackend.bounds(file)
            }
            override fun decode(file: File, sampleSize: Int) = PngPackagerBackend.decode(file, sampleSize)
            override fun createPdf(output: OutputStream): ChapterPdfSink = error("CBZ test must not create PDF")
        }
        val tree = FakeTree()

        val result = runner(tree, parseImages = { html, _ ->
            listOf("$base/${if (html.contains("chapter 1")) "image-one.png" else "image-two.png"}")
        }, packagerBackend = backend).run(
            manifest().copy(storyName = "Story", chapters = records.toList(), chapterConcurrency = 2),
            BatchCancellation(), progress,
        )

        assertEquals(BatchRunResult.Complete, result)
        assertEquals(listOf(ChapterRunState.COMPLETE, ChapterRunState.COMPLETE), records.map { it.state })
        assertEquals(setOf("2, story.cbz", "2, story (2).cbz"), tree.list().map { it.name.lowercase() }.toSet())
        records.forEachIndexed { index, record ->
            assertTrue(record.hasVerifiedPublication())
            val published = tree.list().single { it.uri == record.publishedUri }
            assertEquals(record.publishedName, published.name)
            val packageBytes = tree.bytes(published)
            assertEquals(packageBytes.size.toLong(), record.publishedLength)
            assertEquals(packageBytes.sha256(), record.publishedSha256)
            val pageBytes = ZipInputStream(ByteArrayInputStream(packageBytes)).use { zip ->
                assertEquals("00001.png", zip.nextEntry!!.name)
                zip.readBytes()
            }
            assertArrayEquals(if (index == 0) firstImage else secondImage, pageBytes)
        }
    }

    @Test fun concurrentChaptersNeverEnterPackageLifecycleTogether() = runBlocking {
        server.createContext("/slow-package") { exchange ->
            Thread.sleep(120)
            exchange.respond("text/html", "<html>chapter</html>".toByteArray())
        }
        val active = AtomicInteger()
        val maximum = AtomicInteger()
        val backend = object : ChapterPackagerBackend {
            override fun bounds(file: File): ChapterImageBounds {
                val count = active.incrementAndGet()
                maximum.updateAndGet { maxOf(it, count) }
                try { Thread.sleep(60) } finally { active.decrementAndGet() }
                return ChapterImageBounds(2, 2)
            }
            override fun decode(file: File, sampleSize: Int) = object : DecodedChapterPage {
                override val width = 2
                override val height = 2
                override fun recycle() = Unit
            }
            override fun createPdf(output: OutputStream): ChapterPdfSink = error("CBZ test must not create PDF")
        }
        val records = mutableListOf(
            BatchChapterRecord("Chapter 1", "$base/slow-package", "1"),
            BatchChapterRecord("Chapter 2", "$base/slow-package", "2"),
            BatchChapterRecord("Chapter 3", "$base/slow-package", "3"),
        )

        val result = runner(FakeTree(), packagerBackend = backend).run(
            manifest().copy(chapters = records.toList(), chapterConcurrency = 3), BatchCancellation(), ListProgress(records),
        )

        assertEquals(BatchRunResult.Complete, result)
        assertEquals(listOf(ChapterRunState.COMPLETE, ChapterRunState.COMPLETE, ChapterRunState.COMPLETE), records.map { it.state })
        assertEquals("chapter packagers overlapped", 1, maximum.get())
    }

    @Test fun nextChapterDownloadsWhilePreviousChapterPackagingIsBlocked() = runBlocking {
        val packaging = CountDownLatch(1)
        val release = CountDownLatch(1)
        val nextDownload = CountDownLatch(1)
        server.createContext("/next") { exchange ->
            nextDownload.countDown()
            exchange.respond("text/html", "<html>next</html>".toByteArray())
        }
        val backend = object : ChapterPackagerBackend {
            override fun bounds(file: File): ChapterImageBounds {
                if (packaging.count == 1L) {
                    packaging.countDown()
                    check(release.await(3, TimeUnit.SECONDS)) { "test packaging release timed out" }
                }
                return ChapterImageBounds(2, 2)
            }
            override fun decode(file: File, sampleSize: Int) = PngPackagerBackend.decode(file, sampleSize)
            override fun createPdf(output: OutputStream): ChapterPdfSink = error("CBZ test must not create PDF")
        }
        val records = mutableListOf(
            BatchChapterRecord("Chapter 1", "$base/chapter", "1"),
            BatchChapterRecord("Chapter 2", "$base/next", "2"),
        )
        val task = async(Dispatchers.IO) {
            runner(FakeTree(), packagerBackend = backend).run(
                manifest().copy(chapters = records.toList(), chapterConcurrency = 2), BatchCancellation(), ListProgress(records),
            )
        }
        assertTrue("first package did not start", packaging.await(2, TimeUnit.SECONDS))
        assertTrue("next chapter download waited for packaging", nextDownload.await(2, TimeUnit.SECONDS))
        release.countDown()
        assertEquals(BatchRunResult.Complete, task.await())
    }

    @Test fun batchCancellationWakesProducersBlockedOnFullHandoff() = runBlocking {
        val packaging = CountDownLatch(1)
        val release = CountDownLatch(1)
        val backend = object : ChapterPackagerBackend {
            override fun bounds(file: File): ChapterImageBounds {
                if (packaging.count == 1L) {
                    packaging.countDown()
                    check(release.await(4, TimeUnit.SECONDS)) { "test packaging release timed out" }
                }
                return ChapterImageBounds(2, 2)
            }
            override fun decode(file: File, sampleSize: Int) = PngPackagerBackend.decode(file, sampleSize)
            override fun createPdf(output: OutputStream): ChapterPdfSink = error("CBZ test must not create PDF")
        }
        val records = (1..4).map { BatchChapterRecord("Chapter $it", "$base/chapter", it.toString()) }.toMutableList()
        val progress = ListProgress(records)
        val cancellation = BatchCancellation()
        val task = async(Dispatchers.IO) {
            runner(FakeTree(), packagerBackend = backend).run(
                manifest().copy(chapters = records.toList(), chapterConcurrency = 2), cancellation, progress,
            )
        }
        assertTrue("finalizer did not begin packaging", packaging.await(2, TimeUnit.SECONDS))
        withTimeout(3000) {
            while (synchronized(records) { records.any { it.state != ChapterRunState.PACKAGING } }) delay(10)
        }
        cancellation.cancel(explicit = true)
        release.countDown()
        val result = task.await()

        assertEquals(BatchRunResult.Failure("Batch cancelled.", BatchFailureKind.CANCELLED), result)
        assertTrue(records.none { it.state == ChapterRunState.COMPLETE })
    }

    @Test fun fatalFinalizerProgressFailureWakesBlockedProducers() = runBlocking {
        val packaging = CountDownLatch(1)
        val release = CountDownLatch(1)
        val backend = object : ChapterPackagerBackend {
            override fun bounds(file: File): ChapterImageBounds {
                if (packaging.count == 1L) {
                    packaging.countDown()
                    check(release.await(4, TimeUnit.SECONDS)) { "test packaging release timed out" }
                }
                return ChapterImageBounds(2, 2)
            }
            override fun decode(file: File, sampleSize: Int) = PngPackagerBackend.decode(file, sampleSize)
            override fun createPdf(output: OutputStream): ChapterPdfSink = error("CBZ test must not create PDF")
        }
        val records = (1..4).map { BatchChapterRecord("Chapter $it", "$base/chapter", it.toString()) }.toMutableList()
        val progress = object : BatchProgress {
            override suspend fun chapter(index: Int) = synchronized(records) { records.getOrNull(index) }
            override suspend fun updateChapter(index: Int, update: (BatchChapterRecord) -> BatchChapterRecord): BatchChapterRecord? {
                synchronized(records) {
                    val old = records.getOrNull(index) ?: return null
                    val next = update(old)
                    if (index == 0 && next.state == ChapterRunState.PUBLISHING) {
                        throw IOException("simulated finalizer progress failure")
                    }
                    return next.also { records[index] = it }
                }
            }
        }
        val task = async(Dispatchers.IO) {
            runner(FakeTree(), packagerBackend = backend).run(
                manifest().copy(chapters = records.toList(), chapterConcurrency = 2), BatchCancellation(), progress,
            )
        }
        assertTrue("finalizer did not begin packaging", packaging.await(2, TimeUnit.SECONDS))
        withTimeout(3000) {
            while (synchronized(records) { records.any { it.state != ChapterRunState.PACKAGING } }) delay(10)
        }
        release.countDown()
        val result = task.await()

        assertTrue(result is BatchRunResult.Failure)
        assertTrue((result as BatchRunResult.Failure).message.contains("Batch progress could not be saved"))
        assertTrue(records[0].state != ChapterRunState.COMPLETE)
    }

    @Test fun handedOffPackagingFailureIsReturnedAndPersisted() = runBlocking {
        val records = mutableListOf(BatchChapterRecord("Broken package", "$base/chapter", "1"))
        val backend = object : ChapterPackagerBackend {
            override fun bounds(file: File): ChapterImageBounds = throw IOException("simulated package failure")
            override fun decode(file: File, sampleSize: Int) = PngPackagerBackend.decode(file, sampleSize)
            override fun createPdf(output: OutputStream): ChapterPdfSink = error("CBZ test must not create PDF")
        }
        val result = runner(FakeTree(), packagerBackend = backend).run(
            manifest().copy(chapters = records.toList()), BatchCancellation(), ListProgress(records),
        )

        assertTrue(result is BatchRunResult.Failure)
        assertTrue((result as BatchRunResult.Failure).message.contains("Broken package: simulated package failure"))
        assertEquals(ChapterRunState.FAILED, records.single().state)
        assertEquals("simulated package failure", records.single().error)
    }

    @Test fun lostFinalizerOwnershipWakesBlockedProducersBeforePublication() = runBlocking {
        val packaging = CountDownLatch(1)
        val release = CountDownLatch(1)
        val firstChapterFinalizing = CountDownLatch(1)
        val sixthChapterClaimed = CountDownLatch(1)
        val backend = object : ChapterPackagerBackend {
            override fun bounds(file: File): ChapterImageBounds {
                if (file.path.contains("chapter-1")) firstChapterFinalizing.countDown()
                if (packaging.count == 1L) {
                    packaging.countDown()
                    check(release.await(4, TimeUnit.SECONDS)) { "test packaging release timed out" }
                }
                return ChapterImageBounds(2, 2)
            }
            override fun decode(file: File, sampleSize: Int) = PngPackagerBackend.decode(file, sampleSize)
            override fun createPdf(output: OutputStream): ChapterPdfSink = error("CBZ test must not create PDF")
        }
        val records = (1..6).map { BatchChapterRecord("Chapter $it", "$base/chapter", it.toString()) }.toMutableList()
        val progress = object : BatchProgress {
            override suspend fun chapter(index: Int): BatchChapterRecord? {
                if (index == 5) sixthChapterClaimed.countDown()
                return synchronized(records) { records.getOrNull(index) }
            }
            override suspend fun updateChapter(index: Int, update: (BatchChapterRecord) -> BatchChapterRecord): BatchChapterRecord? {
                if (index in 1..3 && synchronized(records) { update(records[index]).state == ChapterRunState.PACKAGING }) {
                    check(firstChapterFinalizing.await(3, TimeUnit.SECONDS)) { "chapter 1 did not reach finalizer" }
                    check(sixthChapterClaimed.await(3, TimeUnit.SECONDS)) { "chapter 6 was not claimed after a handoff" }
                }
                synchronized(records) {
                    val old = records.getOrNull(index) ?: return null
                    val next = update(old)
                    if (index == 0 && next.state == ChapterRunState.PUBLISHING) return null
                    return next.also { records[index] = it }
                }
            }
        }
        val tree = FakeTree()
        val task = async(Dispatchers.IO) {
            runner(tree, packagerBackend = backend).run(
                manifest().copy(chapters = records.toList(), chapterConcurrency = 4), BatchCancellation(), progress,
            )
        }
        assertTrue("finalizer did not begin packaging", packaging.await(2, TimeUnit.SECONDS))
        assertTrue("chapter 6 was not claimed", sixthChapterClaimed.await(3, TimeUnit.SECONDS))
        withTimeout(3_000) {
            while (synchronized(records) { records.slice(1..3).any { it.state != ChapterRunState.PACKAGING } }) delay(10)
        }
        release.countDown()
        val result = withTimeout(3_000) { task.await() }

        assertTrue(result is BatchRunResult.Failure)
        assertTrue((result as BatchRunResult.Failure).message.contains("Batch stopped and can resume"))
        assertTrue("ownership loss must stop all waiting producers", records.none { it.state == ChapterRunState.COMPLETE })
        assertTrue("ownership loss must prevent publication", tree.list().none { it.name.endsWith(".cbz") })
    }

    @Test fun unresolvedPublicationJournalBlocksQualificationAndFreshChapterWork() = runBlocking {
        val tree = FakeTree().apply {
            seed(".pending", byteArrayOf())
            seed(".pending", byteArrayOf())
        }
        val unresolved = PublicationRecord("pending-token", PublicationState.CREATE_PENDING, emptyList(), ".pending",
            expectedName = "chapter.cbz", expectedLength = 1, expectedSha256 = "00")
        val records = mutableListOf(
            BatchChapterRecord("Interrupted Chapter", "$base/chapter", "1", state = ChapterRunState.PUBLISHING,
                publicationStateJson = unresolved.encode()),
            BatchChapterRecord("Fresh Chapter", "$base/chapter2", "2"),
        )
        val progress = ListProgress(records)

        val result = runner(tree).run(manifest().copy(chapters = records.toList()), BatchCancellation(), progress)

        assertTrue(result is BatchRunResult.Failure)
        assertTrue((result as BatchRunResult.Failure).message.contains("ambiguous"))
        assertEquals(0, tree.createCount)
        assertEquals(2, tree.list().size)
        assertTrue(requests.isEmpty())
        assertEquals(ChapterRunState.QUEUED, records[1].state)
    }

    @Test fun unresolvedPartialAfterPublicationFailureStopsPeerBeforeItPublishes() = runBlocking {
        val tree = FakeTree(failFirstPartialWrite = true, failPartialDelete = true)
        val records = mutableListOf(
            BatchChapterRecord("Chapter 1", "$base/chapter", "1"),
            BatchChapterRecord("Chapter 2", "$base/chapter2", "2"),
        )
        val result = runner(tree).run(manifest().copy(chapters = records.toList(), chapterConcurrency = 2),
            BatchCancellation(), ListProgress(records))

        assertTrue(result is BatchRunResult.Failure)
        assertTrue((result as BatchRunResult.Failure).message.contains("Could not resolve failed chapter publication"))
        assertTrue(tree.list().none { it.name.endsWith(".cbz") })
        assertEquals(1, tree.list().count { it.name.endsWith(".partial") })
        assertEquals(3, tree.createCount) // two qualification probes and one failed partial
    }

    @Test fun publishingRecoveryCompletesVerifiedOutputWithoutFetchingAgain() = runBlocking {
        val tree = FakeTree()
        val bytes = byteArrayOf(1, 2, 3, 4)
        val published = tree.seed("001 - Chapter 1.cbz", bytes)
        val sha = bytes.sha256()
        val journal = PublicationRecord(
            token = "interrupted-token",
            state = PublicationState.COMPLETE,
            snapshot = emptyList(),
            partialName = ".partial",
            createdUri = published.uri,
            createdId = published.id,
            expectedName = published.name,
            expectedLength = bytes.size.toLong(),
            expectedSha256 = sha,
            finalUri = published.uri,
        )
        val progress = MutableProgress(BatchChapterRecord(
            title = "Chapter 1",
            url = "$base/chapter",
            number = "1",
            state = ChapterRunState.PUBLISHING,
            publicationStateJson = journal.encode(),
            publishedUri = null,
        ))

        assertEquals(BatchRunResult.Complete, runner(tree).run(manifest(), BatchCancellation(), progress))
        assertEquals(ChapterRunState.COMPLETE, progress.record.state)
        assertEquals(published.uri, progress.record.publishedUri)
        assertTrue(progress.record.hasVerifiedPublication())
        assertTrue(progress.record.publicationStateJson == null)
        assertTrue(requests.isEmpty())
        assertEquals(1, tree.list().size)
    }

    @Test fun publishingRecoveryWithoutPackageRestartsFromFirstPage() = runBlocking {
        val tree = FakeTree()
        val work = File(temporaryFolder.root, "batches/test-batch/chapter-1")
        val progress = MutableProgress(BatchChapterRecord(
            title = "Chapter 1",
            url = "$base/chapter",
            number = "1",
            state = ChapterRunState.PUBLISHING,
            workDirectory = work.absolutePath,
            packagePath = File(work, "chapter.cbz").absolutePath,
        ))

        assertEquals(BatchRunResult.Complete, runner(tree).run(manifest(), BatchCancellation(), progress))
        assertEquals(ChapterRunState.COMPLETE, progress.record.state)
        assertEquals(1, progress.record.pagesCompleted)
        assertEquals(1, progress.record.totalPages)
        assertEquals(listOf("/chapter", "/image.png"), requests)
        assertEquals(1, tree.list().size)
    }

    @Test fun retryKeepsVerifiedFirstChapterAndProcessesOnlyFailedSecondChapter() = runBlocking {
        val tree = FakeTree()
        val firstBytes = byteArrayOf(9, 8, 7)
        val published = tree.seed("001 - Chapter 1.cbz", firstBytes)
        val sha = firstBytes.sha256()
        val previous = manifest().copy(
            state = BatchState.FAILED,
            ownsActiveSlot = false,
            chapters = listOf(
                BatchChapterRecord("Chapter 1", "$base/chapter", "1", state = ChapterRunState.COMPLETE,
                    publishedUri = published.uri, publishedName = published.name, publishedLength = firstBytes.size.toLong(),
                    publishedSha256 = sha),
                BatchChapterRecord("Chapter 2", "$base/chapter2", "2", state = ChapterRunState.FAILED, error = "Network failed"),
            ),
        )
        val preparer = runner(tree)
        val prepared = preparer.prepareRetry(previous)
        val retry = previous.copy(batchId = "retry-batch", chapters = prepared, state = BatchState.RUNNING, ownsActiveSlot = true)

        assertEquals(ChapterRunState.COMPLETE, prepared[0].state)
        assertEquals(ChapterRunState.QUEUED, prepared[1].state)
        assertEquals(BatchRunResult.Complete, preparer.run(retry, BatchCancellation(), ListProgress(prepared.toMutableList())))
        assertEquals(listOf("/chapter2", "/image.png"), requests)
        assertEquals(2, tree.list().count { !it.name.startsWith(".upm-probe-") })
    }

    @Test fun resumesQueuedPeerAndPreservesEarlierFailedChapterError() = runBlocking {
        val tree = FakeTree()
        val priorError = "Original network failure"
        val records = mutableListOf(
            BatchChapterRecord("Chapter 1", "$base/chapter", "1", state = ChapterRunState.FAILED, error = priorError),
            BatchChapterRecord("Chapter 2", "$base/chapter2", "2"),
        )
        val batch = manifest().copy(chapters = records.toList())

        val result = runner(tree).run(batch, BatchCancellation(), ListProgress(records))

        assertTrue(result is BatchRunResult.Failure)
        assertTrue((result as BatchRunResult.Failure).message.contains("Chapter 1: $priorError"))
        assertEquals(priorError, records[0].error)
        assertEquals(ChapterRunState.FAILED, records[0].state)
        assertEquals(ChapterRunState.COMPLETE, records[1].state)
        assertEquals(listOf("/chapter2", "/image.png"), requests)
    }

    @Test fun cleanupFailureAfterVerifiedPublicationKeepsCompleteProof() = runBlocking {
        val tree = FakeTree()
        val bytes = byteArrayOf(3, 1, 4)
        val published = tree.seed("001 - Chapter 1.cbz", bytes)
        val sha = bytes.sha256()
        val complete = BatchChapterRecord(
            "Chapter 1", "$base/chapter", "1", state = ChapterRunState.COMPLETE,
            packagePath = File(temporaryFolder.root, "outside.cbz").absolutePath,
            publishedUri = published.uri, publishedName = published.name,
            publishedLength = bytes.size.toLong(), publishedSha256 = sha,
        )
        val progress = MutableProgress(complete)

        val result = runner(tree).run(manifest(), BatchCancellation(), progress)

        assertTrue(result is BatchRunResult.Failure)
        assertTrue((result as BatchRunResult.Failure).message.contains("Chapter 1: published, but cleanup failed"))
        assertEquals(ChapterRunState.COMPLETE, progress.record.state)
        assertTrue(progress.record.hasVerifiedPublication())
        assertEquals(published.uri, progress.record.publishedUri)
        assertTrue(requests.isEmpty())
    }

    @Test fun retryRecoversTerminalPublishingJournalAsCompleteWithoutFetchingAgain() = runBlocking {
        val tree = FakeTree()
        val bytes = byteArrayOf(3, 4, 5)
        val published = tree.seed("001 - Chapter 1.cbz", bytes)
        val journal = PublicationRecord("retry-token", PublicationState.COMPLETE, emptyList(), ".partial",
            published.uri, published.id, published.name, bytes.size.toLong(), bytes.sha256(), published.uri)
        val previous = manifest().copy(state = BatchState.CANCELLED, ownsActiveSlot = false,
            chapters = listOf(BatchChapterRecord("Chapter 1", "$base/chapter", "1",
                state = ChapterRunState.CANCELLED, publicationStateJson = journal.encode())))

        val prepared = runner(tree).prepareRetry(previous)

        assertEquals(ChapterRunState.COMPLETE, prepared.single().state)
        assertEquals(published.uri, prepared.single().publishedUri)
        assertTrue(prepared.single().hasVerifiedPublication())
        assertEquals(null, prepared.single().workDirectory)
        assertTrue(requests.isEmpty())
        assertEquals(1, tree.list().count { it.name == published.name })
    }

    @Test fun retryCleansCancelledPrivateWorkAndResetsProgress() = runBlocking {
        val tree = FakeTree()
        val work = File(temporaryFolder.root, "batches/test-batch/chapter-1").apply { mkdirs() }
        File(work, "stale.page").writeBytes(byteArrayOf(1))
        val previous = manifest().copy(state = BatchState.CANCELLED, ownsActiveSlot = false,
            chapters = listOf(BatchChapterRecord("Chapter 1", "$base/chapter", "1",
                state = ChapterRunState.CANCELLED, workDirectory = work.absolutePath,
                packagePath = File(work, "chapter.cbz").absolutePath, pagesCompleted = 3, totalPages = 5)))

        val prepared = runner(tree).prepareRetry(previous).single()

        assertEquals(ChapterRunState.QUEUED, prepared.state)
        assertEquals(0, prepared.pagesCompleted)
        assertEquals(null, prepared.totalPages)
        assertEquals(null, prepared.workDirectory)
        assertFalse(work.exists())
        assertTrue(requests.isEmpty())
    }

    @Test fun retryCleanupMarkerReconcilesCompletedPublicationJournalFirst() = runBlocking {
        val tree = FakeTree()
        val bytes = byteArrayOf(7, 8, 9)
        val published = tree.seed("001 - Chapter 1.cbz", bytes)
        val journal = PublicationRecord("complete-token", PublicationState.COMPLETE, emptyList(), ".partial",
            published.uri, published.id, published.name, bytes.size.toLong(), bytes.sha256(), published.uri)
        val complete = BatchChapterRecord("Chapter 1", "$base/chapter", "1", state = ChapterRunState.COMPLETE,
            publicationStateJson = journal.encode(), publishedUri = published.uri, publishedName = published.name,
            publishedLength = bytes.size.toLong(), publishedSha256 = bytes.sha256(), retryCleanupPending = true)
        val reservation = manifest().copy(state = BatchState.RETRY_PREPARING, ownsActiveSlot = true, chapters = listOf(complete))

        val prepared = runner(tree).prepareRetry(reservation, BatchCancellation()) { _, _ -> }.single()

        assertEquals(ChapterRunState.COMPLETE, prepared.state)
        assertTrue(prepared.hasVerifiedPublication())
        assertEquals(journal.encode(), prepared.publicationStateJson)
        assertFalse(prepared.retryCleanupPending)
        assertTrue(requests.isEmpty())
        assertEquals(1, tree.list().count { it.name == published.name })
    }

    @Test fun retryUsesPersistedSourceWorkDirectoryAfterInterruptedReservation() = runBlocking {
        val tree = FakeTree()
        val work = File(temporaryFolder.root, "batches/old-work/chapter-1").apply { mkdirs() }
        File(work, "stale.page").writeBytes(byteArrayOf(1))
        val interrupted = BatchChapterRecord("Chapter 1", "$base/chapter", "1", state = ChapterRunState.CANCELLED,
            workDirectory = work.absolutePath, packagePath = File(work, "chapter.cbz").absolutePath)
        val reservation = manifest().copy(batchId = "retry-two", sourceWorkBatchId = "old-work",
            state = BatchState.RETRY_PREPARING, ownsActiveSlot = true, chapters = listOf(interrupted))

        val prepared = runner(tree).prepareRetry(reservation, BatchCancellation()) { _, _ -> }.single()

        assertEquals(ChapterRunState.QUEUED, prepared.state)
        assertFalse(work.exists())
        assertEquals("old-work", reservation.sourceWorkBatchId)
    }

    @Test fun retryPersistsFirstChapterProofBeforeSecondChapterPreparationFails() = runBlocking {
        val tree = FakeTree()
        val firstBytes = byteArrayOf(1, 2, 3)
        val published = tree.seed("001 - Chapter 1.cbz", firstBytes)
        val first = BatchChapterRecord("Chapter 1", "$base/chapter", "1", state = ChapterRunState.COMPLETE,
            publishedUri = published.uri, publishedName = published.name, publishedLength = firstBytes.size.toLong(),
            publishedSha256 = firstBytes.sha256())
        val invalid = BatchChapterRecord("Chapter 2", "$base/chapter2", "2", state = ChapterRunState.FAILED,
            publicationStateJson = "not-json")
        val reservation = manifest().copy(state = BatchState.RETRY_PREPARING, ownsActiveSlot = true,
            chapters = listOf(first, invalid))
        val checkpoints = mutableListOf<BatchChapterRecord>()

        assertTrue(runCatching { runner(tree).prepareRetry(reservation, BatchCancellation()) { index, record ->
            if (index == 0) checkpoints += record
        } }.isFailure)

        val proofCheckpoint = checkpoints.last { !it.retryCleanupPending }
        assertEquals(ChapterRunState.COMPLETE, proofCheckpoint.state)
        assertTrue(proofCheckpoint.hasVerifiedPublication())
        assertEquals(published.uri, proofCheckpoint.publishedUri)
    }

    @Test fun retryPersistsNullJournalAfterSafPartialCleanup() = runBlocking {
        val tree = FakeTree()
        val bytes = byteArrayOf(8, 9)
        val partial = tree.seed(".partial", bytes)
        val journal = PublicationRecord(token = "cleanup-token", state = PublicationState.READY_TO_RENAME,
            snapshot = emptyList(), partialName = ".partial", createdUri = partial.uri, createdId = partial.id,
            expectedName = "chapter.cbz", expectedLength = bytes.size.toLong(), expectedSha256 = bytes.sha256())
        val record = BatchChapterRecord("Chapter 1", "$base/chapter", "1", state = ChapterRunState.FAILED,
            publicationStateJson = journal.encode())
        val reservation = manifest().copy(state = BatchState.RETRY_PREPARING, ownsActiveSlot = true, chapters = listOf(record))
        val checkpoints = mutableListOf<BatchChapterRecord>()

        val prepared = runner(tree).prepareRetry(reservation, BatchCancellation()) { _, chapter -> checkpoints += chapter }.single()

        assertEquals(ChapterRunState.QUEUED, prepared.state)
        assertTrue(checkpoints.any { it.publicationStateJson?.let(PublicationRecord::decode)?.state == PublicationState.CLEANUP_PENDING })
        assertTrue(checkpoints.any { it.publicationStateJson == null && !it.retryCleanupPending })
        assertTrue(tree.list().none { it.uri == partial.uri || it.id == partial.id })
    }

    @Test fun retryDoesNotQualifyDestinationBeforeResolvingOldJournal() = runBlocking {
        val tree = FakeTree().apply {
            seed(".pending", byteArrayOf())
            seed(".pending", byteArrayOf())
        }
        val unresolved = PublicationRecord("pending-token", PublicationState.CREATE_PENDING, emptyList(), ".pending",
            expectedName = "chapter.cbz", expectedLength = 1, expectedSha256 = "00")
        val reservation = manifest().copy(state = BatchState.RETRY_PREPARING, ownsActiveSlot = true,
            chapters = listOf(BatchChapterRecord("Interrupted Chapter", "$base/chapter", "1",
                state = ChapterRunState.FAILED, publicationStateJson = unresolved.encode())))

        assertTrue(runCatching { runner(tree).prepareRetry(reservation, BatchCancellation()) { _, _ -> } }.isFailure)

        assertEquals(0, tree.createCount)
        assertEquals(2, tree.list().size)
    }

    @Test fun retryCleanupIntentReplaysAfterCrash() = runBlocking {
        val tree = FakeTree()
        val work = File(temporaryFolder.root, "batches/test-batch/chapter-1").apply { mkdirs() }
        File(work, "stale.page").writeBytes(byteArrayOf(1))
        val original = BatchChapterRecord("Chapter 1", "$base/chapter", "1", state = ChapterRunState.CANCELLED,
            workDirectory = work.absolutePath, packagePath = File(work, "chapter.cbz").absolutePath)
        val reservation = manifest().copy(state = BatchState.RETRY_PREPARING, ownsActiveSlot = true,
            chapters = listOf(original))
        var checkpoint: BatchChapterRecord? = null

        assertTrue(runCatching {
            runner(tree).prepareRetry(reservation, BatchCancellation()) { _, record ->
                checkpoint = record
                if (record.retryCleanupPending) error("simulated process loss")
            }
        }.isFailure)
        assertTrue(checkNotNull(checkpoint).retryCleanupPending)
        assertTrue(work.exists())

        val replay = reservation.copy(chapters = listOf(checkNotNull(checkpoint)))
        val finished = runner(tree).prepareRetry(replay, BatchCancellation()) { _, record -> checkpoint = record }.single()
        assertFalse(finished.retryCleanupPending)
        assertFalse(work.exists())
    }

    @Test fun cancellationDuringBlockedSafQualificationStopsNextCreate() = runBlocking {
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val tree = FakeTree(onCreate = { name ->
            if (name.contains("-a")) { entered.countDown(); check(release.await(2, TimeUnit.SECONDS)) }
        })
        val reservation = manifest().copy(state = BatchState.RETRY_PREPARING, ownsActiveSlot = true)
        val cancellation = BatchCancellation()
        val task = async(Dispatchers.IO) {
            runCatching { runner(tree).prepareRetry(reservation, cancellation) { _, _ -> } }
        }
        assertTrue(entered.await(2, TimeUnit.SECONDS))
        cancellation.cancel(explicit = true)
        release.countDown()
        assertTrue(task.await().isFailure)
        assertEquals(1, tree.createCount)
    }

    @Test fun corruptImageFailsChapterAndPublishesNoFinalOutput() = runBlocking {
        val tree = FakeTree()
        val progress = MutableProgress()
        val result = runner(tree, parseImages = { _, _ -> listOf("$base/corrupt.png") }, packagerBackend = CorruptAwarePackagerBackend)
            .run(manifest(), BatchCancellation(), progress)

        assertTrue(result is BatchRunResult.Failure)
        assertEquals(ChapterRunState.FAILED, progress.record.state)
        assertTrue(tree.list().none { it.name.endsWith(".cbz") })
    }

    private fun pngBytes(rgb: Int): ByteArray = ByteArrayOutputStream().also { output ->
        ImageIO.write(BufferedImage(2, 2, BufferedImage.TYPE_INT_RGB).apply { setRGB(0, 0, rgb) }, "png", output)
    }.toByteArray()

    private fun runner(
        tree: FakeTree,
        parseImages: (String, String) -> List<String> = { _, _ -> listOf("$base/image.png") },
        packagerBackend: ChapterPackagerBackend = PngPackagerBackend,
    ) = UpMangaBatchRunner(
        batchRoot = File(temporaryFolder.root, "batches"),
        folderAccess = FolderAccessCheck { true },
        fetcher = UpMangaChapterFetcher(::validateLocalUrl),
        parseImages = parseImages,
        transfer = PageTransfer(
            validateUrl = ::validateLocalUrl,
            atomicRename = { source, destination -> Files.move(File(source).toPath(), File(destination).toPath(), ATOMIC_MOVE) },
        ),
        packager = ChapterPackager(
            backend = packagerBackend,
            atomicRename = { source, destination -> Files.move(File(source).toPath(), File(destination).toPath(), ATOMIC_MOVE) },
        ),
        openTree = { tree },
    )

    private fun validateLocalUrl(value: String): URI = URI(value).also {
        require(it.scheme == "http" && it.host == "127.0.0.1")
    }

    private fun manifest() = BatchManifest(
        batchId = "test-batch",
        storyUrl = "$base/story",
        outputFormat = ChapterOutputFormat.CBZ.name,
        destinationUri = "content://fake/tree",
        chapters = listOf(BatchChapterRecord("Chapter 1", "$base/chapter", "1")),
        state = BatchState.RUNNING,
        ownsActiveSlot = true,
        schedulerBranch = SchedulerBranch.WORK_MANAGER,
        schedulerIdentity = "test-work",
        scheduleAttempts = 1,
    )

    private class MutableProgress(initial: BatchChapterRecord = BatchChapterRecord("Chapter 1", "", "1")) : BatchProgress {
        var record = initial
        override suspend fun chapter(index: Int): BatchChapterRecord? = if (index == 0) record else null
        override suspend fun updateChapter(index: Int, update: (BatchChapterRecord) -> BatchChapterRecord): BatchChapterRecord? {
            if (index != 0) return null
            return update(record).also { record = it }
        }
    }

    private class ListProgress(private val records: MutableList<BatchChapterRecord>) : BatchProgress {
        override suspend fun chapter(index: Int): BatchChapterRecord? = synchronized(records) { records.getOrNull(index) }
        override suspend fun updateChapter(index: Int, update: (BatchChapterRecord) -> BatchChapterRecord): BatchChapterRecord? {
            synchronized(records) {
                val old = records.getOrNull(index) ?: return null
                return update(old).also { records[index] = it }
            }
        }
    }

    private object PngPackagerBackend : ChapterPackagerBackend {
        override fun bounds(file: File) = ChapterImageBounds(2, 2)
        override fun decode(file: File, sampleSize: Int) = object : DecodedChapterPage {
            override val width = 2
            override val height = 2
            override fun recycle() = Unit
        }
        override fun createPdf(output: OutputStream): ChapterPdfSink = error("CBZ test must not create PDF")
    }

    private object CorruptAwarePackagerBackend : ChapterPackagerBackend {
        override fun bounds(file: File): ChapterImageBounds {
            val image = ImageIO.read(file) ?: error("Corrupt image")
            return ChapterImageBounds(image.width, image.height)
        }
        override fun decode(file: File, sampleSize: Int) = PngPackagerBackend.decode(file, sampleSize)
        override fun createPdf(output: OutputStream): ChapterPdfSink = error("CBZ test must not create PDF")
    }

    private class FakeTree(
        private val onCreate: (String) -> Unit = {},
        private val failFirstPartialWrite: Boolean = false,
        private val failPartialDelete: Boolean = false,
    ) : SafDocumentTree {
        private data class Node(val id: String, var name: String, var bytes: ByteArray)
        private val nodes = linkedMapOf<String, Node>()
        private var next = 0
        private var partialWriteFailed = false
        var createCount = 0

        @Synchronized fun seed(name: String, bytes: ByteArray): SafDocument {
            val node = Node("doc-${++next}", name, bytes)
            nodes[node.id] = node
            return doc(node)
        }

        @Synchronized override fun list(): List<SafDocument> = nodes.values.map(::doc)

        @Synchronized override fun create(name: String, mimeType: String): SafDocument? {
            createCount++
            onCreate(name)
            if (nodes.values.any { it.name == name }) return null
            val node = Node("doc-${++next}", name, byteArrayOf())
            nodes[node.id] = node
            return doc(node)
        }

        @Synchronized override fun openWrite(document: SafDocument): OutputStream {
            if (failFirstPartialWrite && document.name.endsWith(".partial") && !partialWriteFailed) {
                partialWriteFailed = true
                throw IOException("simulated partial write failure")
            }
            return object : ByteArrayOutputStream() {
            override fun close() {
                synchronized(this@FakeTree) { nodes.getValue(document.id).bytes = toByteArray() }
            }
            }
        }

        @Synchronized override fun openRead(document: SafDocument): InputStream = ByteArrayInputStream(nodes.getValue(document.id).bytes)

        @Synchronized override fun rename(document: SafDocument, name: String): SafDocument? {
            if (nodes.values.any { it.id != document.id && it.name.equals(name, ignoreCase = true) }) return null
            val node = nodes.getValue(document.id)
            node.name = name
            return doc(node)
        }

        @Synchronized override fun delete(document: SafDocument): Boolean {
            if (failPartialDelete && document.name.endsWith(".partial")) return false
            return nodes.remove(document.id) != null
        }
        @Synchronized fun bytes(document: SafDocument): ByteArray = nodes.getValue(document.id).bytes
        private fun doc(node: Node) = SafDocument("content://fake/${node.id}", node.id, node.name, node.bytes.size.toLong())
    }
}

private fun com.sun.net.httpserver.HttpExchange.respond(type: String, body: ByteArray) {
    responseHeaders.add("Content-Type", type)
    sendResponseHeaders(200, body.size.toLong())
    responseBody.use { it.write(body) }
}

private fun ByteArray.sha256(): String = java.security.MessageDigest.getInstance("SHA-256")
    .digest(this).joinToString("") { "%02x".format(it) }
