# compiler/lib_target.nim — `tuck build --lib`: a Tuck module as a shared
# library with a C interface (docs/android/DESIGN.md, step 2).
#
# The interface is the module's `tuck iface` report (compiler/iface_report):
# every export becomes a C function named by its `symbol`, a wrapper over the
# Tuck fn that converts at the boundary and owns what it converts:
#
#   integers, floats, bool   by value, as the C type of their size
#   str                      `TuckStr {data, len}` both ways: copied in (and
#                            dropped after the call), copied OUT into a
#                            malloc'd NUL-terminated block the caller frees
#                            with `tuck_<m>_free`. No Tuck storage is ever
#                            owned by the caller
#   Seq[u8]                  `TuckBytes {data, len}`, the same way
#   !T                       the function returns an int32 status, 0 for a
#                            value (written through a last `out` pointer
#                            unless T is void), else the error's code
#
# `tuck_<m>_init` starts the runtime once: Nim's module initialisers (Nim is
# run with `--noMain`, its NimMain renamed per module so two Tuck libraries
# can share a process), then what a hosted main would run first (registry
# hand-over, actor registration). The host calls it before anything else:
# `JNI_OnLoad` on Android (D2), the test's `main` here.
#
# A Tuck panic or an exception nobody handled inside an export prints its
# message and aborts: it cannot cross a C frame.
#
# Nim backend only; Odin and D are DESIGN.md step 9.
import std/[json, strutils]

proc nimType(spelled: string): string =
  ## The Nim type the Nim backend emits for a boundary type Tuck spells so.
  case spelled
  of "int": "int"
  of "i8", "i16", "i32", "i64": "int" & spelled[1 .. ^1]
  of "u8", "u16", "u32", "u64": "uint" & spelled[1 .. ^1]
  of "f32": "float32"
  of "f64": "float64"
  of "bool": "bool"
  of "str": "string"
  of "Seq[u8]": "seq[uint8]"
  else: spelled

proc cSideType(t: JsonNode): string =
  ## The Nim spelling of the type the C caller sees.
  case t["kind"].getStr
  of "int": (if t["signed"].getBool: "int" else: "uint") & $t["bits"].getInt
  of "float": "float" & $t["bits"].getInt
  of "bool": "bool"
  of "str": "TuckStr"
  of "bytes": "TuckBytes"
  else: "void"

proc argIn(name: string, t: JsonNode, pre, post: var string): string =
  ## The Tuck argument for C parameter `name`; conversions that allocate go
  ## in `pre` and their drops in `post`.
  case t["kind"].getStr
  of "str", "bytes":
    let local = "tuckArgˑ" & name
    let conv = if t["kind"].getStr == "str": "tuckLibStrIn" else: "tuckLibBytesIn"
    pre.add "    var " & local & " = " & conv & "(" & name & ")\n"
    post.add "    tuckDrop(" & local & ")\n"
    local
  of "bool": name
  else: nimType(t["spelled"].getStr) & "(" & name & ")"

proc valueOut(expr: string, t: JsonNode): string =
  ## `expr` (a Tuck value held in a `var`) as the C caller receives it.
  case t["kind"].getStr
  of "str": "tuckLibStrOut(" & expr & ")"
  of "bytes": "tuckLibBytesOut(" & expr & ")"
  of "bool": expr
  else: cSideType(t) & "(" & expr & ")"

proc exportWrapper(e: JsonNode, mangled: string): string =
  ## One export's C function.
  let sym = e["symbol"].getStr
  let res = e["result"]
  let fails = e["fails"].getBool
  let void = res["kind"].getStr == "void"
  var params: seq[string]
  var args: seq[string]
  var pre, post = ""
  for p in e["params"]:
    let n = p["name"].getStr
    params.add n & ": " & cSideType(p["type"])
    args.add argIn(n, p["type"], pre, post)
  if fails and not void: params.add "tuckOut: ptr " & cSideType(res)
  let ret = if fails: "int32" elif void: "void" else: cSideType(res)
  let call = mangled & "(" & args.join(", ") & ")"
  result = "proc " & sym & "*(" & params.join(", ") & "): " & ret &
           " {.exportc: \"" & sym & "\", dynlib, cdecl.} =\n  try:\n" & pre
  if fails:
    result.add "    var tuckR = " & call & "\n" & post &
      "    if tuckR.status != tsOk:\n" &
      "      return (if tuckR.err == 0: -1'i32 else: int32(tuckR.err))\n"
    if not void: result.add "    tuckOut[] = " & valueOut("tuckR.value", res) & "\n"
    result.add "    return 0'i32\n"
  elif void:
    result.add "    " & call & "\n" & post
  else:
    result.add "    var tuckR = " & call & "\n" & post &
      "    return " & valueOut("tuckR", res) & "\n"
  result.add "  except Exception as tuckErr:\n    tuckLibPanic(\"" & sym &
             "\", tuckErr.msg)\n\n"

const LibPrelude = """

# --- C interface (tuck build --lib, compiler/lib_target.nim) ---------------
type
  TuckStr* {.bycopy.} = object
    data*: ptr UncheckedArray[char]
    len*: int64
  TuckBytes* {.bycopy.} = object
    data*: ptr UncheckedArray[uint8]
    len*: int64

proc tuckLibMalloc(n: csize_t): pointer {.importc: "malloc", header: "<stdlib.h>".}
proc tuckLibCFree(p: pointer) {.importc: "free", header: "<stdlib.h>".}
proc tuckLibAbort() {.importc: "abort", header: "<stdlib.h>", noreturn.}

proc tuckLibPanic(fn, msg: string) {.noreturn.} =
  stderr.writeLine("tuck: unhandled error in " & fn & ": " & msg)
  tuckLibAbort()

proc tuckLibStrIn(s: TuckStr): string =
  result = newString(int(s.len))
  if s.len > 0: copyMem(addr result[0], s.data, int(s.len))

proc tuckLibBytesIn(s: TuckBytes): seq[uint8] =
  result = newSeq[uint8](int(s.len))
  if s.len > 0: copyMem(addr result[0], s.data, int(s.len))

proc tuckLibStrOut(s: var string): TuckStr =
  let p = cast[ptr UncheckedArray[char]](tuckLibMalloc(csize_t(s.len + 1)))
  if s.len > 0: copyMem(p, addr s[0], s.len)
  p[s.len] = '\0'
  result = TuckStr(data: p, len: int64(s.len))
  tuckDrop(s)

proc tuckLibBytesOut(s: var seq[uint8]): TuckBytes =
  let p = cast[ptr UncheckedArray[uint8]](tuckLibMalloc(csize_t(max(s.len, 1))))
  if s.len > 0: copyMem(p, addr s[0], s.len)
  result = TuckBytes(data: p, len: int64(s.len))
  tuckDrop(s)

"""

proc libNimMainPrefix*(module: string): string =
  ## Nim's `--nimMainPrefix`: NimMain becomes `tuck_<m>_NimMain`, so two Tuck
  ## libraries loaded into one process do not collide.
  "tuck_" & module & "_"

proc libEntry*(report: JsonNode, mangledOf: proc (name: string): string,
               startup: string): string =
  ## The Nim appended to the entry module for a `--lib` build: the boundary
  ## helpers, `tuck_<m>_init`, `tuck_<m>_free`, and one wrapper per export.
  ## `startup` is what a hosted main runs before main, one statement a line.
  let m = report["module"].getStr
  let initSym = report["lifecycle"]["init"].getStr
  result = LibPrelude &
    "proc " & libNimMainPrefix(m) & "NimMain() {.importc, cdecl.}\n" &
    "var tuckLibStarted = false\n" &
    "proc " & initSym & "*() {.exportc: \"" & initSym & "\", dynlib, cdecl.} =\n" &
    "  if tuckLibStarted: return\n  " &
    # After NimMain, which runs this module's own initialisers: the flag's
    # `= false` among them.
    libNimMainPrefix(m) & "NimMain()\n  tuckLibStarted = true\n"
  for ln in startup.splitLines:
    if ln.strip != "": result.add "  " & ln.strip & "\n"
  let freeSym = "tuck_" & m & "_free"
  result.add "\nproc " & freeSym & "*(p: pointer) {.exportc: \"" & freeSym &
             "\", dynlib, cdecl.} =\n  tuckLibCFree(p)\n\n"
  for e in report["exports"]:
    result.add exportWrapper(e, mangledOf(e["name"].getStr))

proc libFileName*(module: string): string =
  ## The library's file name: what `-l<module>` and `System.loadLibrary`
  ## look for on Linux and Android.
  "lib" & module & ".so"
