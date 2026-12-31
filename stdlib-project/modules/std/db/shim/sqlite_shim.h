/* std.db's sqlite3 driver: the C every backend calls (sqlite.tuck declares it).
 *
 * sqlite3's pointers stay in the tables of sqlite_shim.c; Tuck holds their
 * handles, integers >= 0 (-1: none). Text crosses as bytes: what C reads is a
 * guarded `BufRead` (a pointer and its size), what it writes back a guarded
 * `BufWrite`, after a call that says how many bytes there are. Every result is
 * sqlite's own code, or -1 for a handle that names nothing.
 */
#ifndef TK_SQLITE_SHIM_H
#define TK_SQLITE_SHIM_H
#include <stdint.h>

int64_t tk_sqlite_open(const uint8_t *path, uint64_t size);
void tk_sqlite_close(int64_t db);
uint64_t tk_sqlite_error_size(int64_t db);
uint64_t tk_sqlite_error(int64_t db, uint8_t *dst, uint64_t cap);

int64_t tk_sqlite_prepare(int64_t db, const uint8_t *sql, uint64_t size);
void tk_sqlite_finalize(int64_t st);
int64_t tk_sqlite_bind_int(int64_t st, int64_t idx, int64_t v);
int64_t tk_sqlite_bind_real(int64_t st, int64_t idx, double v);
int64_t tk_sqlite_bind_text(int64_t st, int64_t idx, const uint8_t *text, uint64_t size);
int64_t tk_sqlite_bind_null(int64_t st, int64_t idx);
int64_t tk_sqlite_step(int64_t st);
int64_t tk_sqlite_columns(int64_t st);
int64_t tk_sqlite_column_type(int64_t st, int64_t col);
int64_t tk_sqlite_column_int(int64_t st, int64_t col);
double tk_sqlite_column_real(int64_t st, int64_t col);
uint64_t tk_sqlite_column_size(int64_t st, int64_t col);
uint64_t tk_sqlite_column_text(int64_t st, int64_t col, uint8_t *dst, uint64_t cap);
#endif
