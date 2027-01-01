# compiler/codegen/d/d_assign.nim
#
# Assignment: targets, local declarations, appends, moved and in-place
# assignment, rebinding, and a task call bound to a name (stackful or
# stackless).

import std/[strutils, sets]
import ../../[ast, resolution, ast_query, twin_calls, codegen_common, decl_index, concurrency]
import ./d_ctx
import ./d_calls, ./d_literals, ./d_ops

proc genDLocalDecl(ctx: var DCodegenCtx, e: Expr, valStr: string): string

proc genDAssignTarget*(ctx: var DCodegenCtx, e: Expr): string   # below

proc genDMovedCall(ctx: var DCodegenCtx, e: Expr): string =
  ## `x = f(x, ...)` on a threaded-container fn: call the MOVED twin, which
  ## may have the container destructively, and skip the defensive copy on the
  ## result — it IS the moved value. "" when this is not that shape.
  let threaded = threadedCall(e)
  if threaded == nil: return ""
  let name = movedName(ctx.resolveDCallee(threaded))
  let call = name & "(" &
             ctx.genDCallArgs(threaded).join(", ") & ")"
  # A DECLARATION needs its type in D. `threadedCall` accepts decls now
  # — that is what lets `let f = sweep(b.ask, ...)` reach the twin at all —
  # and without this the emitted `tuck_f = ...` named something never
  # declared, which dmd answers with "undefined identifier".
  if e.isDecl and e.target.kind == exkVar and
     e.target.name notin ctx.definedVars and
     not ctx.res.isOwnerField(e.target):
    ctx.definedVars.incl(e.target.name)
    return ctx.genDLocalDecl(e, call)
  if e.dropsOld: return "rt.tuckReplace(" & ctx.genDAssignTarget(e.target) & ", " & call & ")"
  ctx.genDAssignTarget(e.target) & " = " & call

proc genDStacklessBind(ctx: var DCodegenCtx, e: Expr, ret: string,
                       args: seq[string], slot: string): string =
  ## `let r = {args} task` outside a frame, under stackless (#216): the
  ## frame gets a slot here, and this fn lends its thread until it is done.
  ## (A frame's own await is a stage cut, never this.)
  let v = e.assignVal
  # The callee as this module spells it: `lib.tuckˑtaskˑt` for an imported
  # task, so the frame's names carry its module (M21).
  let callName = ctx.resolveDCallee(v)
  let declT = ctx.dDeclType(ctx.res.typeFor(e.target))
  let target =
    if e.target.kind == exkVar and e.target.name notin ctx.definedVars:
      ctx.definedVars.incl(e.target.name)
      (if declT != "": declT else: ret) & " " & e.target.name
    else: ctx.genDExpr(e.target)
  # Its root frame on THIS stack (#219): this fn waits right here.
  "rt.TuckSlot!(" & (if ret == "void": "bool" else: ret) & ") " & slot & ";\n" &
    ctx.indD & stacklessCtorD(callName).replace("TuckNewˑ", "TuckFˑ") & " " & slot & "F;\n" &
    ctx.indD & "rt.tuckSlReady(&" & stacklessCtorD(callName) & "(&" & slot & "F, &" & slot &
    ", null" & (if args.len > 0: ", " & args.join(", ") else: "") & ").tuckHdr);\n" &
    ctx.indD & target & " = rt.tuckSlAwaitMain(&" & slot & ")"

proc genDBoundTaskCall(ctx: var DCodegenCtx, e: Expr): string =
  ## `let r = {args} someTask` — spawn the task into a result slot and wait
  ## for it. "" when this assignment is not a task call.
  ##
  ## Await, not block: inside a coroutine awaitResult yields so everything
  ## else keeps running; in `main` (a plain fn, never a coroutine) it drives
  ## the scheduler instead. Mirrors the Nim backend's newAsyncResult /
  ## spawnResult / awaitResult triple.
  let v = e.assignVal
  let task = taskCallee(ctx.res, ctx.module, v)
  if task == nil: return ""
  let ret = ctx.taskRetTypeD(task)
  let callName = ctx.resolveDCallee(v)
  let args = ctx.genDCallArgs(v)
  let slot = ctx.freshName("tuckSlot")
  if concurrencyMode == cmStackless: return ctx.genDStacklessBind(e, ret, args, slot)
  # Three statements, laid out here — the caller strips its own indent and
  # terminator for this shape (see genDStmt's boundTaskCall test).
  var res = "auto " & slot & " = rt.newAsyncResult!(" & ret & ")();\n"
  res.add(ctx.indD & "rt.spawnResult(" & slot & ", &" & callName &
          (if args.len > 0: ", " & args.join(", ") else: "") & ");\n")
  let declT = ctx.dDeclType(ctx.res.typeFor(e.target))
  let targetDecl =
    if e.target.kind == exkVar and e.target.name notin ctx.definedVars:
      ctx.definedVars.incl(e.target.name)
      (if declT != "": declT else: ret) & " " & e.target.name
    else: ctx.genDExpr(e.target)
  res.add(ctx.indD & targetDecl & " = rt.awaitResult(" & slot & ")")
  res

proc genDAssignTarget*(ctx: var DCodegenCtx, e: Expr): string =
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
  if not hasBracketBase(e): return ctx.genDExpr(e)
  case e.kind
  of exkBracket:
    ctx.genDAssignTarget(e.brReceiver) & "[" &
      ctx.genDExpr(e.brArgs[0]) & "]"
  of exkField:
    let base = ctx.genDAssignTarget(e.receiver)
    let inSum = ctx.sumFieldPlace(e, base)
    if inSum != "": inSum else: base & "." & e.fieldName
  else: ctx.genDExpr(e)

proc genIndexedStore*(ctx: var DCodegenCtx, e: Expr): string =
  ## `xs[i] = v`, the setter the checker chose. A container reached through
  ## another index (`ps[i].ys[j] = v`) is printed as a place (#295).
  if not storesInNested(ctx.res, e): return ctx.genDBracket(e)
  let call = ctx.res.call(e)
  let args = payloadArgs(ctx.res, ctx.module, call)
  "rt." & call.callee.name & "(" & ctx.genDAssignTarget(args[0]) & ", " &
    ctx.genDExpr(args[1]) & ", " & ctx.genDExpr(args[2]) & ")"

proc genDLocalDecl(ctx: var DCodegenCtx, e: Expr, valStr: string): string =
  ## A name's FIRST assignment declares it, with its type stated. A STATED
  ## type wins outright — this backend already refuses to let D re-infer, so
  ## an author's annotation is exactly the fact it wants.
  let stated = if e.declType != nil: ctx.dDeclType(e.declType) else: ""
  let declT = if stated != "": stated
              else: ctx.declTypeForValue(e.target, copiedValue(e.assignVal))
  if declT == "":
    return dUnsupported("a declaration of '" & e.target.name &
                        "' whose type the checker did not settle")
  declT & " " & e.target.name & " = " & valStr

proc genDAppend*(ctx: var DCodegenCtx, e: Expr): string =
  ## `xs += v` — an append, or a str concat, grown in place. ownership_nodes
  ## made the decision; this prints it. D's `~=` on an array grows through
  ## the GC's capacity, so it is amortised where `a ~ b` builds a whole new
  ## array each time — an O(n) loop against an O(n^2) one.
  ## The block growth leaves behind is freed (`rt.tuckPush`), and so are a
  ## `str`'s old bytes when the body owns them (`appendFreesOld`).
  let target = ctx.genDAssignTarget(e.appendTarget)
  let value = ctx.genDExpr(e.appendValue)
  if e.appendsElement and e.appendFilled:   # room reserved before the loop
    "rt.tuckPushFilled(" & target & ", " & value & ")"
  elif e.appendsElement: "rt.tuckPush(" & target & ", " & value & ")"
  elif e.appendFreesOld: "rt.tuckStrAppend(" & target & ", " & value & ")"
  else: target & " ~= " & value

proc genDInPlaceAssign(ctx: var DCodegenCtx, e: Expr): string =
  ## An assignment that updates its target IN PLACE rather than rebinding
  ## it, or "" when this is not one. (An append grown in place is no longer
  ## one of them: it reaches the emitter as `exkAppend`.)
  # A threaded-container call assigned back over its own argument may take
  # it destructively, so it calls the MOVED twin — and the result needs no
  # defensive dup either, since it IS the moved value.
  ctx.genDMovedCall(e)

proc genDRebind(ctx: var DCodegenCtx, e: Expr): string =
  ## The ordinary assignment: a field of the actor, a new local, a register
  ## field's setter, or a plain store — re-validating a field's invariants.
  let valStr = ctx.genDExpr(e.assignVal)
  # A FIELD is never a new local: inside an actor handler `total += n`
  # assigns the singleton's field, so it must not be declared here.
  if ctx.res.isOwnerField(e.target):
    if e.dropsOld: return "rt.tuckReplace(self." & e.target.name & ", " & valStr & ")"
    return "self." & e.target.name & " = " & valStr
  if e.target.kind == exkVar and e.target.name notin ctx.definedVars:
    ctx.definedVars.incl(e.target.name)
    return ctx.genDLocalDecl(e, valStr)
  if e.target.kind == exkField and e.target.receiver != nil and
     e.target.receiver.kind == exkRegisterRef:
    let prefix = registerAccessorPrefix(ctx.module, e.target.receiver.refName,
                                        e.target.fieldName)
    if prefix != "":
      return ctx.pkgQualifierD(registerAccessorOrigin(ctx.module,
               e.target.receiver.refName, e.target.fieldName)) & prefix &
             "_set(" & valStr & ")"
  result = if e.dropsOld:   # the old value is dropped once the new exists
             "rt.tuckReplace(" & ctx.genDAssignTarget(e.target) & ", " & valStr & ")"
           else: ctx.genDAssignTarget(e.target) & " = " & valStr
  # A field assignment is a mutation site and re-validates, exactly as a `..`
  # chain step does — one shared decision so the three backends cannot drift
  # on which sites check. See codegen_common.assignInvariantOwner.
  let owner = assignInvariantOwner(ctx.res, e)
  if owner != "" and ctx.index.hasInvariants(owner):
    result.add(";\n" & "    ".repeat(ctx.indent) & "validate_" & owner & "(" &
               ctx.genDExpr(e.target.receiver) & ")")

proc genDAssign*(ctx: var DCodegenCtx, e: Expr): string =
  ## First assignment to a name declares it, with the CHECKER'S type stated
  ## explicitly. `auto x = 0` would make x a 32-bit D int while Tuck (and
  ## the Nim backend's inference) makes it 64-bit — a value past 2^31 then
  ## wraps in one backend and not the other. Verified with dmd; hidden
  ## Nim-ism #2.
  ##
  ## NEVER `auto`, and never `var`: Tuck HAS a typechecker, so every
  ## declaration's type is a fact the compiler already established, and the
  ## emitted code states it. Asking the target compiler to re-infer would
  ## make the two inference algorithms agree by luck — which is exactly how
  ## the 32-bit `auto x = 0` divergence got in. A type this backend cannot
  ## state is a GAP, reported like any other, not a request for D to guess.
  # `let r = {args} someTask` — schedule the task AND await its result. It
  # reads as an ordinary call at the source level, which is the point
  # (spec §9.2): the effect marker is the async annotation, there is no
  # await keyword.
  if ctx.res.isPeekedStore(e):      # read directly by another thread (#424)
    return "rt.tuckPoke(" & ctx.genDAssignTarget(e.target) & ", " & ctx.genDExpr(e.assignVal) & ")"
  let bound = ctx.genDBoundTaskCall(e)
  if bound != "": return bound
  let inPlace = ctx.genDInPlaceAssign(e)
  if inPlace != "": return inPlace
  ctx.genDRebind(e)
