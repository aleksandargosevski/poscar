// SQLite behind plain handles, using the system library so the file format, WAL and FTS5 match the Swift app.
#include <sqlite3.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// The window writes on every key press. SQLite's own waiting grows to 100 ms a time, which is felt;
// writes here are short, so it looks again after half a millisecond, for ten seconds at most.
static int wait_a_moment(void *unused, int tries) {
    (void)unused;
    if (tries > 20000) return 0;
    usleep(500);
    return 1;
}

int32_t poscar_db_open(const uint8_t *path, size_t path_len, int32_t read_only, uint64_t *out) {
    *out = 0;
    char *name = strndup((const char *)path, path_len);
    if (!name) return SQLITE_NOMEM;
    sqlite3 *db = NULL;
    int flags = (read_only ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_NOMUTEX;
    int code = sqlite3_open_v2(name, &db, flags, NULL);
    free(name);
    if (code != SQLITE_OK) {
        sqlite3_close_v2(db);
        return code;
    }
    sqlite3_busy_handler(db, wait_a_moment, NULL);
    sqlite3_exec(db, "PRAGMA foreign_keys = ON", NULL, NULL, NULL);
    *out = (uint64_t)(uintptr_t)db;
    return SQLITE_OK;
}

void poscar_db_close(uint64_t db) {
    sqlite3_close_v2((sqlite3 *)(uintptr_t)db);
}

uint64_t poscar_db_error(uint64_t db, uint8_t *out, size_t cap) {
    const char *text = sqlite3_errmsg((sqlite3 *)(uintptr_t)db);
    size_t len = strlen(text);
    if (len > cap) len = cap;
    memcpy(out, text, len);
    return len;
}

int32_t poscar_db_prepare(uint64_t db, const uint8_t *sql, size_t sql_len, uint64_t *out) {
    sqlite3_stmt *stmt = NULL;
    int code = sqlite3_prepare_v2((sqlite3 *)(uintptr_t)db, (const char *)sql, (int)sql_len, &stmt, NULL);
    *out = (uint64_t)(uintptr_t)stmt;
    return code;
}

int32_t poscar_db_bind_int(uint64_t stmt, int32_t index, int64_t value) {
    return sqlite3_bind_int64((sqlite3_stmt *)(uintptr_t)stmt, index, value);
}

int32_t poscar_db_bind_text(uint64_t stmt, int32_t index, const uint8_t *text, size_t len) {
    return sqlite3_bind_text64((sqlite3_stmt *)(uintptr_t)stmt, index, len ? (const char *)text : "", len, SQLITE_TRANSIENT, SQLITE_UTF8);
}

int32_t poscar_db_bind_blob(uint64_t stmt, int32_t index, const uint8_t *data, size_t len) {
    return sqlite3_bind_blob64((sqlite3_stmt *)(uintptr_t)stmt, index, len ? (const void *)data : "", len, SQLITE_TRANSIENT);
}

int32_t poscar_db_bind_null(uint64_t stmt, int32_t index) {
    return sqlite3_bind_null((sqlite3_stmt *)(uintptr_t)stmt, index);
}

int64_t poscar_db_changes(uint64_t db) {
    return sqlite3_changes64((sqlite3 *)(uintptr_t)db);
}

int64_t poscar_db_total_changes(uint64_t db) {
    return sqlite3_total_changes64((sqlite3 *)(uintptr_t)db);
}

int64_t poscar_db_last_id(uint64_t db) {
    return sqlite3_last_insert_rowid((sqlite3 *)(uintptr_t)db);
}

int32_t poscar_db_step(uint64_t stmt) {
    return sqlite3_step((sqlite3_stmt *)(uintptr_t)stmt);
}

int64_t poscar_db_int(uint64_t stmt, int32_t column) {
    return sqlite3_column_int64((sqlite3_stmt *)(uintptr_t)stmt, column);
}

uint64_t poscar_db_size(uint64_t stmt, int32_t column) {
    // Reading the value first makes sqlite3_column_bytes report the UTF-8 length.
    sqlite3_column_blob((sqlite3_stmt *)(uintptr_t)stmt, column);
    return (uint64_t)sqlite3_column_bytes((sqlite3_stmt *)(uintptr_t)stmt, column);
}

void poscar_db_copy(uint64_t stmt, int32_t column, uint8_t *out, size_t len) {
    const void *data = sqlite3_column_blob((sqlite3_stmt *)(uintptr_t)stmt, column);
    if (data && len) memcpy(out, data, len);
}

void poscar_db_finish(uint64_t stmt) {
    sqlite3_finalize((sqlite3_stmt *)(uintptr_t)stmt);
}
