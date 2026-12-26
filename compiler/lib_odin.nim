# compiler/lib_odin.nim — `tuck build --lib --odin` (docs/android/DESIGN.md
# step 9): the C interface of compiler/lib_target.nim, for the Odin backend.
#
# The same report, the same ABI (DESIGN.md §4a), so the generated C header
# and the Kotlin bindings are unchanged. The difference is only how Odin
# meets it: the entry file is emitted as usual and this writes a second file
# of the same package, `<m>_lib.odin`, holding
#
#   - one `@(export) proc "c"` per export. A C caller brings no Odin
#     `context`, so each sets one up first: the runtime's default context
#     with the allocator the emitted `main` installs (rt.tuckTrackAllocator,
#     the arena), so a value the wrapper converts is freed by the allocator
#     the Tuck code uses;
#   - `tuck_<m>_init` (the runtime itself starts with the library, from
#     `.init_array`: Odin's shared-library startup) and `tuck_<m>_free`;
#   - the TuckHost table, `tuck_<m>_install`, and one proc per host import
#     under the bare name the Tuck call site uses (the emitter gives those
#     no runtime forwarder: codegen_common.libHostImports).
#
# The package is built with `-build-mode:shared`; the emitted `main` stays,
# an ordinary proc nobody calls.
import std/[json, sequtils, strutils]

proc odinType(spelled: string): string =
  ## The Odin type the Odin backend emits for a boundary type Tuck spells so.
  case spelled
  of "int", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64",
     "f32", "f64", "bool": spelled
  of "str": "string"
  of "Seq[u8]": "[dynamic]u8"
  else: spelled

proc cSide(t: JsonNode): string =
  ## The Odin spelling of the type the C caller sees.
  case t["kind"].getStr
  of "int": (if t["signed"].getBool: "i" else: "u") & $t["bits"].getInt
  of "float": "f" & $t["bits"].getInt
  of "bool": "bool"
  of "str": "TuckStr"
  of "bytes": "TuckBytes"
  else: ""

proc argIn(name: string, t: JsonNode, pre, post: var string): string =
  ## The Tuck argument for C parameter `name`; conversions that allocate go
  ## in `pre` and their drops in `post`.
  case t["kind"].getStr
  of "str", "bytes":
    let local = "tuckArg_" & name
    let conv = if t["kind"].getStr == "str": "tuckLibStrIn" else: "tuckLibBytesIn"
    pre.add "\t" & local & " := " & conv & "(" & name & ")\n"
    post.add "\trt.tuckDrop(" & local & ")\n"
    local
  of "bool": name
  else: odinType(t["spelled"].getStr) & "(" & name & ")"

proc valueOut(expr: string, t: JsonNode): string =
  case t["kind"].getStr
  of "str": "tuckLibStrOut(" & expr & ")"
  of "bytes": "tuckLibBytesOut(" & expr & ")"
  of "bool": expr
  else: cSide(t) & "(" & expr & ")"

proc exportWrapper(e: JsonNode, mangled: string, gated: bool): string =
  ## One export's C function; `gated` as in compiler/lib_target.nim.
  let sym = e["symbol"].getStr
  let res = e["result"]
  let fails = e["fails"].getBool
  let void = res["kind"].getStr == "void"
  var params, args: seq[string]
  var pre, post = ""
  for p in e["params"]:
    let n = p["name"].getStr
    params.add n & ": " & cSide(p["type"])
    args.add argIn(n, p["type"], pre, post)
  if fails and not void: params.add "tuckOut: ^" & cSide(res)
  let ret = if fails: " -> i32" elif void: "" else: " -> " & cSide(res)
  let call = mangled & "(" & args.join(", ") & ")"
  result = "@(export, link_name=\"" & sym & "\")\n" & sym & " :: proc \"c\" (" &
    params.join(", ") & ")" & ret & " {\n\tcontext = tuckLibContext()\n" &
    (if gated: "\trt.tuckLibEnter()\n\tdefer rt.tuckLibLeave()\n" else: "") & pre
  if fails:
    result.add "\ttuckR := " & call & "\n" & post &
      "\tif tuckR.status != .Ok {\n\t\treturn -1 if tuckR.err == 0 else i32(tuckR.err)\n\t}\n"
    if not void: result.add "\ttuckOut^ = " & valueOut("tuckR.value", res) & "\n"
    result.add "\treturn 0\n"
  elif void:
    result.add "\t" & call & "\n" & post
  else:
    result.add "\ttuckR := " & call & "\n" & post &
      "\treturn " & valueOut("tuckR", res) & "\n"
  result.add "}\n\n"

const Prelude = """package main

// The C interface of `tuck build --lib --odin` (compiler/lib_odin.nim).
// Generated; do not edit.

import "base:runtime"
import "core:c/libc"
import rt "./tuckrt"

TuckStr :: struct {
	data: [^]u8,
	len:  i64,
}
TuckBytes :: struct {
	data: [^]u8,
	len:  i64,
}

@(private="file")
tuckLibContext :: proc "contextless" () -> runtime.Context {
	c := runtime.default_context()
	context = c
	c.allocator = rt.tuckTrackAllocator()
	c.assertion_failure_proc = rt.tuckAssertionFailure   // logcat on Android
	return c
}

@(private="file")
tuckLibPanic :: proc(fn, msg: string) -> ! {
	rt.tuckErrln("tuck: unhandled error in ", fn, ": ", msg, sep = "")
	libc.abort()
}

@(private="file")
tuckLibStrIn :: proc(s: TuckStr) -> string {
	if s.len == 0 { return "" }
	b := make([]u8, int(s.len))
	copy(b, s.data[:s.len])
	return string(b)
}

@(private="file")
tuckLibBytesIn :: proc(s: TuckBytes) -> [dynamic]u8 {
	b := make([dynamic]u8, int(s.len))
	if s.len > 0 { copy(b[:], s.data[:s.len]) }
	return b
}

@(private="file")
tuckLibStrOut :: proc(s: string) -> TuckStr {
	p := cast([^]u8)libc.malloc(uint(len(s) + 1))
	if len(s) > 0 { copy(p[:len(s)], s) }
	p[len(s)] = 0
	r := TuckStr{p, i64(len(s))}
	rt.tuckDrop(s)
	return r
}

@(private="file")
tuckLibBytesOut :: proc(s: [dynamic]u8) -> TuckBytes {
	p := cast([^]u8)libc.malloc(uint(max(len(s), 1)))
	if len(s) > 0 { copy(p[:len(s)], s[:]) }
	r := TuckBytes{p, i64(len(s))}
	rt.tuckDrop(s)
	return r
}

@(private="file")
tuckLibStrView :: proc(s: string) -> TuckStr {
	return TuckStr{raw_data(s), i64(len(s))}
}

@(private="file")
tuckLibBytesView :: proc(s: [dynamic]u8) -> TuckBytes {
	return TuckBytes{raw_data(s[:]), i64(len(s))}
}

"""

proc hostArg(name: string, t: JsonNode): string =
  case t["kind"].getStr
  of "str": "tuckLibStrView(" & name & ")"
  of "bytes": "tuckLibBytesView(" & name & ")"
  of "bool": name
  else: cSide(t) & "(" & name & ")"

proc hostResult(call: string, res: JsonNode, gated: bool): string =
  ## The call, outside the library's gate, and its result as Tuck's.
  let leave = if gated: "\trt.tuckLibLeave()\n" else: ""
  let back = if gated: "\trt.tuckLibEnter()\n" else: ""
  if res["kind"].getStr == "void": return leave & "\t" & call & "\n" & back
  leave & "\ttuckR := " & call & "\n" & back &
    (case res["kind"].getStr
     of "bool": "\treturn tuckR\n"
     of "str": "\tdefer libc.free(tuckR.data)\n\treturn tuckLibStrIn(tuckR)\n"
     of "bytes": "\tdefer libc.free(tuckR.data)\n\treturn tuckLibBytesIn(tuckR)\n"
     else: "\treturn " & odinType(res["spelled"].getStr) & "(tuckR)\n")

proc hostHop(called: string, i: JsonNode): string =
  ## The body of a host import in a gated library, as in lib_target.nim: the
  ## library's thread makes the call for an actor with a thread of its own.
  let res = i["result"]
  let void = res["kind"].getStr == "void"
  var names, fields, sent: seq[string]
  for p in i["params"]:
    let n = p["name"].getStr
    names.add n
    fields.add "p_" & n & ": " & odinType(p["type"]["spelled"].getStr)
    sent.add "e.p_" & n
  let inits = names.mapIt("p_" & it & " = " & it).join(", ")
  if not void: fields.add "back: " & odinType(res["spelled"].getStr)
  "\tif rt.onActor {\n" &
    "\t\tEnv :: struct {" & fields.join(", ") & "}\n" &
    "\t\tenv := Env{" & inits & "}\n" &
    "\t\trt.tuckCallApp(proc \"c\" (at: rawptr) {\n" &
    "\t\t\tcontext = tuckLibContext()\n\t\t\te := (^Env)(at)\n" &
    "\t\t\t" & (if void: "" else: "e.back = ") & called & "(" & sent.join(", ") & ")\n" &
    "\t\t}, &env)\n\t\treturn" & (if void: "" else: " env.back") & "\n\t}\n" &
    "\t" & (if void: "" else: "return ") & called & "(" & names.join(", ") & ")\n"

proc hostProc(i: JsonNode, install: string, gated: bool): string =
  let n = i["name"].getStr
  let res = i["result"]
  var params, args: seq[string]
  for p in i["params"]:
    let pn = p["name"].getStr
    params.add pn & ": " & odinType(p["type"]["spelled"].getStr)
    args.add hostArg(pn, p["type"])
  let ret = if res["kind"].getStr == "void": "" else: " -> " & odinType(res["spelled"].getStr)
  let sig = " :: proc(" & params.join(", ") & ")" & ret & " {\n"
  let called = "tuckHost_" & n
  (if gated: "@(private=\"file\")\n" & called else: n) & sig &
    "\tif tuckLibHost." & n & " == nil {\n\t\ttuckLibPanic(\"" & n &
    "\", \"called before the app installed it (" & install & ")\")\n\t}\n" &
    hostResult("tuckLibHost." & n & "(" & args.join(", ") & ")", res, gated) & "}\n\n" &
    (if gated: n & sig & hostHop(called, i) & "}\n\n" else: "")

proc hostSection(report: JsonNode, gated: bool): string =
  let install = report["lifecycle"]{"install"}.getStr
  if install == "": return ""
  result = "tuckLibHostTable :: struct {\n"
  for i in report["imports"]:
    if i["provider"].getStr != "host": continue
    var ps: seq[string]
    for p in i["params"]: ps.add p["name"].getStr & ": " & cSide(p["type"])
    let ret = if i["result"]["kind"].getStr == "void": "" else: " -> " & cSide(i["result"])
    result.add "\t" & i["name"].getStr & ": proc \"c\" (" & ps.join(", ") & ")" & ret & ",\n"
  result.add "}\n\n@(private=\"file\")\ntuckLibHost: tuckLibHostTable\n\n" &
    "@(export, link_name=\"" & install & "\")\n" & install &
    " :: proc \"c\" (h: ^tuckLibHostTable) {\n\ttuckLibHost = h^\n}\n\n"
  for i in report["imports"]:
    if i["provider"].getStr == "host": result.add hostProc(i, install, gated)

proc libOdinFile*(report: JsonNode, mangledOf: proc (name: string): string,
                  gated: bool): string =
  ## `<m>_lib.odin`: the package's C interface. `gated`: the library has tasks
  ## or actors (tuckrt/tuck_lib.odin).
  let m = report["module"].getStr
  let initSym = report["lifecycle"]["init"].getStr
  let freeSym = "tuck_" & m & "_free"
  result = Prelude & "@(private=\"file\")\ntuckLibStarted: bool\n\n" &
    "@(export, link_name=\"" & initSym & "\")\n" & initSym &
    " :: proc \"c\" () {\n\tcontext = tuckLibContext()\n" &
    "\tif tuckLibStarted { return }\n\ttuckLibStarted = true\n" &
    (if gated: "\trt.tuckLibEnter()\n\tdefer rt.tuckLibLeave()\n" else: "") &
    "\ttuckLibBegin()\n" & (if gated: "\trt.tuckLibStart()\n" else: "") & "}\n\n" &
    "@(export, link_name=\"" & freeSym & "\")\n" & freeSym &
    " :: proc \"c\" (p: rawptr) {\n\tlibc.free(p)\n}\n\n"
  for e in report["exports"]:
    result.add exportWrapper(e, mangledOf(e["name"].getStr), gated)
  result.add hostSection(report, gated)
