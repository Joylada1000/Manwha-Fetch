package com.joylada.mahwafetch

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.pdf.PdfDocument
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStream
import java.util.UUID
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import java.util.concurrent.CancellationException

internal data class ChapterImageBounds(val width: Int, val height: Int)

internal class PermanentBatchFailure(message: String) : IOException(message)

internal interface DecodedChapterPage {
    val width: Int
    val height: Int
    fun recycle()
}

internal interface ChapterPdfSink : AutoCloseable {
    fun addPage(page: DecodedChapterPage)
    fun finish()
}

/** Keeps Android image/PDF calls replaceable for local JVM tests. */
internal interface ChapterPackagerBackend {
    fun bounds(file: File): ChapterImageBounds
    fun decode(file: File, sampleSize: Int): DecodedChapterPage?
    fun createPdf(output: OutputStream): ChapterPdfSink
}

internal class ChapterPackager(
    private val backend: ChapterPackagerBackend = AndroidChapterPackagerBackend,
    private val atomicRename: (String, String) -> Unit = { source, destination ->
        android.system.Os.rename(source, destination)
    },
    private val beforeAtomicRename: () -> Unit = {},
) {
    fun packageChapter(
        pages: List<File>,
        format: ChapterOutputFormat,
        output: File,
        cancellation: BatchCancellation? = null,
        mangaDexCredits: List<String> = emptyList(),
    ): File {
        if (pages.isEmpty()) throw PermanentBatchFailure("Chapter has no pages.")
        if (pages.any { !it.isFile }) throw PermanentBatchFailure("A chapter page is missing.")
        val parent = output.absoluteFile.parentFile ?: throw IOException("Output has no parent directory")
        if (!parent.exists() && !parent.mkdirs()) throw IOException("Cannot create package directory")
        if (output.exists()) throw IOException("Chapter output already exists")
        val temp = File(parent, ".${output.name}.${UUID.randomUUID()}.part")
        try {
            FileOutputStream(temp).use { stream ->
                when (format) {
                    ChapterOutputFormat.CBZ -> writeCbz(pages, stream, cancellation, mangaDexCredits)
                    ChapterOutputFormat.PDF -> writePdf(pages, stream, cancellation)
                }
                if (format == ChapterOutputFormat.PDF) checkActive(cancellation)
                stream.fd.sync()
            }
            if (output.exists()) throw IOException("Chapter output already exists")
            beforeAtomicRename()
            checkActive(cancellation)
            atomicRename(temp.absolutePath, output.absolutePath)
            return output
        } catch (failure: Throwable) {
            temp.delete()
            throw failure
        }
    }

    private fun writeCbz(
        pages: List<File>,
        output: FileOutputStream,
        cancellation: BatchCancellation?,
        mangaDexCredits: List<String>,
    ) {
        val zip = createChapterZipOutput(output)
        try {
            pages.forEachIndexed { index, file ->
                checkActive(cancellation)
                withDecodedPage(file, cancellation) { }
                val extension = file.extension.lowercase().takeIf { it in IMAGE_EXTENSIONS }
                    ?: throw PermanentBatchFailure("Page has an unsupported image filename extension")
                zip.putNextEntry(ZipEntry("${(index + 1).toString().padStart(5, '0')}.$extension"))
                file.inputStream().use { input ->
                    val buffer = ByteArray(COPY_BUFFER_SIZE)
                    while (true) {
                        checkActive(cancellation)
                        val count = input.read(buffer)
                        if (count < 0) break
                        zip.write(buffer, 0, count)
                    }
                }
                zip.closeEntry()
            }
            if (mangaDexCredits.isNotEmpty()) {
                checkActive(cancellation)
                zip.putNextEntry(ZipEntry("ComicInfo.xml"))
                val credits = mangaDexCredits.distinct().joinToString(", ")
                zip.write("""<?xml version="1.0" encoding="utf-8"?>
<ComicInfo><Notes>${xmlEscape("Scanlation group credit: $credits. Source: MangaDex.")}</Notes><Web>https://mangadex.org</Web></ComicInfo>""".toByteArray(Charsets.UTF_8))
                zip.closeEntry()
            }
            zip.finish()
            zip.flush()
        } finally {
            zip.close()
        }
    }

    private fun xmlEscape(value: String): String = buildString(value.length) {
        value.forEach { char ->
            append(when (char) {
                '&' -> "&amp;"
                '<' -> "&lt;"
                '>' -> "&gt;"
                '"' -> "&quot;"
                '\'' -> "&apos;"
                else -> char.toString()
            })
        }
    }

    private fun writePdf(pages: List<File>, output: FileOutputStream, cancellation: BatchCancellation?) {
        val jpegPages = pages.map { file ->
            JpegPdfWriter.inspect(file) { checkActive(cancellation) }
        }
        if (jpegPages.all { it != null }) {
            jpegPages.forEachIndexed { index, jpeg ->
                val expected = checkNotNull(jpeg)
                val page = decodeWithinBudget(
                    pages[index],
                    cancellation,
                    minimumSampleSize = JPEG_VALIDATION_SAMPLE_SIZE,
                    expectedBounds = ChapterImageBounds(expected.width, expected.height),
                )
                page.recycle()
            }
            JpegPdfWriter.write(jpegPages.filterNotNull(), output) { checkActive(cancellation) }
            return
        }

        writeRasterPdf(pages, output, cancellation)
    }

    private fun writeRasterPdf(pages: List<File>, output: FileOutputStream, cancellation: BatchCancellation?) {
        val pdf = backend.createPdf(output)
        try {
            pages.forEach { file ->
                checkActive(cancellation)
                withDecodedPage(file, cancellation, pdf::addPage)
            }
            pdf.finish()
        } finally {
            pdf.close()
        }
    }

    private fun <T> withDecodedPage(
        file: File,
        cancellation: BatchCancellation?,
        use: (DecodedChapterPage) -> T,
    ): T {
        val page = decodeWithinBudget(file, cancellation)
        return try {
            checkActive(cancellation)
            use(page)
        } finally {
            page.recycle()
        }
    }

    private fun decodeWithinBudget(file: File, cancellation: BatchCancellation?): DecodedChapterPage {
        return decodeWithinBudget(file, cancellation, minimumSampleSize = 1, expectedBounds = null)
    }

    private fun decodeWithinBudget(
        file: File,
        cancellation: BatchCancellation?,
        minimumSampleSize: Int,
        expectedBounds: ChapterImageBounds?,
    ): DecodedChapterPage {
        checkActive(cancellation)
        val bounds = backend.bounds(file)
        if (bounds.width <= 0 || bounds.height <= 0) throw PermanentBatchFailure("Page image has invalid dimensions")
        if (expectedBounds != null && bounds != expectedBounds) throw PermanentBatchFailure("JPEG dimensions changed while packaging")
        var sampleSize = maxOf(samplingSize(bounds), minimumSampleSize)
        while (true) {
            checkActive(cancellation)
            val page = backend.decode(file, sampleSize) ?: throw PermanentBatchFailure("Page image is corrupt or unsupported")
            if (fitsBudget(page.width, page.height)) return page
            page.recycle()
            if (sampleSize >= MAX_SAMPLE_SIZE) throw PermanentBatchFailure("Page image exceeds the decode budget")
            sampleSize *= 2
        }
    }

    private fun samplingSize(bounds: ChapterImageBounds): Int {
        var sample = 1
        while (!fitsBudget(ceilDiv(bounds.width, sample), ceilDiv(bounds.height, sample))) {
            if (sample >= MAX_SAMPLE_SIZE) throw PermanentBatchFailure("Page image exceeds the decode budget")
            sample *= 2
        }
        return sample
    }

    private fun fitsBudget(width: Int, height: Int): Boolean =
        width > 0 && height > 0 && width <= MAX_WIDTH && height <= MAX_HEIGHT &&
            width.toLong() * height.toLong() <= MAX_PIXELS

    private fun ceilDiv(value: Int, divisor: Int): Int =
        ((value.toLong() + divisor - 1L) / divisor).toInt()

    private fun checkActive(cancellation: BatchCancellation?) {
        if (cancellation?.cancelled == true || Thread.currentThread().isInterrupted) {
            throw CancellationException("Chapter packaging cancelled")
        }
    }

    private companion object {
        const val MAX_WIDTH = 2_048
        const val MAX_HEIGHT = 8_192
        const val MAX_PIXELS = 8_388_608L
        const val MAX_SAMPLE_SIZE = 1 shl 30
        const val JPEG_VALIDATION_SAMPLE_SIZE = 4
        const val COPY_BUFFER_SIZE = 32 * 1024
        val IMAGE_EXTENSIONS = setOf("jpg", "jpeg", "png", "gif", "webp", "bmp")
    }
}

internal fun createChapterZipOutput(output: OutputStream): ZipOutputStream =
    ZipOutputStream(object : BufferedOutputStream(output, 32 * 1024) {
        override fun close() = flush()
    })

private object AndroidChapterPackagerBackend : ChapterPackagerBackend {
    override fun bounds(file: File): ChapterImageBounds {
        val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.absolutePath, options)
        return ChapterImageBounds(options.outWidth, options.outHeight)
    }

    override fun decode(file: File, sampleSize: Int): DecodedChapterPage? {
        val bitmap = BitmapFactory.decodeFile(
            file.absolutePath,
            BitmapFactory.Options().apply { inSampleSize = sampleSize },
        ) ?: return null
        return AndroidDecodedChapterPage(bitmap)
    }

    override fun createPdf(output: OutputStream): ChapterPdfSink = AndroidChapterPdfSink(output)
}

private class AndroidDecodedChapterPage(private val bitmap: Bitmap) : DecodedChapterPage {
    override val width: Int get() = bitmap.width
    override val height: Int get() = bitmap.height
    override fun recycle() = bitmap.recycle()
    fun bitmapForPdf(): Bitmap = bitmap
}

private class AndroidChapterPdfSink(private val output: OutputStream) : ChapterPdfSink {
    private val document = PdfDocument()
    private val pageBounds = Rect()
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
    private var pageNumber = 0
    private var closed = false

    override fun addPage(page: DecodedChapterPage) {
        val bitmapPage = page as? AndroidDecodedChapterPage
            ?: throw IllegalArgumentException("PDF backend received a page from another image backend")
        val info = PdfDocument.PageInfo.Builder(page.width, page.height, ++pageNumber).create()
        val documentPage = document.startPage(info)
        pageBounds.set(0, 0, page.width, page.height)
        documentPage.canvas.drawBitmap(
            bitmapPage.bitmapForPdf(),
            null,
            pageBounds,
            paint,
        )
        document.finishPage(documentPage)
    }

    override fun finish() {
        document.writeTo(output)
        output.flush()
        close()
    }

    override fun close() {
        if (!closed) {
            closed = true
            document.close()
        }
    }
}
