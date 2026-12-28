package com.joylada.panelist

import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document

/** DocumentsContract reads; documents cross to Dart as maps. */
object SafFolders {
    /** True for tree-scoped document URIs (`tree/<treeId>/document/<docId>`). */
    fun isTreeDocument(uri: Uri): Boolean {
        val segments = uri.pathSegments
        return segments.size >= 4 && segments[0] == "tree" && segments[2] == "document"
    }

    /** Document ID of the folder represented by a tree or tree-scoped document URI. */
    fun folderDocumentId(uri: Uri): String =
        if (isTreeDocument(uri)) DocumentsContract.getDocumentId(uri)
        else DocumentsContract.getTreeDocumentId(uri)

    fun rootDocument(tree: Uri): Uri =
        DocumentsContract.buildDocumentUriUsingTree(tree, folderDocumentId(tree))

    fun rootDocumentInfo(context: Context, tree: Uri): Map<String, Any?>? = get(context, rootDocument(tree))

    fun list(context: Context, tree: Uri): List<Map<String, Any?>> =
        listChildren(context, tree, folderDocumentId(tree))

    fun listChildren(context: Context, tree: Uri, documentId: String): List<Map<String, Any?>> {
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, documentId)
        return context.contentResolver.query(children, null, null, null, null)?.use { cursor ->
            buildList {
                while (cursor.moveToNext()) {
                    val id = cursor.getString(cursor.getColumnIndexOrThrow(Document.COLUMN_DOCUMENT_ID))
                    add(document(cursor, DocumentsContract.buildDocumentUriUsingTree(tree, id)))
                }
            }
        } ?: error("Provider returned null enumeration")
    }

    fun get(context: Context, uri: Uri): Map<String, Any?>? =
        context.contentResolver.query(uri, null, null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) document(cursor, uri) else null
        }

    fun hasAccess(context: Context, value: String): Boolean = try {
        val uri = Uri.parse(value)
        val authority = uri.authority
        val treeId = DocumentsContract.getTreeDocumentId(uri)
        // Child folders created inside a picked tree are addressed as
        // tree-scoped document URIs; the persisted grant stays on the parent tree.
        val persisted = context.contentResolver.persistedUriPermissions.any {
            it.uri.authority == authority &&
                it.isReadPermission &&
                it.isWritePermission &&
                runCatching { DocumentsContract.getTreeDocumentId(it.uri) }.getOrNull() == treeId
        }
        persisted && context.contentResolver.query(
            rootDocument(uri), arrayOf(Document.COLUMN_DOCUMENT_ID), null, null, null,
        )?.use { it.moveToFirst() } == true
    } catch (_: Exception) {
        false
    }

    fun displayName(context: Context, tree: Uri): String = try {
        context.contentResolver.query(
            rootDocument(tree), arrayOf(Document.COLUMN_DISPLAY_NAME), null, null, null,
        )?.use { if (it.moveToFirst()) it.getString(0) else null } ?: "Selected folder"
    } catch (_: Exception) {
        "Selected folder"
    }

    private fun document(cursor: Cursor, uri: Uri): Map<String, Any?> {
        val idColumn = cursor.getColumnIndexOrThrow(Document.COLUMN_DOCUMENT_ID)
        val nameColumn = cursor.getColumnIndexOrThrow(Document.COLUMN_DISPLAY_NAME)
        val sizeColumn = cursor.getColumnIndex(Document.COLUMN_SIZE)
        val metadata = buildMap {
            cursor.columnNames.forEachIndexed { index, column ->
                if (index != idColumn && index != nameColumn && index != sizeColumn) {
                    put(column, if (cursor.isNull(index)) null else cursor.getString(index))
                }
            }
        }
        return mapOf(
            "uri" to uri.toString(),
            "id" to cursor.getString(idColumn),
            "name" to cursor.getString(nameColumn),
            "size" to if (sizeColumn >= 0 && !cursor.isNull(sizeColumn)) cursor.getLong(sizeColumn) else null,
            "metadata" to metadata,
        )
    }
}
