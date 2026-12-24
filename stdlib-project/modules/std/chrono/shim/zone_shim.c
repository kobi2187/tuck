/* C impl module for std.chrono's time zones, the twin of zone_shim.nim. The
 * rules are the OS tz database read through libc. NOT thread-safe: libc keeps
 * the zone in the TZ variable. */
#define _DEFAULT_SOURCE 1
#include "tuck_shim.h"
#include <stdio.h>
#include <time.h>
#include <unistd.h>

enum { NO_ZONE = 999999 };

static bool zone_ok(const char *zone) {
  char path[512];
  if (!*zone || *zone == '/' || *zone == ':' || strstr(zone, "..")) return false;
  if (strcmp(zone, "UTC") == 0) return true;
  snprintf(path, sizeof path, "/usr/share/zoneinfo/%s", zone);
  return access(path, F_OK) == 0;
}
static bool here(tk_str zone, int64_t t, struct tm *tm) {
  char *name = tuck_cstr(zone);
  time_t at = (time_t)t;
  bool ok = zone_ok(name);
  if (ok) {
    setenv("TZ", name, 1);
    tzset();
    ok = localtime_r(&at, tm) != 0;
  }
  free(name);
  return ok;
}

/* Seconds east of UTC in force then, or 999999 for an unknown zone. */
int64_t tuck_tzOffsetAt(tk_str zone, int64_t epochSec) {
  struct tm tm;
  return here(zone, epochSec, &tm) ? tm.tm_gmtoff : NO_ZONE;
}
int64_t tuck_tzIsDst(tk_str zone, int64_t epochSec) {
  struct tm tm;
  return here(zone, epochSec, &tm) && tm.tm_isdst > 0;
}
tk_seq tuck_tzAbbrev(tk_str zone, int64_t epochSec) {
  struct tm tm;
  if (!here(zone, epochSec, &tm) || !tm.tm_zone) return tuck_none;
  return tuck_bytes(tm.tm_zone, (int64_t)strlen(tm.tm_zone));
}
