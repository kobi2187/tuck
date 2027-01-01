# compiler/codegen/odin/odin_assign.nim
#
# Assignment: targets, declarations (typed by the union when a variant is
# narrowed), validated stores, threaded and moved assignment, appends.

import std/[strutils, sets]
import ../../[ast, resolution, ast_query, codegen_common, twin_calls]
from ../../twin_shape import seqFieldNames
import ./odin_ctx
import ./odin_calls, ./odin_memory

proc throughPayload(ctx: OdinCodegenCtx, e: Expr): bool =
  ## Does the place `e` lie inside a payload sum's variant?
  var at = e
  while at != nil:
    if at.kind == exkBracket: at = at.brReceiver
    elif at.kind != exkField: return false
    elif payloadSumTypeName(ctx.module, ctx.res.typeFor(at.receiver)) != "": return true
    else: at = at.receiver
  false

proc genOdinAssignTarget*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## Emitting an assignment TARGET. A bracket index must address the element
  ## IN PLACE: the read path resolves `xs[i]` to a tuckAt() call, which
  ## returns a COPY, so `xs[i].f = v` assigned into a temporary and the
  ## backend rejected it ("cannot be assigned to") after the checker had
  ## passed it clean. Direct indexing is what every backend spells here, and
  ## it keeps its own bounds check.
  ##
  ## Only the bracket case diverges; anything else defers to the normal
  ## emitter, which knows about field vars, stamped calls and the rest.
  if e == nil: return ""
  if not hasBracketBase(e) and not ctx.throughPayload(e): return ctx.genOdinExpr(e)
  case e.kind
  of exkBracket:
    if ctx.res.typeFor(e.brReceiver).isEdge:
      return ctx.genOdinAssignTarget(e.brReceiver) & ".at^"
    ctx.genOdinAssignTarget(e.brReceiver) & "[" &
      ctx.genOdinExpr(e.brArgs[0]) & "]"
  of exkField:
    let f = sumFieldRead(ctx.res, ctx.module, e)
    let bound = if f.sum != "": ctx.boundVariantField(e) else: ""
    if bound != "": return bound
    let base = ctx.genOdinAssignTarget(e.receiver)
    let pre = ctx.importPrefix(f.sum)
    # A union's payload is written through its address: `x.(T).f` is a value.
    if f.accessor != "": pre & f.accessor & "_at(&" & base & ")^"
    elif f.owner != "": "(&" & base & ".(" &
      ctx.variantType(f.sum, f.owner, ctx.res.typeFor(e.receiver)) & "))." & e.fieldName
    else: base & "." & e.fieldName
  else: ctx.genOdinExpr(e)

proc genIndexedStore*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `xs[i] = v`, the setter the checker chose. A container reached through
  ## another index (`ps[i].ys[j] = v`) is printed as a place (#295).
  if not storesInNested(ctx.res, e): return ctx.genCallResolved(e)
  let call = ctx.res.call(e)
  let args = payloadArgs(ctx.res, ctx.module, call)
  genRtCall(call.callee.name, @[ctx.genOdinAssignTarget(args[0]),
                                ctx.genOdinExpr(args[1]), ctx.genOdinExpr(args[2])])

proc withAssignValidate(ctx: var OdinCodegenCtx, e: Expr,
                        stmt: string): string =
  ## A field assignment is a mutation site and re-validates, exactly as a `..`
  ## chain step does. One shared decision across the backends, so they cannot
  ## drift on WHICH sites check — see codegen_common.assignInvariantOwner.
  result = stmt
  let owner = assignInvariantOwner(ctx.res, e)
  if owner != "" and ctx.index.hasInvariants(owner):
    result.add("\n" & "  ".repeat(ctx.indent) & "validate_" & owner & "(" &
               ctx.genOdinExpr(e.target.receiver) & ")")

proc genOdinVarDecl(ctx: var OdinCodegenCtx, e: Expr, valStr: string): string =
  ## The first assignment to a name, which DECLARES it.
  ctx.definedVars.incl(e.target.name)
  # A STATED type wins over both `:=` inference and the union-naming case:
  # the author wrote it precisely because the value cannot say what it is.
  let stated = if e.declType != nil: ctx.odinType(e.declType) else: ""
  let ut = if stated != "": stated
           else: ctx.unionDeclType(copiedValue(e.assignVal))
  let decl = if ut == "": e.target.name & " := " & valStr
             else: e.target.name & ": " & ut & " = " & valStr
  # A local the ownership pass frees at scope exit is followed by its
  # `defer` drops, as statements of their own (ownership_nodes). `defer`
  # rather than a free at the last use, because a defer needs no POSITION:
  # Odin runs it on every path out of the block. See EV-20.
  decl

proc throughElement(e: Expr): bool =
  ## Does the place `e` go through an index?
  var at = e
  while at != nil and at.kind == exkField: at = at.receiver
  at != nil and at.kind == exkBracket

proc dropThenStore(ctx: var OdinCodegenCtx, e: Expr, place, valStr: string): string =
  ## `place = valStr`, dropping the old value first when the assignment says
  ## so (`dropsOld`): the new value is built, the old one freed, then stored.
  if not e.dropsOld: return place & " = " & valStr
  let next = ctx.freshName("tuckNext")
  let ind = "  ".repeat(ctx.indent)
  result = next & " := " & valStr & "\n" & ind
  var tgt = place
  if e.target.throughElement:     # `xs[f()].name`: found once, used twice
    let at = ctx.freshName("tuckAt")
    result.add at & " := &" & place & "\n" & ind
    tgt = at & "^"
  if e.dropsOldDeep:
    return result & ctx.odinDrop(ctx.res.typeFor(e.target), tgt, true) & "\n" &
           ind & tgt & " = " & next
  # A record owns its Seq fields, so dropping one drops each of them.
  let fields = seqFieldNames(ctx.res, ctx.module, ctx.res.typeFor(e.target))
  if fields.len == 0: result.add "rt.tuckFree(" & tgt & ")\n" & ind
  for f in fields: result.add "rt.tuckFree(" & tgt & "." & f & ")\n" & ind
  result.add tgt & " = " & next

proc genThreadedAssign(ctx: var OdinCodegenCtx, e, threaded: Expr): string =
  ## `x = f(x)` calling the MOVED twin, with no fix-up copies after it.
  let base = ctx.genOdinExpr(threaded.callee)
  # A DECLARATION introduces the name, so Odin wants `:=`; a reassignment
  # wants `=`. selfThreadedCall accepts both shapes now, and this is the
  # only place the difference shows.
  let isNew = e.isDecl and e.target.name notin ctx.definedVars and
              not ctx.res.isOwnerField(e.target)
  if isNew: ctx.definedVars.incl(e.target.name)
  let call = movedName(base) & "(" & ctx.genCallArgs(threaded).join(", ") & ")"
  if isNew: ctx.genOdinAssignTarget(e.target) & " := " & call
  else: ctx.dropThenStore(e, ctx.genOdinAssignTarget(e.target), call)

proc genReassign(ctx: var OdinCodegenCtx, e: Expr, valStr: string): string =
  ## An assignment to something that already exists.
  if e.target.kind == exkField and e.target.receiver != nil and
     e.target.receiver.kind == exkRegisterRef:
    let prefix = registerAccessorPrefix(ctx.module, e.target.receiver.refName,
                                        e.target.fieldName)
    if prefix != "":
      return ctx.pkgQualifier(registerAccessorOrigin(ctx.module,
               e.target.receiver.refName, e.target.fieldName)) & prefix &
             "_set(" & valStr & ")"
  let tgt = ctx.genOdinAssignTarget(e.target)
  # THE OLD VALUE DIES HERE. A `defer` cannot reach this: it fires once, and
  # a loop abandons one buffer per iteration. Step 5 of the ownership pass.
  #
  # AFTER THE NEW VALUE IS BUILT, not before: `xs = {k: xs[0]} f` reads the
  # old value to make the new one, and freeing first handed it freed memory
  # (57 where Nim and D compute 8). The new value is fresh — step 5 only
  # fires when every value assigned is — so freeing the old one once it
  # exists can never free the new one.
  ctx.withAssignValidate(e, ctx.dropThenStore(e, tgt, valStr))

proc genAppend*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `xs += v` — an append assigned back over its own argument, grown in place
  ## by the runtime's `tuckPush` (Odin's `append`, amortised alike). ownership_nodes made the decision; this
  ## prints it. Odin's strings do not grow: `s += t` is a concatenation that
  ## frees the old bytes when the body owns them (`appendFreesOld`), and
  ## leaves them otherwise (an actor's field may hold a static literal).
  let target = ctx.genOdinAssignTarget(e.appendTarget)
  let value = ctx.genOdinExpr(e.appendValue)
  if e.appendsElement and e.appendFilled:   # room reserved before the loop
    "rt.tuckPushFilled(&" & target & ", " & value & ")"
  elif e.appendsElement: "rt.tuckPush(&" & target & ", " & value & ")"
  elif e.appendFreesOld: "rt.tuckStrAppend(&" & target & ", " & value & ")"
  else: target & " = rt.tuckConcat(" & target & ", " & value & ")"

proc genAssign*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## First assignment to a name DECLARES it (`:=`); later ones assign (`=`).
  if ctx.isTaskArgsBind(e):
    return ctx.genOdinTaskArgsBind(e, "  ".repeat(ctx.indent))
  # Same fact one level up: a threaded-container call assigned back over its
  # own argument calls the MOVED twin, and needs no fix-up copies after it.
  let threaded = threadedCall(e)
  if threaded != nil: return ctx.genThreadedAssign(e, threaded)
  let valStr = ctx.genOdinExpr(e.assignVal)
  if ctx.res.isPeekedStore(e):      # read directly by another thread (#424)
    return "rt.tuckPoke(&" & ctx.genOdinAssignTarget(e.target) & ", " & valStr & ")"
  if e.target.kind == exkVar and e.target.name notin ctx.definedVars and
     not ctx.res.isOwnerField(e.target):
    return ctx.genOdinVarDecl(e, valStr)
  ctx.genReassign(e, valStr)
