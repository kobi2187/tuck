# compiler/tuck_say.nim — one line of runtime diagnostics, and logcat on
# Android. Its own module because tuck_coro, tuck_async and tuck_sl stop with
# a message too, and tuck_rt imports them, not they it; tuck_rt re-exports it.
# The Odin and D twins are tuck_rt.odin's tuckErrln and tuckrt_d/tuck_say.d.

when defined(tuckDebug): import ./tuck_debug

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

# A proc that ends the program, said to the C compiler. Nim keeps its own
# `noreturn` to itself under --exceptions:goto (a raise there does return, with
# a flag set), so the C compiler thought the code after a failed check ran on,
# and made every later check of the same index and every reload again. Not on a
# board: there the address a stop was called from names the failing line.
const tuckStopDecl* =
  when defined(freestanding): "N_LIB_PRIVATE __attribute__((noinline)) $# $#$#"
  else: "N_LIB_PRIVATE __attribute__((noreturn, noinline, cold)) $# $#$#"

when not defined(freestanding):
  proc tuckStopNow(msg: string) {.exportc: "tuck_stop_now", noreturn, codegenDecl: tuckStopDecl.} =
    tuckSay(msg)
    when defined(tuckDebug):
      if tuckDebugged(): tuckBreak()   # there it can still be looked at
    quit(1)

  proc tuckStop*(msg: string) {.importc: "tuck_stop_now", noreturn, codegenDecl: tuckStopDecl.}
    ## A runtime check that stops the program (an index out of bounds, an
    ## overflow, a pool out of room): the message, then exit 1. Nothing can
    ## catch one, so it is not an exception. Reached as a C name because Nim
    ## takes a C fn never to raise: printing may (an IOError), and through this
    ## one place every `xs[i]` and `+` would, with the error flag read after
    ## each. `--panics:on` (tuck.nim) says the same of Nim's own defects.
