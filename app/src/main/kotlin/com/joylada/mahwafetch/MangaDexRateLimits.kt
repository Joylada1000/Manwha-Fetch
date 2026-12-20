package com.joylada.mahwafetch

import java.io.InterruptedIOException
import kotlin.math.min

/** Shared app-process pacing for MangaDex API and At-Home requests. */
internal class MangaDexRateLimits(
    private val nowMillis: () -> Long = System::currentTimeMillis,
    private val sleep: (Long) -> Unit = Thread::sleep,
) {
    private val lock = Any()
    private var apiStartsAfter = 0L
    private var atHomeStartsAfter = 0L
    private var serverCooldownUntil = 0L

    fun awaitApi(checkActive: () -> Unit = {}) = await(atHome = false, checkActive)

    fun awaitAtHome(checkActive: () -> Unit = {}) = await(atHome = true, checkActive)

    fun extendFromRateLimitHeader(value: String?) {
        val seconds = value?.trim()?.takeIf { it.isNotEmpty() && it.all(Char::isDigit) }
            ?.toLongOrNull() ?: return
        val maxSeconds = Long.MAX_VALUE / 1_000L
        val until = if (seconds > maxSeconds) Long.MAX_VALUE else seconds * 1_000L
        synchronized(lock) { serverCooldownUntil = maxOf(serverCooldownUntil, until) }
    }

    private fun await(atHome: Boolean, checkActive: () -> Unit) {
        while (true) {
            checkActive()
            val wait = synchronized(lock) {
                val now = nowMillis()
                val deadline = maxOf(apiStartsAfter, serverCooldownUntil, if (atHome) atHomeStartsAfter else now)
                if (deadline <= now) {
                    apiStartsAfter = safeAdd(now, API_SPACING_MS)
                    if (atHome) atHomeStartsAfter = safeAdd(now, AT_HOME_SPACING_MS)
                    return
                }
                deadline - now
            }
            try {
                sleep(min(wait, CANCELLABLE_SLEEP_MS))
            } catch (failure: InterruptedException) {
                Thread.currentThread().interrupt()
                throw InterruptedIOException("MangaDex request wait was cancelled").also { it.initCause(failure) }
            }
        }
    }

    private fun safeAdd(left: Long, right: Long): Long =
        if (left > Long.MAX_VALUE - right) Long.MAX_VALUE else left + right

    private companion object {
        const val API_SPACING_MS = 200L
        const val AT_HOME_SPACING_MS = 1_500L
        const val CANCELLABLE_SLEEP_MS = 100L
    }
}

internal val MangaDexSharedRateLimits = MangaDexRateLimits()
