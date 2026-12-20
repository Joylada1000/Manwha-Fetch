package com.joylada.mahwafetch

import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.EOFException
import java.io.File
import java.io.FileInputStream
import java.io.FilterOutputStream
import java.io.IOException
import java.io.OutputStream
import java.io.RandomAccessFile
import java.math.BigDecimal
import java.nio.charset.StandardCharsets
import java.util.Locale

internal data class JpegPdfPage(
    val file: File,
    val width: Int,
    val height: Int,
    val colorTransform: Int?,
    val length: Long,
)

/** Writes bounded baseline and progressive JPEG pages as PDF DCT image streams without full-size rasterization. */
internal object JpegPdfWriter {
    fun inspect(file: File, checkActive: () -> Unit): JpegPdfPage? {
        if (file.extension.lowercase() !in setOf("jpg", "jpeg")) return null
        val length = file.length()
        if (length < 4L) return null

        val frame = try {
            DataInputStream(BufferedInputStream(FileInputStream(file))).use { input ->
                if (input.readUnsignedShort() != SOI) return null
                var dimensions: Frame? = null
                var adobeTransform: Int? = null

                while (true) {
                    checkActive()
                    if (input.read() != 0xFF) return null
                    var marker = input.read()
                    while (marker == 0xFF) marker = input.read()
                    if (marker < 0 || marker == 0x00 || marker == SOI || marker == EOI) return null
                    if (marker == SOS) {
                        val scan = readSegment(input, checkActive) ?: return null
                        if (scan.size < 4) return null
                        val parsedFrame = dimensions ?: return null
                        if ((scan[0].toInt() and 0xFF) !in 1..parsedFrame.components) return null
                        val transform = when (parsedFrame.components) {
                            1 -> if (adobeTransform == null || adobeTransform == 0) null else return null
                            3 -> (adobeTransform ?: 1).takeIf { it in 0..1 } ?: return null
                            else -> return null
                        }
                        if (file.length() != length || !endsWithEoi(file, length)) return null
                        return@use JpegPdfPage(file, parsedFrame.width, parsedFrame.height, transform, length)
                    }
                    if (marker in RST0..RST7 || marker == TEM) continue

                    val segment = readSegment(input, checkActive) ?: return null
                    when (marker) {
                        SOF0, SOF2 -> {
                            if (dimensions != null || segment.size < 9) return null
                            val precision = segment[0].toInt() and 0xFF
                            val height = unsignedShort(segment, 1)
                            val width = unsignedShort(segment, 3)
                            val components = segment[5].toInt() and 0xFF
                            if (precision != 8 || width <= 0 || height <= 0 ||
                                components !in setOf(1, 3) || segment.size != 6 + components * 3
                            ) return null
                            dimensions = Frame(width, height, components)
                        }
                        in SOF_MARKERS -> return null // Unsupported JPEG modes use Android fallback.
                        APP2 -> if (segment.startsWith(ICC_PROFILE)) return null
                        APP14 -> if (segment.startsWith(ADOBE)) {
                            if (segment.size < 12) return null
                            adobeTransform = segment[11].toInt() and 0xFF
                        }
                    }
                }
                @Suppress("UNREACHABLE_CODE")
                null
            }
        } catch (_: EOFException) {
            null
        }

        return frame
    }

    fun write(pages: List<JpegPdfPage>, output: OutputStream, checkActive: () -> Unit) {
        require(pages.isNotEmpty())
        val objectCount = 2 + pages.size * 3
        val offsets = LongArray(objectCount + 1)
        val pdf = CountingOutputStream(BufferedOutputStream(output))

        pdf.write("%PDF-1.4\n%\u00e2\u00e3\u00cf\u00d3\n".toByteArray(StandardCharsets.ISO_8859_1))
        writeObject(pdf, offsets, 1, "<< /Type /Catalog /Pages 2 0 R >>")
        val kids = pages.indices.joinToString(" ") { "${pageObject(it)} 0 R" }
        writeObject(pdf, offsets, 2, "<< /Type /Pages /Kids [$kids] /Count ${pages.size} >>")

        pages.forEachIndexed { index, page ->
            checkActive()
            val pageId = pageObject(index)
            val contentId = pageId + 1
            val imageId = pageId + 2
            val geometry = page.geometry()
            writeObject(
                pdf,
                offsets,
                pageId,
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ${geometry.pageWidth} ${geometry.pageHeight}] " +
                    "/Resources << /XObject << /Im0 $imageId 0 R >> >> /Contents $contentId 0 R >>",
            )

            val content = ("q\n${geometry.imageWidth} 0 0 ${geometry.imageHeight} " +
                "${geometry.x} ${geometry.y} cm\n/Im0 Do\nQ\n").toByteArray(StandardCharsets.US_ASCII)
            offsets[contentId] = pdf.count
            pdf.write(ascii("$contentId 0 obj\n<< /Length ${content.size} >>\nstream\n"))
            pdf.write(content)
            pdf.write(ascii("endstream\nendobj\n"))

            offsets[imageId] = pdf.count
            val colorSpace = if (page.colorTransform == null) "/DeviceGray" else "/DeviceRGB"
            val decodeParameters = page.colorTransform?.let { "/DecodeParms << /ColorTransform $it >> " }.orEmpty()
            pdf.write(
                ascii(
                    "$imageId 0 obj\n<< /Type /XObject /Subtype /Image /Width ${page.width} /Height ${page.height} " +
                        "/ColorSpace $colorSpace /BitsPerComponent 8 /Filter /DCTDecode $decodeParameters/Length ${page.length} >>\nstream\n",
                ),
            )
            copyImage(page, pdf, checkActive)
            pdf.write(ascii("\nendstream\nendobj\n"))
        }

        val xrefOffset = pdf.count
        pdf.write(ascii("xref\n0 ${objectCount + 1}\n0000000000 65535 f \n"))
        for (id in 1..objectCount) {
            checkActive()
            val offset = offsets[id]
            if (offset > MAX_XREF_OFFSET) throw IOException("PDF exceeds classic xref offset limit")
            pdf.write(ascii(String.format(Locale.US, "%010d 00000 n \n", offset)))
        }
        pdf.write(ascii("trailer\n<< /Size ${objectCount + 1} /Root 1 0 R >>\nstartxref\n$xrefOffset\n%%EOF\n"))
        pdf.flush()
    }

    private fun copyImage(page: JpegPdfPage, output: OutputStream, checkActive: () -> Unit) {
        var copied = 0L
        FileInputStream(page.file).use { input ->
            val buffer = ByteArray(COPY_BUFFER_SIZE)
            while (true) {
                checkActive()
                val count = input.read(buffer)
                if (count < 0) break
                copied += count
                if (copied > page.length) throw IOException("JPEG changed while packaging")
                output.write(buffer, 0, count)
            }
        }
        if (copied != page.length) throw IOException("JPEG changed while packaging")
    }

    private fun writeObject(output: CountingOutputStream, offsets: LongArray, id: Int, body: String) {
        offsets[id] = output.count
        output.write(ascii("$id 0 obj\n$body\nendobj\n"))
    }

    private fun readSegment(input: DataInputStream, checkActive: () -> Unit): ByteArray? {
        val length = input.readUnsignedShort()
        if (length < 2) return null
        val remaining = length - 2
        val payload = ByteArray(remaining)
        var offset = 0
        while (offset < remaining) {
            checkActive()
            val count = input.read(payload, offset, minOf(remaining - offset, COPY_BUFFER_SIZE))
            if (count < 0) throw EOFException()
            offset += count
        }
        return payload
    }

    private fun endsWithEoi(file: File, length: Long): Boolean =
        RandomAccessFile(file, "r").use { input ->
            if (input.length() != length) false
            else {
                input.seek(length - 2)
                input.readUnsignedShort() == EOI
            }
        }

    private fun unsignedShort(bytes: ByteArray, offset: Int): Int =
        ((bytes[offset].toInt() and 0xFF) shl 8) or (bytes[offset + 1].toInt() and 0xFF)

    private fun ByteArray.startsWith(prefix: ByteArray): Boolean =
        size >= prefix.size && prefix.indices.all { this[it] == prefix[it] }

    private fun pageObject(index: Int): Int = 3 + index * 3

    private fun JpegPdfPage.geometry(): Geometry {
        val scale = minOf(1.0, MAX_PAGE_EDGE.toDouble() / width, MAX_PAGE_EDGE.toDouble() / height)
        val imageWidth = width * scale
        val imageHeight = height * scale
        val pageWidth = maxOf(MIN_PAGE_EDGE, imageWidth)
        val pageHeight = maxOf(MIN_PAGE_EDGE, imageHeight)
        return Geometry(
            pdfNumber(pageWidth), pdfNumber(pageHeight),
            pdfNumber(imageWidth), pdfNumber(imageHeight),
            pdfNumber((pageWidth - imageWidth) / 2.0), pdfNumber((pageHeight - imageHeight) / 2.0),
        )
    }

    private fun pdfNumber(value: Double): String = value.toString().let { number ->
        if ('E' in number || 'e' in number) BigDecimal.valueOf(value).stripTrailingZeros().toPlainString() else number
    }

    private fun ascii(value: String): ByteArray = value.toByteArray(StandardCharsets.US_ASCII)

    private data class Frame(val width: Int, val height: Int, val components: Int)
    private data class Geometry(
        val pageWidth: String,
        val pageHeight: String,
        val imageWidth: String,
        val imageHeight: String,
        val x: String,
        val y: String,
    )

    private class CountingOutputStream(output: OutputStream) : FilterOutputStream(output) {
        var count = 0L
            private set

        override fun write(value: Int) {
            out.write(value)
            count++
        }

        override fun write(bytes: ByteArray, offset: Int, length: Int) {
            out.write(bytes, offset, length)
            count += length
        }
    }

    private const val SOI = 0xFFD8
    private const val EOI = 0xFFD9
    private const val SOS = 0xDA
    private const val TEM = 0x01
    private const val RST0 = 0xD0
    private const val RST7 = 0xD7
    private const val SOF0 = 0xC0
    private const val SOF2 = 0xC2
    private const val MAX_PAGE_EDGE = 14_400
    private const val MIN_PAGE_EDGE = 3.0
    private const val APP2 = 0xE2
    private const val APP14 = 0xEE
    private const val COPY_BUFFER_SIZE = 64 * 1024
    private const val MAX_XREF_OFFSET = 9_999_999_999L
    private val SOF_MARKERS = setOf(0xC1, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF)
    private val ICC_PROFILE = "ICC_PROFILE\u0000".toByteArray(StandardCharsets.US_ASCII)
    private val ADOBE = "Adobe".toByteArray(StandardCharsets.US_ASCII)
}
