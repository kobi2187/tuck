# compiler/arith_fits.nim
#
# AN OVERFLOW CHECK THAT CANNOT FAIL IS NOT EMITTED. `+ - *` on `int` traps
# when the result does not fit (#246). Often it cannot fail to fit:
#
#   for i in 0 ..< n:          i is at most the largest int less one
#     s = s + xs[i + 1]        so `i + 1` fits; `s + ..` is not known to
#
#   fn fib({n: int}) -> int:
#     if n < 2: return n
#     return ({n: n - 1} fib) + ({n: n - 2} fib)      n is 2 or more here
#
# This pass gives every name of a body the range its values lie in, and marks
# each operator whose exact result is inside its type (`aaFits`); the emitters
# print those plain.
#
# WHERE A RANGE COMES FROM
#   - a number; the type (`u8 ^int` is 0..255, an unknown `int` is any int);
#   - `.len`, which is not negative; `% m`, which is less than `m`;
#   - a `for` over a range, from its bounds;
#   - a local, from everything stored in it anywhere in the body;
#   - a condition on a local, inside its branch or loop and, when the branch
#     leaves, after it, up to where the local is written.
# A name that is written where this pass does not look is any value of its type.
#
# THE WIDTH OF `int` is the target's: 32 bits on a Cortex-M. The emitted text
# is the same for all of them, so a mark needs the proof to hold at both.
import std/[tables, sets]
from std/strutils import parseBiggestInt, replace
import ast, ast_ops, ast_query
import resolution
from typecheck_flow import alwaysExits

type
  Range = object
    ## The values from `lo` to `hi`; none at all when `lo > hi`.
    lo, hi: int64

  Fits = object
    res: Resolution
    wide: bool                      ## `int` has 64 bits
    names: Table[string, Range]     ## each local of the body
    followed: HashSet[string]       ## every write to these stands in the body
    known: Table[string, Range]     ## what the conditions around here say
    marking: bool                   ## in the walk, where what is known holds
    fit: HashSet[NodeId]            ## operators whose result fits
    done: Table[NodeId, Range]
      ## the walk's sums so far. Each stands under what was known when it was
      ## walked, which is where its parent asks for it again.

const
  Any = Range(lo: low(int64), hi: high(int64))
  Ranged = ["int", "i64", "i32", "i16", "i8", "u32", "u16", "u8"]
    ## The types followed. A `u64` goes past what a Range holds, and a type of
    ## the program's own may wrap or saturate: each is `Any`, and so is all
    ## that is computed in it.
  Empty = Range(lo: 1, hi: 0)
  Rounds = 4      ## how often a local may grow before it is any value

proc isEmpty(r: Range): bool = r.lo > r.hi

proc join(a, b: Range): Range =
  if a.isEmpty: b
  elif b.isEmpty: a
  else: Range(lo: min(a.lo, b.lo), hi: max(a.hi, b.hi))

proc meet(a, b: Range): Range =
  Range(lo: max(a.lo, b.lo), hi: min(a.hi, b.hi))

# --- exact arithmetic on the ends -----------------------------------------------

type Exact = tuple[ok: bool, v: int64]

proc sum(a, b: int64): Exact =
  let r = cast[int64](cast[uint64](a) + cast[uint64](b))
  if (b >= 0) == (r >= a): (true, r) else: (false, 0'i64)

proc difference(a, b: int64): Exact =
  let r = cast[int64](cast[uint64](a) - cast[uint64](b))
  if (b >= 0) == (r <= a): (true, r) else: (false, 0'i64)

proc product(a, b: int64): Exact =
  if a == 0 or b == 0: return (true, 0'i64)
  if low(int64) in [a, b] or abs(a) > high(int64) div abs(b): return
  (true, a * b)

proc exact(op: BinOp, a, b: int64): Exact =
  ## `a op b`, or not ok when 64 bits do not hold it.
  case op
  of boAdd: sum(a, b)
  of boSub: difference(a, b)
  of boMul: product(a, b)
  else: (false, 0'i64)

proc over(op: BinOp, a, b: Range): tuple[ok: bool, r: Range] =
  ## Every `x op y`; not ok when one of them has no 64-bit value. The extremes
  ## of `+ - *` stand at the ends.
  result.ok = true
  result.r = Empty
  for x in [a.lo, a.hi]:
    for y in [b.lo, b.hi]:
      let e = exact(op, x, y)
      if not e.ok: return (false, Empty)
      result.r = result.r.join(Range(lo: e.v, hi: e.v))

# --- the range of an expression ---------------------------------------------------

proc ofType(f: Fits, t: Type): Range =
  ## Any value of `t`.
  result = Any
  if t == nil or t.kind != tkNamed: return
  case t.name
  of "int":
    if not f.wide: result = Range(lo: low(int32), hi: high(int32))
  of "i32": result = Range(lo: low(int32), hi: high(int32))
  of "i16": result = Range(lo: low(int16), hi: high(int16))
  of "i8": result = Range(lo: low(int8), hi: high(int8))
  of "u32": result = Range(lo: 0, hi: int64(high(uint32)))
  of "u16": result = Range(lo: 0, hi: int64(high(uint16)))
  of "u8": result = Range(lo: 0, hi: int64(high(uint8)))
  else: discard

proc isInt(t: Type): bool =
  t != nil and t.kind == tkNamed and t.name in ["int", "i64"]

proc within(a, b: Range): bool = a.lo >= b.lo and a.hi <= b.hi

proc rangeOf(f: var Fits, e: Expr): Range

proc literal(f: Fits, e: Expr): Range =
  result = f.ofType(f.res.typeFor(e))
  if e.litKind != lkInt: return
  try:
    let v = parseBiggestInt(e.litValue.replace("_", ""))
    result = Range(lo: v, hi: v)
  except ValueError: discard      # `0xFF`: any value of its type

proc remainder(a, b, all: Range): Range =
  ## `a % b` has the sign of `a` and is smaller than `b`.
  if b.lo <= 0: return all
  result = Range(lo: (if a.lo >= 0: 0'i64 else: -(b.hi - 1)),
                 hi: (if a.hi <= 0: 0'i64 else: b.hi - 1))
  if a.lo >= 0: result.hi = min(result.hi, a.hi)

proc quotient(a, b, all: Range): Range =
  ## `a /i b` is no further from zero than `a`, for a positive `b`.
  if b.lo <= 0: return all
  Range(lo: (if a.lo >= 0: 0'i64 else: a.lo div b.lo),
        hi: (if a.hi <= 0: 0'i64 else: a.hi div b.lo))

proc binary(f: var Fits, e: Expr): Range =
  let all = f.ofType(f.res.typeFor(e))
  let a = f.rangeOf(e.left)
  let b = f.rangeOf(e.right)
  if a.isEmpty or b.isEmpty: return Empty
  case e.binOp
  of boAdd, boSub, boMul:
    let (ok, r) = over(e.binOp, a, b)
    if not ok or not r.within(all): return all
    if f.marking and f.res.typeFor(e).isInt: f.fit.incl e.id
    r
  of boMod: remainder(a, b, all)
  of boDivInt: quotient(a, b, all)
  else: all

proc binaryOnce(f: var Fits, e: Expr): Range =
  ## `binary`, asked once of each operator on the walk (`Fits.done`).
  if not f.marking or not e.id.isSet: return f.binary(e)
  if e.id notin f.done: f.done[e.id] = f.binary(e)
  f.done[e.id]

proc named(f: Fits, e: Expr): Range =
  result = f.names.getOrDefault(e.name, f.ofType(f.res.typeFor(e)))
  if f.res.isOwnerField(e): result = f.ofType(f.res.typeFor(e))
  elif e.name in f.known: result = result.meet(f.known[e.name])

proc isLength(f: Fits, e: Expr): bool =
  ## `xs.len` of a list or a text, as a field or as the call it means.
  let (name, of0) =
    if e.kind == exkField: (e.fieldName, e.receiver)
    elif e.kind == exkCall and e.callee != nil and e.callee.kind == exkVar and
         e.args.len == 1: (e.callee.name, e.args[0])
    else: ("", nil)
  if name notin ["len", "count"]: return false
  let t = f.res.typeFor(of0)
  seqElem(t) != nil or (t != nil and t.kind == tkNamed and t.name == "str")

proc printedAs(f: Fits, e: Expr): Expr =
  ## The call that stands in `e`'s place, or `e`.
  if e.kind != exkCall and f.res.hasCall(e): f.res.call(e) else: e

proc rangeOf(f: var Fits, e: Expr): Range =
  ## Every value `e` can have. Marks the operators under it as it goes.
  if e == nil: return Any
  let t = f.res.typeFor(e)
  if t == nil or t.kind != tkNamed or t.name notin Ranged: return Any
  let n = f.printedAs(e)
  let all = f.ofType(t)
  if f.isLength(n): return Range(lo: 0, hi: all.hi)
  case n.kind
  of exkLit: f.literal(n)
  of exkVar: f.named(n)
  of exkBinary: f.binaryOnce(n)
  of exkUnary:
    if n.unaryOp != uoNeg: return all
    let (ok, r) = over(boSub, Range(lo: 0, hi: 0), f.rangeOf(n.operand))
    if ok and r.within(all): r else: all
  of exkCast:
    # A conversion that keeps the value; any other may change it.
    let r = f.rangeOf(n.castOperand)
    if r.within(all): r else: all
  else: all

# --- the locals -------------------------------------------------------------------

proc stored(f: Fits, name: string, t: Type, r: Range, was: Table[string, Range],
            round: int): Range =
  ## `name` after a store of `r`: grown, or any value once it has grown for
  ## too long.
  result = was.getOrDefault(name, Empty).join(r)
  if round >= Rounds and result != was.getOrDefault(name, Empty):
    result = f.ofType(t)

proc loopRange(f: var Fits, loop: Expr): Range =
  ## What a `for` over a range gives its name.
  let it = loop.iterable
  let lo = f.rangeOf(it.left)
  let hi = f.rangeOf(it.right)
  if lo.isEmpty or hi.isEmpty: return Empty
  let last = if it.binOp == boRangeExcl: exact(boSub, hi.hi, 1) else: (true, hi.hi)
  if last.ok: Range(lo: lo.lo, hi: last.v) else: Empty

proc isRange(e: Expr): bool =
  e != nil and e.kind == exkBinary and e.binOp in {boRangeExcl, boRangeIncl}

type Locals = object
  stores: seq[Expr]               ## every assignment to a whole local
  loops: seq[Expr]                ## every `for` over a range
  declared, other: HashSet[string]  ## given a value here; given one elsewhere

proc bindsIn(p: Pattern, acc: var HashSet[string]) =
  if p == nil: return
  case p.kind
  of pkVar, pkBind: acc.incl p.name
  of pkTypeTest: acc.incl p.bindAs
  of pkTuple:
    for q in p.elems: bindsIn(q, acc)
  of pkRecord:
    for (_, q) in p.fields: bindsIn(q, acc)
  of pkOr:
    for q in p.alternatives: bindsIn(q, acc)
  of pkWild, pkLit: discard

proc noteStore(l: var Locals, n: Expr) =
  ## An assignment; a store into a part of a local is no store of a number.
  if n.target == nil or n.target.kind != exkVar: return
  l.stores.add n
  if n.takes: l.other.incl n.target.name
  elif n.isDecl: l.declared.incl n.target.name

proc noteLoop(l: var Locals, n: Expr) =
  if n.iterable.isRange and n.iter != nil and n.iter.kind == pkVar:
    l.loops.add n
    l.declared.incl n.iter.name
  else: bindsIn(n.iter, l.other)

proc noteOther(l: var Locals, n: Expr) =
  ## The other nodes that bind a name or empty a place.
  if n.kind == exkMatch:
    for a in n.arms: bindsIn(a.pattern, l.other)
  elif n.kind == exkSelect:
    for a in n.selArms:
      for p in a.binding: l.other.incl p.name
  elif n.kind == exkReset:
    for m in n.nodes:
      if m.kind == exkVar: l.other.incl m.name

proc localsOf(res: Resolution, body: Expr): Locals =
  for n in body.printed(res):
    if n.kind == exkAssign: result.noteStore(n)
    elif n.kind == exkFor: result.noteLoop(n)
    else: result.noteOther(n)

proc solve(f: var Fits, l: Locals) =
  ## The range of every local, from all that is stored in it: grown until
  ## nothing changes.
  var round = 0
  var changed = true
  while changed:
    changed = false
    let was = f.names
    for s in l.stores:
      let name = s.target.name
      if name notin l.declared or name in l.other: continue
      f.names[name] = f.stored(name, f.res.typeFor(s.target),
                               f.rangeOf(s.assignVal), f.names, round)
    for s in l.loops:
      if s.iter.name in l.other: continue
      f.names[s.iter.name] = f.stored(s.iter.name, f.res.typeFor(s.iterable.left),
                                      f.loopRange(s), f.names, round)
    if f.names != was: changed = true
    inc round

# --- what a condition says ----------------------------------------------------------

proc opposite(op: BinOp): BinOp =
  case op
  of boLt: boGe
  of boGe: boLt
  of boGt: boLe
  of boLe: boGt
  of boEq: boNeq
  of boNeq: boEq
  else: op

proc mirrored(op: BinOp): BinOp =
  case op
  of boLt: boGt
  of boGt: boLt
  of boLe: boGe
  of boGe: boLe
  else: op

proc learnName(f: var Fits, name: Expr, op: BinOp, other: Expr) =
  ## `name op other` holds. `other` was computed before that was known, so
  ## nothing in it is marked here.
  if name.kind != exkVar or name.name notin f.followed or
     f.res.isOwnerField(name): return
  let marking = f.marking
  f.marking = false
  let r = f.rangeOf(other)
  f.marking = marking
  if r.isEmpty: return
  var k = Any
  case op
  of boLt: k.hi = (if r.hi == low(int64): r.hi else: r.hi - 1)
  of boLe: k.hi = r.hi
  of boGt: k.lo = (if r.lo == high(int64): r.lo else: r.lo + 1)
  of boGe: k.lo = r.lo
  of boEq: k = r
  else: return
  f.known[name.name] = f.known.getOrDefault(name.name, k).meet(k)

proc learn(f: var Fits, cond: Expr, holds: bool) =
  ## What `cond` being true (or false) says of names that never change.
  if cond == nil: return
  if cond.kind == exkUnary and cond.unaryOp == uoNot:
    f.learn(cond.operand, not holds)
  if cond.kind != exkBinary: return
  if cond.binOp == (if holds: boAnd else: boOr):
    f.learn(cond.left, holds)
    f.learn(cond.right, holds)
  elif cond.binOp in {boLt, boLe, boGt, boGe, boEq, boNeq}:
    let op = if holds: cond.binOp else: cond.binOp.opposite
    f.learnName(cond.left, op, cond.right)
    f.learnName(cond.right, op.mirrored, cond.left)

# --- the walk -------------------------------------------------------------------------

proc walk(f: var Fits, e: Expr)

proc walkParts(f: var Fits, e: Expr) =
  for c in e.children: f.walk(c)
  if e.kind != exkCall and f.res.hasCall(e): f.walk(f.res.call(e))

proc under(f: var Fits, cond: Expr, holds: bool, body: Expr) =
  ## `body`, where `cond` is known.
  let outer = f.known
  f.learn(cond, holds)
  f.walk(body)
  f.known = outer

proc forgetWritten(f: var Fits, e: Expr) =
  ## What `e` may have stored over is no longer known.
  if f.known.len == 0 or e == nil: return
  for n in e.printed(f.res):
    if n.kind == exkAssign and n.target != nil and n.target.kind == exkVar:
      f.known.del n.target.name

proc walkLoop(f: var Fits, loop, cond, body: Expr) =
  ## A body that runs again: what an earlier round wrote is not known in it.
  let outer = f.known
  f.forgetWritten(loop)
  f.walk(cond)
  f.under(cond, true, body)
  f.known = outer

proc walkBlock(f: var Fits, e: Expr) =
  ## Statement by statement; each is walked with what holds before it.
  let outer = f.known
  for s in e.stmts:
    f.walk(s)
    f.forgetWritten(s)
    if s != nil and s.kind == exkIf and s.elseBranch == nil and
       alwaysExits(s.thenBranch):
      f.learn(s.cond, false)          # still here: it was false
  f.known = outer

proc walk(f: var Fits, e: Expr) =
  ## Every operator under `e`, with what is known where it stands.
  if e == nil: return
  case e.kind
  of exkBlock: f.walkBlock(e)
  of exkWhile: f.walkLoop(e, e.whileCond, e.whileBody)
  of exkFor:
    f.walk(e.iterable)
    f.walkLoop(e, nil, e.body)
  of exkDefer:                        # runs later, whatever is known here
    let outer = f.known
    f.known.clear
    f.walkParts(e)
    f.known = outer
  of exkIf:
    f.walk(e.cond)
    f.under(e.cond, true, e.thenBranch)
    f.under(e.cond, false, e.elseBranch)
  of exkBinary:
    if e.binOp in {boAnd, boOr}:      # the right side runs when the left says so
      f.walk(e.left)
      f.under(e.left, e.binOp == boAnd, e.right)
    else:
      f.walkParts(e)
      discard f.rangeOf(e)
  else: f.walkParts(e)

proc fitting(res: Resolution, params: seq[Param], body: Expr, wide: bool): HashSet[NodeId] =
  ## The operators of `body` whose result fits, for one width of `int`.
  var l = res.localsOf(body)
  for p in params:
    if p.name in l.declared: l.other.incl p.name     # one name, two locals
  var f = Fits(res: res, wide: wide)
  f.followed = l.declared - l.other
  for p in params:
    if p.name notin l.other: f.followed.incl p.name
  f.solve(l)
  f.marking = true
  f.walk(body)
  f.fit

proc markFitting*(res: Resolution, m: Module) =
  ## Every `+ - *` of `m` on an `int` or `i64` that cannot overflow.
  for d in m.allDecls:
    let params = if d.kind == dkFn: d.fnParams else: @[]
    for body in d.ownExprs:
      if body == nil: continue
      let both = res.fitting(params, body, true) * res.fitting(params, body, false)
      for n in body.printed(res):
        if n.id in both and res.arithMark(n) == aaPolicy: res.markArith(n, aaFits)
