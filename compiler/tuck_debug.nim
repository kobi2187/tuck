# compiler/tuck_debug.nim: is a debugger attached, and pause in it.
#
# For a debug build (`tuck b --debug`, which defines `tuckDebug`): a probe
# (tuck_probe) and a failed run-time check (tuck_say.tuckStop) pause in the
# debugger rather than end the program before it can be looked at.

proc getenv(name: cstring): cstring {.importc, header: "<stdlib.h>".}

when defined(windows):
  proc IsDebuggerPresent(): int32 {.importc, stdcall, dynlib: "kernel32".}
  proc DebugBreak() {.importc, stdcall, dynlib: "kernel32".}
else:
  proc cRaise(sig: cint): cint {.importc: "raise", header: "<signal.h>".}
  var SIGTRAP {.importc, header: "<signal.h>".}: cint

when defined(linux):
  proc open(path: cstring, flags: cint): cint {.importc, header: "<fcntl.h>", varargs.}
  proc read(fd: cint, into: pointer, n: csize_t): int {.importc, header: "<unistd.h>".}
  proc close(fd: cint): cint {.importc, header: "<unistd.h>".}

  proc traced(): bool =
    ## The kernel names the process that traces this one, 0 for none.
    var b: array[4096, char]
    let fd = open("/proc/self/status", 0)
    if fd < 0: return false
    let n = read(fd, addr b, csize_t(b.len))
    discard close(fd)
    const key = "TracerPid:\t"
    for i in 0 .. n - key.len - 1:
      if b[i] == 'T' and b.toOpenArray(i, i + key.len - 1) == key:
        return b[i + key.len] != '0'
    false

proc tuckDebugged*(): bool =
  ## Asked at each stop, not once: a debugger can attach while it runs.
  ## `TUCK_DEBUGGER=1` is for a system that cannot tell.
  when defined(linux): traced()
  elif defined(windows): IsDebuggerPresent() != 0
  else: getenv("TUCK_DEBUGGER") != nil

proc tuckBreak*() =
  when defined(windows): DebugBreak() else: discard cRaise(SIGTRAP)
