package com.joylada.mahwafetch

import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpServer
import java.awt.image.BufferedImage
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.InetSocketAddress
import java.net.URI
import java.nio.file.Files
import java.nio.file.Paths
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import javax.imageio.ImageIO
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class PageTransferTest {
    @Rule @JvmField val temporaryFolder = TemporaryFolder()

    @Test fun sendsGodDoujinRefererForProtectedImageCdn() = runBlocking {
        val referer = AtomicReference<String?>()
        val png = imageBytes("png")
        LocalServer { exchange ->
            referer.set(exchange.requestHeaders.getFirst("Referer"))
            respond(exchange, png, "image/png")
        }.use { server ->
            transfer(openConnection = { java.net.URL(server.url("/page")).openConnection() as java.net.HttpURLConnection })
                .downloadChapter(
                    listOf("https://server1.webtoon168.com/img-api/page.jpeg"),
                    temporaryFolder.newFolder("god-doujin"),
                    BatchCancellation(),
                    PageTransfer.RetryAfterGate(),
                    sourceUrl = "https://god-doujin.com/manga/series/",
                )
            assertEquals("https://god-doujin.com/", referer.get())

            referer.set(null)
            transfer(openConnection = { java.net.URL(server.url("/page")).openConnection() as java.net.HttpURLConnection })
                .downloadChapter(
                    listOf("https://www.go-manga.com/page.jpeg"),
                    temporaryFolder.newFolder("go-manga"),
                    BatchCancellation(),
                    PageTransfer.RetryAfterGate(),
                    sourceUrl = "https://www.go-manga.com/story/",
                )
            assertEquals(null, referer.get())
        }
    }

    @Test
    fun transfersPngAndJpegInSourceOrderWithAtMostSixConcurrentRequests() = runBlocking {
        val png = imageBytes("png")
        val jpeg = imageBytes("jpeg")
        val payloads = listOf(png, jpeg, png, jpeg, png, jpeg)
        val firstSixStarted = CountDownLatch(6)
        val firstFiveFinished = CountDownLatch(5)
        val inFlight = AtomicInteger()
        val maximumInFlight = AtomicInteger()
        val pageProgress = ConcurrentLinkedQueue<Pair<Int, Int>>()
        val completionOrder = mutableListOf<Int>()
        val lock = Any()

        LocalServer { exchange ->
            val index = exchange.requestURI.path.removePrefix("/page/").toInt()
            val active = inFlight.incrementAndGet()
            maximumInFlight.updateAndGet { current -> maxOf(current, active) }
            try {
                firstSixStarted.countDown()
                if (index == 0) assertTrue(firstFiveFinished.await(5, TimeUnit.SECONDS))
                respond(exchange, payloads[index], "image/${if (index % 2 == 0) "png" else "jpeg"}")
                synchronized(lock) { completionOrder += index }
                if (index in 1..5) firstFiveFinished.countDown()
            } finally {
                inFlight.decrementAndGet()
            }
        }.use { server ->
            val urls = payloads.indices.map { server.url("/page/$it") }
            val parent = temporaryFolder.newFolder("ordered")
            val startedAt = System.nanoTime()
            val result = transfer().downloadChapter(urls, parent, BatchCancellation()) { completed, total ->
                pageProgress += completed to total
            }
            val parallelMillis = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startedAt)

            assertTrue("first six requests did not overlap", firstSixStarted.await(1, TimeUnit.SECONDS))
            assertTrue("only one request was in flight", maximumInFlight.get() > 1)
            assertTrue("worker limit exceeded: ${maximumInFlight.get()}", maximumInFlight.get() <= 6)
            assertTrue("page zero completed before delayed peers", completionOrder.first() in 1..5)
            assertEquals(payloads.indices.map { it + 1 }, pageProgress.map { it.first }.sorted())
            assertTrue(pageProgress.all { it.second == payloads.size })
            assertEquals(payloads.indices.map { "page-${(it + 1).toString().padStart(5, '0')}.${if (it % 2 == 0) "png" else "jpg"}" }, result.files.map { it.name })
            result.files.zip(payloads).forEach { (file, bytes) -> assertArrayEquals(bytes, file.readBytes()) }

            val sequentialParent = temporaryFolder.newFolder("sequential")
            val sequentialStartedAt = System.nanoTime()
            urls.forEach { url -> transfer().downloadChapter(listOf(url), sequentialParent, BatchCancellation()) }
            val sequentialMillis = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - sequentialStartedAt)
            println("G005 timing (informational): sequential-six=${sequentialMillis}ms; six-worker=${parallelMillis}ms; ratio=${if (parallelMillis == 0L) "n/a" else "%.2f".format(sequentialMillis.toDouble() / parallelMillis)}")
        }
    }

    @Test fun retryAfterGateIsSharedByConcurrentTransfersAndFreshForNextBatch() = runBlocking {
        val png = imageBytes("png")
        val firstRateLimit = CountDownLatch(1)
        val rateCount = AtomicInteger()
        val rateAt = AtomicLong()
        val otherAt = AtomicLong()
        LocalServer { exchange ->
            if (exchange.requestURI.path == "/rate") {
                if (rateCount.incrementAndGet() == 1) {
                    rateAt.set(System.nanoTime())
                    exchange.responseHeaders.add("Retry-After", "1")
                    respond(exchange, byteArrayOf(), "text/plain", 429)
                    firstRateLimit.countDown()
                } else respond(exchange, png, "image/png")
            } else {
                otherAt.set(System.nanoTime())
                respond(exchange, png, "image/png")
            }
        }.use { server ->
            val transfer = transfer()
            val gate = PageTransfer.RetryAfterGate()
            val rateWork = async(Dispatchers.IO) {
                transfer.downloadChapter(listOf(server.url("/rate")), temporaryFolder.newFolder("rate"), BatchCancellation(), gate)
            }
            assertTrue(firstRateLimit.await(3, TimeUnit.SECONDS))
            delay(150)
            transfer.downloadChapter(listOf(server.url("/other")), temporaryFolder.newFolder("shared"), BatchCancellation(), gate)
            rateWork.await()
            assertTrue("peer request ignored Retry-After", otherAt.get() - rateAt.get() >= TimeUnit.MILLISECONDS.toNanos(800))

            val freshStarted = System.nanoTime()
            transfer.downloadChapter(listOf(server.url("/other")), temporaryFolder.newFolder("fresh"), BatchCancellation(), PageTransfer.RetryAfterGate())
            assertTrue("later batch inherited old Retry-After", TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - freshStarted) < 800)
        }
    }

    @Test
    fun mangaDexValidatorOverridesStaticSourcePolicyAndReportsSuccessfulPageWithoutAuth() = runBlocking {
        val png = imageBytes("png")
        val reports = ConcurrentLinkedQueue<MangaDexPageAttempt>()
        val authorization = ConcurrentLinkedQueue<String?>()
        LocalServer { exchange ->
            authorization += exchange.requestHeaders.getFirst("Authorization")
            exchange.responseHeaders.add("X-Cache", "HIT")
            respond(exchange, png, "image/png")
        }.use { server ->
            val parent = temporaryFolder.newFolder("mangadex-override")
            val validator: (String) -> URI = { URI(it).also { uri -> require(uri.host == "127.0.0.1") } }
            val result = transfer().downloadChapter(
                listOf(server.url("/data/hash/1.jpg")), parent, BatchCancellation(), PageTransfer.RetryAfterGate(),
                sourceUrl = "https://mangadex.org/title/example",
                urlValidator = validator,
                onAttempt = reports::add,
            )
            assertArrayEquals(png, result.files.single().readBytes())
            assertEquals(listOf<String?>(null), authorization.toList())
            assertEquals(1, reports.size)
            val report = reports.single()
            assertEquals(server.url("/data/hash/1.jpg"), report.url)
            assertTrue(report.success)
            assertEquals(png.size.toLong(), report.bytes)
            assertTrue(report.durationMillis >= 0)
            assertTrue(report.cached)
        }
    }

    @Test
    fun mangaDexReportsEachFailedBodyAttemptWithPartialBytesButNotRedirectHops() = runBlocking {
        val png = imageBytes("png")
        val reports = ConcurrentLinkedQueue<MangaDexPageAttempt>()
        val paths = ConcurrentLinkedQueue<String>()
        LocalServer { exchange ->
            paths += exchange.requestURI.path
            if (exchange.requestURI.path == "/redirect") {
                exchange.responseHeaders.add("Location", "/truncated")
                respond(exchange, byteArrayOf(), "text/plain", 302)
            } else {
                exchange.responseHeaders.add("Content-Type", "image/png")
                exchange.responseHeaders.add("X-Cache", "MISS")
                exchange.sendResponseHeaders(200, (png.size + 10).toLong())
                exchange.responseBody.use { it.write(png) }
            }
        }.use { server ->
            val validator: (String) -> URI = { URI(it).also { uri -> require(uri.host == "127.0.0.1") } }
            val failure = runCatching {
                transfer().downloadChapter(
                    listOf(server.url("/redirect")), temporaryFolder.newFolder("mangadex-partial"), BatchCancellation(), PageTransfer.RetryAfterGate(),
                    sourceUrl = "https://mangadex.org/title/example", urlValidator = validator,
                    onAttempt = reports::add,
                )
            }.exceptionOrNull()
            assertTrue(failure is MangaDexManifestRefreshRequired)
            assertEquals(listOf("/redirect", "/truncated", "/redirect", "/truncated", "/redirect", "/truncated"), paths.toList())
            assertEquals(3, reports.size)
            assertTrue(reports.all { !it.success && it.bytes == png.size.toLong() && !it.cached })
            assertTrue(reports.all { it.url.endsWith("/truncated") })
        }
    }

    @Test
    fun mangaDexRefreshFailureIsTypedOnlyForFirstGenerationAndForStaleNodeStatuses() = runBlocking {
        val counts = AtomicInteger()
        LocalServer { exchange ->
            counts.incrementAndGet()
            respond(exchange, byteArrayOf(), "text/plain", 403)
        }.use { server ->
            val validator: (String) -> URI = { URI(it) }
            val first = runCatching {
                transfer().downloadChapter(
                    listOf(server.url("/data/hash/1.jpg")), temporaryFolder.newFolder("first-node"), BatchCancellation(), PageTransfer.RetryAfterGate(),
                    sourceUrl = "https://mangadex.org/title/example", urlValidator = validator,
                )
            }.exceptionOrNull()
            assertTrue(first is MangaDexManifestRefreshRequired)
            val refreshed = runCatching {
                transfer().downloadChapter(
                    listOf(server.url("/data/hash/1.jpg")), temporaryFolder.newFolder("second-node"), BatchCancellation(), PageTransfer.RetryAfterGate(),
                    sourceUrl = "https://mangadex.org/title/example", urlValidator = validator, refreshNodeOnFailure = false,
                )
            }.exceptionOrNull()
            assertTrue(refreshed is PermanentBatchFailure)
            assertEquals(2, counts.get())
        }
    }

    @Test
    fun rejectsInvalidMediaMagicTruncationAndCorruptBodiesAndCleansChapterFiles() = runBlocking {
        val png = imageBytes("png")
        val invalidCases = listOf(
            "false-content-type" to { exchange: HttpExchange -> respond(exchange, png, "text/html") },
            "html-as-image" to { exchange: HttpExchange -> respond(exchange, "<html>blocked</html>".toByteArray(), "image/jpeg") },
            "short-signature-no-length" to { exchange: HttpExchange -> respond(exchange, png.take(5).toByteArray(), "image/png") },
            "truncated-declared-length" to { exchange: HttpExchange ->
                exchange.responseHeaders.add("Content-Type", "image/png")
                exchange.sendResponseHeaders(200, (png.size + 20).toLong())
                exchange.responseBody.use { it.write(png) }
            },
            "random-corrupt" to { exchange: HttpExchange -> respond(exchange, ByteArray(64) { (it * 31).toByte() }, "image/png") },
        )

        LocalServer { exchange ->
            val name = exchange.requestURI.path.removePrefix("/")
            invalidCases.single { it.first == name }.second(exchange)
        }.use { server ->
            invalidCases.forEach { (path, _) ->
                val parent = temporaryFolder.newFolder("failed-$path")
                val failure = runCatching {
                    transfer().downloadChapter(listOf(server.url("/$path")), parent, BatchCancellation())
                }.exceptionOrNull()
                assertTrue("$path unexpectedly succeeded", failure is IOException)
                assertTrue("$path left partial chapter data", parent.listFiles().orEmpty().isEmpty())
            }
        }
    }

    @Test
    fun retriesTransientFailuresWithinBoundAndStopsOnUnauthorizedOrForbidden() = runBlocking {
        val png = imageBytes("png")
        val counts = mutableMapOf<String, AtomicInteger>()
        LocalServer { exchange ->
            val path = exchange.requestURI.path
            val count = counts.getOrPut(path) { AtomicInteger() }.incrementAndGet()
            when (path) {
                "/eventual" -> if (count < 3) respond(exchange, byteArrayOf(), "text/plain", 503) else respond(exchange, png, "image/png")
                "/always-503" -> respond(exchange, byteArrayOf(), "text/plain", 503)
                "/401", "/403" -> respond(exchange, byteArrayOf(), "text/plain", if (path == "/401") 401 else 403)
                else -> error("unexpected path $path")
            }
        }.use { server ->
            transfer().downloadChapter(listOf(server.url("/eventual")), temporaryFolder.newFolder("eventual"), BatchCancellation())
            assertEquals(3, counts.getValue("/eventual").get())

            val exhaustedParent = temporaryFolder.newFolder("exhausted")
            assertTrue(runCatching {
                transfer().downloadChapter(listOf(server.url("/always-503")), exhaustedParent, BatchCancellation())
            }.exceptionOrNull() is IOException)
            assertEquals(3, counts.getValue("/always-503").get())
            assertTrue(exhaustedParent.listFiles().orEmpty().isEmpty())

            listOf("/401", "/403").forEach { path ->
                val parent = temporaryFolder.newFolder("denied-${path.drop(1)}")
                assertTrue(runCatching {
                    transfer().downloadChapter(listOf(server.url(path)), parent, BatchCancellation())
                }.exceptionOrNull() is IOException)
                assertEquals(1, counts.getValue(path).get())
                assertTrue(parent.listFiles().orEmpty().isEmpty())
            }
        }
    }

    @Test
    fun validatesResolvedRedirectTargetBeforeOpeningConnection() = runBlocking {
        val png = imageBytes("png")
        val opened = ConcurrentLinkedQueue<String>()
        LocalServer { exchange ->
            when (exchange.requestURI.path) {
                "/allowed-redirect" -> {
                    exchange.responseHeaders.add("Location", "/final")
                    respond(exchange, byteArrayOf(), "text/plain", 302)
                }
                "/denied-redirect" -> {
                    exchange.responseHeaders.add("Location", "http://evil.example/never-open")
                    respond(exchange, byteArrayOf(), "text/plain", 302)
                }
                "/final" -> respond(exchange, png, "image/png")
                else -> error("unexpected path ${exchange.requestURI.path}")
            }
        }.use { server ->
            val localValidator: (String) -> URI = { value ->
                URI(value).also { uri ->
                    require(uri.scheme == "http" && uri.host == "127.0.0.1" && uri.port == server.port)
                }
            }
            val transfer = transfer(
                validateUrl = localValidator,
                openConnection = { url ->
                    opened += url.toString()
                    url.openConnection() as java.net.HttpURLConnection
                },
            )

            val accepted = transfer.downloadChapter(
                listOf(server.url("/allowed-redirect")),
                temporaryFolder.newFolder("redirect-allowed"),
                BatchCancellation(),
            )
            assertEquals(listOf(server.url("/allowed-redirect"), server.url("/final")), opened.toList())
            assertArrayEquals(png, accepted.files.single().readBytes())

            opened.clear()
            val parent = temporaryFolder.newFolder("redirect-denied")
            val failure = runCatching {
                transfer.downloadChapter(listOf(server.url("/denied-redirect")), parent, BatchCancellation())
            }.exceptionOrNull()
            assertTrue("disallowed redirect unexpectedly succeeded", failure is IllegalArgumentException)
            assertEquals(listOf(server.url("/denied-redirect")), opened.toList())
            assertTrue(parent.listFiles().orEmpty().isEmpty())
        }
    }

    @Test
    fun retryAfterGateDelaysRetriesAndNewPageSubmissionsTogether() = runBlocking {
        val png = imageBytes("png")
        val firstSixStarted = CountDownLatch(6)
        val releasePeers = CountDownLatch(1)
        val rateLimitedReturned = CountDownLatch(1)
        val rateLimitedAt = AtomicLong()
        val newPageStartedAt = AtomicLong()
        val rateAttempts = AtomicInteger()
        val newPageStarted = CountDownLatch(1)

        LocalServer { exchange ->
            when (val path = exchange.requestURI.path) {
                "/rate" -> {
                    firstSixStarted.countDown()
                    if (rateAttempts.incrementAndGet() == 1) {
                        exchange.responseHeaders.add("Retry-After", "1")
                        rateLimitedAt.set(System.nanoTime())
                        respond(exchange, byteArrayOf(), "text/plain", 429)
                        rateLimitedReturned.countDown()
                    } else respond(exchange, png, "image/png")
                }
                "/new-page" -> {
                    firstSixStarted.countDown()
                    newPageStartedAt.set(System.nanoTime())
                    newPageStarted.countDown()
                    respond(exchange, png, "image/png")
                }
                else -> {
                    firstSixStarted.countDown()
                    assertTrue(releasePeers.await(5, TimeUnit.SECONDS))
                    respond(exchange, png, "image/png")
                }
            }
        }.use { server ->
            val urls = listOf("/rate", "/peer-1", "/peer-2", "/peer-3", "/peer-4", "/peer-5", "/new-page")
                .map(server::url)
            val parent = temporaryFolder.newFolder("retry-after")
            val work = async(Dispatchers.IO) { transfer().downloadChapter(urls, parent, BatchCancellation()) }
            assertTrue("six initial requests did not start", firstSixStarted.await(5, TimeUnit.SECONDS))
            assertTrue("rate-limit response was not observed", rateLimitedReturned.await(5, TimeUnit.SECONDS))
            // Let the client consume the 429 before releasing held peer responses.
            delay(100)
            releasePeers.countDown()
            assertTrue("queued page never started", newPageStarted.await(4, TimeUnit.SECONDS))
            val elapsedMillis = TimeUnit.NANOSECONDS.toMillis(newPageStartedAt.get() - rateLimitedAt.get())
            assertTrue("shared Retry-After gate opened early at ${elapsedMillis}ms", elapsedMillis >= 800)
            assertEquals(7, work.await().files.size)
            assertEquals(2, rateAttempts.get())
        }
    }

    @Test
    fun cancellationWakesWorkersWaitingBehindRetryAfterGate() = runBlocking {
        val png = imageBytes("png")
        val firstSixStarted = CountDownLatch(6)
        val releasePeers = CountDownLatch(1)
        val rateLimitedReturned = CountDownLatch(1)
        val peersFinished = CountDownLatch(5)
        val rateAttempts = AtomicInteger()
        val queuedPageStarted = AtomicBoolean()
        val cancellation = BatchCancellation()

        LocalServer { exchange ->
            when (val path = exchange.requestURI.path) {
                "/rate" -> {
                    firstSixStarted.countDown()
                    if (rateAttempts.incrementAndGet() == 1) {
                        exchange.responseHeaders.add("Retry-After", "30")
                        respond(exchange, byteArrayOf(), "text/plain", 429)
                        rateLimitedReturned.countDown()
                    } else respond(exchange, png, "image/png")
                }
                "/queued" -> {
                    queuedPageStarted.set(true)
                    respond(exchange, png, "image/png")
                }
                else -> {
                    firstSixStarted.countDown()
                    assertTrue(releasePeers.await(5, TimeUnit.SECONDS))
                    respond(exchange, png, "image/png")
                    peersFinished.countDown()
                }
            }
        }.use { server ->
            val urls = listOf("/rate", "/peer-1", "/peer-2", "/peer-3", "/peer-4", "/peer-5", "/queued")
                .map(server::url)
            val parent = temporaryFolder.newFolder("cancel-gated")
            val work = async(Dispatchers.IO) {
                runCatching { transfer().downloadChapter(urls, parent, cancellation) }.exceptionOrNull()
            }
            assertTrue(firstSixStarted.await(5, TimeUnit.SECONDS))
            assertTrue(rateLimitedReturned.await(5, TimeUnit.SECONDS))
            delay(100)
            releasePeers.countDown()
            assertTrue("peer responses did not finish", peersFinished.await(5, TimeUnit.SECONDS))
            delay(350) // Let the 250 ms retry backoff finish so both workers reach the gate.
            assertFalse("queued request bypassed Retry-After", queuedPageStarted.get())

            val cancelledAt = System.nanoTime()
            cancellation.cancel(explicit = true)
            val failure = withTimeout(2_000) { work.await() }
            val elapsedMillis = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - cancelledAt)
            assertTrue("transfer did not report cancellation", failure is CancellationException)
            assertTrue("gate cancellation took ${elapsedMillis}ms", elapsedMillis < 2_000)
            assertFalse(queuedPageStarted.get())
            assertTrue(parent.listFiles().orEmpty().isEmpty())
        }
    }

    @Test
    fun cancellationDisconnectsActiveRequestsAndPreventsAdditionalPageStarts() = runBlocking {
        val started = CountDownLatch(1)
        val requestCount = AtomicInteger()
        val cancellationRequested = AtomicBoolean()
        val opensAfterCancellation = AtomicInteger()
        val clientDisconnected = CountDownLatch(1)
        val cancellation = BatchCancellation()
        LocalServer { exchange ->
            requestCount.incrementAndGet()
            exchange.responseHeaders.add("Content-Type", "image/png")
            exchange.sendResponseHeaders(200, 0)
            started.countDown()
            try {
                exchange.responseBody.use { output ->
                    output.write(imageBytes("png"))
                    output.flush()
                    val chunk = ByteArray(32 * 1024)
                    while (true) {
                        output.write(chunk)
                        output.flush()
                    }
                }
            } catch (_: IOException) {
                // Client disconnect is expected after cancellation.
                clientDisconnected.countDown()
            }
        }.use { server ->
            val urls = (0 until 12).map { server.url("/stream/$it") }
            val parent = temporaryFolder.newFolder("cancelled")
            val work = async(Dispatchers.IO) {
                runCatching {
                    transfer(openConnection = { url ->
                        if (cancellationRequested.get()) opensAfterCancellation.incrementAndGet()
                        url.openConnection() as java.net.HttpURLConnection
                    }).downloadChapter(urls, parent, cancellation)
                }.exceptionOrNull()
            }
            assertTrue("request did not reach server", started.await(5, TimeUnit.SECONDS))
            cancellation.cancel(explicit = true)
            cancellationRequested.set(true)
            val failure = work.await()
            assertTrue("transfer did not stop: $failure", failure is CancellationException)
            assertEquals("a connection opened after cancellation", 0, opensAfterCancellation.get())
            assertTrue("active server response did not observe disconnect", clientDisconnected.await(5, TimeUnit.SECONDS))
            assertTrue("more than six requests reached server", requestCount.get() <= 6)
            assertTrue(parent.listFiles().orEmpty().isEmpty())
        }
    }

    private fun transfer(
        openConnection: ((java.net.URL) -> java.net.HttpURLConnection)? = null,
        validateUrl: (String) -> URI = { URI(it) },
    ) =
        PageTransfer(
            validateUrl = validateUrl,
            openConnection = openConnection ?: { it.openConnection() as java.net.HttpURLConnection },
            atomicRename = { source, destination -> Files.move(Paths.get(source), Paths.get(destination), ATOMIC_MOVE) },
        )

    private fun imageBytes(format: String): ByteArray {
        val image = BufferedImage(2, 2, BufferedImage.TYPE_INT_RGB).apply {
            setRGB(0, 0, 0x00FF00)
            setRGB(1, 0, 0xFF0000)
            setRGB(0, 1, 0x0000FF)
            setRGB(1, 1, 0xFFFFFF)
        }
        return ByteArrayOutputStream().use { output ->
            check(ImageIO.write(image, format, output))
            output.toByteArray()
        }
    }

    private fun respond(exchange: HttpExchange, body: ByteArray, contentType: String, status: Int = 200) {
        exchange.responseHeaders.add("Content-Type", contentType)
        exchange.sendResponseHeaders(status, body.size.toLong())
        exchange.responseBody.use { it.write(body) }
    }

    private fun respond(exchange: HttpExchange, body: String, contentType: String) =
        respond(exchange, body.toByteArray(), contentType)

    private class LocalServer(handler: (HttpExchange) -> Unit) : AutoCloseable {
        private val executor = Executors.newCachedThreadPool { task ->
            Thread(task, "page-transfer-test-server").apply { isDaemon = true }
        }
        private val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0).apply {
            setExecutor(this@LocalServer.executor)
            createContext("/") { exchange -> handler(exchange) }
            start()
        }

        val port get() = server.address.port

        fun url(path: String) = "http://127.0.0.1:$port$path"

        override fun close() {
            server.stop(0)
            executor.shutdownNow()
        }
    }
}
