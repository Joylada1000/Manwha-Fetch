package com.joylada.panelist

import android.app.ActivityManager
import android.content.ContentValues
import android.content.Context
import android.os.Environment
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.pdf.PdfDocument
import android.graphics.pdf.PdfRenderer
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.MediaStore
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Android APIs the Dart engine needs. Blocking calls run off the main thread. */
class PlatformBridge(
    private val context: Context,
    private val engine: AppEngine,
) : MethodChannel.MethodCallHandler {
    var activity: MainActivity? = null

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val scheduler by lazy { BatchScheduler(context) }
    private val handles = AtomicInteger()
    private val streams = ConcurrentHashMap<Int, AutoCloseable>()
    private val bitmaps = ConcurrentHashMap<Int, Bitmap>()
    private val documents = ConcurrentHashMap<Int, Pdf>()

    private class Pdf(val path: String) {
        val document = PdfDocument()
        var pages = 0
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "ready" -> {
                engine.markReady()
                result.success(null)
            }
            "jobState" -> {
                UserInitiatedDownloadJobService.updateState(call.argument<Int>("invocation")!!, call.argument<Boolean>("reschedule")!!)
                result.success(null)
            }
            "pickFolder" -> activity?.pickFolder(result) ?: result.error("no-activity", "Open the app to choose a folder.", null)
            "openFolder" -> activity?.openFolder(call.argument<String>("tree")!!, result) ?: result.success(false)
            "pickImage" -> activity?.pickImage(result) ?: result.error("no-activity", "Open the app to choose a cover.", null)
            "requestNotifications" -> activity?.requestNotifications(result)
                ?: result.success(DownloadNotifications.permitted(context))
            else -> scope.launch {
                try {
                    val value = withContext(Dispatchers.IO) { handle(call) }
                    if (value === Unimplemented) result.notImplemented() else result.success(value)
                } catch (failure: SecurityException) {
                    result.error("folder-access", failure.message, null)
                } catch (failure: Throwable) {
                    result.error("platform", failure.message ?: failure.javaClass.simpleName, null)
                }
            }
        }
    }

    private object Unimplemented

    private fun handle(call: MethodCall): Any? {
        fun text(name: String): String = call.argument<String>(name)!!
        fun number(name: String): Int = call.argument<Int>(name)!!
        val resolver = context.contentResolver
        return when (call.method) {
            "info" -> {
                val activityManager = context.getSystemService(ActivityManager::class.java)
                val memoryInfo = ActivityManager.MemoryInfo().also { activityManager?.getMemoryInfo(it) }
                val packageInfo = context.packageManager.getPackageInfo(context.packageName, 0)
                @Suppress("DEPRECATION")
                val buildNumber = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    packageInfo.longVersionCode
                } else {
                    packageInfo.versionCode.toLong()
                }
                mapOf(
                    "sdkInt" to Build.VERSION.SDK_INT,
                    "batchRoot" to java.io.File(context.noBackupFilesDir, "batches").absolutePath,
                    "libraryPath" to java.io.File(context.filesDir, "library.json").absolutePath,
                    "cacheRoot" to java.io.File(context.cacheDir, "reader").absolutePath,
                    "userAgent" to System.getProperty("http.agent"),
                    "totalMem" to memoryInfo.totalMem,
                    "isLowRamDevice" to (activityManager?.isLowRamDevice ?: false),
                    "memoryClass" to (activityManager?.memoryClass ?: 0),
                    "appVersion" to "${packageInfo.versionName} ($buildNumber)",
                )
            }
            "hasFolderAccess" -> SafFolders.hasAccess(context, text("uri"))
            "saveCover" -> saveCover(text("path"), text("name"))
            "notify" -> DownloadNotifications.update(context, number("slot"), text("batchId"), text("text"))
            "copyDocument" -> {
                resolver.openInputStream(Uri.parse(text("uri")))?.use { input ->
                    FileOutputStream(text("path")).use { input.copyTo(it) }
                } ?: error("The downloaded file could not be opened.")
                null
            }
            "renderPdf" -> renderPdf(text("path"), text("target"))

            "submit" -> scheduler.submit(
                text("branch"), text("identity"), text("batchId"), number("slot"), call.argument<Boolean>("wifiOnly")!!,
            )
            "query" -> scheduler.query(text("branch"), text("identity"), text("batchId"), number("slot"))
            "cancelScheduled" -> {
                engine.cancelledBatches += text("batchId")
                scheduler.cancel(text("branch"), text("identity"), text("batchId"), number("slot"))
            }

            "list" -> SafFolders.list(context, Uri.parse(text("tree")))
            "listChildren" -> SafFolders.listChildren(context, Uri.parse(text("tree")), text("documentId"))
            "folderRoot" -> SafFolders.rootDocumentInfo(context, Uri.parse(text("tree")))
            "create" -> {
                val tree = Uri.parse(text("tree"))
                DocumentsContract.createDocument(resolver, SafFolders.rootDocument(tree), text("mime"), text("name"))
                    ?.let { SafFolders.get(context, it) }
            }
            "createChild" -> {
                val tree = Uri.parse(text("tree"))
                val parent = DocumentsContract.buildDocumentUriUsingTree(tree, text("parentId"))
                DocumentsContract.createDocument(resolver, parent, text("mime"), text("name"))
                    ?.let { SafFolders.get(context, it) }
            }
            "createFolder" -> {
                val tree = Uri.parse(text("tree"))
                val created = DocumentsContract.createDocument(
                    resolver,
                    SafFolders.rootDocument(tree),
                    DocumentsContract.Document.MIME_TYPE_DIR,
                    text("name"),
                ) ?: return null
                val id = DocumentsContract.getDocumentId(created)
                try {
                    // The parent tree's persisted grant covers descendants, so
                    // address the new folder by tree-scoped document URI instead
                    // of requesting a separate (nonexistent) persistable grant.
                    val folderUri = DocumentsContract.buildDocumentUriUsingTree(tree, id)
                    check(SafFolders.hasAccess(context, folderUri.toString())) {
                        "The new folder is not accessible."
                    }
                    val info = SafFolders.get(context, folderUri)
                        ?: error("The new folder could not be read.")
                    mapOf(
                        "treeUri" to folderUri.toString(),
                        "uri" to folderUri.toString(),
                        "id" to id,
                        "name" to (info["name"]?.toString() ?: text("name")),
                    )
                } catch (failure: Throwable) {
                    runCatching { DocumentsContract.deleteDocument(resolver, created) }
                    throw failure
                }
            }
            "rename" -> DocumentsContract.renameDocument(resolver, Uri.parse(text("uri")), text("name"))
                ?.let { SafFolders.get(context, it) }
            "renameRoot" -> {
                val tree = Uri.parse(text("tree"))
                val oldRoot = SafFolders.rootDocument(tree)
                val oldName = SafFolders.get(context, oldRoot)?.get("name")?.toString()
                val renamed = DocumentsContract.renameDocument(resolver, oldRoot, text("name")) ?: return null
                val id = DocumentsContract.getDocumentId(renamed)
                if (!SafFolders.isTreeDocument(tree) &&
                    id != DocumentsContract.getTreeDocumentId(tree)
                ) {
                    // Renaming a picked tree root changed its tree ID; the old
                    // persisted grant cannot cover the new tree. Undo rather
                    // than leave a folder the app can no longer open.
                    if (oldName != null) {
                        runCatching { DocumentsContract.renameDocument(resolver, renamed, oldName) }
                    }
                    return null
                }
                val updated = DocumentsContract.buildDocumentUriUsingTree(tree, id)
                SafFolders.get(context, updated)?.plus("treeUri" to updated.toString())
            }
            "writeDocument" -> {
                val descriptor = resolver.openFileDescriptor(Uri.parse(text("uri")), "wt")
                    ?: error("The document could not be opened for writing.")
                descriptor.use { file ->
                    val output = FileOutputStream(file.fileDescriptor)
                    FileInputStream(File(text("path"))).use { input -> input.copyTo(output) }
                    output.flush()
                    output.fd.sync()
                }
                null
            }
            "delete" -> DocumentsContract.deleteDocument(resolver, Uri.parse(text("uri")))
            "openWrite" -> resolver.openOutputStream(Uri.parse(text("uri")), "w")?.let(::keep)
            "openRead" -> resolver.openInputStream(Uri.parse(text("uri")))?.let(::keep)
            "write" -> {
                (streams.getValue(number("handle")) as OutputStream).write(call.argument<ByteArray>("bytes")!!)
                null
            }
            "read" -> {
                val buffer = ByteArray(CHUNK_SIZE)
                val count = (streams.getValue(number("handle")) as InputStream).read(buffer)
                if (count < 0) null else buffer.copyOf(count)
            }
            "closeStream" -> {
                streams.remove(number("handle"))?.close()
                null
            }

            "bounds" -> {
                val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                BitmapFactory.decodeFile(text("path"), options)
                mapOf("width" to options.outWidth, "height" to options.outHeight)
            }
            "boundsList" -> {
                val paths = call.argument<List<String>>("paths") ?: emptyList()
                paths.map { path ->
                    val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                    BitmapFactory.decodeFile(path, options)
                    mapOf("width" to options.outWidth, "height" to options.outHeight)
                }
            }
            "encodeWebp" -> encodeWebp(text("input"), text("output"), number("quality"))
            "decode" -> BitmapFactory.decodeFile(
                text("path"),
                BitmapFactory.Options().apply { inSampleSize = number("sample") },
            )?.let { bitmap ->
                val handle = handles.incrementAndGet()
                bitmaps[handle] = bitmap
                mapOf("handle" to handle, "width" to bitmap.width, "height" to bitmap.height)
            }
            "recycle" -> {
                bitmaps.remove(number("handle"))?.recycle()
                null
            }
            "createPdf" -> {
                val handle = handles.incrementAndGet()
                documents[handle] = Pdf(text("path"))
                handle
            }
            "addPage" -> addPage(documents.getValue(number("pdf")), bitmaps.getValue(number("page")))
            "finishPdf" -> {
                val pdf = documents.getValue(number("pdf"))
                FileOutputStream(pdf.path).use { output ->
                    pdf.document.writeTo(output)
                    output.flush()
                    output.fd.sync()
                }
                null
            }
            "closePdf" -> {
                documents.remove(number("pdf"))?.document?.close()
                null
            }
            else -> Unimplemented
        }
    }

    private fun saveCover(sourcePath: String, requestedName: String): String {
        val extension = requestedName.substringAfterLast('.', "").lowercase()
        val mime = when (extension) {
            "png" -> "image/png"
            "webp" -> "image/webp"
            "gif" -> "image/gif"
            "bmp" -> "image/bmp"
            else -> "image/jpeg"
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = context.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, requestedName)
                put(MediaStore.MediaColumns.MIME_TYPE, mime)
                put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val collection = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
            val item = resolver.insert(collection, values) ?: error("Could not create the cover file in Downloads.")
            try {
                resolver.openOutputStream(item)?.use { output ->
                    FileInputStream(File(sourcePath)).use { input -> input.copyTo(output) }
                    output.flush()
                } ?: error("Could not write the cover file to Downloads.")
                val finished = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
                resolver.update(item, finished, null, null)
                val actual = resolver.query(
                    item,
                    arrayOf(MediaStore.MediaColumns.DISPLAY_NAME),
                    null,
                    null,
                    null,
                )?.use { cursor -> if (cursor.moveToFirst()) cursor.getString(0) else null } ?: requestedName
                return "${Environment.DIRECTORY_DOWNLOADS}/$actual"
            } catch (failure: Throwable) {
                runCatching { resolver.delete(item, null, null) }
                throw failure
            }
        }
        val directory = context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS)
            ?: error("Downloads storage is unavailable.")
        directory.mkdirs()
        val base = requestedName.substringBeforeLast('.', requestedName)
        val suffixExtension = requestedName.substringAfterLast('.', "")
        var target = File(directory, requestedName)
        var suffix = 2
        while (target.exists()) {
            val next = if (suffixExtension.isEmpty()) "$base ($suffix)" else "$base ($suffix).$suffixExtension"
            target = File(directory, next)
            suffix++
        }
        FileInputStream(File(sourcePath)).use { input ->
            FileOutputStream(target).use { output ->
                input.copyTo(output)
                output.flush()
                output.fd.sync()
            }
        }
        return target.absolutePath
    }

    private fun addPage(pdf: Pdf, bitmap: Bitmap): Any? {
        val info = PdfDocument.PageInfo.Builder(bitmap.width, bitmap.height, ++pdf.pages).create()
        val page = pdf.document.startPage(info)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
        page.canvas.drawBitmap(bitmap, null, Rect(0, 0, bitmap.width, bitmap.height), paint)
        pdf.document.finishPage(page)
        return null
    }

    /** Lossy WebP at the requested quality, preserving the decoded bitmap's dimensions. */
    @Suppress("DEPRECATION")
    private fun encodeWebp(input: String, output: String, quality: Int): Map<String, Int> {
        require(quality in 1..100) { "WebP quality is out of range." }
        val bitmap = BitmapFactory.decodeFile(input)
            ?: error("Page image could not be decoded for WebP conversion.")
        try {
            val format = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                Bitmap.CompressFormat.WEBP_LOSSY
            } else {
                Bitmap.CompressFormat.WEBP
            }
            FileOutputStream(output).use { stream ->
                check(bitmap.compress(format, quality, stream)) {
                    "Page image could not be encoded as WebP."
                }
                stream.flush()
                stream.fd.sync()
            }
            return mapOf("width" to bitmap.width, "height" to bitmap.height)
        } finally {
            bitmap.recycle()
        }
    }

    private fun renderPdf(path: String, target: String): List<String> =
        PdfRenderer(ParcelFileDescriptor.open(File(path), ParcelFileDescriptor.MODE_READ_ONLY)).use { renderer ->
            (0 until renderer.pageCount).map { index ->
                renderer.openPage(index).use { page ->
                    // Page boxes are in image pixels; bound them like the packager does.
                    val scale = minOf(1f, 2048f / page.width, 8192f / page.height)
                    val width = maxOf(1, (page.width * scale).toInt())
                    val height = maxOf(1, (page.height * scale).toInt())
                    val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
                    bitmap.eraseColor(Color.WHITE)
                    page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                    val output = File(target, "%05d.jpg".format(index))
                    output.outputStream().use { bitmap.compress(Bitmap.CompressFormat.JPEG, 92, it) }
                    bitmap.recycle()
                    output.absolutePath
                }
            }
        }

    private fun keep(stream: AutoCloseable): Int = handles.incrementAndGet().also { streams[it] = stream }

    private companion object {
        const val CHUNK_SIZE = 64 * 1024
    }
}
