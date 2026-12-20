package com.joylada.mahwafetch

import com.sun.net.httpserver.HttpServer
import java.net.InetSocketAddress
import java.net.URI
import java.net.URL
import java.net.HttpURLConnection
import java.io.IOException
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test

class UpMangaChapterFetcherTest {
    private lateinit var server: HttpServer
    private lateinit var base: String

    @Before fun startServer() {
        server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.start()
        base = "http://127.0.0.1:${server.address.port}"
    }

    @After fun stopServer() { server.stop(0) }

    @Test fun followsAllowedRedirectAndReturnsFinalUrl() = runBlocking {
        server.createContext("/start") { exchange ->
            exchange.responseHeaders.add("Location", "/chapter")
            exchange.sendResponseHeaders(302, -1)
            exchange.close()
        }
        server.createContext("/chapter") { it.respond(200, "text/html; charset=UTF-8", "<html>ok</html>") }
        val result = fetcher().fetch("$base/start", BatchCancellation())
        assertEquals("<html>ok</html>", result.html)
        assertEquals("$base/chapter", result.finalUrl)
    }

    @Test fun validatesRedirectTargetBeforeOpeningIt() = runBlocking {
        server.createContext("/start") { exchange ->
            exchange.responseHeaders.add("Location", "/blocked")
            exchange.sendResponseHeaders(302, -1)
            exchange.close()
        }
        val opened = mutableListOf<String>()
        val fetcher = fetcher(
            validate = { value ->
                val uri = URI(value)
                require(uri.host == "127.0.0.1" && uri.path != "/blocked") { "blocked target" }
                uri
            },
            opened = opened,
        )
        try {
            fetcher.fetch("$base/start", BatchCancellation())
            fail("Expected redirect validation failure")
        } catch (_: IllegalArgumentException) { }
        assertEquals(listOf("$base/start"), opened)
    }

    @Test fun rejectsUnexpectedTypeAndOversizedHtml() = runBlocking {
        server.createContext("/type") { it.respond(200, "application/json", "{}") }
        server.createContext("/large") { it.respond(200, "text/html", "x".repeat(4 * 1024 * 1024 + 1)) }
        assertFetchFails("/type", "content type")
        assertFetchFails("/large", "size limit")
    }

    @Test fun retriesTransientServerFailureWithinBound() = runBlocking {
        val attempts = AtomicInteger()
        server.createContext("/retry") { exchange ->
            if (attempts.incrementAndGet() < 3) exchange.respond(503, "text/plain", "retry")
            else exchange.respond(200, "application/xhtml+xml", "<p>ready</p>")
        }
        val result = fetcher().fetch("$base/retry", BatchCancellation())
        assertEquals("<p>ready</p>", result.html)
        assertEquals(3, attempts.get())
    }

    @Test fun retriesRateLimitUsingRetryAfter() = runBlocking {
        val attempts = AtomicInteger()
        server.createContext("/rate-limited") { exchange ->
            if (attempts.incrementAndGet() == 1) {
                exchange.responseHeaders.add("Retry-After", "0")
                exchange.respond(429, "text/plain", "slow down")
            } else exchange.respond(200, "text/html", "<p>ready</p>")
        }
        assertEquals("<p>ready</p>", fetcher().fetch("$base/rate-limited", BatchCancellation()).html)
        assertEquals(2, attempts.get())
    }

    @Test fun refusesRetryAfterBeyondPolicyLimitInsteadOfRetryingEarly() = runBlocking {
        val attempts = AtomicInteger()
        server.createContext("/long-rate-limit") { exchange ->
            attempts.incrementAndGet()
            exchange.responseHeaders.add("Retry-After", "120")
            exchange.respond(429, "text/plain", "slow down")
        }
        try {
            fetcher().fetch("$base/long-rate-limit", BatchCancellation())
            fail("Expected a visible long Retry-After failure")
        } catch (failure: IOException) {
            assertTrue(failure.message.orEmpty().contains("60-second retry limit"))
        }
        assertEquals(1, attempts.get())
    }

    @Test fun rateLimitRetriesStayBoundedAndCancellationInterruptsBackoff() = runBlocking {
        val attempts = AtomicInteger()
        server.createContext("/always-rate-limited") { exchange ->
            attempts.incrementAndGet()
            exchange.responseHeaders.add("Retry-After", "0")
            exchange.respond(429, "text/plain", "slow down")
        }
        try {
            fetcher().fetch("$base/always-rate-limited", BatchCancellation())
            fail("Expected bounded retry failure")
        } catch (failure: IOException) {
            assertTrue(failure.message.orEmpty().contains("bounded retries"))
        }
        assertEquals(3, attempts.get())

        val waitingAttempts = AtomicInteger()
        server.createContext("/cancel-backoff") { exchange ->
            waitingAttempts.incrementAndGet()
            exchange.responseHeaders.add("Retry-After", "60")
            exchange.respond(429, "text/plain", "slow down")
        }
        val request = launch { fetcher().fetch("$base/cancel-backoff", BatchCancellation()) }
        while (waitingAttempts.get() == 0) yield()
        request.cancelAndJoin()
        assertEquals(1, waitingAttempts.get())
    }

    @Test fun batchCancellationInterruptsRetryAfterBackoff() = runBlocking {
        val attempts = AtomicInteger()
        server.createContext("/batch-cancel-backoff") { exchange ->
            attempts.incrementAndGet()
            exchange.responseHeaders.add("Retry-After", "60")
            exchange.respond(429, "text/plain", "slow down")
        }
        val cancellation = BatchCancellation()
        val request = async { fetcher().fetch("$base/batch-cancel-backoff", cancellation) }
        withTimeout(1_000) {
            while (attempts.get() == 0) delay(5)
            // Let the 429 response unwind into its Retry-After wait before signaling batch cancellation.
            delay(100)
            cancellation.cancel(explicit = true)
            try {
                request.await()
                fail("Expected batch cancellation")
            } catch (_: kotlinx.coroutines.CancellationException) { }
        }
        assertEquals(1, attempts.get())
    }

    @Test fun stopsAfterThreeTransientFailures() = runBlocking {
        val attempts = AtomicInteger()
        server.createContext("/always-fails") { exchange ->
            attempts.incrementAndGet()
            exchange.respond(503, "text/plain", "retry")
        }
        try {
            fetcher().fetch("$base/always-fails", BatchCancellation())
            fail("Expected bounded retry failure")
        } catch (failure: IOException) {
            assertTrue(failure.message.orEmpty().contains("bounded retries"))
        }
        assertEquals(3, attempts.get())
    }

    @Test fun unauthorizedAndForbiddenAreNotRetried() = runBlocking {
        for (status in listOf(401, 403)) {
            val attempts = AtomicInteger()
            server.createContext("/$status") { exchange ->
                attempts.incrementAndGet()
                exchange.respond(status, "text/plain", "denied")
            }
            try {
                fetcher().fetch("$base/$status", BatchCancellation())
                fail("Expected HTTP $status failure")
            } catch (failure: IOException) {
                assertTrue(failure.message.orEmpty().contains("HTTP $status"))
            }
            assertEquals(1, attempts.get())
        }
    }

    private suspend fun assertFetchFails(path: String, message: String) {
        try {
            fetcher().fetch("$base$path", BatchCancellation())
            fail("Expected failure for $path")
        } catch (failure: IOException) {
            assertTrue(failure.message.orEmpty().contains(message))
        }
    }

    private fun fetcher(
        validate: (String) -> URI = ::validateLocal,
        opened: MutableList<String> = mutableListOf(),
    ) = UpMangaChapterFetcher(validate) { url: URL ->
        synchronized(opened) { opened += url.toString() }
        url.openConnection() as HttpURLConnection
    }

    private fun validateLocal(value: String): URI = URI(value).also {
        require(it.scheme == "http" && it.host == "127.0.0.1" && it.port == server.address.port)
    }

    private fun com.sun.net.httpserver.HttpExchange.respond(status: Int, type: String, body: String) {
        val bytes = body.toByteArray()
        responseHeaders.add("Content-Type", type)
        sendResponseHeaders(status, bytes.size.toLong())
        responseBody.use { it.write(bytes) }
    }
}
