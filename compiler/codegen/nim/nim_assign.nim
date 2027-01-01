# compiler/codegen/nim/nim_assign.nim
#
# Assignment: targets, appends, declarations, stores and field writes.

import std/[strutils, sets]
import ../../[ast, resolution, ast_query, codegen_common]
from ../../ownership_elab import owning
from ../../ownership_rules import isPlaceRead
import ./nim_type, ./nim_ctx
import ./nim_calls

proc genAssignTarget*(ctx: var CodegenCtx, e: Expr): string =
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
  if not hasBracketBase(e): return ctx.genExpr(e)
  case e.kind
  of exkBracket:
    ctx.genAssignTarget(e.brReceiver) & "[" &
      ctx.genExpr(e.brArgs[0]) & "]"
  of exkField:
    let base = ctx.genAssignTarget(e.receiver)
    let inSum = ctx.sumFieldPlace(e, base)
    if inSum != "": inSum else: base & "." & e.fieldName
  else: ctx.genExpr(e)

proc genIndexedStore*(ctx: var CodegenCtx, e: Expr): string =
  ## `xs[i] = v`, the setter the checker chose. A container reached through
  ## another index (`ps[i].ys[j] = v`) is printed as a place (#295).
  if not storesInNested(ctx.res, e): return ctx.genCallResolved(e)
  let call = ctx.res.call(e)
  let args = payloadArgs(ctx.res, ctx.module, call)
  "tuck_rt." & call.callee.name & "(" & ctx.genAssignTarget(args[0]) & ", " &
    ctx.genExpr(args[1]) & ", " & ctx.genExpr(args[2]) & ")"

proc genAppend*(ctx: var CodegenCtx, e: Expr): string =
  ## `xs += v` — an append, or a str concat, grown in place. ownership_nodes
  ## made the decision (`xs = {items: xs, value: v} push` and `s = s + t`,
  ## each assigned back over its own argument); this prints it. A seq and a
  ## string both carry spare capacity, so growing is amortised where `push` /
  ## `tuckConcat` build a whole new value every time — the difference between
  ## an O(n) loop and an O(n^2) one. `tuckPush` / `tuckStrAppend` (not `add`)
  ## because Nim's own growth leaves the block it moved from behind, and a
  ## pushed element is stored by its bits: it is a value the rules moved or
  ## copied in.
  ##
  ## The target is printed as any assignment's is, not as a bare path: the
  ## appended VALUE is built by the ordinary expression emitter, which does
  ## add the `self.`. An actor handler therefore emitted `xs.add(self.xs[...])`
  ## — bare on the left, qualified on the right — and Nim rejected it as an
  ## undeclared identifier (EV-9), and a field inside a payload sum's state
  ## (`c.log`) was no field of the sum. Both held on all three backends.
  let tgt = ctx.genAssignTarget(e.appendTarget)
  let value = ctx.genExpr(e.appendValue)
  if e.appendsElement: "tuckPush(" & tgt & ", " & value & ")"
  else: "tuckStrAppend(" & tgt & ", " & value & ")"

proc genVarDeclaration(ctx: var CodegenCtx, e: Expr, targetStr, valStr: string): string =
  ## Variable declaration with optional stated type.
  let name = e.target.name
  if name notin ctx.definedVars and not ctx.res.isOwnerField(e.target):
    ctx.definedVars.incl(name)
    let declared = if e.declType != nil: ": " & genType(e.declType) else: ""
    return "var " & name & declared & " = " & valStr
  ""

proc genStore(ctx: var CodegenCtx, e: Expr, targetStr, valStr: string): string =
  ## `target = value`. Under `--mm:none` Nim's assignment copies what a place
  ## holds and frees nothing, so a store into a place that owns storage is
  ## by bits: the value was built here or moved in (rule S made every other
  ## read a copy), `tuckStore`; and one that overwrites a live value drops it
  ## first (rule D, `dropsOld`), `tuckReplace`. A bare place read the rules
  ## did not mark keeps Nim's own copy, which is always sound.
  let t = block:
    let tt = ctx.res.typeFor(e.target)
    if tt != nil: tt else: ctx.res.typeFor(e.assignVal)
  if t == nil or not ctx.res.owning(ctx.module, t):
    return targetStr & " = " & valStr
  let bare = ctx.res.isPlaceRead(e.assignVal) and not e.assignVal.movedOut
  if e.dropsOld:
    return "tuckReplace(" & targetStr & ", " &
           (if bare: "tuckCopy(" & valStr & ")" else: valStr) & ")"
  if bare: targetStr & " = " & valStr
  else: "tuckStore(" & targetStr & ", " & valStr & ")"

proc genFieldWrite(ctx: var CodegenCtx, e: Expr,
                   targetStr, valStr: string): string =
  ## A field assignment is a MUTATION SITE, exactly as a `..` chain step is,
  ## and owes the same two things the chain has always paid:
  ##
  ##   1. A register field is a raw pointer with no real field, so writing it
  ##      means CALLING the setter. `REG.F = v` emitted `REG_F_get() = v` and
  ##      nim answered "cannot be assigned to" — the target was rendered with
  ##      the READ emitter, which is what a read of a register spells. Odin
  ##      and D already spelled the setter here (issue #39).
  ##   2. An invariant-carrying value re-validates after it is written. The
  ##      chain form did; the assignment form did not, on ANY backend, so
  ##      `t.celsius = -400` left a value breaking its own contract in plain
  ##      sight (issue #41).
  ##
  ## Both need the VALUE, so neither can live in `genAssignTarget`, which
  ## renders a target alone.
  if e.target != nil and e.target.kind == exkField and
     e.target.receiver != nil and e.target.receiver.kind == exkRegisterRef:
    let regPrefix = registerAccessorPrefix(ctx.module, e.target.receiver.refName,
                                           e.target.fieldName)
    if regPrefix != "":
      return regPrefix & "_set(" & valStr & ")"
  result = ctx.genStore(e, targetStr, valStr)
  let owner = assignInvariantOwner(ctx.res, e)
  if owner != "" and ctx.index.hasInvariants(owner):
    result.add("\n" & "  ".repeat(ctx.indent) & "validate(" &
               ctx.genExpr(e.target.receiver) & ")")

proc genExprAssign*(ctx: var CodegenCtx, e: Expr): string =
  ## An assignment or binding: a declaration, or a plain field or variable
  ## write. The value may be a task's, which is awaited here. (An append grown
  ## in place is no longer one of them: it reaches here as `exkAppend`.)
  let targetStr = ctx.genAssignTarget(e.target)
  if ctx.res.isPeekedStore(e):      # read directly by another thread (#424)
    return "tuckPoke(" & targetStr & ", " & ctx.genExpr(e.assignVal) & ")"
  var valStr = ctx.genAwaitedValue(e)
  if valStr == "": valStr = ctx.genExpr(e.assignVal)
  # A view (ownership_views) is the place's own bits, which Nim's assignment
  # would deep-copy: it owns nothing, and nothing drops it.
  if e.viewBinding: valStr = "tuckBits(" & valStr & ")"
  if e.target.kind == exkVar:
    let declResult = ctx.genVarDeclaration(e, targetStr, valStr)
    if declResult != "": return declResult
  ctx.genFieldWrite(e, targetStr, valStr)
