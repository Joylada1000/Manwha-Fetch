package com.joylada.mahwafetch

import java.io.File
import java.io.FileOutputStream
import java.io.OutputStream
import java.io.ByteArrayOutputStream
import java.awt.image.BufferedImage
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.nio.file.Paths
import java.util.Locale
import java.util.zip.ZipFile
import java.util.zip.ZipEntry
import javax.imageio.ImageIO
import javax.imageio.IIOImage
import javax.imageio.ImageWriteParam
import org.junit.Before
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class ChapterPackagerTest {
    @get:Rule val temporary = TemporaryFolder()

    @Before
    fun resetDimensions() {
        dimensions.clear()
    }

    @Test
    fun cbzKeepsInputOrderAndOriginalBytesWithinDecodeBudget() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val firstBytes = byteArrayOf(1, 2, 3, 4)
        val secondBytes = byteArrayOf(9, 8, 7)
        val first = page(sources, "first.png", firstBytes, 10_000, 9_000)
        val second = page(sources, "second.jpg", secondBytes, 4_000, 8_000)
        val backend = FakeBackend()
        val output = File(temporary.root, "packed/chapter.cbz")

        ChapterPackager(backend, ::atomicRename).packageChapter(
            listOf(first, second), ChapterOutputFormat.CBZ, output,
        )

        ZipFile(output).use { zip ->
            val entries = zip.entries().asSequence().toList()
            assertEquals(listOf("00001.png", "00002.jpg"), entries.map { it.name })
            assertArrayEquals(firstBytes, zip.getInputStream(entries[0]).use { it.readBytes() })
            assertArrayEquals(secondBytes, zip.getInputStream(entries[1]).use { it.readBytes() })
        }
        assertTrue(backend.samples.getValue(first.name) > 1)
        assertTrue(backend.samples.getValue(second.name) > 1)
        assertTrue(backend.maximumWidth <= 2_048)
        assertTrue(backend.maximumHeight <= 8_192)
        assertTrue(backend.maximumPixels <= 8_388_608L)
        assertEquals(10_000.0 / 9_000.0, backend.ratios.getValue(first.name), 0.01)
        assertEquals(4_000.0 / 8_000.0, backend.ratios.getValue(second.name), 0.01)
        assertTrue(backend.maximumLive <= 1)
        assertEquals(0, backend.live)
        assertEquals(listOf("first.png", "second.jpg"), backend.recycleOrder)
        assertEquals(setOf(output.name), File(temporary.root, "packed").list()?.toSet())
    }

    @Test
    fun cbzIncludesMangaDexGroupAndSourceCreditsInComicInfo() {
        val sources = File(temporary.root, "credited-pages").apply { mkdir() }
        val page = page(sources, "page.jpg", byteArrayOf(1, 2, 3), 100, 100)
        val output = File(temporary.root, "credited/chapter.cbz")

        ChapterPackager(FakeBackend(), ::atomicRename).packageChapter(
            listOf(page), ChapterOutputFormat.CBZ, output, mangaDexCredits = listOf("Group A & B", "Group Two"),
        )

        ZipFile(output).use { zip ->
            val info = zip.getInputStream(zip.getEntry("ComicInfo.xml")).bufferedReader().use { it.readText() }
            assertTrue(info.contains("Scanlation group credit: Group A &amp; B, Group Two"))
            assertTrue(info.contains("https://mangadex.org"))
            assertTrue(zip.getEntry("00001.jpg") != null)
        }
    }

    @Test
    fun cbzOutputUsesBulkWritesAndLeavesFileOpenForSync() {
        val outputFile = File(temporary.root, "chapter.cbz")
        val payload = ByteArray(256 * 1024) { (it % 251).toByte() }

        FileOutputStream(outputFile).use { fileOutput ->
            val countedOutput = CountingOutputStream(fileOutput)
            createChapterZipOutput(countedOutput).use { zip ->
                zip.putNextEntry(ZipEntry("00001.png"))
                zip.write(payload)
                zip.closeEntry()
            }
            fileOutput.fd.sync()
            assertTrue(fileOutput.fd.valid())
            assertTrue("Expected buffered bulk writes", countedOutput.bulkWrites > 0)
            assertEquals("Bulk writes must not degrade to per-byte writes", 0, countedOutput.singleByteWrites)
        }

        ZipFile(outputFile).use { zip ->
            assertArrayEquals(payload, zip.getInputStream(zip.getEntry("00001.png")).use { it.readBytes() })
        }
    }

    @Test
    fun pdfKeepsPageOrderAndRecyclesEachImageAfterRendering() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val first = page(sources, "first.png", byteArrayOf(1), 2_000, 1_000)
        val second = page(sources, "second.png", byteArrayOf(2), 1_000, 3_000)
        val backend = FakeBackend()
        val output = File(temporary.root, "packed/chapter.pdf")

        ChapterPackager(backend, ::atomicRename).packageChapter(
            listOf(first, second), ChapterOutputFormat.PDF, output,
        )

        assertEquals("first.png,second.png", output.readText())
        assertEquals(listOf("first.png", "second.png"), backend.pdfOrder)
        assertEquals(listOf("first.png", "second.png"), backend.recycleOrder)
        assertEquals(1, backend.maximumLive)
        assertEquals(0, backend.live)
    }

    @Test
    fun pdfUsesSampledPagesWithinDecodeBudget() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val image = page(sources, "large.png", byteArrayOf(1), 10_000, 9_000)
        val backend = FakeBackend()

        ChapterPackager(backend, ::atomicRename).packageChapter(
            listOf(image), ChapterOutputFormat.PDF, File(temporary.root, "packed/chapter.pdf"),
        )

        assertTrue(backend.samples.getValue(image.name) > 1)
        assertTrue(backend.maximumWidth <= 2_048)
        assertTrue(backend.maximumHeight <= 8_192)
        assertTrue(backend.maximumPixels <= 8_388_608L)
        assertEquals(0, backend.live)
    }

    @Test
    fun baselineJpegPdfEmbedsSourceBytesAndValidatesAtReducedSize() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val firstBytes = jpeg(40, 20) { x, y -> if (y < 10) 0xFFFF0000.toInt() else 0xFF0000FF.toInt() }
        val secondBytes = jpeg(20, 40) { _, _ -> 0xFF00FF00.toInt() }
        val first = page(sources, "first.jpg", firstBytes, 40, 20)
        val second = page(sources, "second.jpeg", secondBytes, 20, 40)
        val backend = FakeBackend()
        val output = File(temporary.root, "packed/chapter.pdf")

        ChapterPackager(backend, ::atomicRename).packageChapter(
            listOf(first, second), ChapterOutputFormat.PDF, output,
        )

        val pdf = output.readBytes()
        val pdfText = pdf.toString(Charsets.ISO_8859_1)
        assertTrue(pdfText.startsWith("%PDF-1.4"))
        assertTrue(pdfText.contains("/Count 2"))
        assertTrue(pdfText.contains("/Filter /DCTDecode"))
        assertTrue(indexOf(pdf, firstBytes) in 0 until indexOf(pdf, secondBytes))
        assertEquals(4, backend.samples[first.name])
        assertEquals(4, backend.samples[second.name])
        assertEquals(0, backend.pdfCreateCalls)
        assertEquals(listOf(first.name, second.name), backend.recycleOrder)
        assertEquals(0, backend.live)
        verifyPdfWithPoppler(output)
    }

    @Test
    fun directWriterPropagatesOutputFlushFailure() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val image = page(sources, "flush.jpg", jpeg(20, 10) { _, _ -> 0xFF123456.toInt() }, 20, 10)
        val jpegPage = checkNotNull(JpegPdfWriter.inspect(image) {})
        val output = object : OutputStream() {
            override fun write(value: Int) = Unit
            override fun flush() = throw java.io.IOException("flush failed")
        }

        assertFailure { JpegPdfWriter.write(listOf(jpegPage), output) {} }
    }

    @Test
    fun progressiveJpegPdfEmbedsSourceBytesInsteadOfUsingRasterFallback() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val bytes = jpeg(48, 24, progressive = true) { x, y ->
            if (y < 12) 0xFFFF0000.toInt() else 0xFF0000FF.toInt()
        }
        assertTrue("Test image must use progressive SOF2", indexOf(bytes, byteArrayOf(0xFF.toByte(), 0xC2.toByte())) >= 0)
        val image = page(sources, "progressive.jpg", bytes, 48, 24)
        val backend = FakeBackend()
        val output = File(temporary.root, "packed/progressive.pdf")

        ChapterPackager(backend, ::atomicRename).packageChapter(listOf(image), ChapterOutputFormat.PDF, output)

        val pdf = output.readBytes()
        assertTrue(indexOf(pdf, bytes) >= 0)
        assertEquals(0, backend.pdfCreateCalls)
        assertEquals(4, backend.samples[image.name])
        verifyPdfWithPoppler(output, expectedPages = 1, expectedWidth = 48, expectedHeight = 24, verifyOrientation = false)
    }

    @Test
    fun jpegGeometryScalesOversizePagesAndCentersExtremeAspectRatio() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val pageSpecs = listOf(20_000 to 10, 10 to 20_000, 1 to 65_000, 40 to 20)
        val pages = pageSpecs.mapIndexed { index, (width, height) ->
            val file = File(sources, "geometry-$index.jpg").apply {
                writeBytes(jpeg(width, height) { _, _ -> 0xFF336699.toInt() })
            }
            dimensions[file.name] = ChapterImageBounds(width, height)
            file
        }
        val output = File(temporary.root, "packed/geometry.pdf")

        ChapterPackager(FakeBackend(), ::atomicRename).packageChapter(pages, ChapterOutputFormat.PDF, output)

        val pdf = output.readText(Charsets.ISO_8859_1)
        val boxes = Regex("/MediaBox \\[0 0 ([^ ]+) ([^]]+)]").findAll(pdf).map {
            it.groupValues[1].toDouble() to it.groupValues[2].toDouble()
        }.toList()
        assertEquals(4, boxes.size)
        boxes.forEach { (width, height) ->
            assertTrue(width in 3.0..14_400.0)
            assertTrue(height in 3.0..14_400.0)
        }
        assertEquals(14_400.0, boxes[0].first, 0.001)
        assertEquals(7.2, boxes[0].second, 0.001)
        assertEquals(7.2, boxes[1].first, 0.001)
        assertEquals(14_400.0, boxes[1].second, 0.001)
        assertEquals(3.0, boxes[2].first, 0.001)
        assertEquals(14_400.0, boxes[2].second, 0.001)
        assertEquals(40.0, boxes[3].first, 0.001)
        assertEquals(20.0, boxes[3].second, 0.001)
        val extremeTransform = Regex("([0-9.]+) 0(?:\\.0+)? 0(?:\\.0+)? ([0-9.]+) ([0-9.]+) 0(?:\\.0+)? cm").findAll(pdf).elementAt(2)
        val expectedImageWidth = 14_400.0 / 65_000.0
        assertEquals(expectedImageWidth, extremeTransform.groupValues[1].toDouble(), 1e-8)
        assertEquals(14_400.0, extremeTransform.groupValues[2].toDouble(), 0.001)
        assertEquals((3.0 - expectedImageWidth) / 2.0, extremeTransform.groupValues[3].toDouble(), 1e-8)
    }

    @Test
    fun tinyCenteredPdfTransformsUsePlainDecimalAndRender() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val pages = listOf(3 to 14_401, 14_401 to 3).mapIndexed { index, (width, height) ->
            val file = File(sources, "tiny-offset-$index.jpg").apply {
                writeBytes(jpeg(width, height) { _, _ -> 0xFF336699.toInt() })
            }
            dimensions[file.name] = ChapterImageBounds(width, height)
            file
        }
        val output = File(temporary.root, "packed/tiny-offset.pdf")

        ChapterPackager(FakeBackend(), ::atomicRename).packageChapter(pages, ChapterOutputFormat.PDF, output)

        val pdf = output.readText(Charsets.ISO_8859_1)
        val transforms = Regex("([0-9]+(?:\\.[0-9]+)?) ([0-9]+(?:\\.[0-9]+)?) ([0-9]+(?:\\.[0-9]+)?) ([0-9]+(?:\\.[0-9]+)?) ([0-9]+(?:\\.[0-9]+)?) ([0-9]+(?:\\.[0-9]+)?) cm")
            .findAll(pdf).map { match -> (1..6).map { match.groupValues[it].toDouble() } }.toList()
        assertEquals(2, transforms.size)
        assertTrue(transforms[0][4] > 0.0)
        assertTrue(transforms[1][5] > 0.0)
        verifyPdfWithPoppler(output, expectedPages = 2, expectedWidth = 3, expectedHeight = 14_400, verifyOrientation = false)
    }

    @Test
    fun grayscaleJpegUsesDirectDeviceGrayImage() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val bytes = jpeg(32, 16, grayscale = true) { x, y ->
            val shade = if (x < 16) 0xFF202020.toInt() else 0xFFE0E0E0.toInt()
            if (y < 8) shade else shade xor 0x000F0F0F
        }
        val image = page(sources, "gray.jpg", bytes, 32, 16)
        val backend = FakeBackend()
        val output = File(temporary.root, "packed/grayscale.pdf")

        ChapterPackager(backend, ::atomicRename).packageChapter(listOf(image), ChapterOutputFormat.PDF, output)

        val pdf = output.readBytes()
        assertTrue(indexOf(pdf, bytes) >= 0)
        assertTrue(pdf.toString(Charsets.ISO_8859_1).contains("/ColorSpace /DeviceGray"))
        assertEquals(0, backend.pdfCreateCalls)
        verifyPdfWithPoppler(output, expectedPages = 1, expectedWidth = 32, expectedHeight = 16, verifyOrientation = false)
    }

    @Test
    fun iccJpegKeepsRasterFallback() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val original = jpeg(32, 16) { _, _ -> 0xFF456789.toInt() }
        val iccSegment = byteArrayOf(0xFF.toByte(), 0xE2.toByte(), 0, 16) +
            "ICC_PROFILE\u0000".toByteArray(Charsets.US_ASCII) + byteArrayOf(1, 1)
        val bytes = original.copyOfRange(0, 2) + iccSegment + original.copyOfRange(2, original.size)
        val image = page(sources, "icc.jpg", bytes, 32, 16)
        val backend = FakeBackend()
        val output = File(temporary.root, "packed/icc.pdf")

        ChapterPackager(backend, ::atomicRename).packageChapter(listOf(image), ChapterOutputFormat.PDF, output)

        assertEquals(1, backend.pdfCreateCalls)
        assertEquals(image.name, output.readText())
    }

    @Test
    fun pdfGeometryUsesAsciiDecimalPointUnderCommaDecimalLocale() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val image = page(sources, "fractional.jpg", jpeg(20_001, 5) { _, _ -> 0xFF123456.toInt() }, 20_001, 5)
        val output = File(temporary.root, "packed/fractional.pdf")
        val previousLocale = Locale.getDefault()
        try {
            Locale.setDefault(Locale.GERMANY)
            ChapterPackager(FakeBackend(), ::atomicRename).packageChapter(listOf(image), ChapterOutputFormat.PDF, output)
        } finally {
            Locale.setDefault(previousLocale)
        }

        val pdf = output.readText(Charsets.ISO_8859_1)
        assertTrue(Regex("/MediaBox \\[0 0 [0-9]+(?:\\.[0-9]+)? [0-9]+(?:\\.[0-9]+)?]").containsMatchIn(pdf))
        assertTrue(Regex("[0-9]+(?:\\.[0-9]+)? 0(?:\\.[0-9]+)? 0(?:\\.[0-9]+)? [0-9]+\\.[0-9]+ [0-9]+(?:\\.[0-9]+)? 0(?:\\.[0-9]+)? cm").containsMatchIn(pdf))
        assertFalse(Regex("/MediaBox \\[[^]]*,[^]]*]").containsMatchIn(pdf))
    }

    @Test
    fun twoHundredJpegPagesUseDirectWriterAndRemainReadable() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val colors = listOf(0xFFF02020.toInt(), 0xFF20F020.toInt(), 0xFF2020F0.toInt(), 0xFFF0F020.toInt())
        val sourcePages = colors.mapIndexed { index, color ->
            val file = page(sources, "stress-$index.jpg", jpeg(16, 8, progressive = true) { _, _ -> color }, 16, 8)
            assertTrue(indexOf(file.readBytes(), byteArrayOf(0xFF.toByte(), 0xC2.toByte())) >= 0)
            file
        }
        val pages = List(200) { sourcePages[it % sourcePages.size] }
        val backend = FakeBackend()
        val output = File(temporary.root, "packed/stress.pdf")
        val started = System.nanoTime()

        ChapterPackager(backend, ::atomicRename).packageChapter(pages, ChapterOutputFormat.PDF, output)

        println("200-page JPEG PDF packaging: ${(System.nanoTime() - started) / 1_000_000} ms (informational)")
        val pdf = output.readBytes()
        assertTrue(pdf.toString(Charsets.ISO_8859_1).contains("/Count 200"))
        var nextSearch = 0
        pages.forEach { page ->
            val embeddedAt = indexOf(pdf, page.readBytes(), nextSearch)
            assertTrue("JPEG streams are out of page order", embeddedAt >= nextSearch)
            nextSearch = embeddedAt + page.length().toInt()
        }
        assertEquals(0, backend.pdfCreateCalls)
        verifyProgressiveStressWithPoppler(output, colors, pages.size)
    }

    @Test
    fun cancellationAtCommitBoundaryLeavesNoFinalOrTemporaryPackage() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val image = page(sources, "commit.jpg", jpeg(40, 20) { _, _ -> 0xFF123456.toInt() }, 40, 20)
        val outputDirectory = File(temporary.root, "packed").apply { mkdir() }
        val output = File(outputDirectory, "chapter.pdf")
        val cancellation = BatchCancellation()

        try {
            ChapterPackager(
                backend = FakeBackend(),
                atomicRename = ::atomicRename,
                beforeAtomicRename = { cancellation.cancel(explicit = false) },
            )
                .packageChapter(listOf(image), ChapterOutputFormat.PDF, output, cancellation)
            throw AssertionError("Expected packaging cancellation")
        } catch (_: java.util.concurrent.CancellationException) { }

        assertFalse(output.exists())
        assertTrue(outputDirectory.list().orEmpty().isEmpty())
    }

    @Test
    fun pdfRenderFailureRecyclesPageAndLeavesNoOutputOrTemporaryFile() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val image = page(sources, "page.png", byteArrayOf(1), 10, 10)
        val backend = FakeBackend().apply { failPdfAdd = true }
        val outputDirectory = File(temporary.root, "packed").apply { mkdir() }

        assertFailure {
            ChapterPackager(backend, ::atomicRename).packageChapter(
                listOf(image), ChapterOutputFormat.PDF, File(outputDirectory, "chapter.pdf"),
            )
        }

        assertEquals(listOf(image.name), backend.recycleOrder)
        assertEquals(0, backend.live)
        assertTrue(outputDirectory.list().orEmpty().isEmpty())
    }

    @Test
    fun atomicRenameFailureLeavesNoFinalOrTemporaryPackage() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val image = page(sources, "page.png", byteArrayOf(1), 10, 10)
        val outputDirectory = File(temporary.root, "packed").apply { mkdir() }

        try {
            ChapterPackager(backend = FakeBackend(), atomicRename = { _, _ -> throw java.io.IOException("rename failed") })
                .packageChapter(listOf(image), ChapterOutputFormat.CBZ, File(outputDirectory, "chapter.cbz"))
            throw AssertionError("Expected atomic rename failure")
        } catch (_: java.io.IOException) { }

        assertFalse(File(outputDirectory, "chapter.cbz").exists())
        assertTrue(outputDirectory.list().orEmpty().isEmpty())
    }

    @Test
    fun corruptAndInvalidPagesLeaveNoFinalOrTemporaryPackage() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val corrupt = page(sources, "corrupt.png", byteArrayOf(0), 100, 100)
        val badBounds = page(sources, "bad.png", byteArrayOf(0), 0, 100)
        val backend = FakeBackend(corrupt = setOf(corrupt.name))
        val outputDirectory = File(temporary.root, "packed").apply { mkdir() }

        assertFailure { ChapterPackager(backend, ::atomicRename).packageChapter(listOf(corrupt), ChapterOutputFormat.PDF, File(outputDirectory, "corrupt.pdf")) }
        assertFailure { ChapterPackager(backend, ::atomicRename).packageChapter(listOf(badBounds), ChapterOutputFormat.CBZ, File(outputDirectory, "bad.cbz")) }
        assertTrue(outputDirectory.list().orEmpty().isEmpty())
        assertFalse(File(outputDirectory, "corrupt.pdf").exists())
        assertFalse(File(outputDirectory, "bad.cbz").exists())
    }

    @Test
    fun invalidImageInputUsesPermanentFailureType() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val corrupt = page(sources, "corrupt.png", byteArrayOf(0), 100, 100)

        try {
            ChapterPackager(FakeBackend(corrupt = setOf(corrupt.name)), ::atomicRename)
                .packageChapter(listOf(corrupt), ChapterOutputFormat.CBZ, File(temporary.root, "bad.cbz"))
            throw AssertionError("Expected invalid image failure")
        } catch (_: PermanentBatchFailure) {
            // Invalid page data is terminal; generic IO failures remain retryable.
        }
    }

    @Test
    fun cancelledPackagingStopsBeforeDecodeAndRemovesItsTemporaryOutput() {
        val sources = File(temporary.root, "pages").apply { mkdir() }
        val page = page(sources, "cancel.png", byteArrayOf(1), 10, 10)
        val backend = FakeBackend()
        val outputDirectory = File(temporary.root, "packed").apply { mkdir() }
        val cancellation = BatchCancellation().apply { cancel(explicit = false) }

        try {
            ChapterPackager(backend, ::atomicRename).packageChapter(
                listOf(page), ChapterOutputFormat.CBZ, File(outputDirectory, "cancel.cbz"), cancellation,
            )
            throw AssertionError("Expected packaging cancellation")
        } catch (_: java.util.concurrent.CancellationException) { }

        assertTrue(backend.samples.isEmpty())
        assertTrue(outputDirectory.list().orEmpty().isEmpty())
    }

    private fun page(directory: File, name: String, bytes: ByteArray, width: Int, height: Int): File =
        File(directory, name).apply {
            writeBytes(bytes)
            dimensions[name] = ChapterImageBounds(width, height)
        }

    private fun jpeg(
        width: Int,
        height: Int,
        progressive: Boolean = false,
        grayscale: Boolean = false,
        pixel: (Int, Int) -> Int,
    ): ByteArray {
        val image = BufferedImage(
            width,
            height,
            if (grayscale) BufferedImage.TYPE_BYTE_GRAY else BufferedImage.TYPE_INT_RGB,
        )
        for (y in 0 until height) for (x in 0 until width) image.setRGB(x, y, pixel(x, y))
        return ByteArrayOutputStream().use { output ->
            if (!progressive) {
                check(ImageIO.write(image, "jpg", output))
            } else {
                val writer = ImageIO.getImageWritersByFormatName("jpg").next()
                try {
                    ImageIO.createImageOutputStream(output).use { imageOutput ->
                        writer.output = imageOutput
                        writer.defaultWriteParam.apply { progressiveMode = ImageWriteParam.MODE_DEFAULT }.let { params ->
                            writer.write(null, IIOImage(image, null, null), params)
                        }
                    }
                } finally {
                    writer.dispose()
                }
            }
            output.toByteArray()
        }
    }

    private fun verifyProgressiveStressWithPoppler(pdf: File, colors: List<Int>, expectedPages: Int) {
        val pdfinfo = executableOnPath("pdfinfo") ?: return
        val info = ProcessBuilder(pdfinfo.absolutePath, pdf.absolutePath).redirectErrorStream(true).start()
        val report = info.inputStream.bufferedReader().use { it.readText() }
        assertEquals(report, 0, info.waitFor())
        assertTrue(report, Regex("Pages:\\s+$expectedPages").containsMatchIn(report))

        val pdftoppm = executableOnPath("pdftoppm") ?: return
        val prefix = File(temporary.root, "stress-rendered")
        val render = ProcessBuilder(
            pdftoppm.absolutePath, "-r", "72", "-png", pdf.absolutePath, prefix.absolutePath,
        ).redirectErrorStream(true).start()
        val renderReport = render.inputStream.bufferedReader().use { it.readText() }
        assertEquals(renderReport, 0, render.waitFor())

        repeat(expectedPages) { pageIndex ->
            val rendered = ImageIO.read(File(temporary.root, "stress-rendered-${(pageIndex + 1).toString().padStart(3, '0')}.png"))
            assertEquals("Wrong width for page ${pageIndex + 1}", 16, rendered.width)
            assertEquals("Wrong height for page ${pageIndex + 1}", 8, rendered.height)
            val actual = rendered.getRGB(8, 4)
            val expected = colors[pageIndex % colors.size]
            val nearest = colors.minBy { color ->
                val dr = ((actual ushr 16) and 0xFF) - ((color ushr 16) and 0xFF)
                val dg = ((actual ushr 8) and 0xFF) - ((color ushr 8) and 0xFF)
                val db = (actual and 0xFF) - (color and 0xFF)
                dr * dr + dg * dg + db * db
            }
            assertEquals("Wrong color/order for page ${pageIndex + 1}", expected, nearest)
        }
    }

    private fun verifyPdfWithPoppler(
        pdf: File,
        expectedPages: Int = 2,
        expectedWidth: Int = 40,
        expectedHeight: Int = 20,
        verifyOrientation: Boolean = true,
    ) {
        val pdfinfo = executableOnPath("pdfinfo") ?: return
        val info = ProcessBuilder(pdfinfo.absolutePath, pdf.absolutePath).redirectErrorStream(true).start()
        val report = info.inputStream.bufferedReader().use { it.readText() }
        assertEquals(report, 0, info.waitFor())
        assertTrue(report, Regex("Pages:\\s+$expectedPages").containsMatchIn(report))

        val pdftoppm = executableOnPath("pdftoppm") ?: return
        val prefix = File(temporary.root, "rendered")
        val render = ProcessBuilder(
            pdftoppm.absolutePath, "-f", "1", "-l", "1", "-singlefile", "-r", "72", "-png",
            pdf.absolutePath, prefix.absolutePath,
        ).redirectErrorStream(true).start()
        val renderReport = render.inputStream.bufferedReader().use { it.readText() }
        assertEquals(renderReport, 0, render.waitFor())
        val rendered = ImageIO.read(File(temporary.root, "rendered.png"))
        assertEquals(expectedWidth, rendered.width)
        assertEquals(expectedHeight, rendered.height)
        if (verifyOrientation) {
            val top = rendered.getRGB(20, 3)
            val bottom = rendered.getRGB(20, 16)
            assertTrue("First page rendered upside down", ((top ushr 16) and 0xFF) > ((top ushr 8) and 0xFF) + 80)
            assertTrue("First page rendered upside down", (bottom and 0xFF) > ((bottom ushr 16) and 0xFF) + 80)
        }
    }

    private fun executableOnPath(name: String): File? = System.getenv("PATH")
        ?.split(File.pathSeparator)
        ?.asSequence()
        ?.map { File(it, name) }
        ?.firstOrNull(File::canExecute)

    private fun indexOf(bytes: ByteArray, sample: ByteArray, fromIndex: Int = 0): Int {
        if (sample.isEmpty() || sample.size > bytes.size) return -1
        for (start in fromIndex..bytes.size - sample.size) {
            if (sample.indices.all { bytes[start + it] == sample[it] }) return start
        }
        return -1
    }

    private fun assertFailure(action: () -> Unit) {
        try {
            action()
            throw AssertionError("Expected packaging to fail")
        } catch (_: java.io.IOException) {
            // expected
        }
    }

    private class CountingOutputStream(private val output: OutputStream) : OutputStream() {
        var bulkWrites = 0
        var singleByteWrites = 0

        override fun write(value: Int) {
            singleByteWrites++
            output.write(value)
        }

        override fun write(bytes: ByteArray, offset: Int, length: Int) {
            bulkWrites++
            output.write(bytes, offset, length)
        }

        override fun flush() = output.flush()
        override fun close() = output.close()
    }

    private fun atomicRename(source: String, destination: String) {
        Files.move(Paths.get(source), Paths.get(destination), StandardCopyOption.ATOMIC_MOVE)
    }

    private class FakeBackend(
        private val corrupt: Set<String> = emptySet(),
    ) : ChapterPackagerBackend {
        val samples = mutableMapOf<String, Int>()
        val ratios = mutableMapOf<String, Double>()
        val recycleOrder = mutableListOf<String>()
        val pdfOrder = mutableListOf<String>()
        var live = 0
        var maximumLive = 0
        var maximumWidth = 0
        var maximumHeight = 0
        var maximumPixels = 0L
        var failPdfAdd = false
        var pdfCreateCalls = 0

        override fun bounds(file: File): ChapterImageBounds = dimensions[file.name]
            ?: error("No dimensions for ${file.name}")

        override fun decode(file: File, sampleSize: Int): DecodedChapterPage? {
            if (file.name in corrupt) return null
            samples[file.name] = sampleSize
            val size = bounds(file)
            val width = ceilDiv(size.width, sampleSize)
            val height = ceilDiv(size.height, sampleSize)
            maximumWidth = maxOf(maximumWidth, width)
            maximumHeight = maxOf(maximumHeight, height)
            maximumPixels = maxOf(maximumPixels, width.toLong() * height)
            ratios[file.name] = width.toDouble() / height
            live++
            maximumLive = maxOf(maximumLive, live)
            return FakePage(
                file.name,
                width,
                height,
                ::recordRecycle,
            )
        }

        override fun createPdf(output: OutputStream): ChapterPdfSink {
            pdfCreateCalls++
            return object : ChapterPdfSink {
            override fun addPage(page: DecodedChapterPage) {
                assertEquals(1, live)
                if (failPdfAdd) throw java.io.IOException("render failed")
                pdfOrder += (page as FakePage).name
            }

            override fun finish() { output.write(pdfOrder.joinToString(",").toByteArray()) }
            override fun close() = Unit
            }
        }

        private fun recordRecycle(name: String) {
            recycleOrder += name
            live--
        }

        private fun ceilDiv(value: Int, divisor: Int): Int = ((value.toLong() + divisor - 1) / divisor).toInt()
    }

    private class FakePage(
        val name: String,
        override val width: Int,
        override val height: Int,
        private val onRecycle: (String) -> Unit,
    ) : DecodedChapterPage {
        private var recycled = false
        override fun recycle() {
            check(!recycled) { "Page recycled more than once" }
            recycled = true
            onRecycle(name)
        }
    }

    companion object {
        private val dimensions = mutableMapOf<String, ChapterImageBounds>()
    }
}
