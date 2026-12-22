import Foundation
import SQLite3

struct StoredUpload: Sendable {
    let id: UUID
    let localIdentifier: String
    let session: String?
    let exportFolder: String?
    let error: String?
    let digest: String?
}

// 只持久化恢复任务所需的信息。字节断点以服务器重新打开会话时的回复为准。
final class UploadQueueStore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.yunce.upload-queue", qos: .utility)
    private let onError: @Sendable (String) -> Void
    // 所有数据库操作在同一串行队列上执行，避免旧的保存请求晚于取消请求写入。
    private var database: OpaquePointer?

    init(onError: @escaping @Sendable (String) -> Void) {
        self.onError = onError
    }

    deinit {
        if let database { sqlite3_close(database) }
    }

    func load(server: String) async -> [StoredUpload]? {
        await withCheckedContinuation { continuation in
            queue.async {
                do {
                    let db = try self.open()
                    let query = try self.prepare(db, """
                        SELECT id, asset, session, folder, error, digest
                        FROM uploads WHERE server = ? ORDER BY seq
                        """)
                    defer { sqlite3_finalize(query) }
                    try self.bind([server], to: query)
                    func text(_ index: Int32) -> String? {
                        guard let value = sqlite3_column_text(query, index) else { return nil }
                        return String(cString: value)
                    }
                    var rows: [StoredUpload] = []
                    var result = sqlite3_step(query)
                    while result == SQLITE_ROW {
                        if let key = text(0), let id = UUID(uuidString: key), let local = text(1) {
                            rows.append(StoredUpload(
                                id: id, localIdentifier: local, session: text(2),
                                exportFolder: text(3), error: text(4), digest: text(5)
                            ))
                        }
                        result = sqlite3_step(query)
                    }
                    try self.check(result, expected: SQLITE_DONE)
                    continuation.resume(returning: rows)
                } catch {
                    self.onError("读取上传队列失败，\(error.localizedDescription)")
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    func save(_ rows: [StoredUpload], server: String) {
        // 保留首次入队的 seq，更新会话或错误时不改变重启后的顺序。
        write(rows, sql: """
            INSERT INTO uploads(server, id, asset, session, folder, error, digest)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(server, id) DO UPDATE SET
                session = excluded.session, folder = excluded.folder,
                error = excluded.error, digest = excluded.digest
            """) { row in
            [server, row.id.uuidString, row.localIdentifier, row.session, row.exportFolder, row.error, row.digest]
        }
    }

    func remove(_ ids: [UUID], server: String) {
        write(ids, sql: "DELETE FROM uploads WHERE server = ? AND id = ?") { [server, $0.uuidString] }
    }

    func clear() {
        queue.async {
            do {
                let db = try self.open()
                try self.check(sqlite3_exec(db, "DELETE FROM uploads", nil, nil, nil))
            } catch {
                self.onError("清空上传队列失败，\(error.localizedDescription)")
            }
        }
    }

    func flush() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { done.resume() }
        }
    }

    private func write<Row: Sendable>(
        _ rows: [Row], sql: String, values: @escaping @Sendable (Row) -> [String?]
    ) {
        guard !rows.isEmpty else { return }
        queue.async {
            do {
                let db = try self.open()
                let statement = try self.prepare(db, sql)
                defer { sqlite3_finalize(statement) }
                try self.check(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil))
                do {
                    for row in rows {
                        try self.bind(values(row), to: statement)
                        try self.check(sqlite3_step(statement), expected: SQLITE_DONE)
                        try self.check(sqlite3_reset(statement))
                    }
                    try self.check(sqlite3_exec(db, "COMMIT", nil, nil, nil))
                } catch {
                    sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                    throw error
                }
            } catch {
                self.onError("保存上传队列失败，\(error.localizedDescription)")
            }
        }
    }

    private func open() throws -> OpaquePointer {
        if let database { return database }
        let manager = FileManager.default
        var directory = try manager.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("UploadQueue", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ])
        var options = URLResourceValues()
        options.isExcludedFromBackup = true
        try directory.setResourceValues(options)

        var handle: OpaquePointer?
        let result = sqlite3_open(directory.appendingPathComponent("queue.sqlite").path, &handle)
        do {
            try check(result)
            guard let db = handle else { throw CocoaError(.fileReadUnknown) }
            try check(sqlite3_busy_timeout(db, 2000))
            try check(sqlite3_exec(db, """
                PRAGMA journal_mode = WAL;
                PRAGMA synchronous = FULL;
                CREATE TABLE IF NOT EXISTS uploads (
                    seq INTEGER PRIMARY KEY, server TEXT NOT NULL, id TEXT NOT NULL,
                    asset TEXT NOT NULL, session TEXT, folder TEXT, error TEXT, digest TEXT,
                    UNIQUE(server, id)
                );
                """, nil, nil, nil))
            database = db
            return db
        } catch {
            if let handle { sqlite3_close(handle) }
            throw error
        }
    }

    private func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil))
        guard let statement else { throw CocoaError(.fileReadUnknown) }
        return statement
    }

    private func bind(_ values: [String?], to statement: OpaquePointer) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            if let value {
                try check(sqlite3_bind_text(statement, index, value, -1, transient))
            } else {
                try check(sqlite3_bind_null(statement, index))
            }
        }
    }

    private func check(_ result: Int32, expected: Int32 = SQLITE_OK) throws {
        if result != expected {
            throw NSError(domain: "SQLite", code: Int(result), userInfo: [
                NSLocalizedDescriptionKey: "数据库错误（\(result)）"
            ])
        }
    }
}
