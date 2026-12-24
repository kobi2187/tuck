# compiler/tuck_clock.nim — the two clocks the runtime reads. std/monotimes and
# std/times read the same ones, and pull in strutils and all of dates: a
# quarter of a second of type-checking in every default build (#303).
import std/posix

proc read(id: ClockId): Timespec {.inline.} = discard clock_gettime(id, result)

proc tuckMonoNs*(): int64 {.inline.} =
  ## Monotonic nanoseconds: never steps back, unlike the wall clock.
  let t = read(CLOCK_MONOTONIC)
  int64(t.tv_sec) * 1_000_000_000 + int64(t.tv_nsec)

proc tuckWallMs*(): int64 {.inline.} =
  ## Milliseconds since the Unix epoch.
  let t = read(CLOCK_REALTIME)
  int64(t.tv_sec) * 1000 + int64(t.tv_nsec) div 1_000_000
