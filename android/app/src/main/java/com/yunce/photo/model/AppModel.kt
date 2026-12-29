package com.yunce.photo.model

import android.app.Application
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Log
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.core.content.ContextCompat
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.booleanPreferencesKey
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
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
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
private val uploadDeviceKey = stringPreferencesKey("uploadDeviceID")
private val concurrencyKey = intPreferencesKey("uploadConcurrency")
private val preloadLibraryKey = booleanPreferencesKey("preloadLibrary")
private val pausedServerKey = stringPreferencesKey("pausedUploadServer")
private const val MOTION_VERSION = 1

enum class Phase { Booting, Connect, Library }

class ThumbnailStore {
    val images = androidx.compose.runtime.mutableStateMapOf<String, ImageBitmap>()
    private val order = ArrayDeque<String>()
    private val slots = Semaphore(4)
    private val failed = mutableSetOf<String>()
    private var bytes = 0L
    private var epoch = 0

    /** 在删除导出目录前复用手机上的小图，沿用现有的内存上限和解码逻辑。 */
    suspend fun retainUploadedPreview(photo: CloudPhoto, bundle: ExportBundle) {
        if (photo.deduped || photo.id in images) return
        val source = bundle.thumbnail?.takeUnless { photo.hasThumbnail == false }
            ?: bundle.image?.takeIf { photo.hasImage } ?: return
        val version = epoch
        val image = withContext(Dispatchers.IO) {
            try {
                if (source.length() in 1L..300L * 1024) decodePreview(source, 320)?.asImageBitmap() else null
            } catch (_: Exception) {
                null // 保留总览从服务器获取预览的正常路径。
            }
        } ?: return
        if (version == epoch && photo.id !in images) remember(photo.id, image)
    }

    suspend fun load(photo: CloudPhoto, fetch: suspend (MediaRole) -> File) {
        val id = photo.id
        if (id in images || id in failed) return
        val version = epoch
        slots.withPermit {
            if (version != epoch || id in images || id in failed) return@withPermit
            var interrupted = false
            suspend fun preview(role: MediaRole): ImageBitmap? {
                return try {
                    val file = fetch(role)
                    withContext(Dispatchers.IO) { decodePreview(file, 320)?.asImageBitmap() }
                } catch (error: CancellationException) {
                    throw error
                } catch (error: ApiException.Transport) {
                    interrupted = error.retryable
                    null
                } catch (_: Exception) {
                    null
                }
            }
            val thumb = if (photo.hasThumbnail != false) preview(MediaRole.Thumbnail) else null
            // 短暂断网时不改拉更大的原图，也不把这张图长期标记为加载失败。
            if (interrupted) return@withPermit
            val image = thumb ?: if (photo.hasImage) preview(MediaRole.Image) else null
            if (interrupted || epoch != version || id in images) return@withPermit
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
    var uploadDevices by mutableStateOf<List<UploadDevice>?>(null)
        private set
    var deviceFilter by mutableStateOf<UploadDevice?>(null)
        private set
    private var deviceRefresh: Job? = null
    private var deviceNameRevision = 0L
    private var uploadsDuringFetch: MutableMap<String, CloudPhoto>? = null
    private val libraryRequests = LibraryRequests()
    internal val selection = LibrarySelection()
    val isLoading get() = libraryRequests.loading == LibraryRequests.Load.Initial
    val isLoadingMore get() = libraryRequests.loading == LibraryRequests.Load.More
    var libraryError by mutableStateOf<String?>(null)
        private set
    var nextBefore by mutableStateOf<String?>(null)
    var banner by mutableStateOf<String?>(null)
    val uploads = androidx.compose.runtime.mutableStateListOf<UploadJob>()
    val logs = androidx.compose.runtime.mutableStateListOf<UploadLogLine>()
    var submittingLogs by mutableStateOf(false)
    var libraryAccess by mutableStateOf(Access.library(app))
        private set
    var libraryRevision by mutableIntStateOf(0)
        private set
    var preloadLibrary by mutableStateOf(false)
        private set
    var uploadConcurrency by mutableIntStateOf(UploadParallelism.DEFAULT)
        private set
    private val parallelism = UploadParallelism()
    var uploadsPaused by mutableStateOf(false)
        private set
    var waiting by mutableIntStateOf(0)
        private set
    var failedUploads by mutableIntStateOf(0)
        private set
    private val sending = androidx.compose.runtime.mutableStateListOf<String>()
    private val confirming = androidx.compose.runtime.mutableStateMapOf<String, Unit>()
    private val resumeWaiters = linkedMapOf<String, CompletableDeferred<Unit>>()
    // 字节进度只更新对应任务的状态，避免每次回调都让整个队列重组。
    private val paces = androidx.compose.runtime.mutableStateMapOf<String, MutableState<UploadPace>>()
    private val titles = androidx.compose.runtime.mutableStateMapOf<String, String>()
    private val emptyPace = UploadPace()

    private lateinit var client: ApiClient
    private val cache = MediaCache(File(app.cacheDir, "YunCe"))
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    val thumbnails = ThumbnailStore()
    val videos = com.yunce.photo.net.VideoCache(app)
    val sections = androidx.compose.runtime.mutableStateListOf<PhotoSection>()
    private val byPhoto = HashMap<String, CloudPhoto>()

    private fun resetPhotos() {
        selection.clear()
        photos.clear()
        sections.clear()
        byPhoto.clear()
    }

    private fun appendPage(items: List<CloudPhoto>) {
        val fresh = items.filter { byPhoto.putIfAbsent(it.id, it) == null }
        if (fresh.isEmpty()) return
        // 补齐日期后，已加载的项目可能移到下一页甚至更早。此时新页不能直接接在末尾。
        if (photos.isNotEmpty() && photoOrder.compare(fresh.first(), photos.last()) < 0) {
            for (photo in fresh) insertSorted(photo)
            return
        }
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
    private var serviceTimedOut = false
    private var enqueuing = 0
    private val network = UploadNetwork(app)
    private val networkWaiters = mutableSetOf<String>()
    private val activeWork = MutableStateFlow(false)
    val uploadWorkActive = activeWork.asStateFlow()
    private var warnedStore = false
    private val uploadStore = UploadStore(app) {
        if (!warnedStore) {
            warnedStore = true
            log("无法保存上传队列，重新打开后可能需要重新选择文件：${it.message}")
            banner = "无法保存上传队列，请检查手机剩余空间"
        }
    }

    fun bootstrap() {
        if (bootstrapped) return
        bootstrapped = true
        scope.launch {
            val prefs = app.yunceStore.data.first()
            // 随安装生成，断开服务器时保留。不同手机即使型号相同也各自归类。
            val deviceId = prefs[uploadDeviceKey] ?: UUID.randomUUID().toString().also { id ->
                app.yunceStore.edit { it[uploadDeviceKey] = id }
            }
            val systemName = withContext(Dispatchers.IO) {
                runCatching { Settings.Global.getString(app.contentResolver, Settings.Global.DEVICE_NAME) }.getOrNull()
            }
            client = ApiClient(UploadDevice.android(deviceId, Build.BRAND, Build.MODEL, systemName))
            serverURL = prefs[serverKey] ?: ""
            uploadConcurrency = UploadParallelism.restored(prefs[concurrencyKey])
            preloadLibrary = prefs[preloadLibraryKey] ?: false
            val base = sessionUrl()
            if (base == null) {
                sweep(emptyList())
                phase = Phase.Connect
            } else {
                val storedJobs = uploadStore.load(base)
                val restored = storedJobs?.also { sweep(it) }.orEmpty()
                for (start in restored.indices step 256) {
                    val batch = restored.subList(start, minOf(start + 256, restored.size))
                    for (job in batch) {
                        byLocal[job.localIdentifier] = job.id
                        if (job.error == null) queue.addLast(job.id) else failedUploads++
                    }
                    uploads.addAll(batch)
                    kotlinx.coroutines.yield()
                }
                uploadsPaused = prefs[pausedServerKey] == base
                if (uploadsPaused && storedJobs != null && queue.isEmpty()) recordPause(false)
                phase = Phase.Library
                if (restored.isNotEmpty()) {
                    val state = if (uploadsPaused) "已暂停" else "等待"
                    log("已恢复 ${restored.size} 项上传任务，$state ${queue.size} 项")
                    fillSlots()
                }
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
        serviceTimedOut = false
        warnedService = false
        network.retryNow()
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
        app.yunceStore.edit {
            it[serverKey] = winner
            it.remove(pausedServerKey)
        }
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
        scope.launch { uploadStore.clear() }
        uploadsPaused = false
        scope.launch {
            app.yunceStore.edit {
                it.remove(serverKey)
                it.remove(pausedServerKey)
            }
        }
        resetPhotos()
        deviceRefresh?.cancel()
        uploadDevices = null
        deviceFilter = null
        filter = LibraryFilter.All
        uploadsDuringFetch = null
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
        libraryError = null
        libraryRequests.cancel()
        thumbnails.clear()
    }

    private suspend fun reload() {
        libraryError = null
        thumbnails.retryFailed()
        fetch(LibraryRequests.Load.Initial)
    }

    suspend fun refresh(): String? {
        if (selection.active) return null
        thumbnails.retryFailed()
        return fetch(LibraryRequests.Load.Refresh)
    }

    fun loadMore() {
        if (libraryRequests.loading != null || nextBefore == null || selection.running != null) return
        scope.launch { fetch(LibraryRequests.Load.More) }
    }

    suspend fun prefetchMore() {
        if (libraryRequests.loading != null || nextBefore == null) return
        fetch(LibraryRequests.Load.More, silent = true)
    }

    fun selectFilter(next: LibraryFilter) {
        if (next == filter || selection.active) return
        filter = next
        reloadFilter()
    }

    fun selectDevice(next: UploadDevice?) {
        if (next?.id == deviceFilter?.id || selection.active || uploadDevices == null) return
        deviceFilter = next
        reloadFilter()
    }

    suspend fun renameDevice(device: UploadDevice, name: String): String? {
        val base = sessionUrl() ?: return "请先连接云册"
        return try {
            val devices = client.renameDevice(base, device.id, name.trim())
            if (sessionUrl() == base) {
                deviceRefresh?.cancel()
                deviceNameRevision++
                updateDeviceChoices(devices)
            }
            null
        } catch (error: ApiException) {
            error.message ?: "设备名称保存失败，请重试"
        }
    }

    private fun updateDeviceChoices(devices: List<UploadDevice>?) {
        uploadDevices = devices
        val selected = deviceFilter ?: return
        devices?.firstOrNull { it.id == selected.id }?.let { deviceFilter = it }
    }

    private fun reloadFilter() {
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

    fun pace(id: String): UploadPace = paces[id]?.value ?: emptyPace

    fun displayTitle(job: UploadJob): String = titles[job.id] ?: job.title

    private fun jobById(id: String): UploadJob? = uploads.getOrNull(locate(id))

    fun activeJob(): UploadJob? = sending.firstOrNull()?.let(::jobById)

    fun runningJobs(): List<UploadJob> = sending.mapNotNull(::jobById)

    fun isRunning(id: String): Boolean = sending.contains(id)

    fun runningCount(): Int = sending.size

    fun confirmingCount(): Int = confirming.size

    fun refreshLibraryAccess() {
        libraryAccess = Access.library(app)
        // 部分授权的范围可以改变，即使权限状态本身没有变化。
        libraryRevision++
    }

    fun changePreloadLibrary(enabled: Boolean) {
        if (enabled == preloadLibrary) return
        preloadLibrary = enabled
        scope.launch { app.yunceStore.edit { it[preloadLibraryKey] = enabled } }
    }

    fun changeUploadConcurrency(value: Int) {
        val next = value.coerceIn(1, UploadParallelism.MAXIMUM)
        if (next == uploadConcurrency) return
        uploadConcurrency = next
        parallelism.reset()
        scope.launch { app.yunceStore.edit { it[concurrencyKey] = next } }
        log("同时上传改为 $next 路")
        ensureDrain()
    }

    fun enqueue(localIdentifiers: List<String>) {
        val base = sessionUrl() ?: return
        if (phase != Phase.Library || localIdentifiers.isEmpty()) return
        val epoch = enqueueEpoch
        scope.launch {
            // 在用户点击上传时就启动前台服务，不等第一批文件准备好。
            enqueuing++
            syncService()
            try {
                enqueueBatches(localIdentifiers, base, epoch)
            } finally {
                enqueuing--
                syncService()
            }
        }
    }

    private suspend fun enqueueBatches(localIdentifiers: List<String>, base: String, epoch: Int) {
        var count = 0
        for (start in localIdentifiers.indices step 256) {
            val batch = withContext(Dispatchers.Default) {
                localIdentifiers.subList(start, minOf(start + 256, localIdentifiers.size)).map {
                    UploadJob(UUID.randomUUID().toString(), it, "照片", "等待上传", 0.0)
                }
            }
            if (epoch != enqueueEpoch || phase != Phase.Library) return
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
            if (accepted.isEmpty()) continue
            uploads.addAll(accepted)
            count += accepted.size
            val write = scope.launch { uploadStore.add(base, accepted) }
            fillSlots()
            write.join()
        }
        if (count > 0) log("加入队列 $count 项，当前等待 $waiting 项")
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
        val current = paces[id]
        if (current == null) paces[id] = mutableStateOf(next) else current.value = next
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
        val next = uploads[index]
        scope.launch { uploadStore.update(next) }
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
        scope.launch { uploadStore.remove(listOf(id)) }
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

    private fun recordPause(paused: Boolean) {
        uploadsPaused = paused
        val base = sessionUrl() ?: return
        scope.launch {
            try {
                app.yunceStore.edit {
                    if (paused) it[pausedServerKey] = base else it.remove(pausedServerKey)
                }
            } catch (error: java.io.IOException) {
                log("无法保存暂停状态，重新打开后请检查上传队列：${error.message}")
                banner = "无法保存暂停状态，请检查手机剩余空间"
            }
        }
    }

    fun pauseUploads() {
        if (uploadsPaused || uploads.size <= failedUploads) return
        recordPause(true)
        requeueInflight()
        log("全部暂停，保留 $waiting 项待传任务")
    }

    fun resumeUploads() {
        if (uploadsPaused) {
            recordPause(false)
            log("全部继续，核对断点后上传")
        }
        network.retryNow()
        ensureDrain()
    }

    fun cancelQueued() {
        enqueueEpoch++
        val waiting = queue.toMutableSet()
        waiting.addAll(resumeWaiters.keys)
        if (waiting.isNotEmpty()) scope.launch { uploadStore.remove(waiting) }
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

    internal fun toggleSelection(photo: CloudPhoto) {
        if (libraryRequests.loading == LibraryRequests.Load.Refresh || photo.id !in byPhoto) return
        selection.toggle(photo.id)
    }

    internal fun confirmSelection(action: LibraryAction) {
        if (selection.pending?.action != action) return
        // 已经发出的分页可能带回删除前的数量，批次结束后再接着取下一页。
        if (action == LibraryAction.Delete) libraryRequests.cancel()
        scope.launch {
            val result = selection.run(action) { photo, progress ->
                when (action) {
                    LibraryAction.Download -> saveToLibrary(photo, refreshDevice = false, progress = progress)
                    LibraryAction.Delete -> delete(photo)
                }
            } ?: return@launch
            if (action == LibraryAction.Download && result.succeeded > 0) libraryRevision++
            if (photos.isEmpty() && nextBefore != null) loadMore()
        }
    }

    private fun removeFromTimeline(id: String) {
        val photo = byPhoto.remove(id) ?: return
        photos.removeAll { it.id == id }
        val section = sectionIndex(photo)
        if (section >= 0) {
            val day = sections[section]
            val rest = day.photos.filterNot { it.id == photo.id }
            if (rest.isEmpty()) sections.removeAt(section) else sections[section] = day.copy(photos = rest)
        }
    }

    suspend fun delete(photo: CloudPhoto) {
        val base = sessionUrl() ?: throw ApiException.BadUrl()
        withContext(Dispatchers.IO) { client.delete(photo.id, base) }
        removeFromTimeline(photo.id)
        total = (total - 1).coerceAtLeast(0)
        refreshDeviceChoices()
        if (photo.kind == PhotoKind.Live) liveCount = (liveCount - 1).coerceAtLeast(0)
        thumbnails.remove(photo.id)
        // 云端已删除，清理本地缓存失败时不能把这一项留在待重试列表中。
        withContext(Dispatchers.IO) {
            try {
                cache.remove(photo.id)
                videos.remove(photo.id)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                Log.w("YunCe", "清理媒体缓存失败", failure)
            }
        }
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

    suspend fun saveToLibrary(
        photo: CloudPhoto,
        refreshDevice: Boolean = true,
        progress: (Double) -> Unit,
    ) {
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
        if (refreshDevice) libraryRevision++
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

    private suspend fun fetch(type: LibraryRequests.Load, silent: Boolean = false): String? {
        val reset = type != LibraryRequests.Load.More
        val changes = linkedMapOf<String, CloudPhoto>()
        val namesAtStart = deviceNameRevision
        try {
            val base = sessionUrl() ?: throw ApiException.BadUrl()
            val kind = filter.kindQuery
            val deviceId = deviceFilter?.id
            val cursor = if (reset) null else nextBefore
            val page = libraryRequests.load(type) {
                uploadsDuringFetch = changes
                withContext(Dispatchers.IO) { client.listPhotos(base, kind, cursor, deviceId) }
            } ?: return null
            if (page.devices == null && deviceId != null) {
                // 旧服务会忽略设备参数，不能把全库内容显示在某个设备下面。
                deviceFilter = null
                if (!reset) {
                    reloadFilter()
                    return null
                }
            }
            if (namesAtStart == deviceNameRevision) updateDeviceChoices(page.devices)
            libraryError = null
            if (reset) {
                resetPhotos()
                banner = null
            }
            appendPage(page.items)
            nextBefore = page.nextBefore
            // 请求发出后，另一条上传可能刚补齐旧照片的设备。较早的分页结果不能撤销这次归类。
            total = if (changes.isEmpty()) page.total else maxOf(total, page.total)
            liveCount = if (changes.isEmpty()) page.liveCount else maxOf(liveCount, page.liveCount)
            changes.values.forEach { place(it, countNew = false) }
            return null
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            val message = error.message ?: "同步失败，请重试"
            if (!silent && (type != LibraryRequests.Load.Refresh || photos.isEmpty())) libraryError = message
            return message
        } finally {
            if (uploadsDuringFetch === changes) uploadsDuringFetch = null
        }
    }

    private fun ensureDrain() = fillSlots()

    private fun fillSlots() {
        if (phase != Phase.Library) return
        if (queue.isEmpty() && inflight.isEmpty()) parallelism.reset()
        // 仅发送中的任务占名额。已交给服务器确认的任务仍在 inflight 中，不能计入传输上限。
        while (!uploadsPaused && !serviceTimedOut && sending.size < parallelism.limit(uploadConcurrency)) {
            // 优先让需要补传的现有任务继续，沿用其会话和重试次数。
            val resumeId = resumeWaiters.keys.firstOrNull()
            if (resumeId != null) {
                sending.add(resumeId)
                ensureSpeedTick()
                resumeWaiters.remove(resumeId)?.complete(Unit)
                continue
            }
            val id = queue.removeFirstOrNull() ?: break
            val job = jobById(id) ?: continue
            if (job.error == null && id !in inflight) launch(id)
        }
        waiting = queue.size + resumeWaiters.size
        syncService()
    }

    private suspend fun acquireUploadSlot(id: String, sent: Long, expected: Long) {
        if (id in sending) return
        val index = locate(id)
        if (index < 0 || confirming.remove(id) == null) throw CancellationException()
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
        networkWaiters.remove(id)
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
        var untrackedExport: File? = null
        var upgradedMotion = false
        try {
            jobById(jobId)?.let { resolveTitle(it) }
            coroutineContext.ensureActive()
            val exported = withContext(Dispatchers.IO) {
                val reused = savedDir?.let { readExport(File(it)) }
                if (reused != null) {
                    val cached = PhotoArchive.recoverTime(app, Uri.parse(identifier), reused.bundle)
                    if (reused.needsMotionCheck) {
                        checkCachedMotion(cached).also { upgradedMotion = it.kind == PhotoKind.Live }
                    } else cached
                } else {
                    val exportContext = coroutineContext
                    PhotoArchive.export(app, Uri.parse(identifier)) { phaseName, value ->
                        exportContext.ensureActive()
                        scope.launch { updateUpload(jobId, token, phaseName, value * 0.7) }
                    }.also {
                        untrackedExport = it.directory
                        storeExport(it)
                    }
                }
            }
            if (!current(jobId, token)) return
            val previousSession = jobById(jobId)?.uploadSession
            // 旧会话里可能已有普通图的分块，不能续传为实况图。
            val session = if (upgradedMotion) UUID.randomUUID().toString() else previousSession ?: jobId
            rememberUpload(jobId, token, session, exported.directory.absolutePath)
            untrackedExport = null
            if (upgradedMotion && previousSession != null) {
                scope.launch(Dispatchers.IO) { client.deleteUpload(previousSession, base) }
            }
            coroutineContext.ensureActive()
            if (phase != Phase.Library) return
            updateUpload(jobId, token, "正在核对", 0.72)
            val digest = withContext(Dispatchers.IO) {
                ContentDigest.hex(exported.kind.wire, exported.image, exported.video)
            }
            val photo = transfer(jobId, token, base, exported, digest, session)
            coroutineContext.ensureActive()
            if (!current(jobId, token) || phase != Phase.Library) return
            if (exported.kind == PhotoKind.Live && (photo.kind != PhotoKind.Live || !photo.hasImage || !photo.hasVideo)) {
                throw ArchiveException("云册未确认实况静图和视频均已保存，请重试。")
            }
            // 批量上传历史照片时，不占用解码资源和缓存去准备首屏以外的项目。
            if (matchesFilters(photo) &&
                (photos.size < 40 || photoOrder.compare(photo, photos[39]) < 0)
            ) {
                thumbnails.retainUploadedPreview(photo, exported)
                if (!current(jobId, token) || phase != Phase.Library) return
            }
            if (photo.deduped) {
                val status = if (photo.kind == PhotoKind.Live) "实况图已在云册" else "已在云册"
                updateUpload(jobId, token, status, 1.0)
                kotlinx.coroutines.yield()
            } else {
                val status = if (photo.kind == PhotoKind.Live) "实况图上传完成" else "上传完成"
                log("${jobTitle(jobId)}：$status")
            }
            clearSpeed(jobId)
            // 成功后一次性从界面移除，落盘不随此时到达的「全部暂停」一起取消。
            scope.launch { uploadStore.remove(listOf(jobId)) }
            removeJob(jobId)
            uploadsDuringFetch?.put(photo.id, photo)
            place(photo)
            scope.launch(Dispatchers.IO) {
                exported.directory.deleteRecursively()
                if (savedDir != null && savedDir != exported.directory.absolutePath) File(savedDir).deleteRecursively()
                if (previousSession == session && photo.deduped) client.deleteUpload(session, base)
            }
        } catch (error: CancellationException) {
            if (current(jobId, token)) clearSpeed(jobId)
            throw error
        } catch (error: Exception) {
            if (current(jobId, token)) clearSpeed(jobId)
            failUpload(jobId, token, error.message ?: "上传失败")
        } finally {
            // 导出完成但还未来得及登记会话就被暂停时，清理这次产生的临时副本。
            untrackedExport?.let { directory ->
                scope.launch(Dispatchers.IO) { directory.deleteRecursively() }
            }
        }
    }

    private suspend fun transfer(
        id: String,
        token: Int,
        base: String,
        exported: ExportBundle,
        digest: String,
        firstSession: String,
    ): CloudPhoto {
        var session = firstSession
        var retries = 0
        var serverRetries = 0
        var checkDigest = true
        while (true) {
            coroutineContext.ensureActive()
            val version = network.version
            try {
                // 重开应用、核对时断网、确认响应丢失，都先确认服务器是否已经归档。
                if (checkDigest || id in confirming) {
                    withContext(Dispatchers.IO) { client.storedCopy(exported, base, digest) }?.let { return it }
                    checkDigest = false
                }
                return withContext(Dispatchers.IO) {
                    client.uploadResumable(
                        session, exported, base, digest,
                        trace = { message -> scope.launch { if (current(id, token)) log("${jobTitle(id)}：$message") } },
                        beforeSending = { sent, expected ->
                            withContext(Dispatchers.Main.immediate) {
                                if (!current(id, token)) throw CancellationException()
                                acquireUploadSlot(id, sent, expected)
                            }
                        },
                        beforeConfirming = { total ->
                            withContext(Dispatchers.Main.immediate) {
                                if (!current(id, token)) throw CancellationException()
                                beginConfirming(id, total)
                            }
                        },
                    ) { sent, expected -> scope.launch { noteBytes(id, token, sent, expected) } }
                }
            } catch (error: ApiException.UploadSessionMismatch) {
                if (session != firstSession) throw error
                session = UUID.randomUUID().toString()
                rememberUpload(id, token, session)
                withContext(Dispatchers.IO) { client.deleteUpload(firstSession, base) }
            } catch (error: ApiException) {
                val disconnected = error is ApiException.Transport && error.retryable
                val status = (error as? ApiException.Server)?.status
                val saving = error is ApiException.Server && error.savingUpload
                val expired = status == 404 && error.message?.contains("上传会话不存在") == true
                if (!disconnected && !saving) {
                    if (!expired && status !in setOf(408, 409, 502, 503, 504)) throw error
                    if (serverRetries++ >= 3) throw error
                }
                if (saving || expired) checkDigest = true
                val seconds = longArrayOf(2, 5, 15, 30, 60, 120)[retries.coerceAtMost(5)]
                retries++
                val index = locate(id)
                if (!current(id, token) || index < 0) throw CancellationException()
                updatesForDisconnect(id, index, seconds)
                networkWaiters.add(id)
                syncService()
                try {
                    network.waitForRetry(version, seconds)
                } finally {
                    if (current(id, token)) {
                        networkWaiters.remove(id)
                        syncService()
                    }
                }
            }
        }
    }

    private fun updatesForDisconnect(id: String, index: Int, seconds: Long) {
        clearSpeed(id)
        if (id in sending) uploads[index] = uploads[index].copy(phase = "等待连接")
        putPace(id, pace(id).copy(speedBytes = 0.0, speedText = ""))
        log("${jobTitle(id)}：等待连接，网络恢复或 ${seconds} 秒后核对断点")
    }

    private fun noteBytes(id: String, token: Int, sent: Long, expected: Long) {
        if (runTokens[id] != token || id !in sending || id in networkWaiters) return
        val index = locate(id)
        if (index < 0 || uploads[index].error != null) return
        val current = pace(id)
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
        var moving = 0
        var stalled = 0
        for (id in sending.toList()) {
            val index = locate(id)
            if (index < 0 || uploads[index].phase != "正在上传") continue
            val pace = pace(id)
            val sent = pace.bytesSent
            val mark = speedMarks[id]
            if (mark == null) {
                speedMarks[id] = now to sent
                continue
            }
            val elapsed = (now - mark.first) / 1000.0
            if (elapsed < 0.9) continue
            if (sent > mark.second) moving++
            else if (sent > 0 && sent < pace.bytesExpected) stalled++
            val rate = (sent - mark.second).coerceAtLeast(0) / elapsed
            putPace(id, pace.copy(speedBytes = rate, speedText = YunCeFormat.speed(rate)))
            speedMarks[id] = now to sent
        }
        if (queue.isEmpty() && resumeWaiters.isEmpty()) return
        val previous = parallelism.limit(uploadConcurrency)
        val next = parallelism.sample(uploadConcurrency, sending.size, moving, stalled)
        if (next != previous) {
            log(if (next < previous) "部分传输反复停顿，后续暂按 $next 路上传" else "传输已趋稳，恢复到 $next 路上传")
            if (next > previous) fillSlots()
        }
    }

    private fun beginConfirming(id: String, total: Long) {
        if (id in confirming) return
        val index = locate(id)
        if (index < 0 || !sending.remove(id)) throw CancellationException()
        val job = uploads[index]
        if (job.phase == "正在上传") parallelism.noteCompletion()
        confirming[id] = Unit
        uploads[index] = job.copy(phase = "正在确认")
        log("${displayTitle(job)}：正在确认")
        putPace(
            id,
            pace(id).copy(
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
        parallelism.reset()
        val jobs = inflight.values.toList()
        inflight.clear()
        sending.clear()
        confirming.clear()
        resumeWaiters.clear()
        networkWaiters.clear()
        stopSpeedTick()
        jobs.forEach { it.cancel() }
        syncService()
    }

    private fun matchesFilters(photo: CloudPhoto): Boolean =
        (filter.kindQuery == null || filter.kindQuery == photo.kind.wire) && photo.devices.includesDevice(deviceFilter)

    // 删除最后一张或给旧照片补录设备后，合并刷新菜单，避免批量操作时每项都重新拉取列表。
    private fun refreshDeviceChoices() {
        if (uploadDevices == null) return
        val base = sessionUrl() ?: return
        deviceRefresh?.cancel()
        deviceRefresh = scope.launch {
            delay(500)
            try {
                val page = client.listPhotos(base, kind = null, before = null, limit = 1)
                if (sessionUrl() == base && page.devices != null) updateDeviceChoices(page.devices)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: ApiException) {
                // 下次翻页或手动刷新时再同步设备，不影响已完成的上传和删除。
            }
        }
    }

    private fun place(photo: CloudPhoto, countNew: Boolean = true) {
        uploadDevices?.let { current ->
            val updated = current.withDevices(photo.devices)
            updateDeviceChoices(updated)
            if (updated.size != current.size || photo.deduped && current.any { it.id == UploadDevice.UNKNOWN }) {
                refreshDeviceChoices()
            }
        }
        val previous = byPhoto[photo.id]
        if (previous != null) {
            if (previous.devices == photo.devices && (previous.takenAt != null || photo.takenAt == null)) return
            removeFromTimeline(photo.id)
        } else if (countNew && !photo.deduped) {
            total += 1
            if (photo.kind == PhotoKind.Live) liveCount += 1
        }
        if (!matchesFilters(photo)) {
            if (photo.id in selection) selection.toggle(photo.id)
            if (previous != null && photos.isEmpty() && nextBefore != null) loadMore()
            return
        }
        insertSorted(photo, skipBeyondPage = previous == null && nextBefore != null)
    }

    private fun insertSorted(photo: CloudPhoto, skipBeyondPage: Boolean = false) {
        val index = photos.binarySearch(photo, photoOrder).let { if (it >= 0) it else -it - 1 }
        if (skipBeyondPage && index == photos.size) return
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
        val current = pace(id)
        if (current.progress != fraction) putPace(id, current.copy(progress = fraction))
    }

    private suspend fun rememberUpload(id: String, token: Int, session: String, directory: String? = null) {
        if (!current(id, token)) throw CancellationException()
        val index = locate(id)
        if (index < 0) throw CancellationException()
        val job = uploads[index]
        val updated = job.copy(
            uploadSession = session,
            exportDirectory = directory ?: job.exportDirectory,
        )
        if (job == updated) return
        uploads[index] = updated
        // 即便用户此时暂停，也要保留已导出的目录和续传会话。
        withContext(NonCancellable) { uploadStore.update(updated) }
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

    private suspend fun checkCachedMotion(cached: ExportBundle): ExportBundle {
        val checked = PhotoArchive.upgradeCachedMotion(cached)
        try {
            coroutineContext.ensureActive()
            storeExport(checked)
        } catch (error: Exception) {
            // 原目录仍由队列持有，清单未更新时只清理本次拆出的新文件。
            if (checked.image != cached.image) checked.image?.delete()
            if (checked.video != cached.video) checked.video?.delete()
            throw error
        }
        return checked
    }

    private fun storeExport(bundle: ExportBundle) {
        val json = JSONObject()
            .put("motionVersion", MOTION_VERSION)
            .put("kind", bundle.kind.wire)
            .put("width", bundle.width)
            .put("height", bundle.height)
        fun part(key: String, file: File?) {
            if (file == null) return
            val size = file.length()
            check(size > 0) { "导出的文件不完整，请重试" }
            json.put(key, file.name).put("${key}Size", size)
        }
        part("image", bundle.image)
        part("video", bundle.video)
        part("thumbnail", bundle.thumbnail)
        bundle.imageFilename?.let { json.put("imageFilename", it) }
        bundle.videoFilename?.let { json.put("videoFilename", it) }
        bundle.imageType?.let { json.put("imageType", it) }
        bundle.videoType?.let { json.put("videoType", it) }
        bundle.duration?.let { json.put("duration", it) }
        bundle.takenAt?.let { json.put("takenAt", it) }
        bundle.contentId?.let { json.put("contentId", it) }
        bundle.latitude?.let { json.put("latitude", it) }
        bundle.longitude?.let { json.put("longitude", it) }
        // 在原目录写完后再原子替换，避免空间不足或中断时破坏仍可重试的旧清单。
        val staged = File.createTempFile("export-", ".tmp", bundle.directory)
        try {
            staged.writeText(json.toString())
            check(staged.renameTo(File(bundle.directory, "export.json"))) { "无法保存上传清单，请重试" }
        } finally {
            staged.delete()
        }
    }

    private data class CachedExport(val bundle: ExportBundle, val needsMotionCheck: Boolean)

    private fun readExport(directory: File): CachedExport? {
        val manifest = File(directory, "export.json")
        if (!manifest.isFile) return null
        val json = runCatching { JSONObject(manifest.readText()) }.getOrNull() ?: return null
        if (!json.has("kind")) return null
        fun file(key: String): File? {
            val name = json.optString(key)
            if (name.isEmpty() || File(name).name != name) return null
            val child = File(directory, name)
            val size = json.optLong("${key}Size", 0)
            return if (size > 0 && child.isFile && child.length() == size) child else null
        }
        val image = file("image")
        val video = file("video")
        val thumbnail = file("thumbnail")
        if (json.has("image") && image == null) return null
        if (json.has("video") && video == null) return null
        val kind = PhotoKind.from(json.optString("kind"))
        if (kind != PhotoKind.Video && image == null || kind != PhotoKind.Image && video == null) return null
        val needsMotionCheck = kind == PhotoKind.Image && json.optInt("motionVersion") < MOTION_VERSION
        if (json.has("thumbnail") && thumbnail == null && !needsMotionCheck) return null
        val bundle = ExportBundle(
            directory = directory,
            kind = kind,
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
        return CachedExport(bundle, needsMotionCheck)
    }

    private fun failUpload(id: String, token: Int, message: String) {
        if (runTokens[id] != token) return
        val index = locate(id)
        if (index < 0) return
        val job = uploads[index]
        if (job.error == null) failedUploads++
        val failed = job.copy(phase = "上传失败", error = message)
        uploads[index] = failed
        scope.launch { uploadStore.update(failed) }
        putPace(id, pace(id).copy(speedText = "", speedBytes = 0.0))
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
        if (uploadsPaused) return false
        if (inflight.isNotEmpty() || queue.isNotEmpty()) return true
        return uploads.any { job ->
            job.error == null && job.phase != "上传失败"
        }
    }

    private fun current(id: String, token: Int): Boolean = runTokens[id] == token

    fun serviceTimeout() {
        // Android 15 的 dataSync 时间用完后只能等待用户回到前台。
        if (uploadsPaused) return
        serviceTimedOut = true
        serviceOn = false
        requeueInflight()
        log("后台上传时间已用完，回到云册后从断点继续")
    }

    private fun requeueInflight() {
        // 先让旧回调失效，再中断请求。会话和已导出的文件留给下一次断点核对。
        for (id in inflight.keys.toList().asReversed()) {
            runTokens.remove(id)
            speedMarks.remove(id)
            val index = locate(id)
            if (index < 0 || uploads[index].error != null) continue
            uploads[index] = uploads[index].copy(phase = "等待续传")
            putPace(id, pace(id).copy(speedBytes = 0.0, speedText = ""))
            queue.addFirst(id)
        }
        cancelInflight()
        waiting = queue.size
    }

    private fun syncService() {
        if (uploadsPaused && enqueuing == 0 && queue.isEmpty() && inflight.isEmpty()) recordPause(false)
        val busy = !uploadsPaused && !serviceTimedOut && (enqueuing > 0 || inflight.isNotEmpty())
        activeWork.value = busy && (enqueuing > 0 || inflight.size > networkWaiters.size + resumeWaiters.size)
        network.watch(busy)
        if (busy && !serviceOn && !warnedService) {
            try {
                ContextCompat.startForegroundService(app, Intent(app, UploadService::class.java))
                serviceOn = true
            } catch (_: Exception) {
                serviceUnavailable()
            }
        } else if (!busy && serviceOn) {
            app.stopService(Intent(app, UploadService::class.java))
            serviceOn = false
        }
    }

    fun serviceUnavailable() {
        serviceOn = false
        warnedService = true
        log("无法启动后台服务，离开应用后上传可能中断")
    }

    private fun sessionUrl(): String? = ServerUrl.normalize(serverURL)

    private fun sweep(restored: List<UploadJob>) {
        scope.launch(Dispatchers.IO) {
            val retained = restored.mapNotNullTo(HashSet()) { it.exportDirectory }
            val cutoff = System.currentTimeMillis() - 24L * 60 * 60 * 1000
            File(app.cacheDir, "YunCeExport").listFiles()?.forEach { file ->
                if (file.lastModified() < cutoff && file.absolutePath !in retained) file.deleteRecursively()
            }
        }
    }
}
