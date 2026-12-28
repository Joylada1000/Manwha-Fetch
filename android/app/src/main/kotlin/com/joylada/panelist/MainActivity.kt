package com.joylada.panelist

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var folderResult: MethodChannel.Result? = null
    private var imageResult: MethodChannel.Result? = null
    private var permissionResult: MethodChannel.Result? = null

    override fun provideFlutterEngine(context: Context): FlutterEngine =
        AppEngine.get(context).also { it.bridge.activity = this }.flutter

    /** Downloads outlive the activity. */
    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onDestroy() {
        val bridge = AppEngine.get(this).bridge
        if (bridge.activity === this) bridge.activity = null
        super.onDestroy()
    }

    fun pickFolder(result: MethodChannel.Result) {
        if (folderResult != null) return result.error("busy", "A folder picker is already open.", null)
        folderResult = result
        startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), PICK_FOLDER)
    }

    fun pickImage(result: MethodChannel.Result) {
        if (imageResult != null) return result.error("busy", "An image picker is already open.", null)
        imageResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "image/*"
            putExtra(
                Intent.EXTRA_MIME_TYPES,
                arrayOf("image/jpeg", "image/png", "image/webp", "image/gif", "image/bmp"),
            )
        }
        startActivityForResult(intent, PICK_IMAGE)
    }

    /** Opens the chosen tree folder in a file manager when one handles it. */
    fun openFolder(treeUri: String, result: MethodChannel.Result) {
        try {
            val tree = Uri.parse(treeUri)
            val document = SafFolders.rootDocument(tree)
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(document, DocumentsContract.Document.MIME_TYPE_DIR)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(intent)
            result.success(true)
        } catch (_: Exception) {
            result.success(false)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == PICK_FOLDER) {
            val result = folderResult ?: return
            folderResult = null
            val uri = data?.data?.takeIf { resultCode == Activity.RESULT_OK } ?: return result.success(null)
            try {
                contentResolver.takePersistableUriPermission(
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
                )
                check(contentResolver.persistedUriPermissions.any {
                    it.uri == uri && it.isReadPermission && it.isWritePermission
                }) { "Could not persist read and write access to that folder." }
                result.success(mapOf("uri" to uri.toString(), "name" to SafFolders.displayName(this, uri)))
            } catch (failure: Exception) {
                result.error("folder-access", failure.message, null)
            }
            return
        }
        if (requestCode == PICK_IMAGE) {
            val result = imageResult ?: return
            imageResult = null
            val uri = data?.data?.takeIf { resultCode == Activity.RESULT_OK } ?: return result.success(null)
            try {
                val name = contentResolver.query(
                    uri,
                    arrayOf(OpenableColumns.DISPLAY_NAME),
                    null,
                    null,
                    null,
                )?.use { cursor ->
                    if (cursor.moveToFirst()) cursor.getString(0) else null
                }?.takeIf { it.isNotBlank() } ?: "cover"
                result.success(
                    mapOf(
                        "uri" to uri.toString(),
                        "name" to name,
                        "mime" to contentResolver.getType(uri),
                    ),
                )
            } catch (failure: Exception) {
                result.error("image", failure.message ?: "Could not read the selected image.", null)
            }
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    fun requestNotifications(result: MethodChannel.Result) {
        if (DownloadNotifications.permitted(this)) return result.success(true)
        if (permissionResult != null) return result.success(false)
        permissionResult = result
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATIONS)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != NOTIFICATIONS) return
        permissionResult?.success(DownloadNotifications.permitted(this))
        permissionResult = null
    }

    private companion object {
        const val PICK_FOLDER = 4001
        const val NOTIFICATIONS = 4002
        const val PICK_IMAGE = 4003
    }
}
