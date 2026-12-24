# compiler/ssa_query.nim
#
# QUESTIONS ASKED OF THE VALUE GRAPH. Construction is `ssa_build.nim`; the
# types are `ssa_ir.nim`.
#
# Separate from both because the questions outnumber the construction and
# change for different reasons: a new consumer adds a query, it does not
# touch the algorithm.
#
# ---------------------------------------------------------------------------
# WHAT BLOCKS BOUGHT
# ---------------------------------------------------------------------------
#
# Every question here used to be string surgery on a `'/'`-joined region
# chain. "Can a read in A be followed by a read in B" was `split('/')`, then
# `split(':')`, then prefix comparison. With real blocks it is REACHABILITY,
# which is what it always was:
#
#   does this read repeat?      -> is its block on a cycle the definition
#                                  is not on
#   can both reads happen?      -> is either block reachable from the other
#   is anything after this arm? -> does the arm's exit reach the join
#
# The old encoding could answer the first two only for the shapes its author
# thought of. This answers them for any graph the builder can produce.
import tables, sets, strutils, algorithm
import ast
import ssa_ir

# --- the graph, forwards ----------------------------------------------------

proc successors*(fn: SsaFn): seq[seq[BlockId]] =
  ## `preds` inverted. Built on demand rather than maintained, because the
  ## construction only ever needs the backwards edges and a stale forward
  ## list would be one more thing to keep in step.
  result = newSeq[seq[BlockId]](fn.blocks.len)
  for b in fn.blocks:
    for p in b.preds:
      result[int32(p)].add b.id

# --- last use --------------------------------------------------------------
#
# ONE QUESTION, asked by following the buffer: after this read, can control
# reach another read of the SAME BUFFER?
#
# The buffer does not keep one SSA name. At a join it becomes the phi — but
# only along the edge that carries it; on the other edges the phi is some
# other buffer. Round a loop it comes back as the head phi only if nothing
# on that path replaced it. So the walk carries the buffer's CURRENT NAME
# with it and re-derives it at every block boundary:
#
#   entering a block that has a phi for the place:
#       the phi's operand for THIS edge is our name -> the phi is our name now
#       it is anything else                         -> the buffer ends here
#   entering any other block:                       -> same name
#   entering the block that DEFINES our name, not as a phi:
#       the definition runs again and makes a new buffer -> ends here
#       (except a field of a named root: `b.lo` of an unchanged `b` is the
#       same field every time; `items[i]` or a `for` element is not)
#
# Any read of the current name on the way means the read was not the last.
#
# This replaced five separate rules — "a read in a loop repeats", "unless the
# definition is in the loop too", "unless the phi carries itself", "reads in
# a phi's own block are the next turn's", "and follow reads through joins".
# Each was right for the shapes it was written against, and `keep` in the
# generics suite was the shape between them: `out` carried round a loop, read
# only on the path that replaces it. Following the buffer answers all six.

type Holder = tuple[blk: BlockId, v, root: ValueId]
  ## Where the walk is, the buffer's current name, and — for a field — the
  ## current name of the record it is a field of (NoValue once that record
  ## is gone, or when the name is not a field).

proc phiIndex(fn: SsaFn): Table[(int32, Place), ValueId] =
  ## The live phi, if any, for each (block, place).
  for v in fn.values:
    if v.def.kind == dkPhi and v.def.inputs.len > 0:
      result[(int32(v.blk), v.place)] = v.id

proc isField(fn: SsaFn, v: ValueId): bool =
  ## Is `v` a field of another value — a projection with an input record —
  ## rather than a whole local?
  let d = fn.values[int32(v)].def
  d.kind == dkProject and d.inputs.len > 0

proc across(fn: SsaFn, phis: Table[(int32, Place), ValueId],
            src, dst: BlockId, v: ValueId): ValueId =
  ## `v` leaving `src` for `dst` through the joins only: the phi it becomes,
  ## itself if there is no phi for its place, NoValue if the phi there takes
  ## something else on this edge.
  let key = (int32(dst), fn.values[int32(v)].place)
  if key notin phis: return v
  let phi = fn.values[int32(phis[key])]
  let preds = fn.blocks[int32(dst)].preds
  doAssert preds.len == phi.def.inputs.len,
    "ssa_query: phi " & $phi.id & " has " & $phi.def.inputs.len &
    " operands for " & $preds.len & " predecessors"
  for k, p in preds:
    if p == src and phi.def.inputs[k] == v: return phi.id
  NoValue

proc carry(fn: SsaFn, phis: Table[(int32, Place), ValueId],
           h: Holder, dst: BlockId): Holder =
  ## The buffer named `h.v` leaving `h.blk` for `dst`: what it is called
  ## there, with NoValue in `v` if it does not get there.
  result = (dst, fn.across(phis, h.blk, dst, h.v), NoValue)
  if not result.v.isSet: return
  if h.root.isSet:
    result.root = fn.across(phis, h.blk, dst, h.root)
    # The record itself is replaced here: a new record, new fields.
    let r = fn.values[int32(h.root)]
    if dst == r.blk and r.def.kind != dkPhi: result.root = NoValue
  let val = fn.values[int32(result.v)]
  if dst != val.blk or val.def.kind == dkPhi or result.v != h.v: return
  # RE-ENTERING THE DEFINITION. It runs again. For a call, a literal, a
  # construction, an element (`items[i]`, a `for` binding) that is a new
  # buffer. For a field it is the SAME buffer exactly when the record it is
  # read out of is still the same record — which the walk has been carrying.
  if fn.isField(result.v) and result.root.isSet and
     result.root == val.def.inputs[0]:
    return
  result.v = NoValue

# HOW FAR A WALK CAN MATTER. Asked of every read, a walk over the rest of the
# body made a body's cost the square of its length. Blocks are ranked so that
# no edge goes to a lower rank (the blocks of a loop share one), and each value
# knows the highest rank any read of it, or of a phi it may become, stands at:
# past that no walk can find one.

proc rankOf(succ: seq[seq[BlockId]]): seq[int] =
  ## Each block's rank: its strongly connected component, in topological
  ## order (Tarjan, with a stack of its own: a body may be very long).
  let n = succ.len
  var order, low = newSeq[int](n)        # 0: not visited
  var open = newSeq[bool](n)
  var path: seq[int]
  var count, comps = 0
  result = newSeq[int](n)
  for start in 0 ..< n:
    if order[start] != 0: continue
    var work = @[(blk: start, next: 0)]
    while work.len > 0:
      let b = work[^1].blk
      if work[^1].next == 0:
        inc count
        order[b] = count
        low[b] = count
        path.add b
        open[b] = true
      if work[^1].next < succ[b].len:
        let s = int(int32(succ[b][work[^1].next]))
        inc work[^1].next
        if order[s] == 0: work.add (blk: s, next: 0)
        elif open[s]: low[b] = min(low[b], order[s])
        continue
      if low[b] == order[b]:
        inc comps
        while true:
          let m = path.pop()
          open[m] = false
          result[m] = -comps             # found last first
          if m == b: break
      discard work.pop()
      if work.len > 0: low[work[^1].blk] = min(low[work[^1].blk], low[b])

const Unread = low(int)

proc lastReads(fn: SsaFn, rank: seq[int]): seq[int] =
  ## For each value, the highest rank it is read at, under its own name or
  ## that of a phi it may become; `Unread` if it never is.
  result = newSeq[int](fn.values.len)
  var work: seq[ValueId]
  for v in fn.values:
    result[int32(v.id)] = Unread
    for u in v.uses:
      result[int32(v.id)] = max(result[int32(v.id)], rank[int32(u.blk)])
    if v.def.kind == dkPhi: work.add v.id
  # A phi's reads are its operands'. Last made first, so most need one visit.
  while work.len > 0:
    let phi = work.pop()
    for op in fn.values[int32(phi)].def.inputs:
      if result[int32(op)] < result[int32(phi)]:
        result[int32(op)] = result[int32(phi)]
        if fn.values[int32(op)].def.kind == dkPhi: work.add op

type Flow = object
  ## What the walks read: the graph forwards, its phis, and how far to go.
  succ: seq[seq[BlockId]]
  phis: Table[(int32, Place), ValueId]
  rank, lastRead: seq[int]

proc flowOf(fn: SsaFn): Flow =
  result.succ = fn.successors()
  result.phis = fn.phiIndex()
  result.rank = rankOf(result.succ)
  result.lastRead = fn.lastReads(result.rank)

proc readAgain(fn: SsaFn, f: Flow, v: ValueId, start: BlockId): bool =
  ## Leaving `start` with the buffer named `v`, is it ever read again?
  if f.lastRead[int32(v)] < f.rank[int32(start)]: return false
  let root = if fn.isField(v): fn.values[int32(v)].def.inputs[0] else: NoValue
  var seen: HashSet[Holder]
  var stack: seq[Holder]
  for s in f.succ[int32(start)]:
    let n = fn.carry(f.phis, (start, v, root), s)
    if n.v.isSet: stack.add n
  while stack.len > 0:
    let h = stack.pop()
    if f.lastRead[int32(h.v)] < f.rank[int32(h.blk)] or
       seen.containsOrIncl(h): continue
    for u in fn.values[int32(h.v)].uses:
      if u.blk == h.blk: return true
    for s in f.succ[int32(h.blk)]:
      let n = fn.carry(f.phis, h, s)
      if n.v.isSet: stack.add n
  false

proc laterInBlock(v: Value, i: int): bool =
  ## Another read of the same value further down the same block.
  for w in v.uses:
    if w.blk == v.uses[i].blk and w.order > v.uses[i].order: return true
  false

proc baseOf(fn: SsaFn, v: ValueId): ValueId =
  ## The record value a projection is read out of, followed to the whole
  ## value it starts from (`a.items.data` -> `a`); `v` itself if it is whole.
  result = v
  while fn.isField(result): result = fn.values[int32(result)].def.inputs[0]

proc overlaps(p, q: Place): bool =
  ## Does one place contain the other (`a` and `a.items`; not `a.tag`)?
  p == q or p.startsWith(q & ".") or q.startsWith(p & ".")

proc overlapping(fn: SsaFn): Table[ValueId, seq[ValueId]] =
  ## For each value, the others read out of the same record version whose
  ## places overlap its own: reading one reads the other's storage.
  var byBase: Table[ValueId, seq[ValueId]]
  for v in fn.values:
    if v.uses.len > 0: byBase.mgetOrPut(fn.baseOf(v.id), @[]).add v.id
  for _, group in byBase:
    for a in group:
      for b in group:
        if a != b and overlaps(fn.values[int32(a)].place,
                               fn.values[int32(b)].place):
          result.mgetOrPut(a, @[]).add b

proc reaches(f: Flow, start, target: BlockId): bool =
  ## Can control get from `start` to `target` (through at least one edge)?
  var seen: HashSet[BlockId]
  var stack = f.succ[int32(start)]
  while stack.len > 0:
    let b = stack.pop()
    if b == target: return true
    if f.rank[int32(b)] > f.rank[int32(target)] or seen.containsOrIncl(b):
      continue
    for s in f.succ[int32(b)]: stack.add s
  false

proc readAfter(fn: SsaFn, f: Flow, others: seq[ValueId], place: Place,
               u: Use): bool =
  ## Is any of `others` read after the read `u`: later in its block, or
  ## once control leaves it, as the same buffer (a loop's next turn reads a
  ## new version, which is not this one)?
  ##
  ## `b.c = {s: b.c.t} R` does not read `b.c.t` again by storing into `b.c`:
  ## the value is bound first, the part it took emptied, and then stored
  ## (ownership_write.resetBeforeStore).
  for o in others:
    let holds = place.startsWith(fn.values[int32(o)].place & ".")
    for w in fn.values[int32(o)].uses:
      if w.blk == u.blk and w.order > u.order and not (w.store and holds):
        return true
    if fn.readAgain(f, o, u.blk): return true
    # `others` are read out of the SAME record version as `u`. One first
    # named in a later block (`if c: r = q.xs.len` after `var m = q`) has no
    # value yet where `u` is, so carrying it across the edge found nothing and
    # `var m = q` looked final — Nim moved `q` and read an empty `q.xs` (audit
    # O4). Any read of it in a block reachable from here reads that buffer.
    for w in fn.values[int32(o)].uses:
      if w.blk != u.blk and f.reaches(u.blk, w.blk): return true
  false

proc finalUses*(fn: SsaFn): HashSet[NodeId] =
  ## The reads after which the buffer they read is never read again: not as
  ## the same value, and not through an overlapping place read out of the
  ## same record (`var b = a` is no final read of `a` when `a.items` is
  ## read after it, and `a.items` none when `a` is).
  ##
  ## Sibling arms need no rule: neither reaches the other. A `defer` does: it
  ## runs at scope exit, after every read the graph can see, so a root it
  ## names has no final read at all.
  let f = fn.flowOf()
  let related = fn.overlapping()
  for v in fn.values:
    if v.uses.len == 0: continue
    if rootOf(v.place) in fn.deferredRoots: continue
    for i, u in v.uses:
      if v.laterInBlock(i): continue
      if fn.readAgain(f, v.id, u.blk): continue
      if fn.readAfter(f, related.getOrDefault(v.id), v.place, u): continue
      result.incl u.at

# --- structural invariants --------------------------------------------------

proc blockErrors(fn: SsaFn): seq[string] =
  ## Every block must be sealed (all its predecessors known) and every
  ## predecessor must name a real block.
  for b in fn.blocks:
    if not b.sealed:
      result.add "block " & b.label & " left unsealed"
    for p in b.preds:
      if not p.isSet or int32(p) >= fn.blocks.len:
        result.add "block " & b.label & " has a bogus predecessor"

proc phiErrors(fn: SsaFn, v: Value): seq[string] =
  ## A live phi has one operand per predecessor of its block, never exactly
  ## one (a trivial phi left in place), and only operands of its own place.
  # A LIVE phi has at least two operands; one means `tryRemoveTrivialPhi` did
  # not run, which is how five versions of an unchanging `exit` happened.
  # Zero means it was removed and the slot is a tombstone.
  if v.def.inputs.len > 1 and
     v.def.inputs.len != fn.blocks[int32(v.blk)].preds.len:
    result.add $v.id & " (" & v.place & ") has " & $v.def.inputs.len &
               " operands for " & $fn.blocks[int32(v.blk)].preds.len &
               " predecessors"
  if v.def.inputs.len == 1:
    result.add $v.id & " (" & v.place & ") is a trivial phi left in place"
  for op in v.def.inputs:
    if not op.isSet or int32(op) >= fn.values.len:
      result.add $v.id & " has a bogus phi operand"
      continue
    # An operand must belong to the SAME place. A phi merging `b.ask` with
    # `b.bid` is meaningless, and it happened.
    if fn.values[int32(op)].place != v.place:
      result.add $v.id & " (" & v.place & ") merges operand from " &
                 fn.values[int32(op)].place

proc isTombstone(v: Value): bool =
  ## A phi `tryRemoveTrivialPhi` removed: no operands, no uses.
  v.def.kind == dkPhi and v.def.inputs.len == 0

proc useErrors(fn: SsaFn, v: Value): seq[string] =
  ## Every recorded read of `v` sits in a real block and is indexed by
  ## `byNode` as a read of `v` itself — the use lists and the front door agree.
  # THE FRONT DOOR AGREES WITH THE USE LISTS. A consumer asks `byNode` which
  # value a read saw; `finalUses` answers from the value's own `uses`. If
  # they disagree, the move decision and the read it is about describe two
  # different buffers. `let a = s` once overwrote the read of `s` with `a`.
  for u in v.uses:
    if not u.blk.isSet or int32(u.blk) >= fn.blocks.len:
      result.add $v.id & " (" & v.place & ") is read in a bogus block"
    if u.at notin fn.byNode:
      result.add $v.id & " (" & v.place & ") has a read the front door " &
                 "does not index"
    elif fn.byNode[u.at] != v.id:
      result.add $v.id & " (" & v.place & ") has a read the front door " &
                 "attributes to " & $fn.byNode[u.at]

proc inputErrors(fn: SsaFn, v: Value): seq[string] =
  ## No input of `v` is a removed phi: removal must reroute every reference to
  ## the tombstone, or a consumer reads a value that no longer exists.
  # NOTHING POINTS AT A REMOVED PHI. Removal reroutes every reference; a
  # projection once kept its input on the tombstone (`f.test` of a parked
  # `f`), so ownership read a value that no longer existed.
  for op in v.def.inputs:
    if not op.isSet or int32(op) >= fn.values.len: continue  # phiErrors says
    if fn.values[int32(op)].isTombstone:
      result.add $v.id & " (" & v.place & ") takes input from removed phi " &
                 $op

proc structuralErrors*(fn: SsaFn): seq[string] =
  ## What must be true of any graph this builder produces. Checked under
  ## `--verify-stages`, and each line here is a bug that happened.
  result = blockErrors(fn)
  for v in fn.values:
    if v.isTombstone:
      if v.uses.len > 0:
        result.add $v.id & " (" & v.place & ") is a removed phi still read"
      continue
    result.add useErrors(fn, v)
    result.add inputErrors(fn, v)
  for v in fn.values:
    case v.def.kind
    of dkPhi: result.add phiErrors(fn, v)
    of dkUndef:
      result.add $v.id & " (" & v.place & ") is Undef — read before any " &
                 "definition reaches it"
    else: discard
  for node, vid in fn.byNode:
    if not vid.isSet or int32(vid) >= fn.values.len:
      result.add "byNode points at a value that does not exist"

# --- rendering --------------------------------------------------------------

proc defText(fn: SsaFn, v: Value): string =
  ## How a value's definition prints in a dump: its kind without the `dk`
  ## prefix, lower-cased, then its inputs in parens.
  result = ($v.def.kind)[2 .. ^1].toLowerAscii
  if v.def.inputs.len > 0:
    var ins: seq[string]
    for i in v.def.inputs: ins.add $i
    result.add "(" & ins.join(", ") & ")"

proc render*(fn: SsaFn): string =
  ## The graph as a reader wants it, and as the goldens pin it: every block
  ## with its predecessors, every live value with where it came from, and
  ## every read by source position with the FINAL verdict beside it.
  ##
  ## Stable on purpose. No NodeIds (they depend on how much of the program
  ## was parsed first) and no removed phis (a tombstone is a construction
  ## detail); value and block numbers stay, because a phi's operands are
  ## meaningless without them.
  let final = fn.finalUses()
  result = "fn " & fn.name & "\n"
  for b in fn.blocks:
    var ps: seq[string]
    for p in b.preds: ps.add $p
    result.add "  " & $b.id & " " & b.label &
               (if ps.len > 0: " <- " & ps.join(" ") else: "") &
               (if b.exits: "  [exits]" else: "") & "\n"
  for v in fn.values:
    if v.def.kind == dkPhi and v.def.inputs.len == 0: continue  # removed
    var reads: seq[string]
    for u in v.uses:
      reads.add $u.line & ":" & $u.col & (if u.at in final: " FINAL" else: "")
    result.add "  " & alignLeft($v.id, 4) & " " &
               alignLeft(v.place & "." & $v.version, 14) & " = " &
               alignLeft(fn.defText(v), 18) & " in " & $v.blk
    if reads.len > 0: result.add "  reads " & reads.join(", ")
    result.add "\n"
  if fn.deferredRoots.len > 0:
    var roots: seq[string]
    for r in fn.deferredRoots: roots.add r
    roots.sort()
    result.add "  deferred: " & roots.join(" ") & "\n"
