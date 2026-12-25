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
# A host import (TuckHost: an `extern:` fn with no C binding, the report's
# provider "host") is a slot in `tuck_<m>_Host`, a table of C function
# pointers the app fills and hands to `tuck_<m>_install`. The Tuck call
# site already names the extern bare, so each becomes a Nim proc of that
# name calling through its slot. Arguments are LENT for the call (a `str` is
# a view of Tuck's own bytes); a returned `str` / `Seq[u8]` block is malloc'd
# by the host and freed here once copied. A slot still empty when it is
# called is a panic naming the fn.
#
# The Nim backend's; the Odin and D twins (DESIGN.md step 9) are
# compiler/lib_odin.nim and compiler/lib_d.nim, and C's is
# compiler/codegen/c/c_lib.nim, over the same report and ABI.
import std/[json, sequtils, strutils]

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

proc exportWrapper(e: JsonNode, mangled: string, gated: bool): string =
  ## One export's C function. `gated`: the library has tasks or actors, so a
  ## call takes its gate (compiler/tuck_lib.nim).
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
           " {.exportc: \"" & sym & "\", dynlib, cdecl.} =\n" &
           (if gated: "  tuckLibEnter()\n  defer: tuckLibLeave()\n" else: "") & "  try:\n" & pre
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
  tuckSay("tuck: unhandled error in " & fn & ": " & msg)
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

proc tuckLibStrView(s: string): TuckStr =
  TuckStr(data: cast[ptr UncheckedArray[char]](cstring(s)), len: int64(s.len))

proc tuckLibBytesView(s: seq[uint8]): TuckBytes =
  TuckBytes(data: (if s.len > 0: cast[ptr UncheckedArray[uint8]](unsafeAddr s[0]) else: nil),
            len: int64(s.len))

proc tuckLibBytesOut(s: var seq[uint8]): TuckBytes =
  let p = cast[ptr UncheckedArray[uint8]](tuckLibMalloc(csize_t(max(s.len, 1))))
  if s.len > 0: copyMem(p, addr s[0], s.len)
  result = TuckBytes(data: p, len: int64(s.len))
  tuckDrop(s)

"""

proc hostArg(name: string, t: JsonNode): string =
  ## A Tuck argument as the host's C function receives it: lent.
  case t["kind"].getStr
  of "str": "tuckLibStrView(" & name & ")"
  of "bytes": "tuckLibBytesView(" & name & ")"
  of "bool": name
  else: cSideType(t) & "(" & name & ")"

proc hostResult(call: string, res: JsonNode, gated: bool): string =
  ## The body after the slot check: the call, and its result as Tuck's. The
  ## app's code runs outside the library's gate, so it may call back in.
  let leave = if gated: "  tuckLibLeave()\n" else: ""
  let back = if gated: "  tuckLibEnter()\n" else: ""
  if res["kind"].getStr == "void": return leave & "  " & call & "\n" & back
  leave & "  let tuckR = " & call & "\n" & back &
    (case res["kind"].getStr
     of "bool": "  tuckR\n"
     of "str": "  result = tuckLibStrIn(tuckR)\n  tuckLibCFree(tuckR.data)\n"
     of "bytes": "  result = tuckLibBytesIn(tuckR)\n  tuckLibCFree(tuckR.data)\n"
     else: "  " & nimType(res["spelled"].getStr) & "(tuckR)\n")

proc hostHop(called: string, i: JsonNode): string =
  ## The body of a host import in a gated library: the call, made on this thread,
  ## or on the library's for an actor with a thread of its own. The arguments
  ## travel by address: the actor waits, so they stay where they are.
  let res = i["result"]
  let void = res["kind"].getStr == "void"
  var names, fields, inits, sent: seq[string]
  for p in i["params"]:
    let n = p["name"].getStr
    names.add n
    fields.add "p_" & n & ": ptr " & nimType(p["type"]["spelled"].getStr)
    inits.add "p_" & n & ": unsafeAddr " & n
    sent.add "e.p_" & n & "[]"
  if not void: fields.add "back: " & nimType(res["spelled"].getStr)
  let there = called & "(" & sent.join(", ") & ")"
  result = "  when not TuckActorsSingle:\n    if tuckOnActor():\n" &
    "      type Env = object\n" &
    (if fields.len == 0: "        nothing: int\n"
     else: fields.mapIt("        " & it & "\n").join) &
    "      var env = Env(" & inits.join(", ") & ")\n" &
    "      tuckCallApp(proc (at: pointer) {.cdecl.} =\n" &
    "        let e = cast[ptr Env](at)\n" &
    (if void: "        " & there else: "        tuckStore(e.back, " & there & ")") &
    ", addr env)\n" &
    "      return" & (if void: "" else: " tuckMove(env.back)") & "\n" &
    "  " & called & "(" & names.join(", ") & ")\n"

proc hostProc(i: JsonNode, install: string, gated: bool): string =
  ## One host import: the Nim proc the Tuck call site names, over its slot.
  let n = i["name"].getStr
  let res = i["result"]
  var params, args: seq[string]
  for p in i["params"]:
    let pn = p["name"].getStr
    params.add pn & ": " & nimType(p["type"]["spelled"].getStr)
    args.add hostArg(pn, p["type"])
  let ret = if res["kind"].getStr == "void": "" else: ": " & nimType(res["spelled"].getStr)
  let sig = "(" & params.join(", ") & ")" & ret & " =\n"
  let called = "tuckHost_" & n
  "proc " & (if gated: called else: n) & sig &
    "  if tuckLibHost." & n & " == nil:\n" &
    "    tuckLibPanic(\"" & n & "\", \"called before the app installed it (" &
    install & ")\")\n" &
    hostResult("tuckLibHost." & n & "(" & args.join(", ") & ")", res, gated) & "\n" &
    (if gated: "proc " & n & sig & hostHop(called, i) & "\n" else: "")

proc hostSection(report: JsonNode, gated: bool): string =
  ## `tuck_<m>_Host`, `tuck_<m>_install` and the host procs; "" with no host
  ## import. The table's fields are in report order, as the header's are.
  let install = report["lifecycle"]{"install"}.getStr
  if install == "": return ""
  result = "type tuckLibHostTable {.bycopy.} = object\n"
  for i in report["imports"]:
    if i["provider"].getStr != "host": continue
    var ps: seq[string]
    for p in i["params"]: ps.add p["name"].getStr & ": " & cSideType(p["type"])
    let ret = if i["result"]["kind"].getStr == "void": "" else: ": " & cSideType(i["result"])
    result.add "  " & i["name"].getStr & ": proc (" & ps.join(", ") & ")" & ret &
      " {.cdecl, gcsafe.}\n"
  result.add "var tuckLibHost: tuckLibHostTable\n" &
    "proc " & install & "*(h: ptr tuckLibHostTable) {.exportc: \"" & install &
    "\", dynlib, cdecl.} =\n  tuckLibHost = h[]\n\n"
  for i in report["imports"]:
    if i["provider"].getStr == "host": result.add hostProc(i, install, gated)

proc libNimMainPrefix*(module: string): string =
  ## Nim's `--nimMainPrefix`: NimMain becomes `tuck_<m>_NimMain`, so two Tuck
  ## libraries loaded into one process do not collide.
  "tuck_" & module & "_"

proc libEntry*(report: JsonNode, mangledOf: proc (name: string): string,
               startup: string, gated: bool): string =
  ## The Nim appended to the entry module for a `--lib` build: the boundary
  ## helpers, `tuck_<m>_init`, `tuck_<m>_free`, and one wrapper per export.
  ## `startup` is what a hosted main runs before main, one statement a line.
  ## `gated`: it has tasks or actors, so its calls share a gate and it has a
  ## thread of its own (compiler/tuck_lib.nim).
  let m = report["module"].getStr
  let initSym = report["lifecycle"]["init"].getStr
  result = LibPrelude &
    "proc " & libNimMainPrefix(m) & "NimMain() {.importc, cdecl.}\n" &
    "var tuckLibStarted = false\n" &
    "proc " & initSym & "*() {.exportc: \"" & initSym & "\", dynlib, cdecl.} =\n" &
    "  if tuckLibStarted: return\n  " &
    # After NimMain, which runs this module's own initialisers: the flag's
    # `= false` among them.
    libNimMainPrefix(m) & "NimMain()\n  tuckLibStarted = true\n" &
    (if gated: "  tuckLibEnter()\n" else: "")
  for ln in startup.splitLines:
    if ln.strip != "": result.add "  " & ln.strip & "\n"
  if gated: result.add "  tuckLibBegin()\n  tuckLibLeave()\n"
  let freeSym = "tuck_" & m & "_free"
  result.add "\nproc " & freeSym & "*(p: pointer) {.exportc: \"" & freeSym &
             "\", dynlib, cdecl.} =\n  tuckLibCFree(p)\n\n"
  for e in report["exports"]:
    result.add exportWrapper(e, mangledOf(e["name"].getStr), gated)
  result.add hostSection(report, gated)

proc libExportsMap*(module: string): string =
  ## A linker version script exporting the library's C interface and nothing
  ## else: every `tuck_<module>_*` symbol (init, free, install, the exports).
  ## The D build links its runtime statically, and without this it exported
  ## all of druntime, Phobos and tuck_rt (~7 MB a library, the linker unable
  ## to drop any of it); two D libraries in one process also bound each
  ## other's runtime symbols.
  "{\n  global: tuck_" & module & "_*;\n  local: *;\n};\n"

proc libFileName*(module: string): string =
  ## The library's file name: what `-l<module>` and `System.loadLibrary`
  ## look for on Linux and Android.
  "lib" & module & ".so"
