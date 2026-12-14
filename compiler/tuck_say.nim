# compiler/tuck_say.nim — one line of runtime diagnostics, and logcat on
# Android. Its own module because tuck_coro, tuck_async and tuck_sl stop with
# a message too, and tuck_rt imports them, not they it; tuck_rt re-exports it.
# The Odin and D twins are tuck_rt.odin's tuckErrln and tuckrt_d/tuck_say.d.

when defined(freestanding):
  proc tuckBoardPuts(s: cstring) {.importc: "tuck_board_puts".}

when defined(android):
  # An Android app's stdout and stderr go nowhere: output is logcat's, tagged
  # with the module's name (`-d:tuckLogTag`, docs/android/DESIGN.md §8).
  const tuckLogTag* {.strdefine.} = "tuck"
  const tuckLogInfo* = 4.cint   # ANDROID_LOG_INFO
  const tuckLogError* = 6.cint  # ANDROID_LOG_ERROR
  proc tuckAndroidLogWrite(prio: cint, tag, text: cstring): cint
    {.importc: "__android_log_write", header: "<android/log.h>".}
  proc tuckLog*(prio: cint, msg: string) =
    discard tuckAndroidLogWrite(prio, tuckLogTag, cstring(msg))

proc tuckSay*(msg: string) =
  ## One line of runtime diagnostics: stderr on a host, the board's console
  ## on metal, which has no stderr (a pool, slab or invariant failure would
  ## not even link for a board while these wrote to it), logcat on Android.
  when defined(freestanding): tuckBoardPuts(cstring(msg & "\n"))
  elif defined(android): tuckLog(tuckLogError, msg)
  else: stderr.writeLine(msg)   # host only
