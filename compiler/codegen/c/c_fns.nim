# compiler/codegen/c/c_fns.nim
#
# Bodies: a fn's, its borrowing wrapper's when it has a moved twin, a stub's,
# a validator's, the error handler's. Each is written once, from the queue.
import std/[sets, strutils, tables]
import ../../[ast, ast_query, codegen_common, resolution, twin_shape]
import ./c_expr, ./c_externs

proc start(ctx: var CCodegenCtx, j: Job) =
  ## A clean slate for one body.
  ctx.enter(j.fn.home)
  ctx.subst = j.subst
  ctx.providers = j.providers
  ctx.buf = ""
  ctx.indent = 1
  ctx.scopes = @[Scope()]
  ctx.forgetAll()
  ctx.refs.clear()
  ctx.matchNarrowed.clear()
  ctx.currentParams = @[]
  ctx.retType = nil
  ctx.retAbsent = false

proc setReturn(ctx: var CCodegenCtx, t: Type) =
  let c = ctx.canon(t)
  ctx.retType = if c.isVoid: nil else: c
  ctx.retAbsent = absentCapable(t)

proc write(ctx: var CCodegenCtx, signature: string) =
  ctx.prog.bodies.add "static " & signature & " {\n" & ctx.buf & "}\n\n"

proc genWrapper(ctx: var CCodegenCtx, j: Job) =
  ## The borrowing entry of a fn with a moved twin: what the body owns is
  ## copied whole, and the body consumes the copies.
  let d = j.fn.d
  for p in d.fnParams:
    if p.name in d.ownedParams:
      let s = ctx.shapeOf(p.typ)
      ctx.line(cName(p.name) & " = " & ctx.copyText(s, cName(p.name)) & ";")
  var args: seq[string]
  for p in d.fnParams:
    args.add (if p.name in d.refParams: "&" else: "") & cName(p.name)
  let twin = ctx.requestFn(j.fn, j.subst, j.providers, twin = true)
  ctx.line((if ctx.retType == nil: "" else: "return ") & twin & "(" & args.join(", ") & ");")

proc genStub(ctx: var CCodegenCtx, d: Decl) =
  ## A pending fn names itself, then does what the error policy says.
  let plan = d.pendingPlan
  ctx.line("tk_pending(" & strLit(d.writtenName) & ", " & $(plan in {ppRoute, ppRouteStop}) &
           ", " & $(plan in {ppStop, ppRouteStop}) & ");")
  if ctx.retType == nil: return
  let s = ctx.shapeOf(ctx.retType)
  case stubGives(d)
  of sgNothing: discard
  of sgMadeUp: ctx.line("return " & s.zero & ";")
  of sgError:
    ctx.line("return (" & s.c & "){.status = TK_ERR, .err = " & errCodeText(PendingErrName) & "};")
  of sgAbsent: ctx.line("return (" & s.c & "){.status = TK_ABSENT};")

proc genDepth(ctx: var CCodegenCtx, j: Job) =
  ## `[depth: N]`: how deep this fn may be entered.
  let d = j.fn.d
  if d.fnDepth <= 0: return
  let v = "depthˑ" & j.cname
  ctx.prog.protos.add "static int " & v & ";\n"
  ctx.line(v & "++;")
  ctx.line("if (" & v & " > " & $d.fnDepth & ") tk_depth_exceeded(" &
           cString(depthDisplayName(d)) & ", " & $d.fnDepth & ");")
  ctx.owe(Owed(line: v & "--;"))

proc genBody(ctx: var CCodegenCtx, j: Job) =
  let d = j.fn.d
  ctx.genDepth(j)
  ctx.genCBlock(d.fnBody)
  if endsLeaving(d.fnBody): return
  let owed = ctx.scopes
  ctx.payDownTo(0)
  ctx.scopes = owed
  # A tail the checker proved unreachable, which C cannot see.
  if ctx.retType != nil: ctx.line("return " & ctx.shapeOf(ctx.retType).zero & ";")

proc genCFn(ctx: var CCodegenCtx, j: Job) =
  ctx.start(j)
  let d = j.fn.d
  if d.isMemo: cUnsupported("`fn memo` (" & depthDisplayName(d) & ")")
  ctx.setReturn(d.fnReturnType)
  let wraps = not j.moved and ctx.movedParamOf(j.fn) != ""
  ctx.currentParams = paramFields(d)
  for p in d.fnParams:
    ctx.define(p.name, ctx.canon(p.typ))
    if (j.fn.refSelf and p.name == "self") or (not wraps and p.name in d.refParams):
      ctx.refs.incl p.name
  if d.isPending: ctx.genStub(d)
  elif wraps: ctx.genWrapper(j)
  else: ctx.genBody(j)
  ctx.write(ctx.signature(j.fn, j.cname, not wraps))

proc genValidator(ctx: var CCodegenCtx, j: Job) =
  ## Each invariant tested on `self`; `--no-invariants` leaves an empty fn.
  ctx.start(j)
  ctx.line("#ifndef TUCK_NO_INVARIANTS")
  for m in j.fn.d.typeMembers:
    if m != nil and m.kind == dkExpr:
      let cond = ctx.genCExpr(m.expr)
      ctx.line("if (!" & cond & ") tk_invariant_failed(" & invariantCondLit(m.expr) & ", " &
               invariantTypeLit(j.fn.d.name) & ");")
  ctx.line("#endif")
  ctx.write("void " & j.cname & "(" & ctx.cType(Type(kind: tkNamed, name: j.fn.d.name)) & " self)")

proc genJob*(ctx: var CCodegenCtx, j: Job) =
  ## One owed body.
  case j.kind
  of jkFn: ctx.genCFn(j)
  of jkValidate: ctx.genValidator(j)
  of jkExtern:
    ctx.start(j)
    ctx.genCExtern(j.fn, j.cname)

proc genCErrHandler*(ctx: var CCodegenCtx, d: Decl): bool =
  ## The application's `on unhandled({code, site})`: the runtime's report, then
  ## its own body. Was there one to write?
  if d.errHandler == nil: return false
  ctx.start(Job(fn: FnEntry(home: ctx.prog.entry)))
  ctx.define("code", Type(kind: tkNamed, name: "u32"))
  ctx.define("site", Type(kind: tkNamed, name: "str"))
  ctx.line("tk_report_unhandled(code, site);")
  ctx.genCBlock(d.errHandler.fnBody)
  ctx.payDownTo(0)
  ctx.prog.protos.add "static void " & UnhandledHandlerName & "(uint32_t code, tk_str site);\n"
  ctx.write("void " & UnhandledHandlerName & "(uint32_t code, tk_str site)")
  true

proc genMains*(ctx: var CCodegenCtx, m: Module): string =
  ## The entry module's top-level statements, run before `fn main`.
  ctx.start(Job(fn: FnEntry(home: ctx.prog.entry)))
  for d in m.decls:
    if d != nil and d.kind == dkExpr: ctx.genCStmt(d.expr)
  ctx.payDownTo(0)
  ctx.buf
