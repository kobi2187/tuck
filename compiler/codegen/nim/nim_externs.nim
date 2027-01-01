# compiler/codegen/nim/nim_externs.nim
#
# Foreign code: importc bindings and `mixin` blocks.

import std/[strutils]
import ../../[ast, ast_query, extern_bufs]
from ../../codegen_common import nimParamName
import ./nim_type, ./nim_ctx, ./nim_expr
import ./nim_fns

proc genImportcBinding*(m: Decl): string =
  ## A C-imported fn. [emit: "c_fn"] sets the importc name; else the Tuck name.
  var params: seq[string]
  for prm in m.fnParams:
    params.add(prm.name & ": " & genType(prm.typ))
  let retStr = if m.fnReturnType != nil: genType(m.fnReturnType) else: "void"
  let cName = if m.externEmit != "": m.externEmit else: m.name
  "proc " & m.name & "*(" & params.join(", ") & "): " & retStr &
    " {.importc: \"" & cName & "\", header: \"" & m.externHeader & "\".}\n"

type GuardedCall = object
  ## A guarded fn's wrapper, in pieces: C's own parameters, the lines before
  ## the call, its arguments, and the lines that drop the pages after it.
  rawParams, prelude, args, after: seq[string]

proc guardedBuffer(g: var GuardedCall, m: Decl, p: Param) =
  ## A buffer: its pages mapped before the call, C given their start.
  let role = bufRole(p.typ)
  g.rawParams.add(nimParamName(p.name) & ": ptr uint8")
  let names = ", \"" & m.name & "\", \"" & p.name & "\")"   # for a fault's message
  let fill = if role == "BufRead": "tuckRegionIn(" & nimParamName(p.name) & names
             else: "tuckRegionOut(" & nimParamName(p.name) & names
  g.prelude.add("  let tuckˑgˑ" & p.name & " = " & fill)
  g.args.add("tuckˑgˑ" & p.name & ".start")
  g.after.add("  tuckRegionDrop(tuckˑgˑ" & p.name & ")")

proc guardedOther(g: var GuardedCall, m: Decl, p: Param) =
  ## Any other parameter: passed as it is, or the size of a buffer, by value
  ## or (the length C writes back) by address.
  let owner = m.sizeOwner(p.name)
  let t = genType(p.typ)
  if owner == "":
    g.rawParams.add(nimParamName(p.name) & ": " & t)
    g.args.add(nimParamName(p.name))
  elif m.lengthByAddress and p.name == m.externLength:
    g.rawParams.add(nimParamName(p.name) & ": ptr " & t)
    g.prelude.add("  var tuckˑgˑlength = " & t & "(tuckˑgˑ" & owner & ".size)")
    g.args.add("tuckˑgˑlength.addr")
  else:
    g.rawParams.add(nimParamName(p.name) & ": " & t)
    g.args.add(t & "(tuckˑgˑ" & owner & ".size)")

proc guardedAnswer(m: Decl): string =
  ## What the wrapper does with C's answer: the bytes back when they fit, and
  ## the integer C returned.
  let ret = m.externRawReturn
  if m.externGives != "":
    let length = if m.lengthByAddress: "uint64(tuckˑgˑlength)" else: "uint64(tuckˑgˑanswer)"
    result = "  result." & m.externGives & " = tuckRegionTake(tuckˑgˑ" & m.externGives &
             ", " & length & ")\n"
    if not ret.returnsNothing: result.add "  result.result = tuckˑgˑanswer\n"
  elif not ret.returnsNothing: result = "  result = tuckˑgˑanswer\n"

proc genGuardedNim*(m: Decl): string =
  ## A C fn taking a guarded buffer (extern_bufs): the C symbol bound under a
  ## name of its own, and the fn Tuck calls, which maps each buffer for the
  ## call, passes C the pointers and sizes, takes back the bytes C wrote when
  ## their length fits, and drops the pages.
  let raw = "tuckˑrawˑ" & m.name
  let cName = if m.externEmit != "": m.externEmit else: m.name
  let ret = m.externRawReturn
  let retStr = if ret.returnsNothing: "void" else: genType(ret)
  var g: GuardedCall
  for p in m.externRawParams:
    if bufRole(p.typ) != "": g.guardedBuffer(m, p)
    else: g.guardedOther(m, p)
  result = "proc " & raw & "(" & g.rawParams.join(", ") & "): " & retStr &
           " {.importc: \"" & cName & "\", header: \"" & m.externHeader & "\".}\n"
  var shown: seq[string]
  for p in m.fnParams: shown.add(nimParamName(p.name) & ": " & genType(p.typ))
  let shownRet = if m.fnReturnType.returnsNothing: "void" else: genType(m.fnReturnType)
  result.add "proc " & m.name & "*(" & shown.join(", ") & "): " & shownRet & " =\n"
  result.add g.prelude.join("\n") & "\n"
  let call = raw & "(" & g.args.join(", ") & ")"
  if ret.returnsNothing: result.add "  " & call & "\n"
  else: result.add "  let tuckˑgˑanswer = " & call & "\n"
  result.add m.guardedAnswer
  result.add g.after.join("\n") & "\n"

proc genMixinMember*(ctx: var CodegenCtx, m: Decl): string =
  ## One member of a mixin/extern/pending block.
  if m.kind in {dkType, dkFnSig}:
    # a C struct or callback signature declared in the extern block — genDecl
    # routes them to the importc/header and cdecl forms
    return ctx.genDecl(m) & "\n"
  if m.kind != dkFn: return ""
  if m.isPending: return genPendingStub(m) & "\n"
  if not m.isExtern:
    # interface contract (sig only, no body): nothing to emit — the
    # implementing types provide the code
    if m.fnBody == nil or takesSelf(m): return ""
    # a mixin is a named bucket of functions (spec 5.1) — emit them
    return ctx.genDecl(m) & "\n"
  if m.isGuarded: return genGuardedNim(m)
  if m.externHeader != "": return genImportcBinding(m)
  ""   # rt-implemented: tuck_rt provides it, nothing to emit here

proc genMixinBlock*(ctx: var CodegenCtx, d: Decl): string =
  ## All three kinds carry members and emit per-member. dkPending emits stubs;
  ## dkExtern emits nothing for rt-implemented fns (tuck_rt provides them) and
  ## importc bindings for C-imported ones; a real mixin's fns are materialised
  ## onto the objects that compose it.
  for m in d.mixinMembers:
    result.add(ctx.genMixinMember(m))
