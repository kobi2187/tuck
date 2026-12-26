# compiler/codegen/c/c_lib.nim
#
# `--lib`: the module's C interface (docs/android/DESIGN.md §4a), over the
# same `tuck iface` report and ABI as the other backends' (compiler/lib_target,
# lib_odin, lib_d). What the boundary does is written on lib_target.nim; here
# both sides of it are C.
import std/[json, strutils, tables]
import ../../ast
import ./c_ctx, ./c_types, ./c_helpers, ./c_instances

const LibTypes = """
typedef struct { const char *data; int64_t len; } TuckStr;
typedef struct { const uint8_t *data; int64_t len; } TuckBytes;
"""

const LibHelpers = """
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef TK_ENTER                   /* no tasks and no actors: nothing to guard */
#define TK_ENTER() ((void)0)
#define TK_LEAVE() ((void)0)
#define tk_to_app(run, env) run(env)
#endif
#if defined(__GNUC__) || defined(__clang__)
#define TK_EXPORT __attribute__((visibility("default")))
#else
#define TK_EXPORT
#endif
static inline tk_str tk_lib_text(TuckStr s) { return s.len > 0 ? tk_from_bytes((tk_seq){(void *)s.data, s.len, 0}) : (tk_str){0}; }
static inline tk_seq tk_lib_bytes(TuckBytes b) { return b.len > 0 ? tk_seq_of(b.data, b.len, 1) : (tk_seq){0}; }
static inline void *tk_lib_block(const void *p, int64_t n) {
  char *r = malloc((size_t)n + 1);
  if (!r) abort();
  if (n > 0) memcpy(r, p, (size_t)n);
  r[n] = 0;
  return r;
}
static inline TuckStr tk_lib_text_out(tk_str s) {
  TuckStr r = {tk_lib_block(s.p, s.len), s.len};
  tk_str_drop(&s);
  return r;
}
static inline TuckBytes tk_lib_bytes_out(tk_seq b) {
  TuckBytes r = {tk_lib_block(b.p, b.len), b.len};
  tk_seq_free(&b);
  return r;
}
static inline void tk_lib_empty(const char *fn, const char *install) {
  tk_say("tuck: unhandled error in "); tk_say(fn);
  tk_say(": called before the app installed it ("); tk_say(install); tk_say(")"); tk_said();
  abort();
}
"""

proc side(t: JsonNode): string = t["kind"].getStr

proc sideType(t: JsonNode): string =
  ## The type the C caller sees.
  case t.side
  of "int": (if t["signed"].getBool: "int" else: "uint") & $t["bits"].getInt & "_t"
  of "float": (if t["bits"].getInt == 32: "float" else: "double")
  of "bool": "bool"
  of "str": "TuckStr"
  of "bytes": "TuckBytes"
  else: "void"

proc fromC(t: JsonNode, text: string): string =
  ## A value of the C side as Tuck's own; what is not a number is copied.
  case t.side
  of "str": "tk_lib_text(" & text & ")"
  of "bytes": "tk_lib_bytes(" & text & ")"
  else: text

proc toC(t: JsonNode, text: string): string =
  ## A value Tuck gives away.
  case t.side
  of "str": "tk_lib_text_out(" & text & ")"
  of "bytes": "tk_lib_bytes_out(" & text & ")"
  else: text

proc lentToC(t: JsonNode, text: string): string =
  ## A value the host reads during the call.
  case t.side
  of "str": "(TuckStr){" & text & ".p, " & text & ".len}"
  of "bytes": "(TuckBytes){" & text & ".p, " & text & ".len}"
  else: text

proc paramList(params: seq[string]): string =
  if params.len == 0: "(void)" else: "(" & params.join(", ") & ")"

# --- what the app supplies ----------------------------------------------------------

proc hostImport*(ctx: CCodegenCtx, name: string): JsonNode =
  ## The report's entry of a fn the app supplies, or nil.
  if ctx.prog.lib == nil: return nil
  for i in ctx.prog.lib["imports"]:
    if i["provider"].getStr == "host" and i["name"].getStr == name: return i

proc hostBody*(ctx: CCodegenCtx, i: JsonNode, ps: seq[string]): string =
  ## A host fn's body: its slot, called with what Tuck lends it.
  let name = i["name"].getStr
  var args: seq[string]
  for k, p in i["params"].getElems: args.add lentToC(p["type"], ps[k])
  result = "  if (!tk_host." & name & ") tk_lib_empty(\"" & name & "\", \"" &
           ctx.prog.lib["lifecycle"]["install"].getStr & "\");\n"
  result.add "  tk_to_" & name & " tk_e = {" & (if args.len == 0: "0" else: args.join(", ")) & "};\n" &
    "  tk_to_app(tk_call_" & name & ", &tk_e);\n"
  let res = i["result"]
  case res.side
  of "void": discard
  of "str", "bytes":
    # The block is the app's malloc, freed here once copied.
    let own = if res.side == "str": "tk_str" else: "tk_seq"
    result.add "  " & own & " tk_r = " & fromC(res, "tk_e.r") &
      ";\n  free((void *)tk_e.r.data);\n  return tk_r;\n"
  else: result.add "  return tk_e.r;\n"

proc hostCall(i: JsonNode): string =
  ## The call of a host fn, as one that another thread can make: the arguments
  ## and the result in a record.
  let name = i["name"].getStr
  let void = i["result"].side == "void"
  var fields, args: seq[string]
  for k, p in i["params"].getElems:
    fields.add sideType(p["type"]) & " p" & $k & ";"
    args.add "e->p" & $k
  if fields.len == 0: fields.add "int nothing;"
  if not void: fields.add sideType(i["result"]) & " r;"
  "typedef struct { " & fields.join(" ") & " } tk_to_" & name & ";\n" &
    "static void tk_call_" & name & "(void *at) {\n  tk_to_" & name & " *e = at;\n  " &
    (if args.len == 0: "(void)e;\n  " else: "") & (if void: "" else: "e->r = ") &
    "tk_host." & name & "(" & args.join(", ") & ");\n}\n"

proc hostTable(report: JsonNode): string =
  ## `tuck_<m>_Host` as the header has it, and `tuck_<m>_install`.
  let install = report["lifecycle"]{"install"}.getStr
  if install == "": return ""
  result = "typedef struct {\n"
  for i in report["imports"]:
    if i["provider"].getStr != "host": continue
    var ps: seq[string]
    for p in i["params"]: ps.add sideType(p["type"])
    result.add "  " & sideType(i["result"]) & " (*" & i["name"].getStr & ")" & paramList(ps) & ";\n"
  result.add "} tk_host_table;\nstatic tk_host_table tk_host;\n" &
    "TK_EXPORT void " & install & "(const tk_host_table *host) { tk_host = *host; }\n"
  for i in report["imports"]:
    if i["provider"].getStr == "host": result.add hostCall(i)

# --- what the library gives -----------------------------------------------------------

type Wrapper = object
  ## One export's C function, as it is put together.
  params, args, before, after: seq[string]

proc addParam(ctx: var CCodegenCtx, w: var Wrapper, f: FnEntry, p: JsonNode, twin: bool) =
  let name = p["name"].getStr
  let t = p["type"]
  w.params.add sideType(t) & " " & cName(name)
  var value = cName(name)
  if t.side in ["str", "bytes"]:
    let own = if t.side == "str": "tk_str" else: "tk_seq"
    value = "tk_in_" & name
    w.before.add own & " " & value & " = " & fromC(t, cName(name)) & ";"
    if not (twin and name in f.d.ownedParams):
      w.after.add (if t.side == "str": "tk_str_drop(&" else: "tk_seq_free(&") & value & ");"
  w.args.add (if twin and name in f.d.refParams: "&" else: "") & value

proc exportWrapper(ctx: var CCodegenCtx, e: JsonNode, f: FnEntry): string =
  let res = e["result"]
  let fails = e["fails"].getBool
  let void = res.side == "void"
  let twin = ctx.movedParamOf(f) != ""
  var w: Wrapper
  for p in e["params"]: ctx.addParam(w, f, p, twin)
  if fails and not void: w.params.add sideType(res) & " *tk_out"
  let call = ctx.requestFn(f, initTable[string, Type](), twin = twin) & "(" & w.args.join(", ") & ")"
  var lines = @["TK_ENTER();"] & w.before
  if void and not fails: lines.add call & ";"
  else:
    ctx.inModule(f.home, initTable[string, Type]()):
      lines.add ctx.shapeOf(f.d.fnReturnType).c & " tk_r = " & call & ";"
  lines.add w.after
  if fails:
    lines.add "TK_LEAVE();"
    lines.add "if (tk_r.status != TK_OK) return tk_r.err == 0 ? -1 : (int32_t)tk_r.err;"
    if not void: lines.add "*tk_out = " & toC(res, "tk_r.value") & ";"
    lines.add "return 0;"
  else:
    lines.add "TK_LEAVE();"
    if not void: lines.add "return " & toC(res, "tk_r") & ";"
  "TK_EXPORT " & (if fails: "int32_t" else: sideType(res)) & " " & e["symbol"].getStr &
    paramList(w.params) & " {\n  " & lines.join("\n  ") & "\n}\n"

proc startLib*(ctx: var CCodegenCtx) =
  ## The boundary's types, ahead of everything that uses them.
  if ctx.prog.lib != nil:
    ctx.prog.types.add LibTypes & LibHelpers & hostTable(ctx.prog.lib)

proc genCLib*(ctx: var CCodegenCtx, mangledOf: proc (name: string): string): string =
  ## Every export's wrapper, and `tuck_<m>_free`.
  let report = ctx.prog.lib
  if report == nil: return ""
  result = "TK_EXPORT void tuck_" & report["module"].getStr & "_free(void *p) { free(p); }\n"
  for e in report["exports"]:
    result.add ctx.exportWrapper(e, ctx.lookupFn(mangledOf(e["name"].getStr)))

proc genLibInit*(ctx: CCodegenCtx, start: string): string =
  ## `tuck_<m>_init`: what a hosted `main` runs first, once; then the thread
  ## that runs the tasks and the actors between calls.
  "TK_EXPORT void " & ctx.prog.lib["lifecycle"]["init"].getStr & "(void) {\n" &
    "  static bool started;\n  if (started) return;\n  started = true;\n  TK_ENTER();\n" & start &
    (if ctx.prog.usesTask: "  tk_lib_start();\n" else: "") & "  TK_LEAVE();\n}\n"
