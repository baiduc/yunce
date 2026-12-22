package com.yunce.photo.model

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import androidx.core.database.sqlite.transaction
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlin.coroutines.cancellation.CancellationException

/** 队列按主线程提交的顺序落盘。字节进度以服务端为准，不在每次回调时写库。 */
internal class UploadStore(
    private val context: Context,
    private val onFailure: (Exception) -> Unit,
) {
    private val writes = Mutex()
    private val database by lazy {
        val file = File(context.noBackupFilesDir, "upload-queue.db")
        SQLiteDatabase.openOrCreateDatabase(file, null).apply {
            execSQL(
                """CREATE TABLE IF NOT EXISTS uploads (
                    id TEXT PRIMARY KEY, server TEXT NOT NULL, uri TEXT NOT NULL,
                    session TEXT, directory TEXT, error TEXT,
                    UNIQUE(server, uri)
                )""",
            )
        }
    }

    private suspend fun <T> access(fallback: T, block: SQLiteDatabase.() -> T): T = writes.withLock {
        try {
            withContext(Dispatchers.IO) { database.block() }
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            onFailure(error)
            fallback
        }
    }

    suspend fun load(server: String): List<UploadJob>? = access<List<UploadJob>?>(null) {
        val root = File(context.cacheDir, "YunCeExport")
        rawQuery(
            "SELECT id, uri, session, directory, error FROM uploads WHERE server=? ORDER BY rowid",
            arrayOf(server),
        ).use { rows ->
            buildList {
                while (rows.moveToNext()) {
                    val error = rows.getString(4)
                    val directory = rows.getString(3)?.takeIf { it.matches(directoryName) }
                    add(
                        UploadJob(
                            id = rows.getString(0), localIdentifier = rows.getString(1),
                            title = "照片", phase = if (error == null) "等待上传" else "上传失败",
                            progress = 0.0, error = error, uploadSession = rows.getString(2),
                            exportDirectory = directory?.let { File(root, it).absolutePath },
                        ),
                    )
                }
            }
        }
    }

    suspend fun add(server: String, jobs: List<UploadJob>) = access(Unit) {
        transaction {
            compileStatement("INSERT OR REPLACE INTO uploads (id, server, uri) VALUES (?, ?, ?)").use { insert ->
                insert.bindString(2, server)
                for (job in jobs) {
                    insert.bindString(1, job.id)
                    insert.bindString(3, job.localIdentifier)
                    insert.executeInsert()
                }
            }
        }
    }

    suspend fun update(job: UploadJob) = access(Unit) {
        execSQL(
            "UPDATE uploads SET session=?, directory=?, error=? WHERE id=?",
            arrayOf(job.uploadSession, job.exportDirectory?.let { File(it).name }, job.error, job.id),
        )
    }

    suspend fun remove(ids: Collection<String>) = access(Unit) {
        transaction {
            compileStatement("DELETE FROM uploads WHERE id=?").use { delete ->
                for (id in ids) {
                    delete.bindString(1, id)
                    delete.executeUpdateDelete()
                }
            }
        }
    }

    suspend fun clear() = access(Unit) { execSQL("DELETE FROM uploads") }

    private val directoryName = Regex("[0-9a-fA-F-]{36}")
}
