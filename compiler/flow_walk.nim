# compiler/flow_walk.nim — one flow walk for every value that has a state.
#
# Leases, parts, sessions and buffer owners are each "a few names, each with a
# set of states it can be in", followed through a body: branches join, a loop
# runs to a fixpoint, `break`/`continue` go to their loop, `return` ends its
# path, a helper's returns come back to its caller, and an exit is checked.
# Four walks wrote that control flow four times and got different parts of it
# wrong (A195-A197: three ran `defer:` where it is written). This module owns
# it once; a check supplies only what its own statements do.
#
# A check is a walk object `W` with a field `fs: FlowState[E]`, where `E` is
# its state at one point of the code. `E` provides
#   isDead(E): bool, join(E, E): E, sameAs(E, E): bool, deadOf(typedesc[E]): E
# and `W` provides (found by `mixin`):
#   step(w, e, s, handled): E     the check's own statements; set `handled`
#                                 or the walk flows the node's children
#   narrowIf(w, cond, s): (E, E)  optional: the states on `then` and `else`
#   atArm(w, e, i, s): E          optional: the states inside arm `i` of match `e`
#   atExit(w, s, line)            optional: the end of a path of the ROOT body
#   onReturn(w, e, s): E          optional: what returning `e` does
#   afterBlock(w, e, s): E        optional: what the end of block `e` does
#
# `defer:` (LANGUAGE-OVERVIEW §15) runs when its BLOCK ends, LIFO, as Nim's
# `defer:`, Odin's `defer` and D's `scope(exit)` all do: at the end of the
# block, at a `return` (every open block of the body), and at a `break` or
# `continue` (the blocks inside the loop).
import ast, ast_ops

type
  LoopFrame[E] = object
    breaks, continues: E
    deferBase: int              ## open blocks when the loop began

  BodyFrame[E] = object
    exits: E                    ## every `return` of this body, joined
    deferBase, loopBase: int

  FlowState*[E] = object
    defers: seq[seq[Expr]]      ## one list per open block
    loops: seq[LoopFrame[E]]
    bodies: seq[BodyFrame[E]]

proc flow*[W, E](w: var W, e: Expr, s: E): E

proc flowChildren*[W, E](w: var W, e: Expr, s: E): E =
  ## Each child in order: what a node with no rule of its own does.
  mixin isDead, join, sameAs, deadOf
  result = s
  for ch in e.children: result = w.flow(ch, result)

proc atRoot*[W](w: W): bool =
  ## Walking the root body, not a helper followed into.
  mixin isDead, join, sameAs, deadOf
  w.fs.bodies.len <= 1

proc runDefers[W, E](w: var W, s: E, downTo: int): E =
  ## The `defer:` blocks of every open block above `downTo`, innermost first.
  mixin isDead, join, sameAs, deadOf
  result = s
  var i = w.fs.defers.high
  while i >= downTo and not result.isDead:
    let list = w.fs.defers[i]
    for j in countdown(list.high, 0): result = w.flow(list[j], result)
    dec i

proc blockFlow[W, E](w: var W, e: Expr, s: E): E =
  mixin isDead, join, sameAs, deadOf, afterBlock
  w.fs.defers.add @[]
  result = s
  for st in e.stmts: result = w.flow(st, result)
  if not result.isDead: result = w.runDefers(result, w.fs.defers.high)
  w.fs.defers.setLen w.fs.defers.len - 1
  when compiles(w.afterBlock(e, result)):
    if not result.isDead: result = w.afterBlock(e, result)

proc ifFlow[W, E](w: var W, e: Expr, s: E): E =
  mixin isDead, join, sameAs, deadOf
  mixin narrowIf
  let c = w.flow(e.cond, s)
  var onThen = c
  var onElse = c
  when compiles(w.narrowIf(e.cond, c)):
    (onThen, onElse) = w.narrowIf(e.cond, c)
  result = w.flow(e.thenBranch, onThen).join(
    if e.elseBranch != nil: w.flow(e.elseBranch, onElse) else: onElse)

proc armEntry[W, E](w: var W, e: Expr, i: int, s: E): E =
  ## The states an arm starts with: the subject's, or what the check narrows
  ## them to.
  mixin isDead, atArm
  result = s
  when compiles(w.atArm(e, i, s)):
    if not s.isDead: result = w.atArm(e, i, s)

proc loopFlow[W, E](w: var W, s: E, cond, body: Expr, exitsAtCond: bool,
                    over: Expr = nil): E =
  ## Zero or more iterations, to a fixpoint; `break` leaves, `continue` goes
  ## round again. `over`: the `for`, whose variable is a new one each time
  ## (the pass's `loopEntry`, if it has one).
  mixin isDead, join, sameAs, deadOf, narrowIf, loopEntry
  w.fs.loops.add LoopFrame[E](breaks: deadOf(E), continues: deadOf(E),
                              deferBase: w.fs.defers.len)
  var head = s
  var atCond = s                  # the states where the condition is false
  for _ in 0 ..< 16:
    atCond = if cond != nil: w.flow(cond, head) else: head
    var inBody = atCond
    when compiles(w.narrowIf(cond, atCond)):
      if cond != nil and not atCond.isDead: (inBody, atCond) = w.narrowIf(cond, atCond)
    when compiles(w.loopEntry(over, inBody)):
      if over != nil and not inBody.isDead: inBody = w.loopEntry(over, inBody)
    let next = head.join(w.flow(body, inBody)).join(w.fs.loops[^1].continues)
    if next.sameAs(head): break
    head = next
    w.fs.loops[^1].continues = deadOf(E)
  let lp = w.fs.loops.pop
  result = lp.breaks
  if exitsAtCond: result = result.join(atCond)

proc leaveFlow[W, E](w: var W, e: Expr, s: E, deferBase: int) =
  ## `return` or `err X`: the fn is left here, its defers run. What `err`
  ## carries is an error, not a value handed to the caller (#433).
  mixin isDead, join, atExit, onReturn
  var at = w.flow(if e.kind == exkReturn: e.returnVal else: e.raiseVal, s)
  when compiles(w.onReturn(e.returnVal, at)):
    if e.kind == exkReturn and not at.isDead: at = w.onReturn(e.returnVal, at)
  at = w.runDefers(at, deferBase)
  if w.fs.bodies.len > 0:
    w.fs.bodies[^1].exits = w.fs.bodies[^1].exits.join(at)
  when compiles(w.atExit(at, e.span.line)):
    if w.atRoot and not at.isDead: w.atExit(at, e.span.line)

proc jumpFlow[W, E](w: var W, e: Expr, s: E): E =
  mixin isDead, join, sameAs, deadOf
  mixin atExit, onReturn
  result = deadOf(E)
  let body = if w.fs.bodies.len > 0: w.fs.bodies[^1] else: BodyFrame[E]()
  case e.kind
  of exkBreak, exkContinue:
    if w.fs.loops.len > body.loopBase:
      let lp = w.fs.loops[^1]
      let at = w.runDefers(s, lp.deferBase)
      if e.kind == exkBreak: w.fs.loops[^1].breaks = lp.breaks.join(at)
      else: w.fs.loops[^1].continues = lp.continues.join(at)
  of exkReturn, exkRaise: w.leaveFlow(e, s, body.deferBase)
  else:                                          # defer: runs when its block ends
    if w.fs.defers.len > 0: w.fs.defers[^1].add e.deferBody
    result = s

proc flow*[W, E](w: var W, e: Expr, s: E): E =
  ## The state after `e`, from the state before it.
  mixin isDead, join, sameAs, deadOf
  mixin step
  if e == nil or s.isDead: return s
  case e.kind
  of exkBlock: result = w.blockFlow(e, s)
  of exkIf: result = w.ifFlow(e, s)
  of exkMatch:
    let c = w.flow(e.subject, s)
    result = deadOf(E)
    for i, arm in e.arms: result = result.join(w.flow(arm.body, w.armEntry(e, i, c)))
  of exkSelect:
    result = deadOf(E)
    for arm in e.selArms: result = result.join(w.flow(arm.body, s))
  of exkFor:
    result = w.loopFlow(w.flow(e.iterable, s), nil, e.body, true, e)
  of exkWhile:
    result = w.loopFlow(s, e.whileCond, e.whileBody, e.whileCond != nil)
  of exkBreak, exkContinue, exkReturn, exkRaise, exkDefer:
    result = w.jumpFlow(e, s)
  else:
    var handled = false
    result = w.step(e, s, handled)
    if not handled: result = w.flowChildren(e, s)

proc walkBody*[W, E](w: var W, body: Expr, s: E, endLine = 0): E =
  ## A whole body, from `s`: the states at its end on any path, its returns
  ## included. At the root, each path's end is also given to `atExit`.
  mixin isDead, join, sameAs, deadOf
  mixin atExit
  w.fs.bodies.add BodyFrame[E](exits: deadOf(E), deferBase: w.fs.defers.len,
                               loopBase: w.fs.loops.len)
  let fin = w.flow(body, s)
  when compiles(w.atExit(fin, endLine)):
    if w.atRoot and not fin.isDead: w.atExit(fin, endLine)
  result = fin.join(w.fs.bodies[^1].exits)
  w.fs.bodies.setLen w.fs.bodies.len - 1
