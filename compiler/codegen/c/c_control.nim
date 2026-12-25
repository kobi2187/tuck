# compiler/codegen/c/c_control.nim
#
# Control flow: return and raise (wrapped in the carrier, paying what every
# open scope owes), if, while, for.
import std/[sets, strutils]
import ../../[ast, ast_query, bounds_guard, codegen_common, resolution]
import ./c_ctx, ./c_types, ./c_helpers, ./c_instances, ./c_literals, ./c_stmts

proc handedBack(ctx: CCodegenCtx, value: string): string =
  ## What a `return` returns. In a stage it ends the frame, which hands the
  ## value to whoever waits for it.
  if ctx.frameRet == "": value
  else: ctx.frameRet & "(tuckF" & (if value == "": "" else: ", " & value) & ")"

proc leaveWith(ctx: var CCodegenCtx, value: string, plain = false) =
  ## `return value`, the value taken before the drops run. `plain`: nothing a
  ## drop could touch is in it.
  if not ctx.owesAnything:
    ctx.line("return " & ctx.handedBack(value) & ";")
    return
  let v = if plain: value else: ctx.temp(ctx.shapeOf(ctx.retType), value)
  ctx.payDownTo(0)
  ctx.line("return " & ctx.handedBack(v) & ";")

proc carrier(ctx: var CCodegenCtx, status: string, rest = ""): string =
  "(" & ctx.cType(ctx.retType) & "){.status = " & status & rest & "}"

proc raisedCode(ctx: var CCodegenCtx, v: Expr): string =
  if isErrEnumRef(ctx.module, v):
    return errCodeText(errNameFor(ctx.module, ctx.moduleName, v.receiver.writtenName,
                                  v.fieldName))
  "(uint32_t)(" & ctx.genCExpr(v) & ")"

proc genCRaise*(ctx: var CCodegenCtx, e: Expr) =
  ## `err X`: a returned value, never an unwinding.
  let code = ctx.raisedCode(e.raiseVal)
  ctx.leaveWith(ctx.carrier("TK_ERR", ", .err = " & code))

proc genWrappedReturn(ctx: var CCodegenCtx, v: Expr) =
  ## Out of a fallible fn every value leaves in the carrier.
  if v.kind == exkRaise:
    ctx.genCRaise(v)
    return
  if isResultCarrierType(ctx.res.typeFor(v)) or v.kind in {exkWrapOk, exkAbsent}:
    ctx.leaveWith(ctx.genCExpr(v))
  elif isErrorDotRef(v):
    ctx.leaveWith(ctx.carrier("TK_ERR", ", .err = " & errCodeText(v.fieldName)))
  else:
    let s = ctx.shapeOf(ctx.retType)
    if s.elem == nil:      # `return f()` with f void
      ctx.line(ctx.genCExpr(v) & ";")
      ctx.leaveWith(ctx.carrier("TK_OK"))
    else:
      let value = ctx.genAs(v, ctx.elemShape(s))
      ctx.leaveWith(ctx.carrier("TK_OK", ", .value = " & value))

proc genBareReturn(ctx: var CCodegenCtx) =
  ## No value: absent where the type admits it, else plain success.
  if ctx.retType == nil:
    ctx.payDownTo(0)
    ctx.line("return " & ctx.handedBack("") & ";")
  elif ctx.shapeOf(ctx.retType).kind == skCarrier:
    ctx.leaveWith(ctx.carrier(if ctx.retAbsent: "TK_ABSENT" else: "TK_OK"), plain = true)
  else: ctx.leaveWith(ctx.shapeOf(ctx.retType).zero, plain = true)

proc genCReturn*(ctx: var CCodegenCtx, e: Expr) =
  let v = e.returnVal
  if v == nil:
    ctx.genBareReturn()
    return
  if ctx.retType == nil:       # `return g()` where both are void
    let text = ctx.genCExpr(v)
    if text != "": ctx.line(text & ";")
    ctx.genBareReturn()
    return
  let s = ctx.shapeOf(ctx.retType)
  if s.kind == skCarrier:
    ctx.genWrappedReturn(v)
    return
  var text = ctx.genAs(v, s)
  # Handing back a value of an invariant-carrying type is a production site,
  # unless it was checked where it was built.
  let t = ctx.res.typeFor(v)
  if t != nil and t.kind == tkNamed and ctx.hasInvariants(t.name) and
     not validatesItself(ctx.module, v):
    text = ctx.temp(s, text)
    ctx.line(ctx.requestValidator(t.name) & "(" & text & ");")
  ctx.leaveWith(text, plain = v.kind == exkLit)

# --- if --------------------------------------------------------------------------------

proc genCIfValue*(ctx: var CCodegenCtx, e: Expr): string =
  ## An `if` that is a value: C's `?:`, unless a branch needs lines of its own.
  let s = ctx.shapeFor(e)
  let cond = ctx.genCExpr(e.cond)
  var a, b = ""
  let forA = ctx.capture:
    inc ctx.indent
    a = ctx.genAs(e.thenBranch, s)
    dec ctx.indent
  let forB = ctx.capture:
    inc ctx.indent
    b = ctx.genAs(e.elseBranch, s)
    dec ctx.indent
  if forA == "" and forB == "": return "(" & cond & " ? " & a & " : " & b & ")"
  result = ctx.fresh()
  ctx.line(s.c & " " & result & ";")
  ctx.line("if (" & cond & ") {")
  ctx.buf.add forA
  ctx.line("  " & result & " = " & a & ";")
  ctx.line("} else {")
  ctx.buf.add forB
  ctx.line("  " & result & " = " & b & ";")
  ctx.line("}")

proc genCIf*(ctx: var CCodegenCtx, e: Expr) =
  ## An `if` and its `elif`s. One whose condition needs lines first goes
  ## inside the `else`, so they run only when it is reached.
  var at = e
  var open = 0
  var head = "if ("
  while true:
    var cond = ""
    let lines = ctx.capture:
      if at != e: inc ctx.indent
      cond = ctx.genCExpr(at.cond)
      if at != e: dec ctx.indent
    if at != e and lines != "":
      ctx.line("} else {")
      inc ctx.indent
      inc open
      head = "if ("
    ctx.buf.add lines
    ctx.line(head & cond & ") {")
    ctx.genCScope(at.thenBranch)
    let rest = at.elseBranch
    if rest == nil: break
    if rest.kind != exkIf or isValueIf(rest):
      ctx.line("} else {")
      ctx.genCScope(rest)
      break
    at = rest
    head = "} else if ("
  ctx.line("}")
  for _ in 0 ..< open:
    dec ctx.indent
    ctx.line("}")

# --- on select ------------------------------------------------------------------------

proc genCSelect*(ctx: var CCodegenCtx, e: Expr) =
  ## A task's `on select` (spec 9.3): `read fd` against `timeout ms`, whichever
  ## is first. One arm alone is a plain wait.
  var read, timeout: Expr
  var fd = "-1"
  var ms = "-1"
  for arm in e.selArms:
    case arm.sourceKind
    of sskRead: (read, fd) = (arm.body, ctx.genCExpr(arm.arg))
    of sskTimeout: (timeout, ms) = (arm.body, "(int64_t)" & ctx.genCExpr(soleFieldValue(arm.arg)))
    of sskTimeoutTyped, sskOther: cUnsupported("this arm of `on select`", e)
  let wait = "tk_wait(" & fd & ", false, " & ms & ")"
  if read == nil or timeout == nil:
    ctx.line(wait & ";")
    ctx.line("{")
    ctx.genCScope(if read == nil: timeout else: read)
  else:
    ctx.line("if (" & wait & ") {")
    ctx.genCScope(read)
    ctx.line("} else {")
    ctx.genCScope(timeout)
  ctx.line("}")

# --- loops -------------------------------------------------------------------------------

proc closeLoop(ctx: var CCodegenCtx, label: string) =
  ctx.line("}")
  if label != "": ctx.line(label & ":;")

proc genCWhile*(ctx: var CCodegenCtx, e: Expr) =
  var cond = "1"
  let lines = ctx.capture:
    if e.whileCond != nil:
      inc ctx.indent
      cond = ctx.genCExpr(e.whileCond)
      dec ctx.indent
  if lines == "": ctx.line("while (" & cond & ") {")
  else:          # tested again each time round, with what the test needs
    ctx.line("while (1) {")
    ctx.buf.add lines
    ctx.line("  if (!(" & cond & ")) break;")
  let label = ctx.genCScope(e.whileBody, scLoop)
  ctx.closeLoop(label)

type LoopHead = object
  ## A `for`, its operands evaluated: the C line, and what binds each turn.
  open: string
  binds: seq[(string, Shape, string)]   # Tuck name, type, value

proc loopNames(e: Expr): seq[string] =
  if e.iter != nil and e.iter.kind == pkTuple:
    for p in e.iter.elems: result.add genPatternStr(p)
  else: result.add genPatternStr(e.iter)

proc rangeHead(ctx: var CCodegenCtx, e: Expr): LoopHead =
  ## `lo ..< hi`: both ends once, the turn's value in the range's own type.
  let r = e.iterable
  let s = ctx.shapeFor(if r.left.kind == exkLit: r.right else: r.left)
  let ends = ctx.genOperands(@[r.left, r.right], @[s, s])
  let (i, stop) = (ctx.fresh(), ctx.fresh())
  let past = if r.binOp == boRangeIncl: " + 1" else: ""
  let wide = if s.signed: "int64_t " else: "uint64_t "
  result.open = "for (" & wide & i & " = " & ends[0] & ", " & stop & " = " & ends[1] & past &
    "; " & i & " < " & stop & "; " & i & "++) {"
  result.binds = @[(loopNames(e)[^1], s, i)]

proc eachHead(ctx: var CCodegenCtx, e: Expr): LoopHead =
  ## `for x in xs`, `for i, x in xs`.
  let s = ctx.shapeFor(e.iterable)
  if s.kind notin {skSeq, skArray}: cUnsupported("a loop over a " & s.key, e)
  let elem = ctx.elemShape(s)
  let i = ctx.fresh()
  let text = ctx.genCExpr(e.iterable)
  let xs = if s.kind == skArray and ctx.isPlace(e.iterable): text else: ctx.temp(s, text)
  let count = if s.kind == skArray: $s.count else: xs & ".len"
  let item = if s.kind == skArray: xs & ".a[" & i & "]"
             else: "((" & elem.c & " *)" & xs & ".p)[" & i & "]"
  result.open = "for (int64_t " & i & " = 0; " & i & " < " & count & "; " & i & "++) {"
  let names = loopNames(e)
  if names.len == 2: result.binds.add (names[0], ctx.shapeOf(Type(kind: tkNamed, name: "int")), i)
  result.binds.add (names[^1], elem, item)

proc genLoop(ctx: var CCodegenCtx, e: Expr, h: LoopHead) =
  ctx.line(h.open)
  let mark = ctx.namesMark
  for (name, s, value) in h.binds:
    if name == "_": continue
    ctx.define(name, s.typ)
    ctx.line("  " & s.c & " " & cName(name) & " = " & value & ";")
  let label = ctx.genCScope(e.body, scLoop)
  ctx.forgetTo(mark)
  ctx.closeLoop(label)

proc reserve(ctx: var CCodegenCtx, e: Expr) =
  ## A counted loop that pushes once a turn: the room first (#210).
  if e.fillTargets.len == 0: return
  let r = e.iterable
  let n = if r.kind == exkBinary:
            "(" & ctx.genCExpr(r.right) & ") - (" & ctx.genCExpr(r.left) & ")" &
              (if r.binOp == boRangeIncl: " + 1" else: "")
          else: "(" & ctx.genCExpr(r) & ").len"
  for t in e.fillTargets:
    ctx.line("tk_seq_room(&" & ctx.genCExpr(t) & ", " & n & ", sizeof(" &
             ctx.elemShape(ctx.shapeFor(t)).c & "));")

proc genCFor*(ctx: var CCodegenCtx, e: Expr) =
  ## A `for`. When its accesses can be proved in range before it starts, an
  ## unchecked copy runs under that test and the checked one otherwise
  ## (bounds_guard).
  ctx.reserve(e)
  let isRange = e.iterable != nil and e.iterable.kind == exkBinary and
                e.iterable.binOp in {boRangeIncl, boRangeExcl}
  let h = if isRange: ctx.rangeHead(e) else: ctx.eachHead(e)
  let guards = loopGuards(e)
  if guards.len == 0:
    ctx.genLoop(e, h)
    return
  var conds: seq[string]
  for g in guards:
    conds.add "(" & ctx.genCExpr(g.low) & ") >= 0 && (" & ctx.genCExpr(g.high) & ") <= " &
      ctx.genCExpr(g.recv) & ".len"
  ctx.line("if (" & conds.join(" && ") & ") {")
  inc ctx.indent
  ctx.fastLoops.incl e.id
  ctx.genLoop(e, h)
  ctx.fastLoops.excl e.id
  dec ctx.indent
  ctx.line("} else {")
  inc ctx.indent
  ctx.genLoop(e, h)
  dec ctx.indent
  ctx.line("}")
