/* C impl module for std.db's sqlite3 driver, the twin of sqlite_shim.nim:
 * sqlite3's pointers stay in these tables, Tuck holds handles, and text comes
 * back as bytes. */
#include "tuck_shim.h"
#include <sqlite3.h>
#pragma comment(lib, "sqlite3")

TUCK_TABLE(sqlite3 *, dbs)
TUCK_TABLE(sqlite3_stmt *, stmts)

static sqlite3 *db_of(int64_t h) { return dbs_at(h) ? *dbs_at(h) : 0; }
static sqlite3_stmt *stmt_of(int64_t s) { return stmts_at(s) ? *stmts_at(s) : 0; }

/* A connection handle >= 0, or -1. */
int64_t tuck_dbOpen(tk_str path) {
  sqlite3 *db = 0;
  char *name = tuck_cstr(path);
  int rc = sqlite3_open(name, &db);
  free(name);
  if (rc == SQLITE_OK) return dbs_add(db);
  sqlite3_close(db);
  return -1;
}
void tuck_dbClose(int64_t h) {
  if (!db_of(h)) return;
  sqlite3_close(db_of(h));
  *dbs_at(h) = 0;
}
/* The sqlite result code (0 = ok); -1 for a bad handle. */
int64_t tuck_dbExec(int64_t h, tk_str sql) {
  char *text;
  int rc;
  if (!db_of(h)) return -1;
  text = tuck_cstr(sql);
  rc = sqlite3_exec(db_of(h), text, 0, 0, 0);
  free(text);
  return rc;
}
tk_seq tuck_dbError(int64_t h) {
  const char *m = db_of(h) ? sqlite3_errmsg(db_of(h)) : "";
  return tuck_bytes(m, (int64_t)strlen(m));
}
/* A statement handle >= 0, or -1. */
int64_t tuck_stmtPrepare(int64_t h, tk_str sql) {
  sqlite3_stmt *s = 0;
  if (!db_of(h) || sqlite3_prepare_v2(db_of(h), sql.len ? sql.p : "", (int)sql.len, &s, 0) != SQLITE_OK)
    return -1;
  return stmts_add(s);
}
void tuck_stmtFinalize(int64_t s) {
  if (!stmt_of(s)) return;
  sqlite3_finalize(stmt_of(s));
  *stmts_at(s) = 0;
}
int64_t tuck_stmtBindInt(int64_t s, int64_t idx, int64_t v) {
  return stmt_of(s) ? sqlite3_bind_int64(stmt_of(s), (int)idx, v) : -1;
}
int64_t tuck_stmtBindReal(int64_t s, int64_t idx, double v) {
  return stmt_of(s) ? sqlite3_bind_double(stmt_of(s), (int)idx, v) : -1;
}
int64_t tuck_stmtBindText(int64_t s, int64_t idx, tk_str v) {
  /* a NULL pointer would bind SQL's null */
  return stmt_of(s) ? sqlite3_bind_text(stmt_of(s), (int)idx, v.len ? v.p : "", (int)v.len,
                                        SQLITE_TRANSIENT) : -1;
}
int64_t tuck_stmtBindNull(int64_t s, int64_t idx) {
  return stmt_of(s) ? sqlite3_bind_null(stmt_of(s), (int)idx) : -1;
}
/* 100 = a row, 101 = done, else an error code; -1 for a bad handle. */
int64_t tuck_stmtStep(int64_t s) { return stmt_of(s) ? sqlite3_step(stmt_of(s)) : -1; }
int64_t tuck_stmtColumns(int64_t s) { return stmt_of(s) ? sqlite3_column_count(stmt_of(s)) : 0; }
/* 1 integer, 2 float, 3 text, 4 blob, 5 null. */
int64_t tuck_stmtColumnType(int64_t s, int64_t col) {
  return stmt_of(s) ? sqlite3_column_type(stmt_of(s), (int)col) : 5;
}
int64_t tuck_stmtColumnInt(int64_t s, int64_t col) {
  return stmt_of(s) ? sqlite3_column_int64(stmt_of(s), (int)col) : 0;
}
double tuck_stmtColumnReal(int64_t s, int64_t col) {
  return stmt_of(s) ? sqlite3_column_double(stmt_of(s), (int)col) : 0;
}
tk_seq tuck_stmtColumnText(int64_t s, int64_t col) {
  const void *p = stmt_of(s) ? sqlite3_column_text(stmt_of(s), (int)col) : 0;
  return p ? tuck_bytes(p, sqlite3_column_bytes(stmt_of(s), (int)col)) : tuck_none;
}
