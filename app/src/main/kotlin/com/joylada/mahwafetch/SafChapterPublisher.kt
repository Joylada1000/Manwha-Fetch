package com.joylada.mahwafetch

import android.content.ContentResolver
import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest
import java.util.concurrent.CancellationException
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

internal data class SafDocument(
    val uri: String,
    val id: String,
    val name: String,
    val size: Long?,
    val metadata: Map<String, String?> = emptyMap(),
)

internal interface SafDocumentTree {
    fun list(): List<SafDocument>
    fun create(name: String, mimeType: String): SafDocument?
    fun openWrite(document: SafDocument): OutputStream?
    fun openRead(document: SafDocument): InputStream?
    fun rename(document: SafDocument, name: String): SafDocument?
    fun delete(document: SafDocument): Boolean
}

internal enum class PublicationState { CREATE_PENDING, WRITING, READY_TO_RENAME, CLEANUP_PENDING, COMPLETE }

internal data class PublicationRecord(
    val token: String,
    val state: PublicationState,
    val snapshot: List<SafDocument>,
    val partialName: String,
    val createdUri: String? = null,
    val createdId: String? = null,
    val expectedName: String,
    val expectedLength: Long,
    val expectedSha256: String,
    val finalUri: String? = null,
) {
    fun encode(): String = JSONObject().apply {
        put("token", token); put("state", state.name); put("partialName", partialName)
        put("createdUri", createdUri); put("createdId", createdId); put("expectedName", expectedName)
        put("expectedLength", expectedLength); put("expectedSha256", expectedSha256); put("finalUri", finalUri)
        put("snapshot", JSONArray().apply { snapshot.forEach { item ->
            put(JSONObject().apply {
                put("uri", item.uri); put("id", item.id); put("name", item.name); put("size", item.size)
                put("metadata", JSONObject().apply { item.metadata.forEach { (key, value) -> put(key, value) } })
            })
        } })
    }.toString()

    companion object {
        fun decode(json: String): PublicationRecord {
            val value = JSONObject(json)
            val items = value.getJSONArray("snapshot")
            val snapshot = buildList {
                for (index in 0 until items.length()) {
                    val item = items.getJSONObject(index)
                    val metadataJson = item.getJSONObject("metadata")
                    val metadata = buildMap { metadataJson.keys().forEach { key -> put(key, metadataJson.optString(key).takeUnless { metadataJson.isNull(key) }) } }
                    add(SafDocument(item.getString("uri"), item.getString("id"), item.getString("name"),
                        if (item.isNull("size")) null else item.getLong("size"), metadata))
                }
            }
            return PublicationRecord(value.getString("token"), PublicationState.valueOf(value.getString("state")), snapshot,
                value.getString("partialName"), value.optString("createdUri").takeIf(String::isNotEmpty),
                value.optString("createdId").takeIf(String::isNotEmpty), value.getString("expectedName"),
                value.getLong("expectedLength"), value.getString("expectedSha256"), value.optString("finalUri").takeIf(String::isNotEmpty))
        }
    }
}

/** Implementations must atomically persist every record before returning. */
internal interface PublicationJournal {
    suspend fun save(record: PublicationRecord)
    suspend fun read(): PublicationRecord?
    suspend fun clear(token: String)
}

internal data class PublishedChapter(val uri: String, val name: String, val length: Long, val sha256: String, val token: String)

/** Call suspend entry points on Dispatchers.IO; only touches documents whose URI and ID are proven owned. */
internal class SafChapterPublisher(
    private val tree: SafDocumentTree,
    private val journal: PublicationJournal,
    private val cancellation: BatchCancellation,
) {
    suspend fun qualify() {
        checkCancellation()
        val before = stableSnapshot(tree.list())
        val aName = ".upm-probe-${UUID.randomUUID()}-a"
        val bName = ".upm-probe-${UUID.randomUUID()}-b"
        var probeA: SafDocument? = null
        var probeB: SafDocument? = null
        val cleanupCandidates = mutableListOf<SafDocument>()
        try {
            checkCancellation()
            probeA = tree.create(aName, "application/octet-stream") ?: error("Provider refused probe A creation")
            if (before.none { it.uri == probeA!!.uri || it.id == probeA!!.id }) cleanupCandidates += probeA!!
            checkCancellation()
            probeB = tree.create(bName, "application/octet-stream") ?: error("Provider refused probe B creation")
            if (before.none { it.uri == probeB!!.uri || it.id == probeB!!.id }) cleanupCandidates += probeB!!
            requireOwnedNew(probeA, before)
            requireOwnedNew(probeB, before)
            val current = stableSnapshot(tree.list())
            val originalA = current.singleOrNull { it.uri == probeA.uri && it.id == probeA.id }
                ?: error("Provider probe A is not uniquely enumerable")
            val originalB = current.singleOrNull { it.uri == probeB.uri && it.id == probeB.id }
                ?: error("Provider probe B is not uniquely enumerable")
            verifyEmptyDocument(originalA)
            verifyEmptyDocument(originalB)
            checkSnapshotPresent(before, current)
            checkCancellation()
            val renamed = try {
                tree.rename(originalA, bName)
            } catch (cancelled: java.util.concurrent.CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                null
            }
            val after = stableSnapshot(tree.list())
            val stableB = after.singleOrNull { it.uri == originalB.uri && it.id == originalB.id }
                ?: error("Provider changed or lost probe B during rename collision")
            check(stableB == originalB) { "Provider changed probe B metadata during collision rename" }
            verifyEmptyDocument(stableB)
            checkSnapshotPresent(before, after)
            if (renamed == null) {
                val unchangedA = after.singleOrNull { it.uri == originalA.uri && it.id == originalA.id }
                    ?: error("Provider refusal left probe A ambiguous")
                check(unchangedA == originalA) { "Provider refusal mutated probe A" }
                verifyEmptyDocument(unchangedA)
                return
            }
            check(renamed.uri != originalB.uri && renamed.id != originalB.id) { "Provider replaced probe B during rename collision" }
            check(before.none { it.uri == renamed.uri || it.id == renamed.id }) { "Provider returned a pre-existing document for probe rename" }
            val renamedDocument = after.singleOrNull { it.uri == renamed.uri && it.id == renamed.id }
                ?: error("Provider rename result is not uniquely enumerable")
            check(renamedDocument == renamed) { "Provider rename result metadata is inconsistent" }
            check(renamedDocument.name != bName) { "Provider did not disambiguate colliding rename" }
            verifyEmptyDocument(renamedDocument)
            if (renamed.uri != originalA.uri || renamed.id != originalA.id) {
                check(after.none { it.uri == originalA.uri && it.id == originalA.id }) { "Old probe A identity remains ambiguous" }
            }
            cleanupCandidates.removeAll { it.uri == originalA.uri && it.id == originalA.id }
            cleanupCandidates += renamedDocument
            probeA = renamedDocument
        } finally {
            var cleanupFailure: Throwable? = null
            cleanupCandidates.distinctBy { it.uri to it.id }.filter { candidate ->
                before.none { it.uri == candidate.uri || it.id == candidate.id }
            }.forEach { probe ->
                runCatching { deleteOwnedProbe(probe) }.exceptionOrNull()?.let { failure ->
                    if (cleanupFailure == null) cleanupFailure = failure else cleanupFailure!!.addSuppressed(failure)
                }
            }
            runCatching { checkSnapshotPresent(before, stableSnapshot(tree.list())) }.exceptionOrNull()?.let { failure ->
                if (cleanupFailure == null) cleanupFailure = failure else cleanupFailure!!.addSuppressed(failure)
            }
            cleanupFailure?.let { throw it }
        }
    }

    suspend fun publish(input: InputStream, expectedName: String, expectedLength: Long, expectedSha256: String): PublishedChapter {
        var inputClosed = false
        try {
            return publishOwned(input, expectedName, expectedLength, expectedSha256) { input.close(); inputClosed = true }
        } finally {
            if (!inputClosed) runCatching(input::close)
        }
    }

    private suspend fun publishOwned(
        input: InputStream,
        expectedName: String,
        expectedLength: Long,
        expectedSha256: String,
        closeInput: () -> Unit,
    ): PublishedChapter {
        require(expectedLength >= 0)
        val current = journal.read()
        check(current == null) { "A prior publication needs recovery or chapter-state commit" }
        val token = UUID.randomUUID().toString()
        checkCancellation()
        val snapshot = stableSnapshot(tree.list())
        val record = PublicationRecord(
            token = token, state = PublicationState.CREATE_PENDING, snapshot = snapshot,
            partialName = ".${UUID.randomUUID()}.partial", expectedName = expectedName,
            expectedLength = expectedLength, expectedSha256 = expectedSha256.lowercase(),
        )
        checkCancellation()
        journal.save(record)
        checkCancellation()
        val created = tree.create(record.partialName, "application/octet-stream")
            ?: throw IllegalStateException("Provider refused partial document")
        var owned: PublicationRecord? = null
        var renameAttempted = false
        try {
            requireOwnedNew(created, snapshot)
            owned = record.copy(state = PublicationState.WRITING, createdUri = created.uri, createdId = created.id)
            journal.save(owned)
            checkCancellation()
            val output = tree.openWrite(created) ?: error("Provider refused document output")
            MessageDigest.getInstance("SHA-256").let { digest ->
                var written = 0L
                output.use { out ->
                    val buffer = ByteArray(COPY_BUFFER_SIZE)
                    while (true) {
                        checkCancellation()
                        val count = input.read(buffer)
                        if (count < 0) break
                        written += count
                        check(written <= expectedLength) { "Package exceeds expected length" }
                        digest.update(buffer, 0, count)
                        out.write(buffer, 0, count)
                    }
                }
                val hash = digest.digest().toHex()
                check(written == expectedLength && hash.equals(record.expectedSha256, true)) { "Package length or hash mismatch" }
            }
            closeInput()
            val renameTarget = stableSnapshot(tree.list()).singleOrNull { it.uri == created.uri && it.id == created.id }
                ?: error("Created partial is missing before publication rename")
            check(renameTarget.name == record.partialName) { "Created partial name changed before publication rename" }
            assertSnapshotUnchanged(snapshot, renameTarget)
            verifyFinal(renameTarget, record.partialName, expectedLength, record.expectedSha256)
            val ready = checkNotNull(owned).copy(state = PublicationState.READY_TO_RENAME)
            journal.save(ready)
            checkCancellation()
            var finalName = ChapterFileNames.withCollisionSuffix(expectedName, tree.list().map { it.name })
            var renamed: SafDocument? = null
            for (attempt in 0 until MAX_RENAME_ATTEMPTS) {
                checkCancellation()
                val intent = ready.copy(expectedName = finalName)
                journal.save(intent)
                renameAttempted = true
                renamed = try {
                    tree.rename(renameTarget, finalName)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    null
                }
                if (renamed != null) break
                val afterRefusal = stableSnapshot(tree.list())
                assertSnapshotUnchanged(snapshot, renameTarget)
                check(afterRefusal.singleOrNull { it.uri == renameTarget.uri && it.id == renameTarget.id } == renameTarget) {
                    "Provider mutated or lost the partial after refusing rename"
                }
                check(afterRefusal.any { it.name == finalName && (it.uri != renameTarget.uri || it.id != renameTarget.id) }) {
                    "Provider refused publication rename without a visible name collision"
                }
                if (attempt + 1 == MAX_RENAME_ATTEMPTS) break
                finalName = ChapterFileNames.withCollisionSuffix(expectedName, afterRefusal.map { it.name })
            }
            val finalDocument = renamed ?: error("Provider repeatedly refused publication rename")
            check(finalDocument.name == checkNotNull(journal.read()).expectedName) { "Provider returned an unexpected publication name" }
            verifyFinal(finalDocument, checkNotNull(journal.read()).expectedName, expectedLength, record.expectedSha256)
            assertSnapshotUnchanged(snapshot, finalDocument)
            if (finalDocument.uri != renameTarget.uri || finalDocument.id != renameTarget.id) {
                check(tree.list().none { it.uri == renameTarget.uri && it.id == renameTarget.id }) {
                    "Provider retained the old partial after returning a new published identity"
                }
            }
            val finalRecord = checkNotNull(journal.read()).copy(
                state = PublicationState.COMPLETE, createdUri = finalDocument.uri, createdId = finalDocument.id,
                finalUri = finalDocument.uri,
            )
            journal.save(finalRecord)
            owned = finalRecord
            return PublishedChapter(finalDocument.uri, finalDocument.name, expectedLength, record.expectedSha256, token)
        } catch (failure: Throwable) {
            if (!renameAttempted) owned?.let { runCatching { cleanupOwned(it) }.exceptionOrNull()?.let(failure::addSuppressed) }
            throw failure
        }
    }

    /** Recovery deletes only a journal-proven owned partial; unresolved create windows fail closed. */
    suspend fun recover(): PublishedChapter? {
        val record = journal.read() ?: return null
        checkCancellation()
        if (record.state == PublicationState.CLEANUP_PENDING) {
            finishCleanup(record)
            return null
        }
        if (record.state == PublicationState.COMPLETE) {
            val uri = record.finalUri ?: error("Completed publication has no final URI")
            val final = tree.list().singleOrNull { it.uri == uri } ?: error("Published document is missing or ambiguous")
            verifyFinal(final, record.expectedName, record.expectedLength, record.expectedSha256)
            assertSnapshotUnchanged(record.snapshot, null)
            return PublishedChapter(uri, record.expectedName, record.expectedLength, record.expectedSha256, record.token)
        }
        if (record.state == PublicationState.READY_TO_RENAME) {
            val current = stableSnapshot(tree.list())
            checkSnapshotPresent(record.snapshot, current)
            val partial = current.singleOrNull { it.uri == record.createdUri && it.id == record.createdId }
            if (partial != null) {
                when (partial.name) {
                    record.expectedName -> {
                        verifyFinal(partial, record.expectedName, record.expectedLength, record.expectedSha256)
                        assertSnapshotUnchanged(record.snapshot, partial)
                        val completed = record.copy(state = PublicationState.COMPLETE, finalUri = partial.uri)
                        journal.save(completed)
                        return PublishedChapter(partial.uri, partial.name, record.expectedLength, record.expectedSha256, record.token)
                    }
                    record.partialName -> {
                        cleanupOwned(record)
                        return null
                    }
                    else -> error("Journaled publication identity has an unexpected name")
                }
            }
            val renamed = current.filter { it.name == record.expectedName && record.snapshot.none { old -> old.uri == it.uri || old.id == it.id } }
            if (renamed.size == 1) {
                val final = renamed.single()
                verifyFinal(final, record.expectedName, record.expectedLength, record.expectedSha256)
                assertSnapshotUnchanged(record.snapshot, final)
                val completed = record.copy(state = PublicationState.COMPLETE, createdUri = final.uri, createdId = final.id, finalUri = final.uri)
                journal.save(completed)
                return PublishedChapter(final.uri, final.name, record.expectedLength, record.expectedSha256, record.token)
            }
            check(renamed.isEmpty()) { "Multiple renamed publication candidates are ambiguous" }
        }
        if (record.createdUri == null || record.createdId == null) {
            val current = stableSnapshot(tree.list())
            checkSnapshotPresent(record.snapshot, current)
            val matches = current.filter { it.name == record.partialName }
            check(matches.none { candidate -> record.snapshot.any { it.uri == candidate.uri || it.id == candidate.id } }) {
                "Pending partial name belongs to a pre-existing document"
            }
            when (matches.size) {
                0 -> journal.clear(record.token)
                1 -> {
                    val candidate = matches.single()
                    check(candidate.size == 0L) { "Unjournaled pending partial is not empty" }
                    verifyEmptyDocument(candidate)
                    val claimed = record.copy(state = PublicationState.WRITING, createdUri = candidate.uri, createdId = candidate.id)
                    journal.save(claimed)
                    cleanupOwned(claimed)
                }
                else -> error("Multiple pending partial documents make ownership ambiguous")
            }
            return null
        }
        cleanupOwned(record)
        return null
    }

    private suspend fun cleanupOwned(record: PublicationRecord) {
        checkCancellation()
        val intent = record.copy(state = PublicationState.CLEANUP_PENDING)
        try {
            journal.save(intent)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            val persisted = try {
                journal.read()
            } catch (readFailure: Exception) {
                failure.addSuppressed(readFailure)
                null
            }
            if (persisted?.token != intent.token || persisted.state != PublicationState.CLEANUP_PENDING) {
                try {
                    // The prior durable record or this invocation's create result still proves ownership.
                    finishCleanup(record)
                } catch (cleanupFailure: Exception) {
                    failure.addSuppressed(cleanupFailure)
                }
            }
            throw failure
        }
        finishCleanup(intent)
    }

    private suspend fun finishCleanup(record: PublicationRecord) {
        checkCancellation()
        val uri = record.createdUri ?: error("Cleanup intent has no owned document URI")
        val id = record.createdId ?: error("Created URI lacks ownership ID")
        val matches = tree.list().filter { it.uri == uri || it.id == id }
        check(matches.size <= 1 && matches.all { it.uri == uri && it.id == id }) { "Cannot prove partial ownership for cleanup" }
        val found = matches.singleOrNull()
        if (found != null) {
            requireOwnedNew(found, record.snapshot)
            checkCancellation()
            check(tree.delete(found)) { "Could not clean failed partial" }
            check(tree.list().none { it.uri == uri || it.id == id }) { "Failed partial remains" }
        }
        assertSnapshotUnchanged(record.snapshot, null)
        journal.clear(record.token)
    }

    private fun assertSnapshotUnchanged(snapshot: List<SafDocument>, owned: SafDocument?) {
        checkCancellation()
        val now = stableSnapshot(tree.list())
        checkSnapshotPresent(snapshot, now.filterNot { it.uri == owned?.uri && it.id == owned?.id })
    }

    private fun verifyFinal(document: SafDocument, name: String, length: Long, hash: String) {
        check(document.name == name && document.size == length) { "Final document metadata mismatch" }
        checkCancellation()
        val input = tree.openRead(document) ?: error("Cannot verify final document")
        val digest = MessageDigest.getInstance("SHA-256")
        var count = 0L
        input.use { stream ->
            val buffer = ByteArray(COPY_BUFFER_SIZE)
            while (true) {
                checkCancellation()
                val n = stream.read(buffer)
                if (n < 0) break
                count += n
                digest.update(buffer, 0, n)
            }
        }
        check(count == length && digest.digest().toHex().equals(hash, true)) { "Final bytes do not match package" }
    }

    private fun requireZeroByte(document: SafDocument) {
        verifyEmptyDocument(document)
    }

    private fun verifyEmptyDocument(document: SafDocument) {
        check(document.size == 0L) { "Provider probe is not zero bytes" }
        checkCancellation()
        val stream = tree.openRead(document) ?: error("Cannot read provider probe")
        val digest = MessageDigest.getInstance("SHA-256")
        var length = 0L
        stream.use {
            val buffer = ByteArray(COPY_BUFFER_SIZE)
            while (true) {
                checkCancellation()
                val count = it.read(buffer)
                if (count < 0) break
                length += count
                digest.update(buffer, 0, count)
            }
        }
        check(length == 0L && digest.digest().toHex() == EMPTY_SHA256) { "Provider probe bytes changed" }
    }

    private fun deleteOwnedProbe(document: SafDocument) {
        check(tree.list().count { it.uri == document.uri && it.id == document.id } == 1) {
            "Provider probe ownership was lost before cleanup"
        }
        check(tree.delete(document)) { "Could not clean provider probe" }
        check(tree.list().none { it.uri == document.uri || it.id == document.id }) { "Provider probe cleanup was incomplete" }
    }

    private fun requireOwnedNew(document: SafDocument, snapshot: List<SafDocument>) {
        check(snapshot.none { it.uri == document.uri || it.id == document.id }) { "Provider returned a pre-existing document" }
        checkCancellation()
        check(tree.list().count { it.uri == document.uri && it.id == document.id } == 1) { "Created document is not uniquely enumerable" }
    }

    private fun checkSnapshotPresent(before: List<SafDocument>, after: List<SafDocument>) {
        check(before.all { old -> after.count { it == old } == 1 }) { "Provider mutated, hid, or lost a pre-existing document" }
    }

    private fun stableSnapshot(documents: List<SafDocument>): List<SafDocument> {
        check(documents.map { it.uri }.toSet().size == documents.size && documents.map { it.id }.toSet().size == documents.size) {
            "Provider enumeration contains duplicate document identity"
        }
        return documents.sortedBy { it.id }
    }

    private fun checkCancellation() { if (cancellation.cancelled) throw java.util.concurrent.CancellationException("Publication cancelled") }

    private fun ByteArray.toHex() = joinToString("") { "%02x".format(it) }

    private companion object {
        const val COPY_BUFFER_SIZE = 32 * 1024
        const val MAX_RENAME_ATTEMPTS = 5
        const val EMPTY_SHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    }
}

/** Android DocumentsContract implementation; only create/rename/delete are issued for app-created nodes. */
internal class AndroidSafDocumentTree(context: Context, treeUri: Uri) : SafDocumentTree {
    private val resolver: ContentResolver = context.applicationContext.contentResolver
    private val treeUri = treeUri
    private val parentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, DocumentsContract.getTreeDocumentId(treeUri))

    override fun list(): List<SafDocument> {
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, DocumentsContract.getTreeDocumentId(treeUri))
        return resolver.query(children, null, null, null, null)?.use { cursor ->
            val idCol = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
            val nameCol = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
            val sizeCol = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_SIZE)
            buildList {
                while (cursor.moveToNext()) {
                    val id = cursor.getString(idCol)
                    add(SafDocument(DocumentsContract.buildDocumentUriUsingTree(treeUri, id).toString(), id,
                        cursor.getString(nameCol), if (sizeCol >= 0 && !cursor.isNull(sizeCol)) cursor.getLong(sizeCol) else null,
                        documentMetadata(cursor, setOf(idCol, nameCol, sizeCol))))
                }
            }
        } ?: error("Provider returned null enumeration")
    }

    override fun create(name: String, mimeType: String): SafDocument? =
        DocumentsContract.createDocument(resolver, parentUri, mimeType, name)?.let(::get)

    override fun openWrite(document: SafDocument): OutputStream? = resolver.openOutputStream(Uri.parse(document.uri), "w")
    override fun openRead(document: SafDocument): InputStream? = resolver.openInputStream(Uri.parse(document.uri))
    override fun rename(document: SafDocument, name: String): SafDocument? =
        DocumentsContract.renameDocument(resolver, Uri.parse(document.uri), name)?.let(::get)
    override fun delete(document: SafDocument): Boolean = DocumentsContract.deleteDocument(resolver, Uri.parse(document.uri))

    private fun get(uri: Uri): SafDocument? = resolver.query(uri, null, null, null, null)?.use { cursor ->
        if (!cursor.moveToFirst()) return@use null
        val id = cursor.getString(cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DOCUMENT_ID))
        val name = cursor.getString(cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DISPLAY_NAME))
        val sizeCol = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_SIZE)
        val idCol = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
        val nameCol = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
        SafDocument(uri.toString(), id, name, if (sizeCol >= 0 && !cursor.isNull(sizeCol)) cursor.getLong(sizeCol) else null,
            documentMetadata(cursor, setOf(idCol, nameCol, sizeCol)))
    }

    private fun documentMetadata(cursor: android.database.Cursor, excluded: Set<Int>): Map<String, String?> = buildMap {
        cursor.columnNames.forEachIndexed { index, column ->
            if (index !in excluded) put(column, if (cursor.isNull(index)) null else cursor.getString(index))
        }
    }
}
