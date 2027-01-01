/* std.db's sqlite3 driver, the one C file every backend links (sqlite_shim.h
 * says what each fn takes and gives). Only what Tuck cannot hold is here: the
 * two pointer tables, and the calls that need a pointer from them. */
#include "sqlite_shim.h"
#include "tuck_handles.h"
#include <sqlite3.h>
#include <stdlib.h>
#include <string.h>
#pragma comment(lib, "sqlite3")

/* sqlite's connections and statements, Tuck holding their handles. */
static tuck_handles dbs = TUCK_HANDLES, stmts = TUCK_HANDLES;

#define DB(h) ((sqlite3 *)tuck_handle_at(&dbs, h))
#define ST(h) ((sqlite3_stmt *)tuck_handle_at(&stmts, h))

/* What sqlite reads to a NUL, copied from bytes that end without one. */
static char *text(const uint8_t *p, uint64_t size) {
  char *s = malloc((size_t)size + 1);
  if (!s) abort();
  memcpy(s, p, (size_t)size);
  s[size] = 0;
  return s;
}

/* n bytes at p into dst when they fit; the length either way, which Tuck
   checks against the room before it takes any back. */
static uint64_t copied(const void *p, uint64_t n, uint8_t *dst, uint64_t cap) {
  if (p && n <= cap) memcpy(dst, p, (size_t)n);
  return n;
}

int64_t tk_sqlite_open(const uint8_t *path, uint64_t size) {
  sqlite3 *db = NULL;
  char *name = text(path, size);
  int rc = sqlite3_open(name, &db);
  free(name);
  if (rc == SQLITE_OK) return tuck_handle_add(&dbs, db);
  sqlite3_close(db);
  return -1;
}

/* close_v2: statements still open finish the connection when they do. */
void tk_sqlite_close(int64_t db) { sqlite3_close_v2(tuck_handle_take(&dbs, db)); }

uint64_t tk_sqlite_error_size(int64_t db) { return DB(db) ? strlen(sqlite3_errmsg(DB(db))) : 0; }

uint64_t tk_sqlite_error(int64_t db, uint8_t *dst, uint64_t cap) {
  const char *m = DB(db) ? sqlite3_errmsg(DB(db)) : "";
  return copied(m, strlen(m), dst, cap);
}

int64_t tk_sqlite_prepare(int64_t db, const uint8_t *sql, uint64_t size) {
  sqlite3_stmt *st = NULL;
  if (!DB(db) || sqlite3_prepare_v2(DB(db), (const char *)sql, (int)size, &st, NULL) != SQLITE_OK)
    return -1;
  return tuck_handle_add(&stmts, st);
}

void tk_sqlite_finalize(int64_t st) { sqlite3_finalize(tuck_handle_take(&stmts, st)); }

int64_t tk_sqlite_bind_int(int64_t st, int64_t idx, int64_t v) {
  return ST(st) ? sqlite3_bind_int64(ST(st), (int)idx, v) : -1;
}
int64_t tk_sqlite_bind_real(int64_t st, int64_t idx, double v) {
  return ST(st) ? sqlite3_bind_double(ST(st), (int)idx, v) : -1;
}
/* TRANSIENT: sqlite copies the text, whose guarded pages go when the call does. */
int64_t tk_sqlite_bind_text(int64_t st, int64_t idx, const uint8_t *s, uint64_t size) {
  return ST(st) ? sqlite3_bind_text(ST(st), (int)idx, (const char *)s, (int)size, SQLITE_TRANSIENT)
                : -1;
}
int64_t tk_sqlite_bind_null(int64_t st, int64_t idx) {
  return ST(st) ? sqlite3_bind_null(ST(st), (int)idx) : -1;
}

int64_t tk_sqlite_step(int64_t st) { return ST(st) ? sqlite3_step(ST(st)) : -1; }
int64_t tk_sqlite_columns(int64_t st) { return ST(st) ? sqlite3_column_count(ST(st)) : 0; }
int64_t tk_sqlite_column_type(int64_t st, int64_t col) {
  return ST(st) ? sqlite3_column_type(ST(st), (int)col) : SQLITE_NULL;
}
int64_t tk_sqlite_column_int(int64_t st, int64_t col) {
  return ST(st) ? sqlite3_column_int64(ST(st), (int)col) : 0;
}
double tk_sqlite_column_real(int64_t st, int64_t col) {
  return ST(st) ? sqlite3_column_double(ST(st), (int)col) : 0;
}
/* sqlite's rule: ask for the text first, then its size, so the size is the
   text's and not that of a number not yet turned into text. */
uint64_t tk_sqlite_column_size(int64_t st, int64_t col) {
  if (!ST(st)) return 0;
  sqlite3_column_text(ST(st), (int)col);
  return (uint64_t)sqlite3_column_bytes(ST(st), (int)col);
}
uint64_t tk_sqlite_column_text(int64_t st, int64_t col, uint8_t *dst, uint64_t cap) {
  const unsigned char *p;
  if (!ST(st)) return 0;
  p = sqlite3_column_text(ST(st), (int)col);
  return copied(p, (uint64_t)sqlite3_column_bytes(ST(st), (int)col), dst, cap);
}
