package com.yunce.photo.model

import android.app.Application
import android.content.Intent
import android.net.Uri
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.core.content.ContextCompat
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.intPreferencesKey
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import com.yunce.photo.UploadService
import com.yunce.photo.media.Access
import com.yunce.photo.media.PhotoArchive
import com.yunce.photo.media.decodePreview
import com.yunce.photo.net.ContentDigest
import com.yunce.photo.net.ApiClient
import com.yunce.photo.net.MediaCache
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import okhttp3.Call
import java.io.File
import java.util.UUID
import java.util.concurrent.atomic.AtomicReference
import org.json.JSONObject
import kotlin.coroutines.coroutineContext
import kotlin.coroutines.cancellation.CancellationException

private val android.content.Context.yunceStore by preferencesDataStore(name = "yunce")

private val serverKey = stringPreferencesKey("serverURL")
private val concurrencyKey = intPreferencesKey("uploadConcurrency")
private const val MAX_CONFIRMATION_BACKLOG = 4

enum class Phase { Booting, Connect, Library }

class ThumbnailStore {
    val images = androidx.compose.runtime.mutableStateMapOf<String, ImageBitmap>()
    private val order = ArrayDeque<String>()
    private val slots = Semaphore(4)
    private val failed = mutableSetOf<String>()
    private var bytes = 0L
    private var epoch = 0

    suspend fun load(photo: CloudPhoto, fetch: suspend (MediaRole) -> File) {
        val id = photo.id
        if (id in images || id in failed) return
        val version = epoch
        slots.withPermit {
            if (version != epoch || id in images || id in failed) return@withPermit
            suspend fun preview(role: MediaRole): ImageBitmap? {
                return try {
                    val file = fetch(role)
                    withContext(Dispatchers.IO) { decodePreview(file, 320)?.asImageBitmap() }
                } catch (error: CancellationException) {
                    throw error
                } catch (_: Exception) {
                    null
                }
            }
            val thumb = if (photo.hasThumbnail != false) preview(MediaRole.Thumbnail) else null
            val image = thumb ?: if (photo.hasImage) preview(MediaRole.Image) else null
            if (epoch != version || id in images) return@withPermit
            if (image == null) failed.add(id) else remember(id, image)
        }
    }

    fun remove(id: String) {
        drop(id)
        order.remove(id)
        failed.remove(id)
    }

    fun clear() {
        epoch++
        images.clear()
        order.clear()
        failed.clear()
        bytes = 0
    }

    fun retryFailed() = failed.clear()

    private fun remember(id: String, image: ImageBitmap) {
        drop(id)
        images[id] = image
        bytes += image.byteSize()
        order.remove(id)
        order.addLast(id)
        while (order.size > 1 && bytes > MAX_THUMB_BYTES) {
            drop(order.removeFirst())
        }
    }

    private fun drop(id: String) {
        val image = images.remove(id) ?: return
        bytes -= image.byteSize()
        if (bytes < 0) bytes = 0
    }

    private fun ImageBitmap.byteSize(): Long = width.toLong() * height.toLong() * 4L

    private companion object {
        const val MAX_THUMB_BYTES = 32L * 1024 * 1024
    }
}

class AppModel(private val app: Application) {
    var phase by mutableStateOf(Phase.Booting)
    var serverURL by mutableStateOf("")
    var linking by mutableStateOf<String?>(null)
    var connectError by mutableStateOf<String?>(null)
    val photos = androidx.compose.runtime.mutableStateListOf<CloudPhoto>()
    var total by mutableIntStateOf(0)
    var liveCount by mutableIntStateOf(0)
    var filter by mutableStateOf(LibraryFilter.All)
    var isLoading by mutableStateOf(false)
    var isLoadingMore by mutableStateOf(false)
    var nextBefore by mutableStateOf<String?>(null)
    var banner by mutableStateOf<String?>(null)
    val uploads = androidx.compose.runtime.mutableStateListOf<UploadJob>()
    val logs = androidx.compose.runtime.mutableStateListOf<UploadLogLine>()
    var submittingLogs by mutableStateOf(false)
    var libraryLimited by mutableStateOf(false)
    var uploadConcurrency by mutableIntStateOf(1)
    var waiting by mutableIntStateOf(0)
        private set
    var failedUploads by mutableIntStateOf(0)
        private set
    private val sending = androidx.compose.runtime.mutableStateListOf<String>()
    private val confirming = androidx.compose.runtime.mutableStateListOf<String>()
    private val resumeWaiters = linkedMapOf<String, CompletableDeferred<Unit>>()
    private val paces = androidx.compose.runtime.mutableStateMapOf<String, UploadPace>()
    private val titles = androidx.compose.runtime.mutableStateMapOf<String, String>()
    private val emptyPace = UploadPace()

    private val client = ApiClient()
    private val cache = MediaCache(File(app.cacheDir, "YunCe"))
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    val thumbnails = ThumbnailStore()
    val videos = com.yunce.photo.net.VideoCache(app)
    val sections = androidx.compose.runtime.mutableStateListOf<PhotoSection>()
    private val byPhoto = HashMap<String, CloudPhoto>()

    private fun resetPhotos() {
        photos.clear()
        sections.clear()
        byPhoto.clear()
    }

    private fun appendPage(items: List<CloudPhoto>) {
        val fresh = items.filter { byPhoto.putIfAbsent(it.id, it) == null }
        if (fresh.isEmpty()) return
        photos.addAll(fresh)
        for (section in fresh.groupedByDay()) {
            val last = sections.lastOrNull()
            if (last?.day == section.day) {
                sections[sections.lastIndex] = last.copy(photos = last.photos + section.photos)
            } else {
                sections.add(section)
            }
        }
    }

    fun photoIndex(id: String): Int {
        val photo = byPhoto[id] ?: return -1
        return photos.binarySearch(photo, photoOrder)
    }

    private val photoOrder = compareByDescending<CloudPhoto> { it.displayDate }.thenByDescending { it.id }

    private fun sectionIndex(photo: CloudPhoto): Int {
        val day = startOfDay(photo.displayDate)
        return sections.binarySearch { day.compareTo(it.day) }
    }

    private var bootstrapped = false
    private var generation = 0
    private val queue = ArrayDeque<String>()
    private val byLocal = HashMap<String, String>()
    private var enqueueEpoch = 0
    private val inflight = mutableMapOf<String, Job>()
    private val runTokens = mutableMapOf<String, Int>()
    private var tokenSeed = 0
    private val speedMarks = mutableMapOf<String, Pair<Long, Long>>()
    private var speedTick: Job? = null
    private class Transfer {
        val active = AtomicReference<Call?>(null)
        val callbacks = mutableListOf<(Double) -> Unit>()
        lateinit var task: Deferred<File>
    }
    private val fileTasks = mutableMapOf<String, Transfer>()
    private var announcedBackground = false
    private var connecting = false
    private var serviceOn = false
    private var warnedService = false

    fun bootstrap() {
        if (bootstrapped) return
        bootstrapped = true
        scope.launch {
            val prefs = app.yunceStore.data.first()
            serverURL = prefs[serverKey] ?: ""
            val saved = prefs[concurrencyKey] ?: 0
            uploadConcurrency = if (saved == 0) 1 else saved.coerceIn(1, 4)
            libraryLimited = Access.isLimited(app)
            sweep()
            if (ServerUrl.normalize(serverURL) == null) {
                phase = Phase.Connect
            } else {
                phase = Phase.Library
                reload()
            }
        }
    }

    fun noteBackground() {
        if (!hasPendingUpload() || announcedBackground) return
        announcedBackground = true
        log("进入后台，正在传输的会继续")
    }

    fun noteForeground() {
        val was = announcedBackground
        announcedBackground = false
        libraryLimited = Access.isLimited(app)
        if (was && hasPendingUpload()) log("回到前台，继续上传")
        if (hasPendingUpload()) ensureDrain()
    }

    fun beginConnect(code: String) {
        if (connecting) return
        connecting = true
        connectError = null
        scope.launch {
            try {
                connectError = runConnect(code)
            } finally {
                linking = null
                connecting = false
            }
        }
    }

    private suspend fun runConnect(code: String): String? {
        val urls = ServerUrl.candidates(code)
        if (urls.isEmpty()) return "请扫描电脑页面上的二维码，或输入页面上的地址。"
        linking = urls.joinToString("\n")
        val winner = try {
            withContext(Dispatchers.IO) { client.firstReachable(urls) }
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            return "试过 ${urls.size} 个地址，都连不上。确认电脑上的云册已启动，手机和电脑在同一个 Wi-Fi。"
        }
        if (winner == null) {
            return "试过 ${urls.size} 个地址，都连不上。确认电脑上的云册已启动，手机和电脑在同一个 Wi-Fi。"
        }
        serverURL = winner
        app.yunceStore.edit { it[serverKey] = winner }
        phase = Phase.Library
        reload()
        return null
    }

    fun forgetServer() {
        val pending = uploads.toList()
        val base = sessionUrl()
        pending.forEach { discardUpload(it, base) }
        serverURL = ""
        linking = null
        scope.launch { app.yunceStore.edit { it.remove(serverKey) } }
        resetPhotos()
        total = 0
        liveCount = 0
        nextBefore = null
        phase = Phase.Connect
        enqueueEpoch++
        queue.clear()
        byLocal.clear()
        uploads.clear()
        paces.clear()
        titles.clear()
        runningIndex.clear()
        waiting = 0
        failedUploads = 0
        logs.clear()
        runTokens.clear()
        speedMarks.clear()
        stopSpeedTick()
        cancelInflight()
        banner = null
        generation += 1
        thumbnails.clear()
    }

    suspend fun reload() {
        generation += 1
        val current = generation
        thumbnails.retryFailed()
        if (photos.isEmpty()) isLoading = true
        try {
            fetch(reset = true, generation = current)
        } finally {
            if (current == generation) isLoading = false
        }
    }

    fun loadMore() {
        if (isLoading || isLoadingMore || nextBefore == null) return
        val current = generation
        isLoadingMore = true
        scope.launch {
            try {
                fetch(reset = false, generation = current)
            } finally {
                isLoadingMore = false
            }
        }
    }

    fun selectFilter(next: LibraryFilter) {
        if (next == filter) return
        filter = next
        resetPhotos()
        nextBefore = null
        scope.launch { reload() }
    }

    suspend fun loadThumb(id: String) {
        val photo = byPhoto[id] ?: return
        thumbnails.load(photo) { role -> file(photo, role) {} }
    }

    fun waitingCount(): Int = waiting

    fun failedCount(): Int = failedUploads

    fun pace(id: String): UploadPace = paces[id] ?: emptyPace

    fun displayTitle(job: UploadJob): String = titles[job.id] ?: job.title

    private fun jobById(id: String): UploadJob? = uploads.getOrNull(locate(id))

    fun activeJob(): UploadJob? = sending.firstOrNull()?.let(::jobById)

    fun runningJobs(): List<UploadJob> = sending.mapNotNull(::jobById)

    fun isRunning(id: String): Boolean = sending.contains(id)

    fun runningCount(): Int = sending.size

    fun confirmingCount(): Int = confirming.size

    fun changeUploadConcurrency(value: Int) {
        val next = value.coerceIn(1, 4)
        if (next == uploadConcurrency) return
        uploadConcurrency = next
        scope.launch { app.yunceStore.edit { it[concurrencyKey] = next } }
        log("同时上传改为 $next 路")
        ensureDrain()
    }

    fun enqueue(localIdentifiers: List<String>) {
        val epoch = enqueueEpoch
        scope.launch {
            var count = 0
            for (start in localIdentifiers.indices step 256) {
                val batch = withContext(Dispatchers.Default) {
                    localIdentifiers.subList(start, minOf(start + 256, localIdentifiers.size)).map {
                        UploadJob(UUID.randomUUID().toString(), it, "照片", "等待上传", 0.0)
                    }
                }
                if (epoch != enqueueEpoch || phase != Phase.Library) return@launch
                val accepted = ArrayList<UploadJob>(batch.size)
                for (job in batch) {
                    val known = byLocal.putIfAbsent(job.localIdentifier, job.id)
                    if (known != null) {
                        jobById(known)?.takeIf { it.error != null }?.let { retry(it) }
                        continue
                    }
                    queue.addLast(job.id)
                    accepted.add(job)
                }
                uploads.addAll(accepted)
                count += accepted.size
                fillSlots()
                kotlinx.coroutines.yield()
            }
            if (count > 0) log("加入队列 $count 项，当前等待 $waiting 项")
        }
    }

    suspend fun resolveTitle(job: UploadJob) {
        if (job.id in titles) return
        val title = withContext(Dispatchers.IO) {
            runCatching { PhotoArchive.previewTitle(app, Uri.parse(job.localIdentifier)) }.getOrDefault(job.title)
        }
        if (byLocal[job.localIdentifier] == job.id) titles[job.id] = title
    }

    private fun removeJob(id: String) {
        val index = locate(id)
        if (index < 0) return
        val job = uploads.removeAt(index)
        if (job.error != null) failedUploads--
        byLocal.remove(job.localIdentifier)
        runningIndex.remove(id)
        titles.remove(id)
        paces.remove(id)
        runTokens.remove(id)
    }

    private fun putPace(id: String, next: UploadPace) {
        if (paces[id] != next) paces[id] = next
    }

    private val runningIndex = HashMap<String, Int>()

    private fun locate(id: String): Int {
        val cached = runningIndex[id]
        if (cached != null && cached < uploads.size && uploads[cached].id == id) return cached
        val index = uploads.indexOfFirst { it.id == id }
        if (index >= 0) runningIndex[id] = index else runningIndex.remove(id)
        return index
    }

    fun retry(job: UploadJob) {
        val index = locate(job.id)
        if (index < 0 || uploads[index].error == null) return
        failedUploads--
        uploads[index] = uploads[index].copy(error = null, phase = "等待上传")
        paces.remove(job.id)
        queue.addLast(job.id)
        ensureDrain()
    }

    fun cancelJob(id: String, quiet: Boolean = false) {
        val job = jobById(id)
        val title = if (job == null) "照片" else displayTitle(job)
        if (job != null) discardUpload(job, sessionUrl())
        val running = releaseTask(id)
        removeJob(id)
        queue.remove(id)
        speedMarks.remove(id)
        if (running != null) {
            running.cancel()
            if (!quiet) log("已跳过正在处理的$title，继续下一项")
        } else if (!quiet) {
            log("已取消 $title")
        }
        ensureDrain()
    }

    fun resumeUploads() {
        ensureDrain()
    }

    fun cancelQueued() {
        enqueueEpoch++
        val waiting = queue.toMutableSet()
        waiting.addAll(resumeWaiters.keys)
        queue.clear()
        resumeWaiters.keys.toList().forEach { releaseTask(it)?.cancel() }
        val cancelled = uploads.filter { waiting.contains(it.id) }
        val count = cancelled.size
        val base = sessionUrl()
        cancelled.forEach {
            discardUpload(it, base)
            byLocal.remove(it.localIdentifier)
            runningIndex.remove(it.id)
            paces.remove(it.id)
            titles.remove(it.id)
        }
        uploads.removeAll { waiting.contains(it.id) }
        waiting.forEach { runTokens.remove(it) }
        if (count > 0) log("已取消 $count 个等待中的任务")
        ensureDrain()
    }

    fun clearLogs() {
        logs.clear()
    }

    fun submitLogs() {
        if (submittingLogs || logs.isEmpty()) return
        val base = sessionUrl() ?: run {
            log("日志没交到电脑：还没有连接")
            return
        }
        val snapshot = logs.toList()
        submittingLogs = true
        scope.launch {
            try {
                withContext(Dispatchers.IO) { client.submitLogs(base, snapshot) }
                log("日志已交到电脑")
            } catch (error: Exception) {
                log("日志没交到电脑：${error.message ?: "没发出去"}")
            } finally {
                submittingLogs = false
            }
        }
    }

    suspend fun delete(photo: CloudPhoto) {
        val base = sessionUrl() ?: throw ApiException.BadUrl()
        withContext(Dispatchers.IO) { client.delete(photo.id, base) }
        photos.removeAll { it.id == photo.id }
        byPhoto.remove(photo.id)
        val section = sectionIndex(photo)
        if (section >= 0) {
            val day = sections[section]
            val rest = day.photos.filterNot { it.id == photo.id }
            if (rest.isEmpty()) sections.removeAt(section) else sections[section] = day.copy(photos = rest)
        }
        total = (total - 1).coerceAtLeast(0)
        if (photo.kind == PhotoKind.Live) liveCount = (liveCount - 1).coerceAtLeast(0)
        thumbnails.remove(photo.id)
        withContext(Dispatchers.IO) { cache.remove(photo.id); videos.remove(photo.id) }
    }

    suspend fun file(photo: CloudPhoto, role: MediaRole, progress: (Double) -> Unit): File {
        val url = remoteUrl(photo, role) ?: throw ApiException.BadUrl()
        val transfer = fileTasks.getOrPut(url) {
            Transfer().also { pending ->
                pending.task = scope.async(start = kotlinx.coroutines.CoroutineStart.LAZY) {
                    val destination = cache.file(photo.id, role.filename(photo))
                    val report: (Double) -> Unit = { value ->
                        scope.launch { pending.callbacks.toList().forEach { it(value) } }
                    }
                    withContext(Dispatchers.IO) {
                        if (role == MediaRole.Video) videos.save(url, photo.id, destination, report)
                        else client.download(url, destination, report, pending.active)
                    }
                }
            }
        }
        transfer.callbacks.add(progress)
        try {
            return transfer.task.await()
        } finally {
            transfer.callbacks.remove(progress)
            if (transfer.callbacks.isEmpty()) {
                fileTasks.remove(url)
                if (!transfer.task.isCompleted) {
                    transfer.active.get()?.cancel()
                    transfer.task.cancel()
                }
            }
        }
    }

    suspend fun saveToLibrary(photo: CloudPhoto, progress: (Double) -> Unit): PhotoArchive.Saved {
        return when (photo.kind) {
            PhotoKind.Image -> {
                val image = file(photo, MediaRole.Image, progress)
                withContext(Dispatchers.IO) { PhotoArchive.save(app, photo, image, null) }
            }
            PhotoKind.Live -> {
                val image = file(photo, MediaRole.Image) { progress(it * 0.45) }
                val video = file(photo, MediaRole.Video) { progress(0.45 + it * 0.45) }
                progress(0.95)
                withContext(Dispatchers.IO) { PhotoArchive.save(app, photo, image, video) }
            }
            PhotoKind.Video -> {
                val video = file(photo, MediaRole.Video, progress)
                withContext(Dispatchers.IO) { PhotoArchive.save(app, photo, null, video) }
            }
        }
    }

    suspend fun cacheSizeText(): String = withContext(Dispatchers.IO) {
        YunCeFormat.fileSize(cache.byteCount() + videos.size())
    }

    suspend fun clearCache() {
        withContext(Dispatchers.IO) { cache.clear(); videos.clear() }
        thumbnails.clear()
        banner = "已清除本机缓存，云端照片还在"
    }

    fun remoteUrl(photo: CloudPhoto, role: MediaRole): String? {
        val base = sessionUrl() ?: return null
        return "$base/v1/photos/${photo.id}/${role.path}"
    }

    fun videoPlaybackUrl(photo: CloudPhoto): String? {
        val local = cache.file(photo.id, MediaRole.Video.filename(photo))
        if (local.isFile && local.length() > 0) return local.toURI().toString()
        return remoteUrl(photo, MediaRole.Video)
    }

    private suspend fun fetch(reset: Boolean, generation: Int) {
        val base = sessionUrl()
        if (base == null) {
            banner = ApiException.BadUrl().message
            return
        }
        try {
            val kind = filter.kindQuery
            val cursor = if (reset) null else nextBefore
            val page = withContext(Dispatchers.IO) { client.listPhotos(base, kind, cursor) }
            if (generation != this.generation) return
            if (reset) {
                resetPhotos()
                banner = null
            }
            appendPage(page.items)
            nextBefore = page.nextBefore
            total = page.total
            liveCount = page.liveCount
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            if (generation != this.generation) return
            banner = error.message
        }
    }

    private fun ensureDrain() = fillSlots()

    private fun fillSlots() {
        while (sending.size < uploadConcurrency) {
            // 优先让需要补传的现有任务继续，沿用其会话和重试次数。
            val resumeId = resumeWaiters.keys.firstOrNull()
            if (resumeId != null) {
                sending.add(resumeId)
                ensureSpeedTick()
                resumeWaiters.remove(resumeId)?.complete(Unit)
                continue
            }
            // 确认不占发送名额，但服务器保存很慢时不能无限积压临时文件。
            if (queue.isEmpty() || inflight.size >= uploadConcurrency + MAX_CONFIRMATION_BACKLOG) break
            val id = queue.removeFirst()
            val job = jobById(id) ?: continue
            if (job.error == null && id !in inflight) launch(id)
        }
        waiting = queue.size + resumeWaiters.size
        syncService()
    }

    private suspend fun acquireUploadSlot(id: String, sent: Long, expected: Long) {
        if (id in sending) return
        val index = locate(id)
        if (index < 0 || !confirming.remove(id)) throw CancellationException()
        uploads[index] = uploads[index].copy(phase = "等待续传")
        putPace(id, UploadPace(bytesSent = sent, bytesExpected = expected, progress = sent.toDouble() / expected))
        val ready = CompletableDeferred<Unit>()
        resumeWaiters[id] = ready
        fillSlots()
        ready.await()
    }

    private fun releaseTask(id: String): Job? {
        sending.remove(id)
        confirming.remove(id)
        resumeWaiters.remove(id)
        return inflight.remove(id)
    }

    private fun launch(jobId: String) {
        tokenSeed += 1
        val token = tokenSeed
        runTokens[jobId] = token
        val task = scope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) { uploadOne(jobId, token) }
        inflight[jobId] = task
        if (!sending.contains(jobId)) sending.add(jobId)
        ensureSpeedTick()
        task.start()
        task.invokeOnCompletion {
            scope.launch {
                if (inflight[jobId] !== task) return@launch
                releaseTask(jobId)
                fillSlots()
            }
        }
    }

    private suspend fun uploadOne(jobId: String, token: Int) {
        if (!current(jobId, token)) return
        val base = sessionUrl()
        if (phase != Phase.Library || base == null) {
            failUpload(jobId, token, "还没有连上电脑")
            return
        }
        val identifier = jobById(jobId)?.localIdentifier ?: return
        val savedDir = jobById(jobId)?.exportDirectory
        try {
            jobById(jobId)?.let { resolveTitle(it) }
            coroutineContext.ensureActive()
            val exported = withContext(Dispatchers.IO) {
                val reused = savedDir?.let { readExport(File(it)) }
                if (reused != null) {
                    reused
                } else {
                    if (savedDir != null) File(savedDir).deleteRecursively()
                    PhotoArchive.export(app, Uri.parse(identifier)) { phaseName, value ->
                        scope.launch { updateUpload(jobId, token, phaseName, value * 0.7) }
                    }
                }
            }
            if (!current(jobId, token)) {
                if (exported.directory.absolutePath != savedDir) {
                    withContext(Dispatchers.IO) { exported.directory.deleteRecursively() }
                }
                return
            }
            rememberUpload(jobId, token, directory = exported.directory.absolutePath)
            if (exported.directory.absolutePath != savedDir) {
                withContext(Dispatchers.IO) { storeExport(exported) }
            }
            coroutineContext.ensureActive()
            if (phase != Phase.Library) return
            updateUpload(jobId, token, "正在核对", 0.72)
            val digest = withContext(Dispatchers.IO) {
                ContentDigest.hex(exported.kind.wire, exported.image, exported.video)
            }
            val existing = withContext(Dispatchers.IO) { client.storedCopy(exported, base, digest) }
            val photo = if (existing != null) {
                existing
            } else {
                coroutineContext.ensureActive()
                if (!current(jobId, token) || phase != Phase.Library) return
                var current = jobById(jobId)?.uploadSession
                if (current == null) {
                    current = UUID.randomUUID().toString()
                    rememberUpload(jobId, token, session = current)
                }
                var restarted = false
                var retries = 0
                var uploaded: CloudPhoto? = null
                while (uploaded == null) {
                    val session = current ?: break
                    try {
                        // 确认响应丢失后先查重；查询本身断网也沿用原来的重试上限。
                        if (jobId in confirming) {
                            uploaded = withContext(Dispatchers.IO) { client.storedCopy(exported, base, digest) }
                            if (uploaded != null) break
                        }
                        uploaded = withContext(Dispatchers.IO) {
                            client.uploadResumable(
                                session,
                                exported,
                                base,
                                digest,
                                trace = { message -> scope.launch { log("${jobTitle(jobId)}：$message") } },
                                beforeSending = { sent, expected ->
                                    withContext(Dispatchers.Main.immediate) { acquireUploadSlot(jobId, sent, expected) }
                                },
                                beforeConfirming = { total ->
                                    withContext(Dispatchers.Main.immediate) { beginConfirming(jobId, total) }
                                },
                            ) { sent, expected ->
                                scope.launch { noteBytes(jobId, token, sent, expected) }
                            }
                        }
                    } catch (error: ApiException.UploadSessionMismatch) {
                        if (restarted) throw error
                        restarted = true
                        val previous = session
                        current = UUID.randomUUID().toString()
                        rememberUpload(jobId, token, session = current)
                        withContext(Dispatchers.IO) { client.deleteUpload(previous, base) }
                    } catch (error: ApiException) {
                        val transient = error is ApiException.Transport ||
                            (error is ApiException.Server && error.status in setOf(408, 502, 503, 504))
                        if (!transient || retries >= 3) throw error
                        val seconds = listOf(2, 5, 15)[retries++]
                        log("${jobTitle(jobId)}：传输中断，${seconds} 秒后核对断点")
                        delay(seconds * 1000L)
                    }
                }
                uploaded ?: return
            }
            coroutineContext.ensureActive()
            if (!current(jobId, token) || phase != Phase.Library) return
            if (photo.deduped) {
                updateUpload(jobId, token, "已在云册", 1.0)
                kotlinx.coroutines.yield()
            } else {
                log("${jobTitle(jobId)}：上传完成")
            }
            clearSpeed(jobId)
            val session = jobById(jobId)?.uploadSession
            withContext(Dispatchers.IO) {
                exported.directory.deleteRecursively()
                if (session != null && photo.deduped) client.deleteUpload(session, base)
            }
            removeJob(jobId)
            place(photo)
        } catch (error: CancellationException) {
            clearSpeed(jobId)
            throw error
        } catch (error: Exception) {
            clearSpeed(jobId)
            failUpload(jobId, token, error.message ?: "上传失败")
        }
    }

    private fun noteBytes(id: String, token: Int, sent: Long, expected: Long) {
        if (runTokens[id] != token || id !in sending) return
        val index = locate(id)
        if (index < 0 || uploads[index].error != null) return
        val current = paces[id] ?: emptyPace
        if (speedMarks[id] == null || sent < current.bytesSent) {
            speedMarks[id] = System.currentTimeMillis() to sent
        }
        val fraction = if (expected > 0) {
            (sent.toDouble() / expected).coerceIn(0.0, 1.0)
        } else {
            current.progress
        }
        if (uploads[index].phase != "正在上传") {
            uploads[index] = uploads[index].copy(phase = "正在上传")
        }
        putPace(
            id,
            current.copy(
                bytesSent = sent,
                bytesExpected = expected.coerceAtLeast(0),
                progress = fraction,
            ),
        )
    }

    private fun ensureSpeedTick() {
        if (speedTick != null) return
        speedTick = scope.launch {
            while (isActive) {
                delay(1000)
                refreshSpeeds()
            }
        }
    }

    private fun stopSpeedTick() {
        speedTick?.cancel()
        speedTick = null
    }

    private fun refreshSpeeds() {
        if (sending.isEmpty()) {
            stopSpeedTick()
            return
        }
        val now = System.currentTimeMillis()
        for (id in sending.toList()) {
            val index = locate(id)
            if (index < 0 || uploads[index].phase != "正在上传") continue
            val pace = paces[id] ?: emptyPace
            val sent = pace.bytesSent
            val mark = speedMarks[id]
            if (mark == null) {
                speedMarks[id] = now to sent
                continue
            }
            val elapsed = (now - mark.first) / 1000.0
            if (elapsed < 0.9) continue
            val rate = (sent - mark.second).coerceAtLeast(0) / elapsed
            putPace(id, pace.copy(speedBytes = rate, speedText = YunCeFormat.speed(rate)))
            speedMarks[id] = now to sent
        }
    }

    private fun beginConfirming(id: String, total: Long) {
        if (id in confirming) return
        val index = locate(id)
        if (index < 0 || !sending.remove(id)) throw CancellationException()
        confirming.add(id)
        val job = uploads[index]
        uploads[index] = job.copy(phase = "正在确认")
        log("${displayTitle(job)}：正在确认")
        putPace(
            id,
            (paces[id] ?: emptyPace).copy(
                bytesSent = total,
                bytesExpected = total,
                progress = 1.0,
                speedText = "",
                speedBytes = 0.0,
            ),
        )
        speedMarks.remove(id)
        fillSlots()
    }

    private fun clearSpeed(id: String) {
        speedMarks.remove(id)
    }

    private fun jobTitle(id: String): String {
        titles[id]?.let { return it }
        val index = locate(id)
        if (index < 0) return "照片"
        return displayTitle(uploads[index])
    }

    private fun cancelInflight() {
        val jobs = inflight.values.toList()
        inflight.clear()
        sending.clear()
        confirming.clear()
        resumeWaiters.clear()
        stopSpeedTick()
        jobs.forEach { it.cancel() }
        syncService()
    }

    private fun place(photo: CloudPhoto) {
        if (photo.id in byPhoto) return
        if (!photo.deduped) {
            total += 1
            if (photo.kind == PhotoKind.Live) liveCount += 1
        }
        if (filter.kindQuery != null && filter.kindQuery != photo.kind.wire) return
        val index = photos.binarySearch(photo, photoOrder).let { if (it >= 0) it else -it - 1 }
        if (index == photos.size && nextBefore != null) return
        byPhoto[photo.id] = photo
        photos.add(index, photo)
        val section = sectionIndex(photo)
        if (section < 0) {
            sections.add(-section - 1, PhotoSection(startOfDay(photo.displayDate), listOf(photo)))
        } else {
            val day = sections[section]
            val position = day.photos.binarySearch(photo, photoOrder)
            val items = day.photos.toMutableList()
            items.add(if (position < 0) -position - 1 else position, photo)
            sections[section] = day.copy(photos = items)
        }
    }

    private fun updateUpload(id: String, token: Int, phase: String, progress: Double) {
        if (!current(id, token)) return
        val index = locate(id)
        if (index < 0) return
        val job = uploads[index]
        val locked = id !in sending || job.phase == "正在核对" || job.phase == "正在上传"
        val exporting = phase.startsWith("正在导出") || phase == "正在生成预览" || phase == "正在准备上传" || phase == "正在读取原文件"
        if (locked && exporting) return
        val changed = job.phase != phase
        if (changed) {
            uploads[index] = job.copy(phase = phase)
            log("${displayTitle(job)}：$phase")
        }
        val fraction = progress.coerceIn(0.0, 1.0)
        val current = paces[id] ?: emptyPace
        if (current.progress != fraction) putPace(id, current.copy(progress = fraction))
    }

    private fun rememberUpload(id: String, token: Int, session: String? = null, directory: String? = null) {
        if (!current(id, token)) return
        val index = locate(id)
        if (index < 0) return
        val job = uploads[index]
        uploads[index] = job.copy(
            uploadSession = session ?: job.uploadSession,
            exportDirectory = directory ?: job.exportDirectory,
        )
    }

    private fun discardUpload(job: UploadJob, base: String?) {
        if (job.exportDirectory == null && job.uploadSession == null) return
        val directory = job.exportDirectory
        val session = job.uploadSession
        scope.launch(Dispatchers.IO) {
            if (directory != null) File(directory).deleteRecursively()
            if (session != null && base != null) client.deleteUpload(session, base)
        }
    }

    private fun storeExport(bundle: ExportBundle) {
        val json = JSONObject()
            .put("kind", bundle.kind.wire)
            .put("width", bundle.width)
            .put("height", bundle.height)
        bundle.image?.let { json.put("image", it.name) }
        bundle.video?.let { json.put("video", it.name) }
        bundle.thumbnail?.let { json.put("thumbnail", it.name) }
        bundle.imageFilename?.let { json.put("imageFilename", it) }
        bundle.videoFilename?.let { json.put("videoFilename", it) }
        bundle.imageType?.let { json.put("imageType", it) }
        bundle.videoType?.let { json.put("videoType", it) }
        bundle.duration?.let { json.put("duration", it) }
        bundle.takenAt?.let { json.put("takenAt", it) }
        bundle.contentId?.let { json.put("contentId", it) }
        bundle.latitude?.let { json.put("latitude", it) }
        bundle.longitude?.let { json.put("longitude", it) }
        File(bundle.directory, "export.json").writeText(json.toString())
    }

    private fun readExport(directory: File): ExportBundle? {
        val manifest = File(directory, "export.json")
        if (!manifest.isFile) return null
        val json = runCatching { JSONObject(manifest.readText()) }.getOrNull() ?: return null
        if (!json.has("kind")) return null
        fun file(key: String): File? {
            val name = json.optString(key)
            if (name.isEmpty()) return null
            val child = File(directory, name)
            return if (child.isFile) child else null
        }
        val image = file("image")
        val video = file("video")
        val thumbnail = file("thumbnail")
        if (json.has("image") && image == null) return null
        if (json.has("video") && video == null) return null
        if (json.has("thumbnail") && thumbnail == null) return null
        return ExportBundle(
            directory = directory,
            kind = PhotoKind.from(json.optString("kind")),
            image = image,
            video = video,
            thumbnail = thumbnail,
            imageFilename = json.optString("imageFilename").ifEmpty { null },
            videoFilename = json.optString("videoFilename").ifEmpty { null },
            imageType = json.optString("imageType").ifEmpty { null },
            videoType = json.optString("videoType").ifEmpty { null },
            width = json.optInt("width"),
            height = json.optInt("height"),
            duration = if (json.has("duration")) json.getDouble("duration") else null,
            takenAt = if (json.has("takenAt")) json.getLong("takenAt") else null,
            contentId = json.optString("contentId").ifEmpty { null },
            latitude = if (json.has("latitude")) json.getDouble("latitude") else null,
            longitude = if (json.has("longitude")) json.getDouble("longitude") else null,
        )
    }

    private fun failUpload(id: String, token: Int, message: String) {
        if (runTokens[id] != token) return
        val index = locate(id)
        if (index < 0) return
        val job = uploads[index]
        if (job.error == null) failedUploads++
        uploads[index] = job.copy(phase = "上传失败", error = message)
        putPace(id, (paces[id] ?: emptyPace).copy(speedText = "", speedBytes = 0.0))
        log("${displayTitle(job)}：失败，$message")
    }

    private fun log(message: String) {
        logs.add(UploadLogLine(UUID.randomUUID().toString(), System.currentTimeMillis(), message))
        if (logs.size > 800) {
            val extra = logs.size - 800
            repeat(extra) { if (logs.isNotEmpty()) logs.removeAt(0) }
        }
    }

    private fun hasPendingUpload(): Boolean {
        if (inflight.isNotEmpty() || queue.isNotEmpty()) return true
        return uploads.any { job ->
            job.error == null && job.phase != "上传失败"
        }
    }

    private fun current(id: String, token: Int): Boolean = runTokens[id] == token

    private fun syncService() {
        val busy = inflight.isNotEmpty()
        if (busy && !serviceOn) {
            try {
                ContextCompat.startForegroundService(app, Intent(app, UploadService::class.java))
                serviceOn = true
            } catch (_: Exception) {
                if (!warnedService) {
                    warnedService = true
                    log("离开应用后上传可能中断")
                }
            }
        } else if (!busy && serviceOn) {
            app.stopService(Intent(app, UploadService::class.java))
            serviceOn = false
        }
    }

    private fun sessionUrl(): String? = ServerUrl.normalize(serverURL)

    private fun sweep() {
        scope.launch(Dispatchers.IO) {
            val cutoff = System.currentTimeMillis() - 24L * 60 * 60 * 1000
            File(app.cacheDir, "YunCeExport").listFiles()?.forEach { file ->
                if (file.lastModified() < cutoff) file.deleteRecursively()
            }
        }
    }
}
