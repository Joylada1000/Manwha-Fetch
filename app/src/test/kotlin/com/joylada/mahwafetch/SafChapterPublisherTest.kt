package com.joylada.mahwafetch

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.util.concurrent.CancellationException
import org.junit.Assert.*
import org.junit.Test
import kotlinx.coroutines.runBlocking

class SafChapterPublisherTest {
    @Test fun publishCommitsUriBeforeWriteAndUsesRenameReturnedIdentity() = runBlocking {
        val tree = FakeTree()
        val journal = MemoryJournal()
        val data = "package bytes".toByteArray()
        tree.renameChangesId = true
        val result = publisher(tree, journal).publish(ByteArrayInputStream(data), "chapter.cbz", data.size.toLong(), sha(data))
        assertEquals("chapter.cbz", result.name)
        assertEquals("renamed-id", tree.byUri(result.uri)!!.id)
        assertTrue(tree.uriJournaledBeforeWrite)
        assertEquals(0, tree.preexistingMutationCount)
        assertEquals(PublicationState.COMPLETE, journal.read()?.state)
        val recovered = publisher(tree, journal).recover()
        assertEquals(result, recovered)
        assertEquals(1, tree.list().size)
        assertEquals(result.token, journal.read()?.token)
        journal.clear(result.token)
        assertNull(journal.read())
    }

    @Test fun collisionIsDisambiguatedAndNeverReplacesExisting() = runBlocking {
        val tree = FakeTree().apply { seed("chapter.cbz", "old".toByteArray()) }
        val before = tree.list()
        val data = byteArrayOf(1, 2, 3)
        val result = publisher(tree, MemoryJournal()).publish(ByteArrayInputStream(data), "chapter.cbz", 3, sha(data))
        assertEquals("chapter (2).cbz", result.name)
        assertEquals(before.single(), tree.list().first { it.id == before.single().id })
        assertArrayEquals("old".toByteArray(), tree.bytes(before.single()))
    }

    @Test fun completedJournalBlocksRepublishUntilCallerCommitsAndClearsToken() = runBlocking {
        val tree = FakeTree()
        val journal = MemoryJournal()
        val bytes = byteArrayOf(2, 3)
        val publisher = publisher(tree, journal)
        val published = publisher.publish(ByteArrayInputStream(bytes), "x.cbz", bytes.size.toLong(), sha(bytes))
        try { publisher.publish(ByteArrayInputStream(bytes), "x.cbz", bytes.size.toLong(), sha(bytes)); fail("must recover prior publication") }
        catch (_: IllegalStateException) { }
        assertEquals(1, tree.list().size)
        assertEquals(published, publisher.recover())
        journal.clear(published.token)
        assertNull(journal.read())
    }

    @Test fun changedOrHiddenPreexistingDocumentFailsClosed() = runBlocking {
        for (mutation in listOf("replace", "hide")) {
            val tree = FakeTree().apply { seed("prior", byteArrayOf(9)); mutateOnCreate = mutation }
            val data = byteArrayOf(1)
            try {
                publisher(tree, MemoryJournal()).publish(ByteArrayInputStream(data), "out.cbz", 1, sha(data))
                fail("expected provider mutation failure")
            } catch (_: IllegalStateException) { }
            assertEquals(1, tree.preexistingMutationCount)
            assertTrue(tree.touchedPreexisting.isEmpty())
        }
    }

    @Test fun cleanupFailureKeepsJournalForRecovery() = runBlocking {
        val tree = FakeTree().apply { failWrite = true; failDelete = true }
        val journal = MemoryJournal()
        try {
            publisher(tree, journal).publish(ByteArrayInputStream(byteArrayOf(1)), "out.cbz", 1, sha(byteArrayOf(1)))
            fail("expected write failure")
        } catch (_: IllegalStateException) { }
        assertNotNull(journal.read())
    }

    @Test fun pendingCreateWithoutVisibleUriClaimsOneNewEmptyExactMatchThenCleansIt() = runBlocking {
        val tree = FakeTree().apply { seed(".token.partial", byteArrayOf()) }
        val journal = MemoryJournal().apply {
            save(PublicationRecord("token", PublicationState.CREATE_PENDING, emptyList(), ".token.partial", expectedName = "x", expectedLength = 0, expectedSha256 = sha(byteArrayOf())))
        }
        publisher(tree, journal).recover()
        assertTrue(tree.list().isEmpty())
        assertNull(journal.read())
    }

    @Test fun createPendingWithoutDocumentCanBeCleared() = runBlocking {
        val tree = FakeTree()
        val journal = MemoryJournal().apply { save(pendingRecord()) }
        publisher(tree, journal).recover()
        assertNull(journal.read())
    }

    @Test fun noUriRecoveryClaimsAndCleansOneExactNewEmptyMatch() = runBlocking {
        val tree = FakeTree().apply { seed(".token.partial", byteArrayOf()) }
        val journal = MemoryJournal().apply { save(pendingRecord()) }
        publisher(tree, journal).recover()
        assertTrue(tree.list().isEmpty())
        assertNull(journal.current)
    }

    @Test fun noUriRecoveryRejectsMultipleOrPreexistingNameMatchesUntouched() = runBlocking {
        val multiple = FakeTree().apply { seed(".token.partial", byteArrayOf()); seed(".token.partial", byteArrayOf()) }
        val journal = MemoryJournal().apply { save(pendingRecord()) }
        try { publisher(multiple, journal).recover(); fail("expected ambiguous match") }
        catch (_: IllegalStateException) { }
        assertEquals(2, multiple.list().size)
        assertNotNull(journal.current)

        val prior = FakeTree().apply { seed(".token.partial", byteArrayOf()) }
        val priorSnapshot = prior.list()
        val priorJournal = MemoryJournal().apply { save(pendingRecord(snapshot = priorSnapshot)) }
        try { publisher(prior, priorJournal).recover(); fail("expected pre-existing match refusal") }
        catch (_: IllegalStateException) { }
        assertEquals(priorSnapshot, prior.list())
    }

    @Test fun noUriRecoveryRejectsNonemptyCandidateUntouched() = runBlocking {
        val tree = FakeTree().apply { seed(".token.partial", byteArrayOf(4)) }
        val before = tree.list()
        val journal = MemoryJournal().apply { save(pendingRecord()) }
        try { publisher(tree, journal).recover(); fail("expected nonempty candidate refusal") }
        catch (_: IllegalStateException) { }
        assertEquals(before, tree.list())
        assertNotNull(journal.current)
    }

    @Test fun qualifyProvesCollisionSafetyAndCleansItsProbes() = runBlocking {
        val tree = FakeTree().apply { seed("prior", byteArrayOf(8)) }
        val before = tree.list()
        publisher(tree, MemoryJournal()).qualify()
        assertEquals(before, tree.list())
        assertTrue(tree.touchedPreexisting.isEmpty())
    }

    @Test fun qualifyCleansProbeAfterProviderChangesItsIdentity() = runBlocking {
        val tree = FakeTree().apply { renameChangesId = true }
        publisher(tree, MemoryJournal()).qualify()
        assertTrue(tree.list().isEmpty())
    }

    @Test fun qualifyNeverDeletesDocumentReturnedByCreateWhenItWasAlreadyPresent() = runBlocking {
        val tree = FakeTree().apply { seed("prior", byteArrayOf(8)); returnPreexistingOnCreate = true }
        val prior = tree.list().single()
        try { publisher(tree, MemoryJournal()).qualify(); fail("expected ownership failure") }
        catch (_: IllegalStateException) { }
        assertEquals(listOf(prior), tree.list())
        assertArrayEquals(byteArrayOf(8), tree.bytes(prior))
    }

    @Test fun renameReturnNameMustMatchPersistedIntent() = runBlocking {
        val tree = FakeTree().apply { wrongRenameName = "provider-renamed.cbz" }
        val journal = MemoryJournal()
        val bytes = byteArrayOf(1, 2)
        try { publisher(tree, journal).publish(ByteArrayInputStream(bytes), "x.cbz", 2, sha(bytes)); fail("expected wrong-name rejection") }
        catch (_: IllegalStateException) { }
        assertEquals(PublicationState.READY_TO_RENAME, journal.read()?.state)
        assertEquals("x.cbz", journal.read()?.expectedName)
    }

    @Test fun readyToRenameRecoversCommittedRenameWithSameOrChangedIdentity() = runBlocking {
        for (changesId in listOf(false, true)) {
            val tree = FakeTree().apply { renameChangesId = changesId; failAfterRename = true }
            val journal = MemoryJournal()
            val bytes = byteArrayOf(4, 5, 6)
            try { publisher(tree, journal).publish(ByteArrayInputStream(bytes), "chapter.cbz", 3, sha(bytes)); fail("simulated crash") }
            catch (_: IllegalStateException) { }
            val ready = journal.read()!!
            assertEquals(PublicationState.READY_TO_RENAME, ready.state)
            assertNull(ready.finalUri)
            val recovered = publisher(tree, journal).recover()!!
            assertEquals("chapter.cbz", recovered.name)
            assertEquals(changesId, tree.byUri(recovered.uri)!!.id == "renamed-id")
            assertEquals(PublicationState.COMPLETE, journal.read()?.state)
            assertArrayEquals(bytes, tree.bytes(tree.byUri(recovered.uri)!!))
        }
    }

    @Test fun readyToRenameIsJournaledBeforeProviderRename() = runBlocking {
        val tree = FakeTree()
        val journal = MemoryJournal()
        tree.journalCheck = { journal.current }
        val bytes = byteArrayOf(3, 4)

        publisher(tree, journal).publish(ByteArrayInputStream(bytes), "x.cbz", bytes.size.toLong(), sha(bytes))

        assertTrue(tree.readyJournaledBeforeRename)
    }

    @Test fun readyRecoveryUsesIdentityWhenPreexistingDocumentHasSameName() = runBlocking {
        val tree = FakeTree().apply {
            seed("x.cbz", byteArrayOf(9))
            seed("x.cbz", byteArrayOf(1, 2))
        }
        val docs = tree.list()
        val existing = docs.first()
        val published = docs.last()
        val bytes = byteArrayOf(1, 2)
        val journal = MemoryJournal().apply {
            save(PublicationRecord(
                token = "token", state = PublicationState.READY_TO_RENAME, snapshot = listOf(existing),
                partialName = ".token.partial", createdUri = "content://fake/missing", createdId = "missing",
                expectedName = "x.cbz", expectedLength = bytes.size.toLong(), expectedSha256 = sha(bytes),
            ))
        }

        val recovered = publisher(tree, journal).recover()!!

        assertEquals(published.uri, recovered.uri)
        assertArrayEquals(byteArrayOf(9), tree.bytes(existing))
        assertEquals(PublicationState.COMPLETE, journal.read()?.state)
    }

    @Test fun readyToRenameCleansJournaledPartialBeforeIgnoringNameCollision() = runBlocking {
        val bytes = byteArrayOf(7, 8, 9)
        val tree = FakeTree().apply {
            seed(".token.partial", bytes)
            seed("x.cbz", bytes)
        }
        val docs = tree.list()
        val partial = docs.single { it.name == ".token.partial" }
        val collision = docs.single { it.name == "x.cbz" }
        val journal = MemoryJournal().apply {
            save(PublicationRecord(
                token = "token", state = PublicationState.READY_TO_RENAME, snapshot = emptyList(),
                partialName = ".token.partial", createdUri = partial.uri, createdId = partial.id,
                expectedName = "x.cbz", expectedLength = bytes.size.toLong(), expectedSha256 = sha(bytes),
            ))
        }

        assertNull(publisher(tree, journal).recover())
        assertEquals(listOf(collision), tree.list())
        assertArrayEquals(bytes, tree.bytes(collision))
        assertNull(journal.read())
    }

    @Test fun cleanupIntentReplaysWhenProcessStopsAfterPartialDeletion() = runBlocking {
        val bytes = byteArrayOf(4, 5, 6)
        val tree = FakeTree().apply { seed(".token.partial", bytes); failListAfterDelete = true }
        val partial = tree.list().single()
        val journal = MemoryJournal().apply {
            save(PublicationRecord(token = "token", state = PublicationState.READY_TO_RENAME, snapshot = emptyList(),
                partialName = ".token.partial", createdUri = partial.uri, createdId = partial.id,
                expectedName = "chapter.cbz", expectedLength = bytes.size.toLong(), expectedSha256 = sha(bytes)))
        }

        try { publisher(tree, journal).recover(); fail("simulated process stop after deletion") }
        catch (_: IllegalStateException) { }
        assertEquals(PublicationState.CLEANUP_PENDING, journal.read()?.state)
        assertTrue(tree.list().isEmpty())

        assertNull(publisher(tree, journal).recover())
        assertNull(journal.read())
    }

    @Test fun qualifyAcceptsExplicitRenameRefusalAndCleansBothProbes() = runBlocking {
        val tree = FakeTree().apply { refuseCollisionRename = true }
        val before = tree.list()
        publisher(tree, MemoryJournal()).qualify()
        assertEquals(before, tree.list())
    }

    @Test fun qualifyAcceptsThrowingProviderRefusalOnlyAfterPreservationChecks() = runBlocking {
        val tree = FakeTree().apply { throwCollisionRename = true }
        publisher(tree, MemoryJournal()).qualify()
        assertTrue(tree.list().isEmpty())
    }

    @Test fun qualifyDetectsSameReportedSizeProbeBContentMutationAndStillCleans() = runBlocking {
        val tree = FakeTree().apply { mutateProbeBOnCollision = true }
        try { publisher(tree, MemoryJournal()).qualify(); fail("expected probe integrity failure") }
        catch (_: IllegalStateException) { }
        assertTrue(tree.list().isEmpty())
    }

    @Test fun qualifyFailsWhenProbeCleanupFails() = runBlocking {
        val tree = FakeTree().apply { failDelete = true }
        try { publisher(tree, MemoryJournal()).qualify(); fail("expected cleanup failure") }
        catch (_: IllegalStateException) { }
        assertEquals(2, tree.list().size)
    }

    @Test fun failedUriCommitDeletesProvenNewDocumentBeforeAnyWrite() = runBlocking {
        val tree = FakeTree()
        val journal = MemoryJournal().apply { failCreatedUriCommit = true }
        val bytes = byteArrayOf(1, 2)
        try { publisher(tree, journal).publish(ByteArrayInputStream(bytes), "x.cbz", 2, sha(bytes)); fail("expected journal failure") }
        catch (_: IllegalStateException) { }
        assertEquals(0, tree.writeCount)
        assertTrue(tree.list().isEmpty())
        assertNull(journal.current)
    }

    @Test fun providerCorruptionIsDetectedBeforeRenameAndOwnedPartialIsCleaned() = runBlocking {
        val tree = FakeTree().apply { corruptOnClose = true }
        val journal = MemoryJournal()
        val bytes = byteArrayOf(1, 2, 3)
        try {
            publisher(tree, journal).publish(ByteArrayInputStream(bytes), "x.cbz", bytes.size.toLong(), sha(bytes))
            fail("expected provider readback mismatch")
        } catch (_: IllegalStateException) { }
        assertEquals(0, tree.renameCount)
        assertTrue(tree.list().isEmpty())
        assertNull(journal.read())
    }

    @Test fun collisionAppearingDuringWriteGetsNumberedName() = runBlocking {
        val tree = FakeTree().apply { collisionDuringWrite = "chapter.cbz" }
        val bytes = byteArrayOf(4, 5)
        val result = publisher(tree, MemoryJournal()).publish(ByteArrayInputStream(bytes), "chapter.cbz", 2, sha(bytes))
        assertEquals("chapter (2).cbz", result.name)
    }

    @Test fun collisionAppearingAtRenameIsLeftUntouchedAndGetsNextSuffix() = runBlocking {
        val tree = FakeTree().apply {
            collisionDuringRename = "chapter.cbz"
            refuseCollisionRename = true
        }
        val bytes = byteArrayOf(4, 5)
        val result = publisher(tree, MemoryJournal()).publish(ByteArrayInputStream(bytes), "chapter.cbz", 2, sha(bytes))
        val collision = tree.list().single { it.name == "chapter.cbz" }
        assertEquals("chapter (2).cbz", result.name)
        assertArrayEquals(byteArrayOf(6), tree.bytes(collision))
        assertTrue(tree.touchedPreexisting.isEmpty())
    }

    @Test fun cancellationStopsCopyAndNeverTouchesPriorUris() = runBlocking {
        val tree = FakeTree().apply { seed("prior", byteArrayOf(7)) }
        val cancellation = BatchCancellation()
        val input = object : ByteArrayInputStream(ByteArray(80_000)) {
            override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
                val count = super.read(buffer, offset, length)
                if (count > 0) cancellation.cancel(explicit = false)
                return count
            }
        }
        try {
            SafChapterPublisher(tree, MemoryJournal(), cancellation).publish(input, "x.cbz", 80_000, sha(ByteArray(80_000)))
            fail("expected cancellation")
        } catch (_: CancellationException) { }
        assertTrue(tree.touchedPreexisting.isEmpty())
    }

    private fun publisher(tree: FakeTree, journal: MemoryJournal) = SafChapterPublisher(tree, journal.also { tree.journalCheck = { it.current } }, BatchCancellation())
    private fun pendingRecord(snapshot: List<SafDocument> = emptyList()) = PublicationRecord(
        token = "token", state = PublicationState.CREATE_PENDING, snapshot = snapshot, partialName = ".token.partial",
        expectedName = "x.cbz", expectedLength = 0, expectedSha256 = sha(byteArrayOf()),
    )
    private fun sha(bytes: ByteArray) = java.security.MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    private class MemoryJournal : PublicationJournal {
        var current: PublicationRecord? = null
        var failCreatedUriCommit = false
        override suspend fun save(record: PublicationRecord) {
            if (failCreatedUriCommit && record.createdUri != null) error("commit failed")
            current = record
        }
        override suspend fun read() = current
        override suspend fun clear(token: String) { if (current?.token == token) current = null }
    }

    private class FakeTree : SafDocumentTree {
        private data class Node(val id: String, var name: String, var bytes: ByteArray, var hidden: Boolean = false)
        private val nodes = linkedMapOf<String, Node>()
        private var next = 0
        private val originalIds = mutableSetOf<String>()
        var renameChangesId = false
        var failWrite = false
        var corruptOnClose = false
        var failDelete = false
        var failListAfterDelete = false
        private var failNextList = false
        var cancelDuringWrite = false
        var mutateOnCreate: String? = null
        var collisionDuringWrite: String? = null
        var collisionDuringRename: String? = null
        var refuseCollisionRename = false
        var throwCollisionRename = false
        var mutateProbeBOnCollision = false
        var returnPreexistingOnCreate = false
        var wrongRenameName: String? = null
        var failAfterRename = false
        var writeCount = 0
        var renameCount = 0
        var uriJournaledBeforeWrite = false
        var readyJournaledBeforeRename = false
        var journalCheck: (() -> PublicationRecord?)? = null
        val touchedPreexisting = mutableSetOf<String>()
        var preexistingMutationCount = 0
        private fun uri(id: String) = "content://fake/$id"
        fun seed(name: String, bytes: ByteArray) { val id = "id${++next}"; originalIds.add(id); nodes[id] = Node(id, name, bytes) }
        override fun list(): List<SafDocument> {
            if (failNextList) { failNextList = false; error("simulated stop after delete") }
            return nodes.values.filterNot { it.hidden }.map { doc(it) }
        }
        override fun create(name: String, mimeType: String): SafDocument? {
            if (returnPreexistingOnCreate) return nodes.values.firstOrNull()?.let(::doc)
            when (mutateOnCreate) {
                "replace" -> { nodes.values.firstOrNull()?.also { it.name = "mutated"; preexistingMutationCount++ } }
                "hide" -> { nodes.values.firstOrNull()?.also { it.hidden = true; preexistingMutationCount++ } }
            }
            val id = "id${++next}"; val node = Node(id, name, byteArrayOf()); nodes[id] = node; return doc(node)
        }
        override fun openWrite(document: SafDocument): OutputStream? {
            val node = requireOwned(document)
            writeCount++
            uriJournaledBeforeWrite = journalCheck?.invoke()?.createdUri == document.uri
            collisionDuringWrite?.also { seed(it, byteArrayOf(6)); collisionDuringWrite = null }
            if (failWrite) error("write failed")
            return object : ByteArrayOutputStream() {
                override fun close() {
                    node.bytes = toByteArray()
                    if (corruptOnClose && node.bytes.isNotEmpty()) node.bytes = node.bytes.dropLast(1).toByteArray()
                    if (cancelDuringWrite) throw CancellationException("stop")
                }
            }
        }
        override fun openRead(document: SafDocument): InputStream? = ByteArrayInputStream(requireOwned(document).bytes)
        override fun rename(document: SafDocument, name: String): SafDocument? {
            renameCount++
            readyJournaledBeforeRename = journalCheck?.invoke()?.state == PublicationState.READY_TO_RENAME
            val node = requireOwned(document)
            collisionDuringRename?.also { seed(it, byteArrayOf(6)); collisionDuringRename = null }
            if (nodes.values.any { it.id != node.id && it.name == name }) {
                val collision = nodes.values.first { it.name == name }
                check(collision.bytes.isNotEmpty() || node.bytes.isEmpty())
                if (mutateProbeBOnCollision) collision.bytes = byteArrayOf(99)
                if (throwCollisionRename) throw java.io.IOException("provider refused rename")
                if (refuseCollisionRename) return null
                // SAF implementations may refuse; this fake safely disambiguates.
            }
            node.name = wrongRenameName ?: if (nodes.values.any { it.id != node.id && it.name == name }) "$name (provider)" else name
            if (renameChangesId) {
                nodes.remove(node.id)
                val changed = "renamed-id"; node.id.let { }
                nodes[changed] = Node(changed, node.name, node.bytes)
                if (failAfterRename) error("simulated crash after provider rename")
                return doc(nodes.getValue(changed))
            }
            if (failAfterRename) error("simulated crash after provider rename")
            return doc(node)
        }
        override fun delete(document: SafDocument): Boolean {
            val node = nodes[document.id] ?: return false
            if (failDelete) return false
            nodes.remove(node.id)
            if (failListAfterDelete) { failListAfterDelete = false; failNextList = true }
            return true
        }
        fun byUri(uri: String) = list().firstOrNull { it.uri == uri }
        fun bytes(doc: SafDocument) = nodes[doc.id]!!.bytes
        private fun requireOwned(document: SafDocument): Node {
            val node = nodes[document.id] ?: error("missing")
            if (document.id in originalIds) touchedPreexisting.add(document.uri)
            return node
        }
        private fun doc(node: Node) = SafDocument(uri(node.id), node.id, node.name,
            if (node.name.endsWith("-b")) 0L else node.bytes.size.toLong(), mapOf("mime" to "application/octet-stream"))
    }
}
