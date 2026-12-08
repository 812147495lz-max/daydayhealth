package whale.brain.probe

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import java.io.File

internal class AndroidOutboxStore(private val context: Context) {
    data class Row(val id: Long, val payload: ByteArray)

    private val database by lazy {
        open(File(context.filesDir, "WhaleBrainHealthOutbox-v2.sqlite3"), wal = true)
    }

    fun enqueue(namespace: String, kind: String, payloads: List<ByteArray>,
                anchorKey: String?, anchorData: ByteArray?) {
        database.inTransaction {
            insertEvents(database, namespace, kind, payloads)
            if (anchorKey != null && anchorData != null) {
                database.execSQL(
                    "INSERT OR REPLACE INTO anchors(key,data) VALUES(?,?)",
                    arrayOf(anchorKey, anchorData)
                )
            }
        }
    }

    fun anchorData(key: String): ByteArray? =
        database.rawQuery("SELECT data FROM anchors WHERE key=?", arrayOf(key)).use { cursor ->
            if (cursor.moveToFirst()) cursor.getBlob(0) else null
        }

    fun peek(namespace: String, kind: String, limit: Int): List<Row> =
        database.rawQuery(
            "SELECT id,payload FROM events WHERE namespace=? AND kind=? ORDER BY id LIMIT ?",
            arrayOf(namespace, kind, limit.coerceIn(1, 1000).toString())
        ).use { cursor ->
            buildList {
                while (cursor.moveToNext()) add(Row(cursor.getLong(0), cursor.getBlob(1)))
            }
        }

    fun acknowledge(ids: List<Long>) {
        if (ids.isEmpty()) return
        database.inTransaction {
            database.compileStatement("DELETE FROM events WHERE id=?").use { delete ->
                for (id in ids) {
                    delete.bindLong(1, id)
                    delete.executeUpdateDelete()
                }
            }
        }
    }

    fun hasMigration(key: String): Boolean =
        database.rawQuery("SELECT 1 FROM migrations WHERE key=?", arrayOf(key)).use { it.moveToFirst() }

    fun migrate(key: String, namespace: String, kind: String, payloads: List<ByteArray>) {
        database.inTransaction {
            if (!hasMigration(key)) {
                insertEvents(database, namespace, kind, payloads)
                database.execSQL("INSERT INTO migrations(key) VALUES(?)", arrayOf(key))
            }
        }
    }

    // Copy a committed snapshot across one read transaction, including WAL-resident rows.
    fun backupData(): ByteArray {
        val file = File.createTempFile("health-outbox-", ".sqlite3", context.cacheDir)
        try {
            open(file, wal = false).use { backup ->
                database.inTransaction {
                    backup.inTransaction {
                        for (table in snapshotTables) copyTable(database, backup, table)
                    }
                }
            }
            return file.readBytes()
        } finally {
            SQLiteDatabase.deleteDatabase(file)
        }
    }

    private fun open(file: File, wal: Boolean): SQLiteDatabase {
        val db = SQLiteDatabase.openOrCreateDatabase(file, null)
        try {
            if (wal) db.enableWriteAheadLogging()
            db.execSQL("PRAGMA synchronous=FULL")
            db.inTransaction { schema.forEach(db::execSQL) }
            return db
        } catch (error: Exception) {
            db.close()
            throw error
        }
    }

    private fun insertEvents(db: SQLiteDatabase, namespace: String, kind: String, payloads: List<ByteArray>) {
        if (payloads.isEmpty()) return
        db.compileStatement("INSERT INTO events(namespace,kind,payload) VALUES(?,?,?)").use { insert ->
            insert.bindString(1, namespace)
            insert.bindString(2, kind)
            for (payload in payloads) {
                insert.bindBlob(3, payload)
                insert.executeInsert()
            }
        }
    }

    private fun copyTable(source: SQLiteDatabase, target: SQLiteDatabase, table: String) {
        // This list contains only internal schema names, never values supplied by callers.
        target.delete(table, null, null)
        source.rawQuery("SELECT * FROM ${table}", null).use { cursor ->
            val columns = cursor.columnNames
            while (cursor.moveToNext()) {
                val row = ContentValues(columns.size)
                for ((index, column) in columns.withIndex()) {
                    when (cursor.getType(index)) {
                        android.database.Cursor.FIELD_TYPE_INTEGER -> row.put(column, cursor.getLong(index))
                        android.database.Cursor.FIELD_TYPE_BLOB -> row.put(column, cursor.getBlob(index))
                        android.database.Cursor.FIELD_TYPE_STRING -> row.put(column, cursor.getString(index))
                        else -> error("Unexpected column type in outbox snapshot")
                    }
                }
                target.insertOrThrow(table, null, row)
            }
        }
    }

    private inline fun SQLiteDatabase.inTransaction(block: () -> Unit) {
        beginTransactionNonExclusive()
        try {
            block()
            setTransactionSuccessful()
        } finally {
            endTransaction()
        }
    }

    private companion object {
        val snapshotTables = listOf("events", "anchors", "migrations", "sqlite_sequence")
        val schema = listOf(
            """CREATE TABLE IF NOT EXISTS events (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                namespace TEXT NOT NULL,
                kind TEXT NOT NULL,
                payload BLOB NOT NULL
            )""",
            "CREATE INDEX IF NOT EXISTS ix_health_event_queue ON events(namespace, kind, id)",
            "CREATE TABLE IF NOT EXISTS anchors (key TEXT PRIMARY KEY, data BLOB NOT NULL)",
            "CREATE TABLE IF NOT EXISTS migrations (key TEXT PRIMARY KEY)"
        )
    }
}
