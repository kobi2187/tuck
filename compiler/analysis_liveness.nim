# compiler/analysis_liveness.nim
#
# WHICH NAMES ARE STILL WANTED AFTER THIS POINT?
#
# This replaces the counting heuristic `analysis_lastuse.nim` used: it
# tallied every textual appearance of a name, stamped the last one, and
# refused to stamp ANYTHING appearing under a loop. Its own header called
# that loop rule "not an optimisation gap to close later for free", and it
# was right about why — a name read once per iteration is read again on the
# next one, so the textually-last occurrence is not dead there. The answer is
# not a better tally; it is to compute liveness properly and let the loop
# reach a fixpoint.
#
# WHY THIS NEEDS NO CONTROL-FLOW GRAPH. Tuck's control flow is entirely
# STRUCTURED — block, if, match, for, while, break, continue, return, raise,
# and nothing else. There is no goto and no exception that unwinds to an
# arbitrary handler, so every construct has one entry and a known set of
# exits, and a backward walk over the tree computes the same answer basic
# blocks would. Building a CFG would add a representation to keep in sync
# with the AST for no extra precision.
#
# WHY IT IS EXACT HERE AND APPROXIMATE ELSEWHERE. Liveness of a NAME is only
# liveness of a VALUE when nothing else can be holding that value. In C or
# C++ that needs alias analysis first; in Rust it needs the borrow graph.
# Tuck has no nil, no refs, and `let b = a` copies — so the name IS the
# value, and this walk is the whole answer rather than a first approximation.
#
# WHAT IS STILL DELIBERATELY NOT STAMPED, and each for its own reason:
#
#   ACTOR AND OBJECT FIELDS. Not locals: they outlive the body, so intra-body
#   liveness says nothing about them. They never reach this pass, because it
#   walks TOP-LEVEL `dkFn` and `dkTask` only — a handler body lives inside a
#   `dkActor` and is not visited. That is the scope the counting pass had and
#   it is kept deliberately: widening it would start stamping names that
#   codegen emits as `self.x`, where an intra-body answer is simply wrong.
#
#   A PLAIN WRITE TARGET. `x = e` stores into x without reading it, so the
#   write must not keep an earlier read from being the last one. `x[i] = e`
#   and `x.f = e` DO read x to find where to store, so those still count.
#
#   ANYTHING A `defer` BODY READS, anywhere in the enclosing scope. A defer
#   runs at scope exit, after the apparent last use of everything it touches,
#   so its reads are live throughout. This is the one place structured
#   control flow is less obliging than it looks.
import ast, tables, sets, strutils
import resolution
import ast_ops

const MaxLoopRounds = 8
  ## A loop's liveness is a fixpoint: what is live at the head depends on
  ## what the body leaves live, which depends on the head. The set only
  ## grows, and it is bounded by the names in the body, so this settles in
  ## two or three rounds. The cap is a guard against a shape the walk
  ## mishandles, and hitting it is answered by keeping everything live —
  ## which withholds stamps rather than granting wrong ones.

type
  Live = object
    ## ACCESS PATHS, not bare names: `b`, `b.ask`, `b.inner.xs`.
    ##
    ## A record's fields are separate buffers, and the copies that remain in
    ## the matching engine are there because the analysis could only say "b
    ## is still live" when the question was "is b.ask still live". Reading
    ## `b.n` does not keep `b.ask` alive, and a name-granular set cannot
    ## express that.
    ##
    ## A bare `b` in the set stands for EVERY path under it — reading the
    ## whole record reads all of it — so membership is prefix-aware
    ## (`isLive`) rather than a plain lookup.
    ##
    ## CHANGED IN PLACE on the way back through a body, never rebuilt per
    ## statement: a new set for each made a body's cost the square of its
    ## length.
    paths: HashSet[string]
    below: Table[string, int]
      ## `b` -> how many paths of the set lie under it (`b.ask`)

  Ctx = object
    ## Walk state for the backward liveness pass: the side-table to stamp, the
    ## names never moved from, and the live sets `break`/`continue` jump to.
    res: Resolution
    skip: Live                ## fields, and anything a `defer` reads
    afterLoop: Live           ## what `break` jumps to
    atLoopHead: Live          ## what `continue` jumps to
    inLoop: bool

proc rootOf(path: string): string =
  ## The variable a dotted path starts at: `b.ask.n` -> `b`. A bare name is
  ## its own root.
  let i = path.find('.')
  if i < 0: path else: path[0 ..< i]

iterator parents(path: string): string =
  ## Every proper prefix of a path: `b.ask.n` -> `b`, `b.ask`.
  var i = path.find('.')
  while i >= 0:
    yield path[0 ..< i]
    i = path.find('.', i + 1)

proc incl(live: var Live, path: string) =
  if live.paths.containsOrIncl(path): return
  for p in path.parents: inc live.below.mgetOrPut(p, 0)

proc incl(live: var Live, other: Live) =
  for p in other.paths: live.incl p

proc excl(live: var Live, path: string) =
  if live.paths.missingOrExcl(path): return
  for p in path.parents:
    dec live.below[p]
    if live.below[p] == 0: live.below.del p

proc contains(live: Live, path: string): bool = path in live.paths

proc isLive(live: Live, path: string): bool =
  ## Is this location still wanted? A path is live if it is in the set, or if
  ## any PREFIX of it is — `b` being live means every field of b is.
  if path.len == 0: return true          # unnameable: assume the worst
  if path in live: return true
  for p in path.parents:
    if p in live: return true
  # ...and a path is also live if something UNDER it is: `b` is wanted when
  # `b.ask` is, because the record is how you reach the field.
  path in live.below

proc uses(c: Ctx, e: Expr, acc: var Live)

proc usesOfAssign(c: Ctx, e: Expr, acc: var Live) =
  ## An assignment reads its value, and reads its target too UNLESS the
  ## target is a plain name.
  uses(c, e.assignVal, acc)
  if e.target != nil and e.target.kind != exkVar:
    uses(c, e.target, acc)

proc uses(c: Ctx, e: Expr, acc: var Live) =
  ## Every name this expression READS.
  if e == nil: return
  if e.kind == exkVar and e.name.len > 0:
    acc.incl(e.name)
    return
  if e.kind == exkField:
    # A call written as a field (`a.total`, `n.toStr`) reads its RECEIVER;
    # it is not the place `a.total`. The SSA graph had this wrong and the
    # oracle agreed with it, so neither caught a move of `a` before `a.total`
    # read it (value_semantics, "a method-style call reads its receiver").
    if c.res.hasCall(e):
      uses(c, c.res.call(e), acc)
      return
    let p = pathOf(e)
    if p.len > 0:
      acc.incl(p)
      # `Shape.Circle {r: i}` — a `.name {args}` the checker did not make a
      # call (a variant construction) still reads its argument. Skipped, the
      # oracle missed `i` there and proved an earlier read final that was not
      # (benches/transpile/dispatch.tuck; the graph had it right).
      uses(c, e.dotArg, acc)
      return
    # Not a nameable path (an index or a call in the chain): fall through and
    # let the receiver be used wholesale.
  if e.kind == exkAssign:
    usesOfAssign(c, e, acc)
    return
  if e.kind == exkCall and e.callee != nil and e.callee.kind == exkVar and
     c.res.declFor(e) != nil:
    for i in 0 ..< e.args.len: uses(c, e.args[i], acc)
    return                       # a fn's name holds nothing to move
  for ch in e.children: uses(c, ch, acc)

proc collectDeferReads(c: var Ctx, e: Expr) =
  ## Everything any `defer` in this body reads is live for the whole body.
  if e == nil: return
  if e.kind == exkDefer:
    var d: Live
    uses(c, e.deferBody, d)
    c.skip.incl(d)
  for ch in e.children: collectDeferReads(c, ch)

proc deadOf(used, live, skip: Live): Live =
  ## Which of these locations is nobody going to want again? Plain set
  ## difference is wrong once the set holds paths: `b.ask` is still wanted
  ## when `b` is live, and a `defer` naming `b` keeps every field of it.
  for p in used.paths:
    if isLive(live, p): continue
    if p in skip or rootOf(p) in skip: continue
    result.incl(p)
  # A ROOT whose every path is dead is itself dead, and it has to be said
  # separately: rule P asks about the WHOLE parameter, not one of
  # its fields, so stamping only `e.num.value` silently dropped the `sink`
  # off every fn that reads a parameter through a field. `isLive` already
  # answers this — a root is live if anything under it is.
  for p in used.paths:
    let r = rootOf(p)
    if r.len == 0 or r in result: continue
    if isLive(live, r) or r in skip: continue
    result.incl(r)

proc lastUseSites(c: Ctx, e: Expr, live: var Live, stamp: bool)

proc overlaps(p, q: string): bool =
  ## Does one path contain the other (`a` and `a.items`; not `a.tag`)?
  p.startsWith(q & ".") or q.startsWith(p & ".")

proc stampSites(c: Ctx, e: Expr, dead: Live) =
  ## Mark the FINAL read of each dead name inside `e`. Walks in evaluation
  ## order and keeps the last site seen, because `f(x, g(x))` reads x twice
  ## and only the second one may be moved from. A read followed, in the same
  ## statement, by a read of an overlapping path is not final either:
  ## `s.minutes + {s: s} f` reads `s.minutes` again through `s`, whether or not
  ## `s` itself is read later still.
  if e == nil: return
  var lastFor: Table[string, tuple[site: Expr, at: int]]
  var wholeAt: Table[string, int]      # where each name was last read whole
  var order = 0
  proc note(n: Expr, path: string, here: int, whole: bool) =
    ## The read `n` of `path` happens at `here`.
    if whole: wholeAt[path] = here
    if path in dead: lastFor[path] = (n, here)
  proc walk(n: Expr, at = -1) =
    ## Records the last site seen for each dead name, in evaluation order, so
    ## the final read wins. `at`: a field's receiver is read where the field
    ## is, not after it.
    if n == nil: return
    let here = if at >= 0: at else: (inc order; order)
    if n.kind == exkVar:
      note(n, n.name, here, whole = at < 0)
      return
    if n.kind == exkField and c.res.hasCall(n):
      walk(c.res.call(n))      # a call written as a field: see `uses`
      return
    if n.kind == exkField:
      let p = pathOf(n)
      if p.len > 0:
        note(n, p, here, whole = false)
        # Keep descending: the ROOT may be dead as a whole, and its stamp is
        # what rule P reads.
        walk(n.receiver, here)
        walk(n.dotArg)           # read after the receiver: see `uses`
        return
    if n.kind == exkAssign:
      walk(n.assignVal)
      if n.target != nil and n.target.kind != exkVar: walk(n.target)
      return
    for ch in n.children: walk(ch)
  walk(e)
  for p, last in lastFor:
    var readAfter = "." in p and wholeAt.getOrDefault(rootOf(p)) > last.at
    for q, other in lastFor:
      if other.at > last.at and overlaps(p, q): readAfter = true
    if not readAfter: markLastUse(c.res, last.site)

proc seqLive(c: Ctx, stmts: seq[Expr], live: var Live, stamp: bool) =
  ## A sequence, walked BACKWARD: each statement's liveOut is what the next
  ## one needs.
  for i in countdown(stmts.high, 0): lastUseSites(c, stmts[i], live, stamp)

proc loopLive(c: Ctx, cond, body: Expr, live: var Live, stamp: bool) =
  ## A loop, to a fixpoint. The body may run again, so anything the NEXT
  ## iteration reads is live at the end of this one — which is exactly what
  ## the old pass could not express and why it vetoed loops outright.
  var c2 = c
  c2.inLoop = true
  c2.afterLoop = live
  for _ in 0 ..< MaxLoopRounds:
    c2.atLoopHead = live
    var inner = live
    lastUseSites(c2, body, inner, false)
    uses(c, cond, inner)
    inner.incl c2.afterLoop
    if inner.paths == live.paths: break
    live = inner
  if stamp:
    c2.atLoopHead = live
    var last = live
    lastUseSites(c2, body, last, true)

proc readBefore(c: Ctx, cond: Expr, live: var Live, stamp: bool) =
  ## `cond` is read before whatever left `live`: stamp its dead reads, then
  ## add them.
  if stamp:
    var read: Live
    uses(c, cond, read)
    stampSites(c, cond, deadOf(read, live, c.skip))
  uses(c, cond, live)

proc ifLive(c: Ctx, e: Expr, live: var Live, stamp: bool) =
  ## Both arms see the same liveOut; the condition is read before either.
  var a = live
  lastUseSites(c, e.thenBranch, a, stamp)
  lastUseSites(c, e.elseBranch, live, stamp)
  live.incl a
  readBefore(c, e.cond, live, stamp)

proc matchLive(c: Ctx, e: Expr, live: var Live, stamp: bool) =
  ## Every arm sees the same liveOut (after its guard's reads); the subject
  ## is read before any of them.
  if e.arms.len > 0:
    let after = live
    live = Live()
    for arm in e.arms:
      var a = after
      lastUseSites(c, arm.body, a, stamp)
      live.incl a
  readBefore(c, e.subject, live, stamp)

proc exitLive(c: Ctx, e: Expr, live: var Live, stamp: bool) =
  ## An exit: nothing after it is live, only what it reads itself.
  live = Live()
  uses(c, e, live)
  if stamp: stampSites(c, e, deadOf(live, Live(), c.skip))

proc stmtLive(c: Ctx, e: Expr, live: var Live, stamp: bool) =
  ## Any other statement: what it reads, plus what is live after it — minus
  ## the name a plain `x = ...` overwrites.
  if stamp:
    # A name this statement reads and nothing after it wants is dead here.
    # A plain `x = ...` also KILLS x, but only for statements before it.
    var read: Live
    uses(c, e, read)
    stampSites(c, e, deadOf(read, live, c.skip))
  if e.kind == exkAssign and e.target != nil and e.target.kind == exkVar:
    live.excl(e.target.name)
  uses(c, e, live)

proc lastUseSites(c: Ctx, e: Expr, live: var Live, stamp: bool) =
  ## Liveness flowing backward through one statement, stamping as it goes:
  ## `live` comes in as what is wanted after it and leaves as what is before.
  if e == nil: return
  case e.kind
  of exkBlock: seqLive(c, e.stmts, live, stamp)
  of exkIf: ifLive(c, e, live, stamp)
  of exkMatch: matchLive(c, e, live, stamp)
  of exkWhile: loopLive(c, e.whileCond, e.whileBody, live, stamp)
  of exkFor:
    loopLive(c, nil, e.body, live, stamp)
    uses(c, e.iterable, live)
  of exkBreak: live = c.afterLoop
  of exkContinue: live = c.atLoopHead
  of exkReturn, exkRaise: exitLive(c, e, live, stamp)
  of exkDefer:
    # Its reads were hoisted into `skip` for the whole body, so it neither
    # stamps nor kills here.
    discard
  else: stmtLive(c, e, live, stamp)

proc markLivenessInto(res: Resolution, m: Module)

proc referenceFinalUses*(res: Resolution, m: Module): HashSet[NodeId] =
  ## THE ORACLE, not the pass. `ssa_liveness.markLivenessSsa` is what stamps
  ## `lastUses` now; this walk is kept, and run only under `--verify-stages`,
  ## as the independent answer the mirror is checked against.
  ##
  ## Keeping it costs a file that nothing on the hot path calls, and buys the
  ## only check on the mirror that is not the mirror's own opinion. When the
  ## two disagree one of them is wrong, and having both is how you find out
  ## which — that is how six builder bugs were found in an afternoon.
  let saved = res.lastUses
  res.lastUses = initHashSet[NodeId]()
  markLivenessInto(res, m)
  result = res.lastUses
  res.lastUses = saved

proc markLivenessInto(res: Resolution, m: Module) =
  ## Stamp every last use in every body this module declares.
  for d in m.decls:
    if d == nil: continue
    var body: Expr
    case d.kind
    of dkFn: body = d.fnBody
    of dkTask: body = d.fnBody
    else: discard
    if body == nil: continue
    var c = Ctx(res: res)
    collectDeferReads(c, body)
    var empty: Live
    lastUseSites(c, body, empty, true)
