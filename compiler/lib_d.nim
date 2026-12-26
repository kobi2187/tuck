# compiler/lib_d.nim — `tuck build --lib --dlang` (docs/android/DESIGN.md
# step 9): the C interface of compiler/lib_target.nim, for the D backend.
#
# The same report and ABI (DESIGN.md §4a); appended to the entry module, as
# the Nim one is:
#
#   - one `extern(C) export` function per export, converting at the boundary
#     exactly as lib_target does (copied in, dropped after; copied out into a
#     malloc'd block). A D exception nobody handled prints and aborts: it
#     cannot cross a C frame;
#   - `tuck_<m>_init` starts druntime once (`rt_init`: the module
#     constructors, among them tuck_rt's, which turns the collector off and
#     sets up the arena), and `tuck_<m>_free`;
#   - the TuckHost table, `tuck_<m>_install`, and one function per host
#     import under the bare name the Tuck call site uses (the emitter gives
#     those no runtime forwarder: codegen_common.libHostImports).
#
# A thread druntime did not start may call in (a JVM thread, Android's
# Dispatchers.IO): the runtime keeps no per-thread constructor, and with the
# collector off nothing scans its stack, so it is not attached.
import std/[json, sequtils, strutils]

proc dType(spelled: string): string =
  ## The D type the D backend emits for a boundary type Tuck spells so.
  case spelled
  of "int", "i64": "long"
  of "i8": "byte"
  of "i16": "short"
  of "i32": "int"
  of "u8": "ubyte"
  of "u16": "ushort"
  of "u32": "uint"
  of "u64": "ulong"
  of "f32": "float"
  of "f64": "double"
  of "bool": "bool"
  of "str": "string"
  of "Seq[u8]": "ubyte[]"
  else: spelled

proc cSide(t: JsonNode): string =
  ## The D spelling of the type the C caller sees.
  case t["kind"].getStr
  of "int":
    let s = case t["bits"].getInt
            of 8: "byte"
            of 16: "short"
            of 32: "int"
            else: "long"
    if t["signed"].getBool: s else: "u" & s
  of "float": (if t["bits"].getInt == 32: "float" else: "double")
  of "bool": "bool"
  of "str": "TuckStr"
  of "bytes": "TuckBytes"
  else: "void"

proc argIn(name: string, t: JsonNode, pre, post: var string): string =
  case t["kind"].getStr
  of "str", "bytes":
    let local = "tuckArg_" & name
    let conv = if t["kind"].getStr == "str": "tuckLibStrIn" else: "tuckLibBytesIn"
    pre.add "        auto " & local & " = " & conv & "(" & name & ");\n"
    post.add "        rt.tuckDrop(" & local & ");\n"
    local
  of "bool": name
  else: "cast(" & dType(t["spelled"].getStr) & ") " & name

proc valueOut(expr: string, t: JsonNode): string =
  case t["kind"].getStr
  of "str": "tuckLibStrOut(" & expr & ")"
  of "bytes": "tuckLibBytesOut(" & expr & ")"
  of "bool": expr
  else: "cast(" & cSide(t) & ") " & expr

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
    params.add cSide(p["type"]) & " " & n
    args.add argIn(n, p["type"], pre, post)
  if fails and not void: params.add cSide(res) & "* tuckOut"
  let ret = if fails: "int" elif void: "void" else: cSide(res)
  let call = mangled & "(" & args.join(", ") & ")"
  result = "extern(C) export " & ret & " " & sym & "(" & params.join(", ") &
    ") {\n" &
    (if gated: "    rt.tuckLibEnter();\n    scope(exit) rt.tuckLibLeave();\n" else: "") & "    try {\n" & pre
  if fails:
    result.add "        auto tuckR = " & call & ";\n" & post &
      "        if (tuckR.status != rt.TuckStatus.Ok)\n" &
      "            return tuckR.err == 0 ? -1 : cast(int) tuckR.err;\n"
    if not void: result.add "        *tuckOut = " & valueOut("tuckR.value", res) & ";\n"
    result.add "        return 0;\n"
  elif void:
    result.add "        " & call & ";\n" & post
  else:
    result.add "        auto tuckR = " & call & ";\n" & post &
      "        return " & valueOut("tuckR", res) & ";\n"
  result.add "    } catch (Throwable tuckErr) {\n        tuckLibPanic(\"" & sym &
    "\", tuckErr.msg);\n    }\n}\n\n"

const Prelude = """

// --- C interface (tuck build --lib --dlang, compiler/lib_d.nim) -----------
extern(C) struct TuckStr { const(char)* data; long len; }
extern(C) struct TuckBytes { const(ubyte)* data; long len; }

private noreturn tuckLibPanic(const(char)[] fn, const(char)[] msg) nothrow {
    // Nim's words, and logcat on Android (tuck_say.d), where stderr goes nowhere.
    import tuck_say : tuckSay;
    import core.stdc.stdlib : abort;
    try tuckSay("tuck: unhandled error in ", fn, ": ", msg);
    catch (Exception) {}
    abort();
}

private string tuckLibStrIn(TuckStr s) {
    if (s.len == 0) return "";
    return s.data[0 .. cast(size_t) s.len].idup;
}

private ubyte[] tuckLibBytesIn(TuckBytes s) {
    if (s.len == 0) return null;
    return s.data[0 .. cast(size_t) s.len].dup;
}

private TuckStr tuckLibStrOut(string s) {
    import core.stdc.stdlib : malloc;
    auto p = cast(char*) malloc(s.length + 1);
    p[0 .. s.length] = s[];
    p[s.length] = 0;
    auto r = TuckStr(p, cast(long) s.length);
    rt.tuckDrop(s);
    return r;
}

private TuckBytes tuckLibBytesOut(ubyte[] s) {
    import core.stdc.stdlib : malloc;
    auto p = cast(ubyte*) malloc(s.length > 0 ? s.length : 1);
    p[0 .. s.length] = s[];
    auto r = TuckBytes(p, cast(long) s.length);
    rt.tuckDrop(s);
    return r;
}

private TuckStr tuckLibStrView(string s) { return TuckStr(s.ptr, cast(long) s.length); }
private TuckBytes tuckLibBytesView(ubyte[] s) { return TuckBytes(s.ptr, cast(long) s.length); }

private __gshared bool tuckLibStarted;

"""

proc hostArg(name: string, t: JsonNode): string =
  case t["kind"].getStr
  of "str": "tuckLibStrView(" & name & ")"
  of "bytes": "tuckLibBytesView(" & name & ")"
  of "bool": name
  else: "cast(" & cSide(t) & ") " & name

proc hostResult(call: string, res: JsonNode, gated: bool): string =
  ## The call, outside the library's gate, and its result as Tuck's.
  const Freed = "    import core.stdc.stdlib : free;\n    scope(exit) free(cast(void*) tuckR.data);\n"
  let leave = if gated: "    rt.tuckLibLeave();\n" else: ""
  let back = if gated: "    rt.tuckLibEnter();\n" else: ""
  if res["kind"].getStr == "void": return leave & "    " & call & ";\n" & back
  leave & "    auto tuckR = " & call & ";\n" & back &
    (case res["kind"].getStr
     of "bool": "    return tuckR;\n"
     of "str": Freed & "    return tuckLibStrIn(tuckR);\n"
     of "bytes": Freed & "    return tuckLibBytesIn(tuckR);\n"
     else: "    return cast(" & dType(res["spelled"].getStr) & ") tuckR;\n")

proc hostHop(called: string, i: JsonNode): string =
  ## The body of a host import in a gated library, as in lib_target.nim: the
  ## library's thread makes the call for an actor with a thread of its own.
  let res = i["result"]
  let void = res["kind"].getStr == "void"
  var names, fields: seq[string]
  for p in i["params"]:
    let n = p["name"].getStr
    names.add n
    fields.add dType(p["type"]["spelled"].getStr) & " p_" & n & "; "
  if not void: fields.add dType(res["spelled"].getStr) & " back; "
  "    if (rt.tuckOnActor) {\n" &
    "        static struct Env { " & fields.join("") & "}\n" &
    "        auto env = Env(" & names.join(", ") & ");\n" &
    "        rt.tuckCallApp(function(void* at) {\n            auto e = cast(Env*) at;\n" &
    "            " & (if void: "" else: "e.back = ") & called & "(" &
    names.mapIt("e.p_" & it).join(", ") & ");\n        }, &env);\n" &
    "        return" & (if void: "" else: " env.back") & ";\n    }\n" &
    "    " & (if void: "" else: "return ") & called & "(" & names.join(", ") & ");\n"

proc hostFn(i: JsonNode, install: string, gated: bool): string =
  let n = i["name"].getStr
  let res = i["result"]
  var params, args: seq[string]
  for p in i["params"]:
    let pn = p["name"].getStr
    params.add dType(p["type"]["spelled"].getStr) & " " & pn
    args.add hostArg(pn, p["type"])
  let ret = if res["kind"].getStr == "void": "void" else: dType(res["spelled"].getStr)
  let sig = "(" & params.join(", ") & ") {\n"
  let called = "tuckHost_" & n
  (if gated: "private " & ret & " " & called else: ret & " " & n) & sig &
    "    if (tuckLibHost." & n & " is null)\n        tuckLibPanic(\"" & n &
    "\", \"called before the app installed it (" & install & ")\");\n" &
    hostResult("tuckLibHost." & n & "(" & args.join(", ") & ")", res, gated) & "}\n\n" &
    (if gated: ret & " " & n & sig & hostHop(called, i) & "}\n\n" else: "")

proc hostSection(report: JsonNode, gated: bool): string =
  let install = report["lifecycle"]{"install"}.getStr
  if install == "": return ""
  result = "extern(C) struct tuckLibHostTable {\n"
  for i in report["imports"]:
    if i["provider"].getStr != "host": continue
    var ps: seq[string]
    for p in i["params"]: ps.add cSide(p["type"]) & " " & p["name"].getStr
    result.add "    " & cSide(i["result"]) & " function(" & ps.join(", ") & ") " &
      i["name"].getStr & ";\n"
  result.add "}\nprivate __gshared tuckLibHostTable tuckLibHost;\n\n" &
    "extern(C) export void " & install & "(const(tuckLibHostTable)* h) {\n" &
    "    tuckLibHost = *h;\n}\n\n"
  for i in report["imports"]:
    if i["provider"].getStr == "host": result.add hostFn(i, install, gated)

proc libDEntry*(report: JsonNode, mangledOf: proc (name: string): string,
                gated: bool): string =
  ## The D appended to the entry module for a `--lib --dlang` build. `gated`:
  ## the library has tasks or actors (tuckrt_d/tuck_coro.d, at its end).
  let m = report["module"].getStr
  let initSym = report["lifecycle"]["init"].getStr
  result = Prelude &
    "extern(C) export void " & initSym & "() {\n" &
    "    import core.runtime : rt_init;\n" &
    "    if (tuckLibStarted) return;\n" &
    "    if (!rt_init()) tuckLibPanic(\"" & initSym & "\", \"druntime did not start\");\n" &
    "    tuckLibStarted = true;\n" &
    (if gated: "    rt.tuckLibEnter();\n" else: "") & "    tuckLibBegin();\n" &
    (if gated: "    rt.tuckLibStart();\n    rt.tuckLibLeave();\n" else: "") & "}\n\n" &
    "extern(C) export void tuck_" & m & "_free(void* p) {\n" &
    "    import core.stdc.stdlib : free;\n    free(p);\n}\n\n"
  for e in report["exports"]:
    result.add exportWrapper(e, mangledOf(e["name"].getStr), gated)
  result.add hostSection(report, gated)
