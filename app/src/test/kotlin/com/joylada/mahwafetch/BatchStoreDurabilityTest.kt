package com.joylada.mahwafetch

import java.io.File
import java.io.FileDescriptor
import java.io.IOException
import java.nio.file.Files
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardCopyOption.REPLACE_EXISTING
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class BatchStoreDurabilityTest {
    @Rule @JvmField val temporaryFolder = TemporaryFolder()

    @Test fun syncFailureLeavesCommittedManifestByteIdenticalAndRemovesTemp() {
        val io = RecordingIo()
        val store = BatchStore(File(temporaryFolder.root, "batches"), io)
        val committed = manifest("sync-failure")
        store.save(committed)
        val final = manifestFile(committed.batchId)
        val bytes = final.readBytes()
        io.failSync = true

        assertFailure { store.save(committed.copy(state = BatchState.SCHEDULED)) }

        assertArrayEquals(bytes, final.readBytes())
        assertFalse(File(final.parentFile, "manifest.json.tmp").exists())
        assertEquals(committed, store.read(committed.batchId))
        assertEquals(listOf("sync"), io.events.takeLast(1))
    }

    @Test fun renameFailureLeavesCommittedManifestByteIdenticalAndRemovesTemp() {
        val io = RecordingIo()
        val store = BatchStore(File(temporaryFolder.root, "batches"), io)
        val committed = manifest("rename-failure")
        store.save(committed)
        val final = manifestFile(committed.batchId)
        val bytes = final.readBytes()
        io.failRename = true

        assertFailure { store.save(committed.copy(state = BatchState.SCHEDULED)) }

        assertArrayEquals(bytes, final.readBytes())
        assertFalse(File(final.parentFile, "manifest.json.tmp").exists())
        assertEquals(committed, store.read(committed.batchId))
        assertTrue(io.lastSource!!.parentFile == io.lastDestination!!.parentFile)
        assertEquals("manifest.json.tmp", io.lastSource!!.name)
        assertEquals("manifest.json", io.lastDestination!!.name)
    }

    @Test fun malformedFinalManifestIsRejectedInsteadOfPromotingTemp() {
        val directory = File(temporaryFolder.root, "batches/malformed").apply { mkdirs() }
        File(directory, "manifest.json").writeText("not-json")
        File(directory, "manifest.json.tmp").writeText("valid-looking stale data")
        val store = BatchStore(File(temporaryFolder.root, "batches"), RecordingIo())

        assertFailure { store.read("malformed") }
        assertTrue(File(directory, "manifest.json.tmp").exists())
    }

    private fun manifest(id: String) = BatchManifest(
        batchId = id,
        storyUrl = "https://up-manga.com/story",
        storyName = "story",
        outputFormat = "CBZ",
        destinationUri = "content://destination/tree",
        chapters = emptyList(),
        state = BatchState.SCHEDULE_PENDING,
        ownsActiveSlot = true,
        schedulerBranch = SchedulerBranch.WORK_MANAGER,
        schedulerIdentity = "work-$id",
        scheduleAttempts = 1,
    )

    private fun manifestFile(id: String) = File(temporaryFolder.root, "batches/$id/manifest.json")

    private fun assertFailure(action: () -> Unit) {
        try {
            action()
            throw AssertionError("expected manifest failure")
        } catch (_: IOException) {
            // Expected injected durability failure.
        } catch (_: org.json.JSONException) {
            // Malformed final JSON must remain a visible failure.
        }
    }

    private class RecordingIo : ManifestIo {
        val events = mutableListOf<String>()
        var failSync = false
        var failRename = false
        var lastSource: File? = null
        var lastDestination: File? = null

        override fun sync(fd: FileDescriptor) {
            events += "sync"
            if (failSync) throw IOException("injected sync failure")
            fd.sync()
        }

        override fun rename(source: String, destination: String) {
            val from = File(source)
            val to = File(destination)
            lastSource = from
            lastDestination = to
            events += "rename"
            check(from.parentFile == to.parentFile)
            if (failRename) throw IOException("injected rename failure")
            Files.move(from.toPath(), to.toPath(), ATOMIC_MOVE, REPLACE_EXISTING)
        }

        override fun delete(file: File): Boolean = file.delete()
    }
}
