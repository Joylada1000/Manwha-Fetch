package com.joylada.mahwafetch

import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpServer
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.URI
import java.nio.file.Files
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.runBlocking
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** Informational paired benchmark; run same harness on v0.1.2 and v0.1.3. */
class BatchTransferBenchmarkTest {
    @Rule @JvmField val temporaryFolder = TemporaryFolder()

    @Test fun printsPairedChapterConcurrencyResultsAsCsv() = runBlocking {
        val version = System.getenv("BENCHMARK_VERSION") ?: "unspecified"
        println("benchmark_version,cap,run,chapters,pages,body_bytes,delay_ms,manifest_max_downloading,http_max_in_flight,wall_ms,pages_per_second")
        repeat(MEASURED_RUNS) { runIndex ->
            val caps = if (runIndex % 2 == 0) listOf(2, 4) else listOf(4, 2)
            for (cap in caps) {
            BenchmarkServer().use { workload ->
                val records = (1..CHAPTERS).map { chapter ->
                    BatchChapterRecord("Chapter $chapter", workload.url("/chapter/$chapter"), chapter.toString())
                }.toMutableList()
                val progress = RecordingProgress(records)
                val tree = BenchmarkTree()
                val runner = UpMangaBatchRunner(
                    batchRoot = File(temporaryFolder.root, "$version-$cap-$runIndex"),
                    folderAccess = FolderAccessCheck { true },
                    fetcher = UpMangaChapterFetcher(::localUrl),
                    parseImages = { _, chapterUrl -> (1..PAGES_PER_CHAPTER).map { "$chapterUrl/page/$it" } },
                    transfer = PageTransfer(validateUrl = ::localUrl,
                        atomicRename = { source, destination -> Files.move(File(source).toPath(), File(destination).toPath(), ATOMIC_MOVE) }),
                    packager = ChapterPackager(backend = BenchmarkPackager,
                        atomicRename = { source, destination -> Files.move(File(source).toPath(), File(destination).toPath(), ATOMIC_MOVE) }),
                    openTree = { tree },
                )
                val manifest = BatchManifest("bench-$cap-$runIndex", workload.url("/story"), ChapterOutputFormat.CBZ.name,
                    "content://benchmark/tree", records.toList(), BatchState.RUNNING, true,
                    SchedulerBranch.WORK_MANAGER, "benchmark", 1, chapterConcurrency = cap)
                val started = System.nanoTime()
                val result = runner.run(manifest, BatchCancellation(), progress)
                val elapsed = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started).coerceAtLeast(1)
                check(result == BatchRunResult.Complete) { "benchmark workload failed: $result" }
                check(workload.requests.get() == CHAPTERS * PAGES_PER_CHAPTER) { "unexpected page request count" }
                val pages = CHAPTERS * PAGES_PER_CHAPTER
                println("$version,$cap,${runIndex + 1},$CHAPTERS,$pages,$BODY_BYTES,$PAGE_DELAY_MS,${progress.maximumDownloading},${workload.maximumInFlight.get()},$elapsed,${"%.2f".format(pages * 1000.0 / elapsed)}")
            }
            }
        }
    }

    private class RecordingProgress(private val records: MutableList<BatchChapterRecord>) : BatchProgress {
        var maximumDownloading = 0
            private set
        override suspend fun chapter(index: Int): BatchChapterRecord? = synchronized(records) { records.getOrNull(index) }
        override suspend fun updateChapter(index: Int, update: (BatchChapterRecord) -> BatchChapterRecord): BatchChapterRecord? = synchronized(records) {
            val old = records.getOrNull(index) ?: return null
            update(old).also { records[index] = it; maximumDownloading = maxOf(maximumDownloading, records.count { row -> row.state == ChapterRunState.DOWNLOADING }) }
        }
    }

    private class BenchmarkServer : AutoCloseable {
        private val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        private val executor = Executors.newCachedThreadPool()
        val requests = AtomicInteger()
        private val inFlight = AtomicInteger()
        val maximumInFlight = AtomicInteger()
        init {
            server.executor = executor
            server.createContext("/") { exchange ->
                val path = exchange.requestURI.path
                if (path.matches(Regex("/chapter/[1-4]"))) respond(exchange, "text/html", path.toByteArray())
                else {
                    val active = inFlight.incrementAndGet()
                    maximumInFlight.updateAndGet { maxOf(it, active) }
                    requests.incrementAndGet()
                    try { Thread.sleep(PAGE_DELAY_MS.toLong()); respond(exchange, "image/png", PNG_BODY) }
                    finally { inFlight.decrementAndGet() }
                }
            }
            server.start()
        }
        fun url(path: String) = "http://127.0.0.1:${server.address.port}$path"
        override fun close() { server.stop(0); executor.shutdownNow() }
    }

    private class BenchmarkTree : SafDocumentTree {
        private val docs = linkedMapOf<String, Pair<String, ByteArray>>()
        private var next = 0
        override fun list() = synchronized(docs) { docs.map { (id, value) -> SafDocument("content://benchmark/$id", id, value.first, value.second.size.toLong()) } }
        override fun create(name: String, mimeType: String): SafDocument? = synchronized(docs) {
            if (docs.values.any { it.first == name }) return null
            val id = "doc-${++next}"; docs[id] = name to byteArrayOf()
            SafDocument("content://benchmark/$id", id, name, 0)
        }
        override fun openWrite(document: SafDocument): OutputStream = object : ByteArrayOutputStream() {
            override fun close() { synchronized(docs) { docs[document.id] = docs.getValue(document.id).first to toByteArray() } }
        }
        override fun openRead(document: SafDocument) = synchronized(docs) { docs.getValue(document.id).second.inputStream() }
        override fun rename(document: SafDocument, name: String): SafDocument? = synchronized(docs) {
            if (docs.any { it.key != document.id && it.value.first.equals(name, true) }) return null
            val bytes = docs.getValue(document.id).second; docs[document.id] = name to bytes
            SafDocument(document.uri, document.id, name, bytes.size.toLong())
        }
        override fun delete(document: SafDocument) = synchronized(docs) { docs.remove(document.id) != null }
    }

    private object BenchmarkPackager : ChapterPackagerBackend {
        override fun bounds(file: File) = ChapterImageBounds(1, 1)
        override fun decode(file: File, sampleSize: Int) = object : DecodedChapterPage {
            override val width = 1; override val height = 1; override fun recycle() = Unit
        }
        override fun createPdf(output: OutputStream): ChapterPdfSink = error("CBZ benchmark")
    }

    private fun localUrl(value: String): URI = URI(value).also { require(it.scheme == "http" && it.host == "127.0.0.1") }

    private companion object {
        const val CHAPTERS = 4
        const val PAGES_PER_CHAPTER = 12
        const val BODY_BYTES = 256 * 1024
        const val PAGE_DELAY_MS = 40
        const val MEASURED_RUNS = 5
        val PNG_BODY: ByteArray = ByteArray(BODY_BYTES).also { body ->
            val image = java.awt.image.BufferedImage(1, 1, java.awt.image.BufferedImage.TYPE_INT_RGB)
            val encoded = ByteArrayOutputStream().also { javax.imageio.ImageIO.write(image, "png", it) }.toByteArray()
            encoded.copyInto(body)
        }
    }
}

private fun respond(exchange: HttpExchange, type: String, body: ByteArray) {
    exchange.responseHeaders.add("Content-Type", type)
    exchange.sendResponseHeaders(200, body.size.toLong())
    exchange.responseBody.use { it.write(body) }
}
