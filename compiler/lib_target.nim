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
# A record, enum, sum or list (the report's `types`, DESIGN.md §4b) gets a
# mirror of its C struct (`tuckLibˑName`, fields by position: only the
# layout must match the header) and three converters: `tuckLibInˑName`
# (C to a fresh Tuck value), `tuckLibOutˑName` (Tuck to a fresh deep-malloc'd
# C value) and `tuckLibReleaseˑName` (frees what a C value holds), the last
# exported as the report's `release`. An argument is converted in and dropped
# after the call, as a `str` is; a result is converted out and then dropped.
#
# The Nim backend's; the Odin and D twins (DESIGN.md step 9) are
# compiler/lib_odin.nim and compiler/lib_d.nim, over the same report and ABI.
import std/[json, strutils]
import mangle, codegen_common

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
  of "enum": "int32"
  of "record", "sum", "list": "tuckLibˑ" & t["name"].getStr
  else: "void"

proc isCompound(t: JsonNode): bool =
  t["kind"].getStr in ["record", "enum", "sum", "list"]

proc tuckType(t: JsonNode): string =
  ## The Nim type the Nim backend emits for a boundary type.
  case t["kind"].getStr
  of "record", "enum", "sum": mangleName(t["name"].getStr, nkType)
  of "list": "seq[" & tuckType(t["of"]) & "]"
  else: nimType(t["spelled"].getStr)

proc inExpr(expr: string, t: JsonNode): string =
  ## A C value as a fresh Tuck value.
  case t["kind"].getStr
  of "str": "tuckLibStrIn(" & expr & ")"
  of "bytes": "tuckLibBytesIn(" & expr & ")"
  of "bool": expr
  of "record", "enum", "sum", "list": "tuckLibInˑ" & t["name"].getStr & "(" & expr & ")"
  else: nimType(t["spelled"].getStr) & "(" & expr & ")"

proc outExpr(expr: string, t: JsonNode): string =
  ## A Tuck value as a fresh C value; `expr` is left as it was.
  case t["kind"].getStr
  of "str": "tuckLibStrCopy(" & expr & ")"
  of "bytes": "tuckLibBytesCopy(" & expr & ")"
  of "bool": expr
  of "record", "enum", "sum", "list": "tuckLibOutˑ" & t["name"].getStr & "(" & expr & ")"
  else: cSideType(t) & "(" & expr & ")"

proc releaseOf(expr: string, t: JsonNode): string =
  ## The statement freeing what C value `expr` holds, or "".
  case t["kind"].getStr
  of "str", "bytes": "tuckLibCFree(" & expr & ".data)"
  of "record", "sum", "list": "tuckLibReleaseˑ" & t["name"].getStr & "(" & expr & ")"
  else: ""

proc argIn(name: string, t: JsonNode, owned: bool, pre, post: var string): string =
  ## The Tuck argument for C parameter `name`; conversions that allocate go
  ## in `pre` and their drops in `post`. An argument the fn owns (`owned`,
  ## rule P) is handed over: its body moves it on or drops it itself.
  if t["kind"].getStr in ["str", "bytes"] or isCompound(t):
    let local = "tuckArgˑ" & name
    pre.add "    var " & local & " = " & inExpr(name, t) & "\n"
    if not owned: post.add "    tuckDrop(" & local & ")\n"
    return local
  inExpr(name, t)

proc valueOut(expr: string, t: JsonNode): string =
  ## `expr` (a Tuck value held in a `var`) as the C caller receives it; the
  ## Tuck value is dropped.
  case t["kind"].getStr
  of "str": "tuckLibStrOut(" & expr & ")"
  of "bytes": "tuckLibBytesOut(" & expr & ")"
  of "record", "enum", "sum", "list":
    "tuckLibGive(tuckLibOutˑ" & t["name"].getStr & ", " & expr & ")"
  else: outExpr(expr, t)

proc mirrorFields(fields: JsonNode, ind: string): string =
  ## A C struct's fields, by position.
  for i, f in fields.getElems: result.add ind & "f" & $i & ": " & cSideType(f["type"]) & "\n"
  if fields.len == 0: result.add ind & "discard\n"

proc mirrorType(t: JsonNode): string =
  ## The Nim twin of one `types` entry's C struct ("" for an enum: int32).
  let n = "tuckLibˑ" & t["name"].getStr
  case t["kind"].getStr
  of "record": "type " & n & " {.bycopy.} = object\n" & mirrorFields(t["fields"], "  ")
  of "list":
    "type " & n & " {.bycopy.} = object\n  data: ptr UncheckedArray[" &
      cSideType(t["of"]) & "]\n  len: int64\n"
  of "sum":
    var s = "type\n"
    var union = "  " & n & "ˑas {.union, bycopy.} = object\n"
    for i, v in t["variants"].getElems:
      if not v["hasFields"].getBool: continue
      let p = "tuckLibˑ" & t["name"].getStr & "_" & v["name"].getStr
      s.add "  " & p & " {.bycopy.} = object\n" & mirrorFields(v["fields"], "    ")
      union.add "    v" & $i & ": " & p & "\n"
    s & union & "  " & n & " {.bycopy.} = object\n    tag: int32\n    payload: " &
      n & "ˑas\n"
  else: ""

proc fieldsIn(src: string, fields: JsonNode): string =
  ## `name: <C field converted in>, ...` for a Tuck object constructor.
  var parts: seq[string]
  for i, f in fields.getElems:
    parts.add f["name"].getStr & ": " & inExpr(src & ".f" & $i, f["type"])
  parts.join(", ")

proc fieldsOut(src: string, fields: JsonNode): string =
  var parts: seq[string]
  for i, f in fields.getElems:
    parts.add "f" & $i & ": " & outExpr(src & "." & f["name"].getStr, f["type"])
  parts.join(", ")

proc fieldsRelease(src: string, fields: JsonNode, ind: string): string =
  for i, f in fields.getElems:
    let r = releaseOf(src & ".f" & $i, f["type"])
    if r != "": result.add ind & r & "\n"

proc recordConverters(t: JsonNode, n, c, tk: string): string =
  "proc tuckLibInˑ" & n & "(c: " & c & "): " & tk & " =\n  " & tk & "(" &
    fieldsIn("c", t["fields"]) & ")\n" &
  "proc tuckLibOutˑ" & n & "(v: " & tk & "): " & c & " =\n  " & c & "(" &
    fieldsOut("v", t["fields"]) & ")\n" &
  "proc tuckLibReleaseˑ" & n & "(c: var " & c & ") =\n  discard\n" &
    fieldsRelease("c", t["fields"], "  ")

proc enumConverters(t: JsonNode, n, tk: string): string =
  var i = "proc tuckLibInˑ" & n & "(c: int32): " & tk & " =\n  case c\n"
  var o = "proc tuckLibOutˑ" & n & "(v: " & tk & "): int32 =\n  case v\n"
  for v in t["variants"]:
    let tag = tk & "." & v["name"].getStr
    i.add "  of " & $v["value"].getInt & "'i32: " & tag & "\n"
    o.add "  of " & tag & ": " & $v["value"].getInt & "'i32\n"
  i.add "  else: tuckLibPanic(\"" & t["cName"].getStr & "\", \"no variant \" & $c)\n"
  i & o & "proc tuckLibReleaseˑ" & n & "(c: var int32) = discard\n"

proc sumConverters(t: JsonNode, n, c, tk: string): string =
  let kind = tk & "Kind"
  var i = "proc tuckLibInˑ" & n & "(c: " & c & "): " & tk & " =\n  case c.tag\n"
  var o = "proc tuckLibOutˑ" & n & "(v: " & tk & "): " & c & " =\n  case v.kind\n"
  var r = "proc tuckLibReleaseˑ" & n & "(c: var " & c & ") =\n  case c.tag\n"
  for x, v in t["variants"].getElems:
    let vn = v["name"].getStr
    let tag = $v["value"].getInt & "'i32"
    i.add "  of " & tag & ": " & tk & "(kind: " & kind & "." & vn
    o.add "  of " & kind & "." & vn & ":\n    result.tag = " & tag & "\n"
    if v["hasFields"].getBool:
      let slot = "c.payload.v" & $x
      let field = sumPayloadField(vn)
      i.add ", " & field & ": " & sumPayloadType(tk, vn) & "(" &
        fieldsIn(slot, v["fields"]) & ")"
      o.add "    result.payload.v" & $x & " = tuckLibˑ" & n & "_" & vn & "(" &
        fieldsOut("v." & field, v["fields"]) & ")\n"
      let rel = fieldsRelease(slot, v["fields"], "    ")
      if rel != "": r.add "  of " & tag & ":\n" & rel
    i.add ")\n"
  i.add "  else: tuckLibPanic(\"" & t["cName"].getStr & "\", \"no variant \" & $c.tag)\n"
  r.add "  else: discard\n"
  i & o & r

proc listConverters(t: JsonNode, n, c, tk: string): string =
  let e = t["of"]
  let rel = releaseOf("c.data[i]", e)
  "proc tuckLibInˑ" & n & "(c: " & c & "): " & tk & " =\n" &
    "  result = newSeq[" & tuckType(e) & "](int(c.len))\n" &
    "  for i in 0 ..< int(c.len): result[i] = " & inExpr("c.data[i]", e) & "\n" &
  "proc tuckLibOutˑ" & n & "(v: " & tk & "): " & c & " =\n" &
    "  result.len = int64(v.len)\n  result.data = cast[ptr UncheckedArray[" &
    cSideType(e) & "]](tuckLibMalloc(csize_t(max(v.len, 1) * sizeof(" &
    cSideType(e) & "))))\n" &
    "  for i in 0 ..< v.len: result.data[i] = " & outExpr("v[i]", e) & "\n" &
  "proc tuckLibReleaseˑ" & n & "(c: var " & c & ") =\n" &
    (if rel != "": "  for i in 0 ..< int(c.len): " & rel & "\n" else: "") &
    "  tuckLibCFree(c.data)\n"

proc converters(t: JsonNode): string =
  ## One `types` entry's converters and its exported release function.
  let n = t["name"].getStr
  let c = cSideType(t)
  let tk = tuckType(t)
  result = case t["kind"].getStr
    of "record": recordConverters(t, n, c, tk)
    of "enum": enumConverters(t, n, tk)
    of "sum": sumConverters(t, n, c, tk)
    else: listConverters(t, n, c, tk)
  let rel = t["release"].getStr
  result.add "proc " & rel & "*(p: ptr " & c & ") {.exportc: \"" & rel &
    "\", dynlib, cdecl.} =\n  if p != nil: tuckLibReleaseˑ" & n & "(p[])\n\n"

proc typesSection(report: JsonNode): string =
  ## The mirrors, then the converters, of every `types` entry, in order.
  for t in report["types"]: result.add mirrorType(t)
  for t in report["types"]: result.add converters(t)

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
    args.add argIn(n, p["type"], p{"owned"}.getBool, pre, post)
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

proc tuckLibStrCopy(s: string): TuckStr =
  let p = cast[ptr UncheckedArray[char]](tuckLibMalloc(csize_t(s.len + 1)))
  if s.len > 0: copyMem(p, unsafeAddr s[0], s.len)
  p[s.len] = '\0'
  TuckStr(data: p, len: int64(s.len))

proc tuckLibBytesCopy(s: seq[uint8]): TuckBytes =
  let p = cast[ptr UncheckedArray[uint8]](tuckLibMalloc(csize_t(max(s.len, 1))))
  if s.len > 0: copyMem(p, unsafeAddr s[0], s.len)
  TuckBytes(data: p, len: int64(s.len))

template tuckLibGive(conv: untyped, v: typed): untyped =
  ## `conv(v)`, a C value, after which the Tuck value `v` is dropped.
  block:
    let tuckG = conv(v)
    tuckDrop(v)
    tuckG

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

proc hostResult(call: string, res: JsonNode): string =
  ## The body after the slot check: the call, and its result as Tuck's.
  case res["kind"].getStr
  of "void", "bool": "  " & call & "\n"
  of "str", "bytes":
    let conv = if res["kind"].getStr == "str": "tuckLibStrIn" else: "tuckLibBytesIn"
    "  let tuckR = " & call & "\n  result = " & conv &
      "(tuckR)\n  tuckLibCFree(tuckR.data)\n"
  else: "  " & nimType(res["spelled"].getStr) & "(" & call & ")\n"

proc hostProc(i: JsonNode, install: string): string =
  ## One host import: the Nim proc the Tuck call site names, over its slot.
  let n = i["name"].getStr
  let res = i["result"]
  var params, args: seq[string]
  for p in i["params"]:
    let pn = p["name"].getStr
    params.add pn & ": " & nimType(p["type"]["spelled"].getStr)
    args.add hostArg(pn, p["type"])
  let ret = if res["kind"].getStr == "void": "" else: ": " & nimType(res["spelled"].getStr)
  "proc " & n & "(" & params.join(", ") & ")" & ret & " =\n" &
    "  if tuckLibHost." & n & " == nil:\n" &
    "    tuckLibPanic(\"" & n & "\", \"called before the app installed it (" &
    install & ")\")\n" &
    hostResult("tuckLibHost." & n & "(" & args.join(", ") & ")", res) & "\n"

proc hostSection(report: JsonNode): string =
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
    if i["provider"].getStr == "host": result.add hostProc(i, install)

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
  result.add "\n" & typesSection(report)
  result.add "\nproc " & freeSym & "*(p: pointer) {.exportc: \"" & freeSym &
             "\", dynlib, cdecl.} =\n  tuckLibCFree(p)\n\n"
  for e in report["exports"]:
    result.add exportWrapper(e, mangledOf(e["name"].getStr))
  result.add hostSection(report)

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
