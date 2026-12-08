import Observation
import Photos
import SwiftUI

@MainActor
@Observable
final class ThumbnailStore {
    var images: [String: UIImage] = [:]
    private var order: [String] = []
    private var inflight: Set<String> = []
    private var failed: Set<String> = []

    func load(id: String, base: URL, token: String, client: APIClient) async {
        guard images[id] == nil, !inflight.contains(id), !failed.contains(id) else { return }
        inflight.insert(id)
        defer { inflight.remove(id) }
        do {
            let url = try await client.download(
                url: base.appending(path: "v1/photos/\(id)/thumbnail"),
                to: MediaCache.file(id: id, name: "thumb.jpg"),
                token: token,
                progress: { _ in }
            )
            guard let image = UIImage(contentsOfFile: url.path) else {
                failed.insert(id)
                return
            }
            images[id] = image
            order.append(id)
            if order.count > 360 {
                for key in order.prefix(120) {
                    images.removeValue(forKey: key)
                }
                order.removeFirst(120)
            }
        } catch {
            failed.insert(id)
        }
    }

    func remove(_ id: String) {
        images.removeValue(forKey: id)
        order.removeAll { $0 == id }
        failed.remove(id)
    }

    func clear() {
        images.removeAll()
        order.removeAll()
        failed.removeAll()
    }
}

@MainActor
@Observable
final class AppModel {
    enum Phase {
        case booting
        case signedOut
        case signedIn
    }

    private struct SessionContext {
        var base: URL
        var token: String
    }

    var phase: Phase = .booting
    var serverURL: String
    var draftEmail: String
    var account: Account?
    var photos: [CloudPhoto] = []
    var total = 0
    var liveCount = 0
    var filter: LibraryFilter = .all
    var isLoading = false
    var isLoadingMore = false
    var nextBefore: String?
    var banner: String?
    var uploads: [UploadJob] = []
    var libraryLimited = false
    let thumbnails = ThumbnailStore()

    private let client = APIClient()
    private let defaults = UserDefaults.standard
    private var token: String?
    private var bootstrapped = false
    private var generation = 0
    private var queue: [UUID] = []
    private var drainTask: Task<Void, Never>?
    private var fileTasks: [String: Task<URL, Error>] = [:]

    private enum Keys {
        static let server = "yunce.serverURL"
        static let email = "yunce.email"
        static let account = "yunce.account"
    }

    init() {
        let stored = UserDefaults.standard
        serverURL = stored.string(forKey: Keys.server) ?? ""
        draftEmail = stored.string(forKey: Keys.email) ?? ""
    }

    func bootstrap() async {
        guard !bootstrapped else { return }
        bootstrapped = true
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        libraryLimited = status == .limited
        token = KeychainStore.load()
        account = loadAccount()
        guard token != nil else {
            phase = .signedOut
            return
        }
        phase = .signedIn
        await reload()
    }

    func login(email: String, password: String, server: String) async throws {
        try await authenticate(server: server, email: email) { base in
            try await self.client.login(base: base, email: email, password: password)
        }
    }

    func register(name: String, email: String, password: String, server: String) async throws {
        try await authenticate(server: server, email: email) { base in
            try await self.client.register(base: base, name: name, email: email, password: password)
        }
    }

    func signOut() {
        token = nil
        account = nil
        defaults.removeObject(forKey: Keys.account)
        KeychainStore.clear()
        photos = []
        total = 0
        liveCount = 0
        nextBefore = nil
        uploads = []
        queue = []
        banner = nil
        generation += 1
        thumbnails.clear()
        phase = .signedOut
    }

    func reload() async {
        generation += 1
        let current = generation
        if photos.isEmpty { isLoading = true }
        defer { if current == self.generation { isLoading = false } }
        await fetch(reset: true, generation: current)
    }

    func loadMore() async {
        guard !isLoading, !isLoadingMore, nextBefore != nil else { return }
        let current = generation
        isLoadingMore = true
        defer { isLoadingMore = false }
        await fetch(reset: false, generation: current)
    }

    func setFilter(_ newFilter: LibraryFilter) async {
        guard newFilter != filter else { return }
        filter = newFilter
        photos = []
        nextBefore = nil
        await reload()
    }

    func ensureLibraryAccess() async -> Bool {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let status: PHAuthorizationStatus
        if current == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        } else {
            status = current
        }
        libraryLimited = status == .limited
        return status == .authorized || status == .limited
    }

    func loadThumb(_ id: String) {
        guard let context = sessionContext() else { return }
        Task {
            await thumbnails.load(id: id, base: context.base, token: context.token, client: client)
        }
    }

    func enqueue(localIdentifiers: [String]) {
        var accepted: [String] = []
        for id in localIdentifiers {
            uploads.removeAll { $0.localIdentifier == id && $0.error != nil }
            if uploads.contains(where: { $0.localIdentifier == id }) { continue }
            if accepted.contains(id) { continue }
            accepted.append(id)
        }
        queue.removeAll { id in !uploads.contains { $0.id == id } }
        guard !accepted.isEmpty else {
            startDrain()
            return
        }
        for id in accepted {
            let job = UploadJob(
                id: UUID(),
                localIdentifier: id,
                title: PhotoArchive.previewTitle(for: id),
                phase: "等待上传",
                progress: 0,
                error: nil
            )
            uploads.append(job)
            queue.append(job.id)
        }
        startDrain()
    }

    func retry(_ job: UploadJob) {
        dismissUpload(job.id)
        enqueue(localIdentifiers: [job.localIdentifier])
    }

    func dismissUpload(_ id: UUID) {
        uploads.removeAll { $0.id == id }
        queue.removeAll { $0 == id }
    }

    func cancelQueued() {
        let waiting = Set(queue)
        queue.removeAll()
        uploads.removeAll { waiting.contains($0.id) }
    }

    func delete(_ photo: CloudPhoto) async throws {
        guard let context = sessionContext() else { throw APIError.badURL }
        do {
            try await client.delete(photoID: photo.id, base: context.base, token: context.token)
        } catch let error as APIError {
            if case .server(let status, _) = error, status == 401 { signOut() }
            throw error
        }
        photos.removeAll { $0.id == photo.id }
        total = max(0, total - 1)
        if photo.kind == .live { liveCount = max(0, liveCount - 1) }
        thumbnails.remove(photo.id)
        MediaCache.remove(photo.id)
    }

    func file(_ photo: CloudPhoto, role: MediaRole, progress: @escaping (Double) -> Void) async throws -> URL {
        let key = "\(photo.id)#\(role.rawValue)"
        if let existing = fileTasks[key] {
            return try await existing.value
        }
        let task = Task<URL, Error> {
            do {
                let url = try await self.performDownload(photo, role: role, progress: progress)
                await MainActor.run { self.fileTasks[key] = nil }
                return url
            } catch {
                await MainActor.run { self.fileTasks[key] = nil }
                throw error
            }
        }
        fileTasks[key] = task
        return try await task.value
    }

    func saveToLibrary(_ photo: CloudPhoto, progress: @escaping (Double) -> Void) async throws {
        switch photo.kind {
        case .image:
            let image = try await file(photo, role: .image, progress: progress)
            try await PhotoArchive.save(
                imageURL: image,
                imageName: photo.imageFilename,
                videoURL: nil,
                videoName: nil,
                kind: .image
            )
        case .live:
            let image = try await file(photo, role: .image) { progress($0 * 0.45) }
            let video = try await file(photo, role: .video) { progress(0.45 + $0 * 0.45) }
            progress(0.95)
            try await PhotoArchive.save(
                imageURL: image,
                imageName: photo.imageFilename,
                videoURL: video,
                videoName: photo.videoFilename,
                kind: .live
            )
        case .video:
            let video = try await file(photo, role: .video, progress: progress)
            try await PhotoArchive.save(
                imageURL: nil,
                imageName: nil,
                videoURL: video,
                videoName: photo.videoFilename,
                kind: .video
            )
        }
    }

    func cacheSizeText() -> String {
        MediaCache.byteCount().fileSizeText
    }

    func clearCache() {
        MediaCache.clear()
        thumbnails.clear()
        banner = "已清除本机缓存，云端照片还在"
    }

    private func authenticate(
        server: String,
        email: String,
        call: (URL) async throws -> AuthResponse
    ) async throws {
        guard let canonical = ServerURL.canonical(server), let base = ServerURL.normalize(server) else {
            throw APIError.badURL
        }
        let auth = try await call(base)
        serverURL = canonical
        draftEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(serverURL, forKey: Keys.server)
        defaults.set(draftEmail, forKey: Keys.email)
        token = auth.token
        account = auth.account
        KeychainStore.save(auth.token)
        saveAccount(auth.account)
        phase = .signedIn
        await reload()
    }

    private func fetch(reset: Bool, generation: Int) async {
        guard let context = sessionContext() else {
            banner = APIError.badURL.errorDescription
            return
        }
        do {
            let page = try await client.listPhotos(
                base: context.base,
                token: context.token,
                kind: filter.kindQuery,
                before: reset ? nil : nextBefore
            )
            guard generation == self.generation else { return }
            if reset {
                photos = page.items
                banner = nil
                nextBefore = page.nextBefore
            } else {
                let existing = Set(photos.map(\.id))
                let fresh = page.items.filter { !existing.contains($0.id) }
                if fresh.isEmpty {
                    nextBefore = nil
                } else {
                    photos.append(contentsOf: fresh)
                    nextBefore = page.nextBefore
                }
            }
            total = page.total
            liveCount = page.liveCount
        } catch let error as APIError {
            guard generation == self.generation else { return }
            if case .server(let status, _) = error, status == 401 {
                signOut()
                return
            }
            banner = error.localizedDescription
        } catch is CancellationError {
            return
        } catch {
            guard generation == self.generation else { return }
            banner = error.localizedDescription
        }
    }

    private func performDownload(_ photo: CloudPhoto, role: MediaRole, progress: @escaping (Double) -> Void) async throws -> URL {
        guard let context = sessionContext() else { throw APIError.badURL }
        let destination = MediaCache.file(id: photo.id, name: role.filename(for: photo))
        do {
            return try await client.download(
                url: context.base.appending(path: "v1/photos/\(photo.id)/\(role.pathComponent)"),
                to: destination,
                token: context.token
            ) { value in
                Task { @MainActor in
                    progress(value)
                }
            }
        } catch let error as APIError {
            if case .server(let status, _) = error, status == 401 { signOut() }
            throw error
        }
    }

    private func startDrain() {
        guard drainTask == nil else { return }
        drainTask = Task { await drain() }
    }

    private func drain() async {
        while !queue.isEmpty {
            let id = queue.removeFirst()
            await uploadOne(id)
        }
        drainTask = nil
        if !queue.isEmpty {
            startDrain()
        }
    }

    private func uploadOne(_ jobID: UUID) async {
        guard uploads.contains(where: { $0.id == jobID }) else { return }
        guard phase == .signedIn, let context = sessionContext() else {
            failUpload(jobID, "登录已失效")
            return
        }
        let background = UIApplication.shared.beginBackgroundTask(withName: "YunCeUpload") {}
        defer {
            if background != .invalid {
                UIApplication.shared.endBackgroundTask(background)
            }
        }
        let identifier = uploads.first(where: { $0.id == jobID })?.localIdentifier ?? ""
        do {
            updateUpload(jobID, phase: "正在读取原文件", progress: 0.02)
            let exported = try await PhotoArchive.export(localIdentifier: identifier) { phase, value in
                self.updateUpload(jobID, phase: phase, progress: value * 0.7)
            }
            defer { try? FileManager.default.removeItem(at: exported.directory) }
            guard phase == .signedIn else { return }
            updateUpload(jobID, phase: "正在上传", progress: 0.7)
            let photo = try await client.upload(bundle: exported, base: context.base, token: context.token) { value in
                Task { @MainActor in
                    self.updateUpload(jobID, phase: "正在上传", progress: 0.7 + 0.3 * value)
                }
            }
            guard self.phase == .signedIn else { return }
            if photo.deduped {
                updateUpload(jobID, phase: "已在云册", progress: 1)
                try? await Task.sleep(for: .seconds(0.8))
            }
            uploads.removeAll { $0.id == jobID }
            place(photo)
        } catch is CancellationError {
            return
        } catch {
            failUpload(jobID, error.localizedDescription)
        }
    }

    private func place(_ photo: CloudPhoto) {
        if !photo.deduped {
            total += 1
            if photo.kind == .live { liveCount += 1 }
        }
        guard filter == .all || filter.rawValue == photo.kind.rawValue else { return }
        guard !photos.contains(where: { $0.id == photo.id }) else { return }
        if let oldest = photos.last?.displayDate, photo.displayDate < oldest, nextBefore != nil {
            return
        }
        let index = photos.firstIndex { $0.displayDate < photo.displayDate } ?? photos.endIndex
        photos.insert(photo, at: index)
    }

    private func updateUpload(_ id: UUID, phase: String, progress: Double) {
        guard let index = uploads.firstIndex(where: { $0.id == id }) else { return }
        uploads[index].phase = phase
        uploads[index].progress = min(max(progress, 0), 1)
    }

    private func failUpload(_ id: UUID, _ message: String) {
        guard let index = uploads.firstIndex(where: { $0.id == id }) else { return }
        uploads[index].phase = "上传失败"
        uploads[index].error = message
    }

    private func sessionContext() -> SessionContext? {
        guard let token, let base = ServerURL.normalize(serverURL) else { return nil }
        return SessionContext(base: base, token: token)
    }

    private func saveAccount(_ account: Account) {
        if let data = try? JSONEncoder().encode(account) {
            defaults.set(data, forKey: Keys.account)
        }
    }

    private func loadAccount() -> Account? {
        guard let data = defaults.data(forKey: Keys.account) else { return nil }
        return try? JSONDecoder().decode(Account.self, from: data)
    }
}
