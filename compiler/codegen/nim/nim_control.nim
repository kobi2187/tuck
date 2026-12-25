# compiler/codegen/nim/nim_control.nim
#
# Control flow: return (typed, wrapped, plain), raise, if, for, while,
# critical sections, defer, send and select.

import std/[strutils, sets, tables]
import ../../[bounds_guard, ast, resolution, ast_query, codegen_common]
from ../../ownership_rules import isPlaceRead
from ../../ownership_elab import owning
import ./nim_type, ./nim_ctx
import ./nim_stmts, ./nim_calls

# exkReturn emission: auto-wrapped tok()/terr() results, typed struct
# literals, invariant-carrying returns, or a plain return.
proc genReturnTypedLit(ctx: var CodegenCtx, v: Expr): string =
  ## `return {value: 42}` against a declared payload record: cast numeric
  ## fields to their declared Nim type so the literal matches
  ## `tuple[value: uint16]` instead of defaulting to `int`.
  var parts: seq[string]
  for f in v.fields:
    var fieldNim = ""
    for fd in ctx.retInnerT.fields:
      if fd.name == f.name: fieldNim = genType(fd.typ)
    let ex = ctx.genExpr(f.value)
    if fieldNim != "" and fieldNim notin ["int", "float", "string", "bool"] and
       (fieldNim.startsWith("uint") or fieldNim.startsWith("int") or
        fieldNim.startsWith("float")):
      parts.add(f.name & ": " & fieldNim & "(" & ex & ")")
    else:
      parts.add(f.name & ": " & ex)
  "return tok((" & parts.join(", ") & "))"

proc genWrappedReturn(ctx: var CodegenCtx, v: Expr): string =
  ## `return` inside a fn declared `-> !T`/`-> ?T`: the value auto-wraps.
  if v.kind == exkRaise:
    return ctx.genExpr(v)  # err X already emits the full error return
  # ...unless it is already one. `return {..} writeFile` inside a fn that
  # itself returns `!void` is a PASS-THROUGH, not a value to wrap: wrapping
  # built TuckResult[TuckResult[tuple[]]], which typechecked clean here and
  # failed in the Nim compile. The checker's own type for the expression is
  # what tells the two apart.
  if isResultCarrierType(ctx.res.typeFor(v)):
    return "return " & ctx.genExpr(v)
  if isErrorDotRef(v):
    # Error.name → app-wide 32-bit code, hashed at Nim compile time
    return "return terr[" & ctx.retInnerNim & "](errCode(\"" & v.fieldName & "\"))"
  if v.kind == exkStruct and ctx.retInnerT != nil and ctx.retInnerT.kind == tkRecord:
    return ctx.genReturnTypedLit(v)
  "return tok(" & ctx.genExpr(v) & ")"

proc genPlainReturn(ctx: var CodegenCtx, e: Expr): string =
  ## A `return`: auto-wrapped into the result carrier in a fallible fn (a bare
  ## return is `tnone`/`tokVoid`), validated for an invariant-carrying type,
  ## or plain.
  if e.returnVal == nil:
    if ctx.retWrapped and ctx.retAbsentCapable:
      # `tnone[T]()` for a plain T (a bare generic param or an ordinary named
      # type) — but NOT when T's Nim text is itself a compound instantiation
      # like `array[N, T]`. In a file that also declares another
      # sufficiently generic-heavy fn (found with `?Array[N, T]` alongside a
      # `chunk[T]` doing nested Seq-of-Seq construction), Nim misread
      # `tnone[array[N, T]]()`'s brackets as an INDEX expression rather than
      # a generic instantiation — "type mismatch ... Expected [] on array" —
      # even though the identical file compiles fine with either piece
      # removed alone. Spelling out what `tnone[T]()` does internally
      # sidesteps the bracket ambiguity for exactly the compound case;
      # kept narrow because the plain-T form is otherwise unaffected and a
      # blanket switch reintroduces the same ambiguity from the other side.
      if '[' in ctx.retInnerNim:
        return "return TuckResult[" & ctx.retInnerNim & "](status: tsAbsent)"
      return "return tnone[" & ctx.retInnerNim & "]()"
    elif ctx.retWrapped and ctx.retInnerNim == "tuple[]": return "return tokVoid()"
    else: return "return"
  elif ctx.retWrapped:
    return ctx.genWrappedReturn(e.returnVal)
  elif ctx.retInvName != "" and not validatesItself(ctx.module, e.returnVal):
    # production site: return value of an invariant-carrying type.
    # `validatesItself` keeps a construction from being wrapped twice — it
    # already validated at the construction site, on this same value.
    return "return " & ctx.genValidated(ctx.res.typeFor(e.returnVal), ctx.genExpr(e.returnVal))
  elif e.returnVal.kind == exkStruct:
    return "return " & ctx.byBits(ctx.res.typeFor(e.returnVal), ctx.genExpr(e.returnVal))
  else: return "return " & ctx.genExpr(e.returnVal)

proc genReturn*(ctx: var CodegenCtx, e: Expr): string =
  ## A `return`. In a stackless stage (#216) the value finishes the FRAME —
  ## into its task slot or its caller's destination — and the stage returns
  ## the hop to whoever resumes next.
  result = ctx.genPlainReturn(e)
  if ctx.frameVar == "": return
  # `return err X`: genRaise already finished the frame with the error, so
  # wrapping it again returned a hop as the frame's value (audit C8).
  if e.returnVal != nil and e.returnVal.kind == exkRaise: return
  if result == "return": return "return tuckSlRetVoid(" & ctx.frameVar & ", tuckSlExit)"
  result = "return tuckSlRet(" & ctx.frameVar & ", " & result["return ".len .. ^1] &
           ", tuckSlExit)"

proc genIndented(ctx: var CodegenCtx, e: Expr): string =
  ## Emit a nested body one level deeper, restoring the indent afterwards.
  ## Twin of odin_control.genIndented.
  ## A nested body is its own SCOPE, so a name declared inside it is gone
  ## afterwards. `definedVars` is what decides declaration-vs-assignment, and
  ## it was keyed by bare name with no scope at all: a second `let lead` in a
  ## SIBLING branch saw the name already present and emitted an assignment to
  ## a variable the first branch had taken out of scope — "undeclared
  ## identifier: tuck_lead". Restoring the set afterwards makes the emitted
  ## scoping match Tuck's. (The same shape as the checker's name-keyed
  ## shadow bug; this is its codegen twin.)
  ##
  ## A body that is not a block — `if c: n = n + 1`, `for c: step` — is ONE
  ## statement, and is laid out exactly as a block holding it would be. It
  ## used to go through genExpr bare and land at column 0, which Nim
  ## rejects; Odin's and D's emitters already indented it.
  let saved = ctx.indent
  let savedVars = ctx.definedVars
  ctx.indent += 1
  result = if e != nil and e.kind != exkBlock:
             ctx.genStmt(e, "  ".repeat(saved))
           else: ctx.genExpr(e)
  ctx.indent = saved
  ctx.definedVars = savedVars

proc loopVarNames(iter: Pattern): string =
  ## The name(s) a `for` binds. Nim's `for a, b in xs` needs both spelled out.
  if iter == nil: return "_"
  if iter.kind == pkVar: return iter.name
  if iter.kind != pkTuple: return "_"
  var names: seq[string]
  for el in iter.elems:
    names.add(if el.kind == pkVar: el.name else: "_")
  names.join(", ")

proc guardCond(ctx: var CodegenCtx, guards: seq[Guard]): string =
  ## The loop's range is in bounds for every access its guards cover.
  var parts: seq[string]
  for g in guards:
    parts.add "(" & ctx.genExpr(g.low) & " >= 0) and (" & ctx.genExpr(g.high) &
              " <= len(" & ctx.genExpr(g.recv) & "))"
  parts.join(" and ")

proc walked(ctx: var CodegenCtx, e: Expr): string =
  ## What a `for` goes over: a Seq by the runtime's own iterator, which does not
  ## ask after each turn whether the Seq changed.
  result = ctx.genExpr(e.iterable)
  if e.iter != nil and e.iter.kind == pkVar and e.iterable.kind == exkVar and
     seqElem(ctx.res.typeFor(e.iterable)) != nil:
    result = "tuckItems(" & result & ")"

proc genFor*(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## A `for` loop; the loop pattern's names become Nim's loop variables.
  let iterStr = loopVarNames(e.iter)
  let iterable = ctx.walked(e)
  var reserve = ""
  if e.fillTargets.len > 0:     # a counted loop that pushes: room first (#210)
    let r = e.iterable
    let n = if r.kind == exkVar: "len(" & r.name & ")"
            else: "(" & ctx.genExpr(r.right) & " - " & ctx.genExpr(r.left) &
                  (if r.binOp == boRangeIncl: " + 1)" else: ")")
    for t in e.fillTargets: reserve.add ind & "tuckReserve(" & t.name & ", " & n & ")\n"
  let guards = loopGuards(e)
  if guards.len == 0:
    return reserve & ind & "for " & iterStr & " in " & iterable & ":\n" & ctx.genIndented(e.body)
  # Its accesses are proved in range before the loop: an unchecked copy under
  # the guard, the original (checked) otherwise (bounds_guard).
  let cond = ctx.guardCond(guards)
  let head = ind & "  for " & iterStr & " in " & iterable & ":\n"
  inc ctx.indent
  ctx.fastLoops.incl e.id
  let fast = head & ctx.genIndented(e.body)
  ctx.fastLoops.excl e.id
  let slow = head & ctx.genIndented(e.body)
  dec ctx.indent
  reserve & ind & "if " & cond & ":\n" & fast & "\n" & ind & "else:\n" & slow

proc genWhile*(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## A `while` loop; a condition-less `loop` is `while true`.
  let condStr = if e.whileCond == nil: "true" else: ctx.genExpr(e.whileCond)
  ind & "while " & condStr & ":\n" & ctx.genIndented(e.whileBody)

proc genCritical*(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## `critical:` — interrupts off on entry, restored on EVERY exit. Enter
  ## returns the mask state it found and exit puts that state back, so a
  ## nested block (or a block entered with interrupts already off) never turns
  ## them on early. `try/finally` makes a `return`, `break` or `?` inside the
  ## body restore the mask too; an unconditional exit at the end of the text
  ## left interrupts off for good on any early way out. The outer `if true:`
  ## is genBlock's scope (a `break` still reaches the enclosing loop); the
  ## saved state is named by node id so nested blocks never shadow it.
  if e.criticalBody == nil: return ind & "discard"
  let saved = "tuckCs" & $uint32(e.id)
  # A known priority ceiling (2.4) masks only that priority and less urgent
  # ones (BASEPRI); without one, everything (PRIMASK).
  let (enter, leave) =
    if e.id in semLayer.criticalCeilings:
      ("tuckCriticalEnterAt(" & $semLayer.criticalCeilings[e.id] & ")",
       "tuckCriticalExitAt(")
    else: ("tuckCriticalEnter()", "tuckCriticalExit(")
  let inner = ind & "  "
  ctx.indent += 1
  var body = ctx.genStmts(e.criticalBody, inner)
  ctx.indent -= 1
  if body.len == 0: body = inner & "  discard"
  ind & "if true:\n" &
    inner & "let " & saved & " = " & enter & "\n" &
    inner & "try:\n" & body & "\n" &
    inner & "finally:\n" &
    inner & "  " & leave & saved & ")"

proc genDefer*(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## `defer:` (spec §7.4) — Nim spells it identically, scope-exit-ordered and
  ## LIFO, so this is a keyword and a body rather than a lowering. All three
  ## backends reach their own native defer for the same reason: nothing about
  ## scope exit needs re-implementing in Tuck. One the ownership rules made
  ## releases what a place owns (`tuckDrop`), on one line.
  ##
  ## The body is always a block — `defer:` opens one, and the parser has no
  ## other form — so there is no inline arm to write.
  if e.deferBody == nil or e.deferBody.kind != exkBlock: return ind & "discard"
  if e.deferReleases and e.deferBody.stmts.len == 1:
    return ind & "defer: " & ctx.genExpr(e.deferBody.stmts[0])
  let body = ctx.genStmts(e.deferBody, ind)
  if body.len == 0: return ind & "discard"
  ind & "defer:\n" & body

proc genUnindented(ctx: var CodegenCtx, e: Expr): string =
  ## Emit an expression with no indentation — for a value position, where a
  ## leading run of spaces would land in the middle of an expression.
  let saved = ctx.indent
  ctx.indent = 0
  result = ctx.genExpr(e)
  ctx.indent = saved

proc genChosen(ctx: var CodegenCtx, e: Expr): string =
  ## A branch's value. Nim copies a literal or a place into the temporary that
  ## holds the choice, and nothing frees that copy: its own bits go in instead.
  ## Where the choice is to own its value, the rules wrote the copy or the move.
  result = ctx.genUnindented(e)
  if ctx.res.owning(ctx.module, ctx.res.typeFor(e)) and
     (e.kind == exkLit or ctx.res.isPlaceRead(e) and not e.movedOut):
    result = "tuckBits(" & result & ")"

proc genValueIf(ctx: var CodegenCtx, e: Expr, condStr: string): string =
  ## R2: an if whose branches are single expressions (not blocks) IS a value.
  ## Nim spells that `if c: a else: b` on one line; the indented statement form
  ## would emit a nested block where an expression is expected.
  "(if " & condStr & ": " & ctx.genChosen(e.thenBranch) & " else: " &
    ctx.genChosen(e.elseBranch) & ")"

proc standsApart(ctx: CodegenCtx, e: Expr): bool =
  ## Must this `if` stay a statement of its own? A task's pause goes ahead of
  ## the condition it runs for, and so does a line's marker.
  if ctx.lineInfo: return true
  if ctx.inTask:
    for n in e.cond.nodes:
      if ctx.res.isAsync(n): return true

proc genIf*(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## An `if`: an if-expression in value position, otherwise a statement with
  ## indented branches.
  let condStr = ctx.genExpr(e.cond)
  if isValueIf(e): return ctx.genValueIf(e, condStr)
  result = ind & "if " & condStr & ":\n" & ctx.genIndented(e.thenBranch)
  # An `elif` chain stays one, at one depth: nested, the text of a long chain
  # grows with the square of its length.
  var rest = e.elseBranch
  while rest.isElif and not ctx.standsApart(rest):
    result.add "\n" & ind & "elif " & ctx.genExpr(rest.cond) & ":\n"
    result.add ctx.genIndented(rest.thenBranch)
    rest = rest.elseBranch
  if rest != nil: result.add "\n" & ind & "else:\n" & ctx.genIndented(rest)

proc genRaiseValue(ctx: var CodegenCtx, e: Expr): string =
  ## The error result `err X` returns.
  let rv = e.raiseVal
  if isErrEnumRef(ctx.module, rv):
    let name = errNameFor(ctx.module, ctx.moduleName, rv.receiver.writtenName,
                          rv.fieldName)
    return "terr[" & ctx.retInnerNim & "](errCode(\"" & name & "\"))"
  "terr[" & ctx.retInnerNim & "](uint32(" & ctx.genExpr(rv) & "))"

proc genRaise*(ctx: var CodegenCtx, e: Expr): string =
  ## `err X` — early-return an error result; in a stackless stage it
  ## finishes the frame with it (#216).
  let v = ctx.genRaiseValue(e)
  if ctx.frameVar == "": "return " & v
  else: "return tuckSlRet(" & ctx.frameVar & ", " & v & ", tuckSlExit)"

proc genExprSend*(ctx: var CodegenCtx, e: Expr): string =
  ## `Actor send handler {payload}`: enqueue the message on the actor's
  ## mailbox, then notify that actor's scheduler slot.
  # `ActorType send handler {payload}` — enqueue a Msg to the actor's
  # singleton mailbox, then wake the scheduler. The message envelope mirrors
  # genActor: kind = msg<Handler>, fields from the payload struct.
  let singleton = actorSingletonName(e.sendActor)
  let msgType = e.sendActor & "Msg"
  let variant = "msg" & capitalize(e.sendHandler)
  var ctorArgs = TagField & ": " & variant
  if e.sendPayload != nil and e.sendPayload.kind == exkStruct:
    for f in e.sendPayload.fields:
      ctorArgs.add(", " & f.name & ": " & ctx.genExpr(f.value))
  let ind = repeat("  ", ctx.indent)
  # statement form: enqueue + notify on two lines at the current indent.
  #
  # The notify NAMES the actor. It used to take no argument, so the runtime
  # had to take a global lock and signal every actor in the program to reach
  # the one that owned this mailbox — O(actors) per send, on a line shared by
  # every sender. The slot global is right here at the send site.
  #
  # The enqueue is the actor's `on_full` (R6): the message is built once and
  # handed to the wrapper, which waits, stops or — `drop` — is the bare
  # enqueue every send used to be.
  let target = actorDeclNamed(ctx.module, ctx.realModules, e.sendActor)
  let mb = singleton & "." &
           (if urgentSend(target, e.sendHandler): UrgentMailbox else: "mailbox")
  let msg = msgType & "(" & ctorArgs & ")"
  let actor = actorLabel(target, e.sendActor)
  let enqueue =
    case actorOnFull(target)
    of ofDrop: "discard enqueue(" & mb & ", " & msg & ")"
    of ofWait: "sendWaiting(" & mb & ", " & msg & ", " &
               actorSlotName(e.sendActor) & ", " & escape(actor) & ")"
    of ofAssert: "sendAsserting(" & mb & ", " & msg & ", " & escape(actor) & ")"
  # An urgent send is handed over at once, batch or not (`flushNow`).
  let flush = if urgentSend(target, e.sendHandler): "\n" & ind & "flushNow(" & mb & ")"
              else: ""
  enqueue & flush & "\n" & ind & "tuckNotifySend(" & actorSlotName(e.sendActor) & ")"

proc selectTimeoutMs(ctx: var CodegenCtx, arm: SelectArm): string =
  ## The `timeout` arm's deadline as a plain int of milliseconds.
  ##
  ## `timeout {5.ms}` passes a duration payload; the runtime wants an int, so
  ## a single-field `{dur}` struct unwraps to its duration and converts. A
  ## bare `timeout 30` is already an int literal and passes through.
  let ms = ctx.genExpr(soleFieldValue(arm.arg))
  if arm.arg != nil and arm.arg.kind == exkLit: ms
  else: "int(" & ms & ")"

proc genExprSelect*(ctx: var CodegenCtx, e: Expr): string =
  ## A task's `on select`: a read and/or timeout arm lowered onto the
  ## runtime's await primitives. The checker refuses every other arm shape.
  # task `on select` (spec §9.3), first cut: exactly a `read <fd>` arm and a
  # `timeout <ms>` arm race via tuckAwaitReadOrTimeout — true = fd readable
  # (run the read body), false = deadline (run the timeout body).
  # Classified, not string-compared: `timeout.5s` is not `timeout`, and the
  # bare compare that missed it is what dropped whole handler bodies into a
  # `discard`. The checker now REFUSES any arm this cannot lower
  # (failIfUnlowerableArm), so the fallback below is unreachable for a
  # checked program and stays only as a belt for direct codegen callers.
  proc armBody(ctx: var CodegenCtx, body: Expr, ind: string,
               nest = true): string =
    ## An arm body is a BLOCK or a single expression, so it is emitted the way a
    ## match arm's is: a block indents itself, an expression gets the branch
    ## indent prefixed. Emitting a block with the expression rule produced
    ## "invalid indentation" the moment arms gained blocks.
    ##
    ## `nest` says whether the body sits inside a branch. The two-arm form
    ## lowers to `if:`/`else:` and its bodies are one level in; the one-arm form
    ## lowers to straight-line code — the await, then the body — and its body
    ## stays at the SAME level. Nesting a sequential body produced Nim's
    ## "invalid indentation".
    if body != nil and body.kind == exkBlock:
      let saved = ctx.indent
      if nest: ctx.indent += 1
      result = ctx.genExpr(body)
      ctx.indent = saved
    elif nest:
      result = ind & "  " & ctx.genExpr(body)
    else:
      result = ind & ctx.genExpr(body)

  var readArm, timeoutArm: ptr SelectArm = nil
  for arm in e.selArms.mitems:
    case arm.sourceKind
    of sskRead: readArm = addr arm
    of sskTimeout: timeoutArm = addr arm
    of sskTimeoutTyped, sskOther: discard   # refused by the checker
  let ind = repeat("  ", ctx.indent)
  # A select with ONE arm is a plain await, not a race. Both single-arm forms
  # are natural to write — "await this read", "wait this long" — and both used
  # to fall to the marker below, which emitted `discard` and threw the arm's
  # body away: the task then answered with a zero-valued record instead of
  # what the arm returned (issue #56). Each runtime already had the primitive.
  # SEQUENTIAL, not nested: the await and the arm body are two statements at
  # the same level, so the body takes `ind` and not a deeper one. The two-arm
  # form indents its bodies only because they sit inside `if:`/`else:`.
  if readArm != nil and timeoutArm == nil:
    return "tuckAwaitRead(" & ctx.genExpr(readArm.arg) & ")\n" &
           ctx.armBody(readArm.body, ind, nest = false)
  if timeoutArm != nil and readArm == nil:
    return "tuckSleep(" & ctx.selectTimeoutMs(timeoutArm[]) & ")\n" &
           ctx.armBody(timeoutArm.body, ind, nest = false)
  if readArm != nil and timeoutArm != nil:
    let fd = ctx.genExpr(readArm.arg)
    let ms = ctx.selectTimeoutMs(timeoutArm[])
    let readBody = ctx.armBody(readArm.body, ind)
    let toBody = ctx.armBody(timeoutArm.body, ind)
    "if tuckAwaitReadOrTimeout(" & fd & ", " & ms & "):\n" & readBody &
      "\n" & ind & "else:\n" & toBody
  else:
    # Unreachable for a checked program — failIfUnlowerableArm rejects these
    # before emission. Kept as a visible marker rather than silence.
    ind & "discard  # select: no lowerable arm (checker should have refused)"
