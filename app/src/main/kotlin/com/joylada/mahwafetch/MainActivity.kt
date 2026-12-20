package com.joylada.mahwafetch

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.lifecycle.lifecycleScope
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.wrapContentWidth
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.Checkbox
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.unit.dp
import java.net.HttpURLConnection
import java.net.URI
import java.util.concurrent.Executors
import java.util.concurrent.Future
import kotlinx.coroutines.launch
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive

class MainActivity : ComponentActivity() {
    private val storyExecutor = Executors.newSingleThreadExecutor()
    private val storyDisconnectExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val parser = MangaParser()
    private val mangaDexCatalog = MangaDexCatalog()
    private val coordinator by lazy { SchedulingCoordinatorHolder.get(applicationContext) }
    private var schedulerStatus by mutableStateOf<String?>(null)
    private var activeBatchId by mutableStateOf<String?>(null)
    private var retryBatchId by mutableStateOf<String?>(null)
    private var batchMonitor: Job? = null

    @Volatile private var requestGeneration = 0
    @Volatile private var activeConnection: HttpURLConnection? = null
    private var storyTask: Future<*>? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        retryBatchId = savedInstanceState?.getString("retryBatchId")
        DownloadNotifications.ensureChannel(this)
        setContent {
            MaterialTheme(
                colorScheme = darkColorScheme(
                    primary = Rose,
                    onPrimary = Base,
                    secondary = Iris,
                    onSecondary = Base,
                    tertiary = Foam,
                    background = Base,
                    onBackground = TextPrimary,
                    surface = SurfaceColor,
                    onSurface = TextPrimary,
                    surfaceVariant = Overlay,
                    onSurfaceVariant = TextSecondary,
                    error = Rose,
                ),
            ) {
                Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
                    DownloaderScreen(
                        onLoad = { url, onResult -> loadStory(url, onResult) },
                        onCancelLoad = ::cancelStoryLoad,
                        schedulerStatus = schedulerStatus,
                        activeBatchId = activeBatchId,
                        retryBatchId = retryBatchId,
                        onStartBatch = ::startBatch,
                        onRetryBatch = ::retryBatch,
                        onCancelBatch = ::cancelBatch,
                    )
                }
            }
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        outState.putString("retryBatchId", retryBatchId)
        super.onSaveInstanceState(outState)
    }

    override fun onResume() {
        super.onResume()
        lifecycleScope.launch {
            val trackedId = activeBatchId ?: retryBatchId
            runCatching {
                val recovered = coordinator.reconcile()
                if (recovered != null) recovered
                else if (trackedId != null) coordinator.readBatch(trackedId)
                else null
            }.onSuccess { manifest ->
                activeBatchId = manifest?.takeIf { it.ownsActiveSlot }?.batchId
                retryBatchId = manifest?.takeIf { it.state.canRetryFromUi() }?.batchId ?: retryBatchId
                schedulerStatus = manifest?.let(::statusFor)
                if (manifest?.ownsActiveSlot == true) monitorBatch(manifest.batchId)
            }.onFailure { failure ->
                schedulerStatus = failure.message ?: "Batch recovery is unavailable."
            }
        }
    }

    override fun onPause() {
        batchMonitor?.cancel()
        batchMonitor = null
        super.onPause()
    }

    override fun onDestroy() {
        cancelStoryLoad()
        batchMonitor?.cancel()
        storyExecutor.shutdownNow()
        storyDisconnectExecutor.shutdown()
        super.onDestroy()
    }

    private fun loadStory(
        rawUrl: String,
        onResult: (Result<List<UpMangaChapter>>) -> Unit,
    ) {
        val start = try {
            val source = MangaUrlPolicy.sourceForStory(rawUrl)
            MangaUrlPolicy.validateDocument(source, rawUrl).normalize()
        } catch (failure: Exception) {
            onResult(Result.failure(failure))
            return
        }

        cancelStoryLoad()
        val generation = ++requestGeneration
        storyTask = storyExecutor.submit {
            val result = runCatching {
                val checkActive = { checkRequestActive(generation) }
                when (MangaUrlPolicy.sourceForDocument(start)) {
                    MangaSource.MANGADEX -> {
                        val catalog = mangaDexCatalog.fetch(rawUrl, checkActive) { connection ->
                            activeConnection = connection
                        }
                        catalog.releases.map { release ->
                            UpMangaChapter(
                                title = release.title,
                                url = "https://mangadex.org/chapter/${release.id}",
                                number = release.chapter,
                                storyName = catalog.title,
                                mangaDexChapterId = release.id,
                                scanlationGroupCredits = release.groups,
                            )
                        }
                    }
                    else -> {
                        val fetched = StoryPageFetcher().fetch(start, checkActive) { connection ->
                            activeConnection = connection
                        }
                        parser.parseStory(fetched.html, fetched.finalUrl)
                    }
                }
            }
            mainHandler.post {
                if (generation == requestGeneration && !isFinishing && !isDestroyed) {
                    storyTask = null
                    onResult(result)
                }
            }
        }
    }

    private fun cancelStoryLoad() {
        requestGeneration++
        val connection = activeConnection
        activeConnection = null
        storyTask?.cancel(true)
        storyTask = null
        connection?.let { storyDisconnectExecutor.execute { it.disconnect() } }
    }

    private fun startBatch(request: BatchRequest, onResult: (Result<BatchManifest>) -> Unit) {
        lifecycleScope.launch {
            val result = runCatching { coordinator.startBatch(request) }
            result.onSuccess { manifest ->
                activeBatchId = manifest.takeIf { it.ownsActiveSlot }?.batchId
                retryBatchId = manifest.takeIf { it.state.canRetryFromUi() }?.batchId
                schedulerStatus = if (manifest.state.isTerminal()) statusFor(manifest)
                else manifest.error ?: if (manifest.ownsActiveSlot) "Batch scheduled." else manifest.state.name
                if (manifest.ownsActiveSlot) monitorBatch(manifest.batchId)
            }.onFailure { failure ->
                schedulerStatus = failure.message ?: "Could not schedule the batch."
            }
            onResult(result)
        }
    }

    private fun retryBatch(batchId: String, onResult: (Result<BatchManifest>) -> Unit) {
        lifecycleScope.launch {
            val result = runCatching { coordinator.retryBatch(batchId) }
            result.onSuccess { manifest ->
                activeBatchId = manifest.takeIf { it.ownsActiveSlot }?.batchId
                retryBatchId = manifest.takeIf { it.state.canRetryFromUi() }?.batchId
                schedulerStatus = manifest.error ?: if (manifest.ownsActiveSlot) "Batch scheduled." else manifest.state.name
                if (manifest.ownsActiveSlot) monitorBatch(manifest.batchId)
            }.onFailure { failure -> schedulerStatus = failure.message ?: "Could not retry the batch." }
            onResult(result)
        }
    }

    private fun cancelBatch(batchId: String, onResult: (Result<BatchManifest?>) -> Unit) {
        coordinator.requestExplicitCancel(batchId)
        lifecycleScope.launch {
            val result = runCatching { coordinator.cancelBatch(batchId) }
            result.onSuccess { manifest ->
                batchMonitor?.cancel()
                batchMonitor = null
                activeBatchId = null
                retryBatchId = manifest?.takeIf { it.state.canRetryFromUi() }?.batchId
                schedulerStatus = manifest?.error ?: "Batch cancelled."
            }.onFailure { failure -> schedulerStatus = failure.message ?: "Could not cancel the batch." }
            onResult(result)
        }
    }

    private fun monitorBatch(batchId: String) {
        batchMonitor?.cancel()
        batchMonitor = lifecycleScope.launch {
            while (isActive && !isFinishing && !isDestroyed) {
                val manifest = runCatching { coordinator.readBatch(batchId) }.getOrNull() ?: break
                schedulerStatus = statusFor(manifest)
                if (manifest.state.isTerminal()) {
                    activeBatchId = null
                    if (manifest.state.canRetryFromUi()) retryBatchId = batchId
                    break
                }
                delay(750)
            }
        }
    }

    private fun statusFor(manifest: BatchManifest): String = when (manifest.state) {
        BatchState.COMPLETE -> "Batch complete."
        BatchState.FAILED -> "${manifest.error ?: "Batch failed."} Tap Retry to continue this batch."
        BatchState.CANCELLED -> "Batch cancelled. Tap Retry to continue this batch."
        BatchState.INTERRUPTED -> "${manifest.error ?: "Batch interrupted."} Tap Retry to continue this batch."
        BatchState.SCHEDULE_FAILED -> "${manifest.error ?: "Batch could not be scheduled."} Tap Retry to continue this batch."
        BatchState.RETRY_PREPARING -> manifest.error ?: "Preparing retry…"
        BatchState.SCHEDULE_PENDING, BatchState.SCHEDULED -> manifest.error ?: "Batch scheduled."
        BatchState.RUNNING -> {
            val active = manifest.chapters.withIndex().firstOrNull { (_, chapter) ->
                chapter.state in setOf(ChapterRunState.DOWNLOADING, ChapterRunState.PACKAGING, ChapterRunState.PUBLISHING)
            }
            val queued = manifest.chapters.withIndex().firstOrNull { (_, chapter) -> chapter.state == ChapterRunState.QUEUED }
            val selected = active ?: queued
            if (selected == null) "Finalizing batch…"
            else {
                val (index, chapter) = selected
                val pages = chapter.totalPages?.let { " (${chapter.pagesCompleted}/$it pages)" }.orEmpty()
                "Chapter ${index + 1} of ${manifest.chapters.size}: ${chapter.state.name.lowercase()}$pages"
            }
        }
    }

    private fun checkRequestActive(generation: Int) {
        if (Thread.currentThread().isInterrupted || generation != requestGeneration) {
            throw InterruptedException("Chapter loading cancelled")
        }
    }

}

private fun BatchState.canRetryFromUi() = this in setOf(
    BatchState.FAILED, BatchState.CANCELLED, BatchState.INTERRUPTED, BatchState.SCHEDULE_FAILED,
)

@Composable
private fun DownloaderScreen(
    onLoad: (String, (Result<List<UpMangaChapter>>) -> Unit) -> Unit,
    onCancelLoad: () -> Unit,
    schedulerStatus: String?,
    activeBatchId: String?,
    retryBatchId: String?,
    onStartBatch: (BatchRequest, (Result<BatchManifest>) -> Unit) -> Unit,
    onRetryBatch: (String, (Result<BatchManifest>) -> Unit) -> Unit,
    onCancelBatch: (String, (Result<BatchManifest?>) -> Unit) -> Unit,
) {
    val context = LocalContext.current
    var form by remember { mutableStateOf(DownloaderFormState()) }
    var chaptersExpanded by rememberSaveable { mutableStateOf(true) }
    var destinationUri by rememberSaveable { mutableStateOf<Uri?>(null) }
    var destinationName by rememberSaveable { mutableStateOf<String?>(null) }
    var pendingBatch by remember { mutableStateOf<BatchRequest?>(null) }
    var isStartingBatch by remember { mutableStateOf(false) }
    val retrying = retryBatchId != null

    fun submitBatch(request: BatchRequest, notificationsDenied: Boolean = false) {
        isStartingBatch = true
        if (notificationsDenied) {
            form = form.copy(status = "Notifications are off; the batch will still be scheduled.", error = null)
        }
        onStartBatch(request) { result ->
            isStartingBatch = false
            result.fold(
                onSuccess = { manifest ->
                    form = form.copy(
                        status = manifest.error ?: if (manifest.ownsActiveSlot) "Batch scheduled." else manifest.state.name,
                        error = null,
                    )
                },
                onFailure = { failure -> form = form.copy(error = failure.message ?: "Could not schedule the batch.", status = null) },
            )
        }
    }

    val notificationPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        val request = pendingBatch
        pendingBatch = null
        if (request != null) submitBatch(request, notificationsDenied = !granted)
    }

    fun startSelectedBatch() {
        val selected = form.chapters.filterIndexed { index, _ -> index in form.selectedChapterIndexes }
        val request = BatchRequest(
            storyUrl = form.storyUrl.trim(),
            outputFormat = form.format!!,
            destinationUri = checkNotNull(destinationUri).toString(),
            chapters = selected,
            chapterConcurrency = form.chapterConcurrency!!,
        )
        if (Build.VERSION.SDK_INT >= 33 &&
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            pendingBatch = request
            notificationPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else submitBatch(request)
    }

    val folderPicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocumentTree()) { uri ->
        if (uri != null) {
            runCatching {
                context.contentResolver.takePersistableUriPermission(
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
                )
                val hasPersistedWriteAccess = context.contentResolver.persistedUriPermissions.any {
                    it.uri == uri && it.isReadPermission && it.isWritePermission
                }
                check(hasPersistedWriteAccess) { "Could not persist read and write access to that folder." }
                uri to queryTreeDisplayName(context, uri)
            }.onSuccess { (selectedUri, name) ->
                destinationUri = selectedUri
                destinationName = name
                form = form.copy(error = null, status = null)
            }.onFailure { failure ->
                form = form.copy(error = failure.message ?: "Could not keep access to that folder.")
            }
        }
    }

    BoxWithConstraints(Modifier.fillMaxSize()) {
        val compact = maxWidth < 480.dp
        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = androidx.compose.foundation.layout.PaddingValues(vertical = 20.dp, horizontal = if (compact) 16.dp else 24.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            item {
                Column(Modifier.fillMaxWidth().widthIn(max = 760.dp).padding(horizontal = 2.dp).alignCenter()) {
                    Text("CodexFetch", style = MaterialTheme.typography.headlineMedium, fontWeight = FontWeight.Bold, color = MaterialTheme.colorScheme.tertiary)
                    Spacer(Modifier.height(4.dp))
                    Text("Load chapters, choose files and folder, then start a batch.", color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            item {
                SectionCard(Modifier.fillMaxWidth().widthIn(max = 760.dp).alignCenter()) {
                    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        SectionTitle("Parallel chapters")
                        OutlinedTextField(
                            value = form.chapterConcurrencyText,
                            onValueChange = { form = form.copy(chapterConcurrencyText = it) },
                            modifier = Modifier.fillMaxWidth(),
                            label = { Text("Chapters at once (1–4)") },
                            singleLine = true,
                            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                            isError = form.chapterConcurrencyError != null,
                        )
                        Text(form.chapterConcurrencyError ?: "Downloads this many chapters in parallel.",
                            color = if (form.chapterConcurrencyError != null) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
            }
            item {
                SectionCard(Modifier.fillMaxWidth().widthIn(max = 760.dp).alignCenter()) {
                    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        SectionTitle("Story URL")
                        OutlinedTextField(
                            value = form.storyUrl,
                            onValueChange = { value ->
                                if (form.isLoading) onCancelLoad()
                                pendingBatch = null
                                chaptersExpanded = true
                                form = form.updateStoryUrl(value)
                            },
                            modifier = Modifier.fillMaxWidth(),
                            label = { Text("Story URL") },
                            singleLine = true,
                        )
                        Text("Sources: Up-Manga, Go-Manga, God-Doujin, WhyToon, MangaDex.",
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                        val loadButton: @Composable () -> Unit = {
                            Button(
                                enabled = !form.isLoading && form.storyUrl.isNotBlank(),
                                onClick = {
                                    form.requestChapterLoad { storyUrl ->
                                        chaptersExpanded = true
                                        form = form.copy(chapters = emptyList(), selectedChapterIndexes = emptySet(), isLoading = true,
                                            chaptersLoaded = false, emptyChaptersMessage = null, error = null, status = null)
                                        onLoad(storyUrl) { result ->
                                            if (form.storyUrl.trim() == storyUrl) {
                                                form = result.fold(
                                                    onSuccess = { chapters ->
                                                        val source = runCatching { MangaUrlPolicy.sourceForStory(storyUrl) }.getOrNull()
                                                        form.copy(chapters = chapters, isLoading = false, chaptersLoaded = true,
                                                            emptyChaptersMessage = if (chapters.isEmpty() && source == MangaSource.MANGADEX)
                                                                "No English chapters available on MangaDex." else null,
                                                            status = if (chapters.isEmpty()) null else "Loaded ${chapters.size} chapters.", error = null)
                                                    },
                                                    onFailure = { failure -> form.copy(isLoading = false, chaptersLoaded = false,
                                                        emptyChaptersMessage = null, status = null, error = failure.message ?: "Could not load chapters.") },
                                                )
                                            }
                                        }
                                    }
                                },
                            ) { Text("Load chapters") }
                        }
                        val cancelButton: @Composable () -> Unit = {
                            if (form.isLoading) OutlinedButton(onClick = {
                                onCancelLoad()
                                form = form.copy(isLoading = false, status = "Chapter loading cancelled.")
                            }) { Text("Cancel") }
                        }
                        if (compact) {
                            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                loadButton()
                                cancelButton()
                            }
                        } else {
                            Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
                                loadButton()
                                cancelButton()
                            }
                        }
                        if (form.isLoading) LinearProgressIndicator(Modifier.fillMaxWidth())
                    }
                }
            }
            if (form.chapters.isNotEmpty()) {
                item {
                    SectionCard(Modifier.fillMaxWidth().widthIn(max = 760.dp).alignCenter()) {
                        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            SectionTitle("Chapters")
                            if (compact) {
                                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                    Text("${form.selectedChapterIndexes.size} of ${form.chapters.size} selected", color = MaterialTheme.colorScheme.onSurfaceVariant)
                                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                        OutlinedButton(onClick = { form = form.toggleAll() }) {
                                            Text(if (form.selectedChapterIndexes.size == form.chapters.size) "Clear selection" else "Select all")
                                        }
                                        OutlinedButton(onClick = { chaptersExpanded = !chaptersExpanded }) {
                                            Text(if (chaptersExpanded) "Collapse list" else "Expand list")
                                        }
                                    }
                                }
                            } else Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                                Text("${form.selectedChapterIndexes.size} of ${form.chapters.size} selected", color = MaterialTheme.colorScheme.onSurfaceVariant)
                                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    OutlinedButton(onClick = { form = form.toggleAll() }) {
                                        Text(if (form.selectedChapterIndexes.size == form.chapters.size) "Clear selection" else "Select all")
                                    }
                                    OutlinedButton(onClick = { chaptersExpanded = !chaptersExpanded }) {
                                        Text(if (chaptersExpanded) "Collapse list" else "Expand list")
                                    }
                                }
                            }
                        }
                    }
                }
                if (chaptersExpanded) itemsIndexed(form.chapters, key = { index, chapter -> "$index:${chapter.url}" }) { index, chapter ->
                    SectionCard(Modifier.fillMaxWidth().widthIn(max = 760.dp).alignCenter()) {
                        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                            Checkbox(checked = index in form.selectedChapterIndexes, onCheckedChange = { form = form.toggleChapter(index) })
                            Column(Modifier.weight(1f).padding(start = 8.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                Text(chapter.title.ifBlank { "Chapter ${index + 1}" }, style = MaterialTheme.typography.bodyLarge)
                                val chapterInfo = chapter.number?.toPlainString() ?: "Special chapter"
                                val credits = chapter.scanlationGroupCredits.joinToString(", ")
                                Text(buildString {
                                    append(chapterInfo)
                                    if (chapter.mangaDexChapterId != null) append(" • English • MangaDex")
                                    if (credits.isNotEmpty()) append(" • ").append(credits)
                                }, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                        }
                    }
                }
            } else if (!form.isLoading && form.error == null && form.chaptersLoaded) {
                item {
                    SectionCard(Modifier.fillMaxWidth().widthIn(max = 760.dp).alignCenter()) {
                        Text(form.emptyChaptersMessage ?: "No chapters found.", color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
            } else if (!form.isLoading && form.error == null) {
                item {
                    SectionCard(Modifier.fillMaxWidth().widthIn(max = 760.dp).alignCenter()) {
                        Text("Paste or enter a story URL, then load its chapters.", color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
            }
            item {
                SectionCard(Modifier.fillMaxWidth().widthIn(max = 760.dp).alignCenter()) {
                    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        SectionTitle("Output format")
                        ChapterOutputFormat.entries.forEach { format ->
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                RadioButton(selected = form.format == format, onClick = { form = form.copy(format = format, status = null) })
                                Text(format.label)
                            }
                        }
                    }
                }
            }
            item {
                SectionCard(Modifier.fillMaxWidth().widthIn(max = 760.dp).alignCenter()) {
                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        SectionTitle("Destination")
                        OutlinedButton(onClick = { folderPicker.launch(null) }) { Text("Choose destination folder") }
                        Text(destinationName ?: "No destination selected", color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
            }
            item {
                Column(Modifier.fillMaxWidth().widthIn(max = 760.dp).alignCenter(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Button(
                        enabled = (retrying || form.canStart(destinationUri != null)) && activeBatchId == null && !isStartingBatch,
                        onClick = {
                            val retryId = retryBatchId
                            if (retryId != null) {
                                isStartingBatch = true
                                onRetryBatch(retryId) { result ->
                                    isStartingBatch = false
                                    result.fold(
                                        onSuccess = { form = form.copy(status = it.error ?: "Retry scheduled.", error = null) },
                                        onFailure = { failure -> form = form.copy(error = failure.message ?: "Could not retry the batch.", status = null) },
                                    )
                                }
                                return@Button
                            }
                            startSelectedBatch()
                        },
                        modifier = Modifier.fillMaxWidth(),
                    ) { Text(if (isStartingBatch) "Scheduling…" else if (retrying) "Retry previous batch" else "Start download") }
                    if (retrying) OutlinedButton(
                        enabled = form.canStart(destinationUri != null) && activeBatchId == null && !isStartingBatch,
                        onClick = ::startSelectedBatch,
                        modifier = Modifier.fillMaxWidth(),
                    ) { Text("Start selected chapters as a new batch") }
                    if (activeBatchId != null) OutlinedButton(
                        enabled = !isStartingBatch,
                        onClick = {
                            isStartingBatch = true
                            onCancelBatch(activeBatchId) { result ->
                                isStartingBatch = false
                                result.fold(
                                    onSuccess = { form = form.copy(status = "Batch cancelled.", error = null) },
                                    onFailure = { failure -> form = form.copy(error = failure.message ?: "Could not cancel the batch.", status = null) },
                                )
                            }
                        },
                        modifier = Modifier.fillMaxWidth(),
                    ) { Text("Cancel active batch") }
                }
            }
            if (schedulerStatus != null) item { StatusCard(Modifier.fillMaxWidth().widthIn(max = 760.dp).alignCenter(), schedulerStatus) }
            if (form.status != null) item { StatusCard(Modifier.fillMaxWidth().widthIn(max = 760.dp).alignCenter(), form.status!!) }
            if (form.error != null) item { StatusCard(Modifier.fillMaxWidth().widthIn(max = 760.dp).alignCenter(), form.error!!, isError = true) }
        }
    }
}

private val Base = Color(0xFF191724)
private val SurfaceColor = Color(0xFF26233A)
private val Overlay = Color(0xFF393552)
private val Rose = Color(0xFFEB6F92)
private val Iris = Color(0xFFC4A7E7)
private val Foam = Color(0xFF9CCFD8)
private val TextPrimary = Color(0xFFE0DEF4)
private val TextSecondary = Color(0xFF908CAA)

@Composable
private fun SectionCard(modifier: Modifier = Modifier, content: @Composable () -> Unit) {
    Card(
        modifier = modifier,
        shape = RoundedCornerShape(20.dp),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surface),
    ) { Column(Modifier.fillMaxWidth().padding(16.dp), content = { content() }) }
}

@Composable
private fun SectionTitle(text: String) {
    Text(text, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.secondary)
}

@Composable
private fun StatusCard(modifier: Modifier, text: String, isError: Boolean = false) {
    SectionCard(modifier) { Text(text, color = if (isError) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface) }
}

private fun Modifier.alignCenter() = fillMaxWidth().wrapContentWidth(Alignment.CenterHorizontally).widthIn(max = 760.dp)

private fun queryTreeDisplayName(context: android.content.Context, treeUri: Uri): String {
    val documentUri = DocumentsContract.buildDocumentUriUsingTree(
        treeUri,
        DocumentsContract.getTreeDocumentId(treeUri),
    )
    return try {
        context.contentResolver.query(
            documentUri,
            arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
            null,
            null,
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) cursor.getString(0) else null
        } ?: "Selected folder"
    } catch (_: Exception) {
        "Selected folder"
    }
}
