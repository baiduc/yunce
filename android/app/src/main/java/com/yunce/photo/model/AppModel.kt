package com.yunce.photo.model

import android.app.Application
import android.content.Intent
import android.graphics.Bitmap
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
import com.yunce.photo.net.ApiClient
import com.yunce.photo.net.MediaCache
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
import kotlinx.coroutines.job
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

enum class Phase { Booting, Connect, Library }

class ThumbnailStore(
    private val cache: MediaCache,
    private val client: ApiClient,
) {
    val images = androidx.compose.runtime.mutableStateMapOf<String, ImageBitmap>()
    private val order = ArrayDeque<String>()
    private val failed = mutableSetOf<String>()
    private val slots = Semaphore(3)
    private var bytes = 0L

    suspend fun load(photo: CloudPhoto, base: String) {
        val id = photo.id
        if (images.containsKey(id) || failed.contains(id)) return
        slots.withPermit {
            coroutineContext.ensureActive()
            if (images.containsKey(id) || failed.contains(id)) return@withPermit
            val bitmap = fetchThumbnail(base, photo)
            coroutineContext.ensureActive()
            if (bitmap != null) remember(id, bitmap.asImageBitmap()) else failed.add(id)
        }
    }

    fun remove(id: String) {
        drop(id)
        order.remove(id)
        failed.remove(id)
    }

    fun clear() {
        images.clear()
        order.clear()
        failed.clear()
        bytes = 0
    }

    fun retryFailed() {
        failed.clear()
    }

    private suspend fun fetchThumbnail(base: String, photo: CloudPhoto): Bitmap? {
        val active = AtomicReference<Call?>(null)
        return try {
            withContext(Dispatchers.IO) {
                coroutineContext.ensureActive()
                val cancelCall = { active.get()?.cancel() }
                coroutineContext.job.invokeOnCompletion { cause ->
                    if (cause is CancellationException) cancelCall()
                }
                val thumb = cachedPreview(base, photo, MediaRole.Thumbnail, active)
                if (thumb != null) return@withContext thumb
                if (!photo.hasImage) return@withContext null
                coroutineContext.ensureActive()
                cachedPreview(base, photo, MediaRole.Image, active)
            }
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            if (!coroutineContext.isActive) throw CancellationException()
            null
        }
    }

    private suspend fun cachedPreview(
        base: String,
        photo: CloudPhoto,
        role: MediaRole,
        active: AtomicReference<Call?>,
    ): Bitmap? {
        val dest = cache.file(photo.id, role.filename(photo))
        if (!dest.isFile || dest.length() == 0L) {
            try {
                client.download("$base/v1/photos/${photo.id}/${role.path}", dest, { _ -> }, active)
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                if (!coroutineContext.isActive) throw CancellationException()
                return null
            }
        }
        coroutineContext.ensureActive()
        return decodePreview(dest, 256)
    }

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
    val sending = androidx.compose.runtime.mutableStateListOf<String>()
    private val paces = androidx.compose.runtime.mutableStateMapOf<String, UploadPace>()
    private val titles = androidx.compose.runtime.mutableStateMapOf<String, String>()
    private val emptyPace = UploadPace()

    private val client = ApiClient()
    private val cache = MediaCache(File(app.cacheDir, "YunCe"))
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    val thumbnails = ThumbnailStore(cache, client)

    private var bootstrapped = false
    private var generation = 0
    private val queue = mutableListOf<String>()
    private val inflight = mutableMapOf<String, Job>()
    private val runTokens = mutableMapOf<String, Int>()
    private var tokenSeed = 0
    private val speedMarks = mutableMapOf<String, Pair<Long, Long>>()
    private var speedTick: Job? = null
    private val fileTasks = mutableMapOf<String, Deferred<File>>()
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
        photos.clear()
        total = 0
        liveCount = 0
        nextBefore = null
        phase = Phase.Connect
        queue.clear()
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
        photos.clear()
        nextBefore = null
        scope.launch { reload() }
    }

    suspend fun loadThumb(id: String) {
        val base = sessionUrl() ?: return
        val photo = photos.firstOrNull { it.id == id } ?: return
        thumbnails.load(photo, base)
    }

    fun waitingCount(): Int = waiting

    fun failedCount(): Int = failedUploads

    fun pace(id: String): UploadPace = paces[id] ?: emptyPace

    fun displayTitle(job: UploadJob): String = titles[job.id] ?: job.title

    fun activeJob(): UploadJob? {
        if (sending.isNotEmpty()) {
            val wanted = sending.toSet()
            for (job in uploads) {
                if (job.id in wanted) return job
            }
        }
        if (inflight.isEmpty()) return null
        for (job in uploads) {
            if (inflight.containsKey(job.id)) return job
        }
        return null
    }

    fun runningJobs(): List<UploadJob> {
        if (sending.isEmpty()) return emptyList()
        val wanted = sending.toSet()
        val found = ArrayList<UploadJob>(wanted.size)
        for (job in uploads) {
            if (job.id in wanted) {
                found.add(job)
                if (found.size == wanted.size) break
            }
        }
        return found
    }

    fun isRunning(id: String): Boolean = sending.contains(id)

    fun runningCount(): Int = sending.size

    fun changeUploadConcurrency(value: Int) {
        val next = value.coerceIn(1, 4)
        if (next == uploadConcurrency) return
        uploadConcurrency = next
        scope.launch { app.yunceStore.edit { it[concurrencyKey] = next } }
        log("同时上传改为 $next 路")
        ensureDrain()
    }

    fun enqueue(localIdentifiers: List<String>) {
        val indexByLocal = HashMap<String, Int>(uploads.size * 2)
        for (index in uploads.indices) {
            val local = uploads[index].localIdentifier
            if (local !in indexByLocal) indexByLocal[local] = index
        }
        val queued = HashSet(queue)
        val seen = HashSet<String>(localIdentifiers.size * 2)
        val accepted = ArrayList<String>()
        var revived = false
        for (id in localIdentifiers) {
            if (!seen.add(id)) continue
            val index = indexByLocal[id]
            if (index != null) {
                val job = uploads[index]
                if (job.error == null) continue
                uploads[index] = job.copy(error = null, phase = "等待上传")
                paces.remove(job.id)
                if (queued.add(job.id)) queue.add(job.id)
                revived = true
                continue
            }
            accepted.add(id)
        }
        if (accepted.isNotEmpty()) {
            val jobs = ArrayList<UploadJob>(accepted.size)
            for (id in accepted) {
                val job = UploadJob(
                    id = UUID.randomUUID().toString(),
                    localIdentifier = id,
                    title = "照片",
                    phase = "等待上传",
                    progress = 0.0,
                )
                jobs.add(job)
                queue.add(job.id)
            }
            uploads.addAll(jobs)
            resolveTitles(jobs)
        }
        if (accepted.isEmpty() && !revived) {
            ensureDrain()
            return
        }
        recountUploads()
        if (accepted.isNotEmpty()) log("加入队列 ${accepted.size} 项，当前等待 ${waiting} 项")
        ensureDrain()
    }

    private fun resolveTitles(jobs: List<UploadJob>) {
        scope.launch(Dispatchers.IO) {
            val batch = ArrayList<Pair<String, String>>(80)
            fun publish() {
                if (batch.isEmpty()) return
                val ready = batch.toList()
                batch.clear()
                scope.launch { applyTitles(ready) }
            }
            for (job in jobs) {
                batch.add(job.id to PhotoArchive.previewTitle(app, Uri.parse(job.localIdentifier)))
                if (batch.size >= 80) publish()
            }
            publish()
        }
    }

    private fun applyTitles(pairs: List<Pair<String, String>>) {
        for ((id, title) in pairs) {
            if (title.isNotEmpty() && titles[id] != title) titles[id] = title
        }
    }

    private fun recountUploads() {
        var wait = 0
        var failed = 0
        for (job in uploads) {
            if (job.error != null) failed += 1
            else if (job.phase == "等待上传") wait += 1
        }
        waiting = wait
        failedUploads = failed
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
        val index = uploads.indexOfFirst { it.id == job.id }
        if (index < 0) return
        uploads[index] = uploads[index].copy(error = null, phase = "等待上传")
        paces.remove(job.id)
        if (!queue.contains(job.id)) queue.add(job.id)
        recountUploads()
        ensureDrain()
    }

    fun cancelJob(id: String, quiet: Boolean = false) {
        val job = uploads.firstOrNull { it.id == id }
        val title = if (job == null) "照片" else displayTitle(job)
        if (job != null) discardUpload(job, sessionUrl())
        val running = inflight.remove(id)
        sending.remove(id)
        paces.remove(id)
        titles.remove(id)
        uploads.removeAll { it.id == id }
        queue.removeAll { it == id }
        runTokens.remove(id)
        speedMarks.remove(id)
        if (running != null) {
            running.cancel()
            if (!quiet) log("已跳过正在处理的$title，继续下一项")
        } else if (!quiet) {
            log("已取消 $title")
        }
        recountUploads()
        ensureDrain()
    }

    fun resumeUploads() {
        ensureDrain()
    }

    fun cancelQueued() {
        val waiting = queue.toSet()
        queue.clear()
        val cancelled = uploads.filter { waiting.contains(it.id) }
        val count = cancelled.size
        val base = sessionUrl()
        cancelled.forEach {
            discardUpload(it, base)
            paces.remove(it.id)
            titles.remove(it.id)
        }
        uploads.removeAll { waiting.contains(it.id) }
        waiting.forEach { runTokens.remove(it) }
        recountUploads()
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
        total = (total - 1).coerceAtLeast(0)
        if (photo.kind == PhotoKind.Live) liveCount = (liveCount - 1).coerceAtLeast(0)
        thumbnails.remove(photo.id)
        withContext(Dispatchers.IO) { cache.remove(photo.id) }
    }

    suspend fun file(photo: CloudPhoto, role: MediaRole, progress: (Double) -> Unit): File {
        val key = "${photo.id}#${role.name}"
        fileTasks[key]?.let { return it.await() }
        val deferred = scope.async {
            try {
                performDownload(photo, role, progress)
            } finally {
                fileTasks.remove(key)
            }
        }
        fileTasks[key] = deferred
        return deferred.await()
    }

    suspend fun saveToLibrary(photo: CloudPhoto, progress: (Double) -> Unit) {
        when (photo.kind) {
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
        YunCeFormat.fileSize(cache.byteCount())
    }

    fun clearCache() {
        scope.launch(Dispatchers.IO) { cache.clear() }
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
        val remote = remoteUrl(photo, MediaRole.Video) ?: return null
        cacheVideo(photo)
        return remote
    }

    fun cacheVideo(photo: CloudPhoto) {
        scope.launch {
            try {
                file(photo, MediaRole.Video) {}
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
            }
        }
    }

    private suspend fun fetch(reset: Boolean, generation: Int) {
        val base = sessionUrl()
        if (base == null) {
            banner = ApiException.BadUrl().message
            return
        }
        try {
            val page = withContext(Dispatchers.IO) {
                client.listPhotos(base, filter.kindQuery, if (reset) null else nextBefore)
            }
            if (generation != this.generation) return
            if (reset) {
                photos.clear()
                photos.addAll(page.items)
                banner = null
                nextBefore = page.nextBefore
            } else {
                val existing = photos.map { it.id }.toSet()
                val fresh = page.items.filter { it.id !in existing }
                if (fresh.isEmpty()) {
                    nextBefore = null
                } else {
                    photos.addAll(fresh)
                    nextBefore = page.nextBefore
                }
            }
            total = page.total
            liveCount = page.liveCount
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            if (generation != this.generation) return
            banner = error.message
        }
    }

    private suspend fun performDownload(photo: CloudPhoto, role: MediaRole, progress: (Double) -> Unit): File {
        val base = sessionUrl() ?: throw ApiException.BadUrl()
        val destination = cache.file(photo.id, role.filename(photo))
        return withContext(Dispatchers.IO) {
            client.download(
                remoteUrl(photo, role) ?: throw ApiException.BadUrl(),
                destination,
                { value -> scope.launch { progress(value) } },
            )
        }
    }

    private fun ensureDrain() {
        reconcileQueue()
        fillSlots()
    }

    private fun reconcileQueue() {
        val queued = queue.toSet()
        val running = inflight.keys
        for (job in uploads) {
            if (job.error == null && job.phase == "等待上传" && job.id !in running && job.id !in queued) {
                queue.add(job.id)
            }
        }
    }

    private fun fillSlots() {
        while (sending.size < uploadConcurrency && queue.isNotEmpty()) {
            val id = queue.removeAt(0)
            if (uploads.any { it.id == id && it.error == null }) launch(id)
        }
        if (inflight.isEmpty()) {
            reconcileQueue()
            if (queue.isNotEmpty()) {
                fillSlots()
                return
            }
        }
        syncService()
    }

    private fun launch(jobId: String) {
        tokenSeed += 1
        val token = tokenSeed
        runTokens[jobId] = token
        val task = scope.launch { uploadOne(jobId, token) }
        inflight[jobId] = task
        if (!sending.contains(jobId)) sending.add(jobId)
        ensureSpeedTick()
        task.invokeOnCompletion {
            scope.launch {
                sending.remove(jobId)
                if (inflight[jobId] === task) inflight.remove(jobId)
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
        val identifier = uploads.firstOrNull { it.id == jobId }?.localIdentifier ?: return
        val savedDir = uploads.firstOrNull { it.id == jobId }?.exportDirectory
        try {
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
            val existing = withContext(Dispatchers.IO) { client.storedCopy(exported, base) }
            val photo = if (existing != null) {
                existing
            } else {
                coroutineContext.ensureActive()
                if (!current(jobId, token) || phase != Phase.Library) return
                var current = uploads.firstOrNull { it.id == jobId }?.uploadSession
                if (current == null) {
                    current = UUID.randomUUID().toString()
                    rememberUpload(jobId, token, session = current)
                }
                var restarted = false
                var uploaded: CloudPhoto? = null
                while (uploaded == null) {
                    val session = current ?: break
                    try {
                        uploaded = withContext(Dispatchers.IO) {
                            client.uploadResumable(
                                session,
                                exported,
                                base,
                                trace = { message -> scope.launch { log("${jobTitle(jobId)}：$message") } },
                            ) { sent, expected, committed ->
                                scope.launch { noteBytes(jobId, token, sent, expected, committed) }
                            }
                        }
                    } catch (error: ApiException.UploadSessionMismatch) {
                        if (restarted) throw error
                        restarted = true
                        val previous = session
                        current = UUID.randomUUID().toString()
                        rememberUpload(jobId, token, session = current)
                        withContext(Dispatchers.IO) { client.deleteUpload(previous, base) }
                    }
                }
                uploaded ?: return
            }
            coroutineContext.ensureActive()
            if (!current(jobId, token) || phase != Phase.Library) return
            if (photo.deduped) {
                updateUpload(jobId, token, "已在云册", 1.0)
                delay(400)
            } else {
                log("${jobTitle(jobId)}：上传完成")
            }
            clearSpeed(jobId)
            val session = uploads.firstOrNull { it.id == jobId }?.uploadSession
            withContext(Dispatchers.IO) {
                exported.directory.deleteRecursively()
                if (session != null) client.deleteUpload(session, base)
            }
            paces.remove(jobId)
            titles.remove(jobId)
            uploads.removeAll { it.id == jobId }
            runTokens.remove(jobId)
            place(photo)
        } catch (error: CancellationException) {
            clearSpeed(jobId)
            throw error
        } catch (error: Exception) {
            clearSpeed(jobId)
            failUpload(jobId, token, error.message ?: "上传失败")
        }
    }

    private fun noteBytes(id: String, token: Int, sent: Long, expected: Long, committed: Boolean) {
        if (runTokens[id] != token) return
        val index = locate(id)
        if (index < 0) return
        if (uploads[index].phase == "正在确认") return
        if (committed && expected > 0 && sent >= expected) {
            beginConfirming(id, index, sent, expected)
            return
        }
        val current = paces[id] ?: emptyPace
        if (speedMarks[id] == null) {
            speedMarks[id] = System.currentTimeMillis() to sent
        }
        val fraction = if (expected > 0) {
            (sent.toDouble() / expected).coerceIn(0.0, 1.0)
        } else {
            current.progress
        }
        if (uploads[index].phase != "正在上传") {
            uploads[index] = uploads[index].copy(phase = "正在上传")
            recountUploads()
        }
        putPace(
            id,
            current.copy(
                bytesSent = maxOf(current.bytesSent, sent),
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

    private fun beginConfirming(id: String, index: Int, sent: Long, expected: Long) {
        val job = uploads[index]
        val already = job.phase == "正在确认"
        if (!already) {
            uploads[index] = job.copy(phase = "正在确认")
            recountUploads()
            log("${displayTitle(uploads[index])}：正在确认")
        }
        putPace(
            id,
            (paces[id] ?: emptyPace).copy(
                bytesSent = sent,
                bytesExpected = expected.coerceAtLeast(0),
                progress = 1.0,
                speedText = "",
                speedBytes = 0.0,
            ),
        )
        speedMarks.remove(id)
        val freed = sending.remove(id)
        if (freed) fillSlots()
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
        stopSpeedTick()
        jobs.forEach { it.cancel() }
        syncService()
    }

    private fun place(photo: CloudPhoto) {
        if (!photo.deduped) {
            total += 1
            if (photo.kind == PhotoKind.Live) liveCount += 1
        }
        if (filter.kindQuery != null && filter.kindQuery != photo.kind.wire) return
        if (photos.any { it.id == photo.id }) return
        val oldest = photos.lastOrNull()?.displayDate
        if (oldest != null && photo.displayDate < oldest && nextBefore != null) return
        val index = photos.indexOfFirst { it.displayDate < photo.displayDate }
        if (index < 0) photos.add(photo) else photos.add(index, photo)
    }

    private fun updateUpload(id: String, token: Int, phase: String, progress: Double) {
        if (!current(id, token)) return
        val index = locate(id)
        if (index < 0) return
        val job = uploads[index]
        val locked = job.phase == "正在核对" || job.phase == "正在上传" || job.phase == "正在确认"
        val exporting = phase.startsWith("正在导出") || phase == "正在生成预览" || phase == "正在准备上传" || phase == "正在读取原文件"
        if (locked && exporting) return
        val changed = job.phase != phase
        if (changed) {
            uploads[index] = job.copy(phase = phase)
            recountUploads()
            log("${displayTitle(job)}：$phase")
        }
        val fraction = progress.coerceIn(0.0, 1.0)
        val current = paces[id] ?: emptyPace
        if (current.progress != fraction) putPace(id, current.copy(progress = fraction))
    }

    private fun rememberUpload(id: String, token: Int, session: String? = null, directory: String? = null) {
        if (!current(id, token)) return
        val index = uploads.indexOfFirst { it.id == id }
        if (index < 0) return
        val job = uploads[index]
        uploads[index] = job.copy(
            uploadSession = session ?: job.uploadSession,
            exportDirectory = directory ?: job.exportDirectory,
        )
    }

    private fun discardUpload(job: UploadJob, base: String?) {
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
        val index = uploads.indexOfFirst { it.id == id }
        if (index < 0) return
        val job = uploads[index]
        uploads[index] = job.copy(phase = "上传失败", error = message)
        putPace(id, (paces[id] ?: emptyPace).copy(speedText = "", speedBytes = 0.0))
        recountUploads()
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
