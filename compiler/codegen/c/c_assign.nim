# compiler/codegen/c/c_assign.nim
#
# Assignment: a name's first one declares it, with the checker's type; the
# overwrite of a value that owns something; appends in place; the moved twin.
import std/[tables, sets, strutils]
import ../../[ast, ast_query, codegen_common, resolution, twin_calls]
import ./c_ctx, ./c_types, ./c_helpers, ./c_instances, ./c_literals, ./c_hardware
from ../../type_layout import floatName

proc declaredShape(ctx: var CCodegenCtx, e: Expr): Shape =
  ## A new local's type: the stated one, else its value's, else its name's.
  if e.declType != nil:
    let t = ctx.canon(e.declType)
    if t.isClosed: return ctx.shapeOf(t)
  for source in [copiedValue(e.assignVal), e.target]:
    let t = ctx.typeAt(source)
    if t != nil: return ctx.shapeOf(t)
  cUnsupported("a declaration of '" & e.target.name & "' whose type the checker did not settle", e)

proc isNewLocal(ctx: CCodegenCtx, e: Expr): bool =
  e.target.kind == exkVar and e.target.name notin ctx.locals and
    not ctx.res.isOwnerField(e.target)

proc genStore(ctx: var CCodegenCtx, e: Expr) =
  ## A value into a place that already is one. With `dropsOld` the old value
  ## goes once the new one exists.
  let s = ctx.shapeFor(e.target)
  let v = ctx.genAs(e.assignVal, s)
  if e.dropsOld and ctx.owns(s):
    let t = ctx.temp(s, v)
    let place = ctx.genCExpr(e.target)
    ctx.line(ctx.dropStmt(s, place))
    ctx.line(place & " = " & t & ";")
  else:
    ctx.line(ctx.genCExpr(e.target) & " = " & v & ";")
  # A field assignment is a mutation somebody can see: checked as `..` is.
  let owner = assignInvariantOwner(ctx.res, e)
  if owner != "" and ctx.hasInvariants(owner):
    ctx.line(ctx.requestValidator(owner) & "(" & ctx.genCExpr(e.target.receiver) & ");")

proc genPeekedStore(ctx: var CCodegenCtx, e: Expr) =
  ## A store to a word another thread reads directly: atomic, as that read is (#424).
  let s = ctx.shapeFor(e.target)
  let place = ctx.genCExpr(e.target)
  let v = ctx.genAs(e.assignVal, s)
  let f = floatName(ctx.res, ctx.module, ctx.res.typeFor(e.target))
  ctx.line((if f == "": "tk_poke(" & place else: "tk_poke_" & f & "(&" & place) & ", " & v & ");")

proc genCAssign*(ctx: var CCodegenCtx, e: Expr) =
  if ctx.res.isPeekedStore(e):
    ctx.genPeekedStore(e)
    return
  if e.target.kind == exkField and e.target.receiver != nil and
     e.target.receiver.kind == exkRegisterRef:
    ctx.genCRegisterWrite(e)
    return
  if e.assignVal != nil and taskCallee(ctx.res, ctx.module, e.assignVal) != nil:
    ctx.awaited.incl e.assignVal.id
  if not ctx.isNewLocal(e):
    ctx.genStore(e)
    return
  let s = ctx.declaredShape(e)
  let v = ctx.genAs(e.assignVal, s)
  ctx.define(e.target.name, s.typ)
  ctx.line(s.c & " " & cName(e.target.name) & " = " & v & ";")

proc genCAppend*(ctx: var CCodegenCtx, e: Expr) =
  ## `xs += v`, grown in place: one element, a str's bytes, or a whole Seq.
  let s = ctx.shapeFor(e.appendTarget)
  if e.appendsElement:
    let elem = ctx.elemShape(s)
    var v = ctx.genAs(e.appendValue, elem)
    if e.appendValue.kind notin {exkLit, exkVar}: v = ctx.temp(elem, v)
    ctx.line("*(" & elem.c & " *)tk_push(&" & ctx.genCExpr(e.appendTarget) & ", sizeof(" &
             elem.c & ")) = " & v & ";")
    return
  let v = ctx.genCExpr(e.appendValue)
  let place = ctx.genCExpr(e.appendTarget)
  if s.kind == skSeq:
    ctx.line("tk_seq_append(&" & place & ", " & v & ", sizeof(" & ctx.elemShape(s).c & "));")
  elif e.appendFreesOld: ctx.line("tk_str_append(&" & place & ", " & v & ");")
  else: ctx.line(place & " = tk_str_cat(" & place & ", " & v & ");")

proc genCReset*(ctx: var CCodegenCtx, e: Expr) =
  ## A place left empty after its value moved out on some path.
  ctx.line(ctx.genCExpr(e.resetPlace) & " = " & ctx.shapeFor(e.resetPlace).zero & ";")
