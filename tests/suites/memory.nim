## Does a loop accumulate garbage?
##
## This suite exists because nothing else in the tree could ask. The Odin
## backend leaked every heap value it copied — 75 KB per message, OOM-killed
## at 13.6 GB on a 200k-order program — while passing every assertion in the
## suite (KNOWN-BUGS-EVENTS.md EV-12, issue #77). It passed because the
## programs are CORRECT: `okCheck` is clean, the emitted text is plausible,
## the exit code is right. Only the memory is wrong, and memory was the one
## thing no assertion looked at.
##
## The budgets here are deliberately loose. They are not performance
## assertions and should not be tightened into ones — each is set well above
## what a non-leaking backend needs and well below what a leaking one
## reaches, so the gap does the work and ordinary allocator variation does
## not. A budget that fails on a 2x wobble would be turned off within a
## month.
##
## Every assertion runs on all three backends, because the one that leaks is
## the one without a collector and a Nim-only check reports green.
##
## What is HERE is what holds on all three today. The copy-per-iteration loop
## that found EV-12 does not, so it lives in `known_bugs` as a `bugOpen` —
## stating the correct behaviour, failing, and reporting itself — rather than
## as a red line here.
import ../harness

proc run*(t: var T) =
  ## Registers the memory assertions: loops whose memory must stay inside a
  ## loose budget on all three backends (a leak blows through it).

  # The move path, which should allocate NOTHING per iteration: `x = f(x)`
  # hands the buffer to the twin, `append` reallocs it in place, and the same
  # buffer comes back. 2 000 000 iterations in a budget a single copy loop
  # would blow, so this fails loudly if the move ever stops firing.
  t.src """
import seq

fn grow({xs: Seq[int], v: int}) -> Seq[int]:
  var out = xs
  out = {items: out, value: v} push
  return out

fn main() -> int:
  var acc = [0]
  var i = 0
  for i < 2000000:
    acc = {xs: acc, v: i} grow
    i = i + 1
  if acc[500] != 499:
    return 1
  return 0
"""
  t.okCheck "a self-threaded append loop checks"
  t.runs "...and computes the right answer", 0
  t.hostPeakRss "...and 2M appends stay in one buffer", 131072

  # --- a MOVED twin frees the parameter it owns, and only then ------------
  #
  # The twin owns its moved parameter: the caller either transferred it
  # (movedCallInto proved the argument dead) or the wrapper handed over a
  # copy. So it may free it at exit — but ONLY if the value it returns
  # carries none of the parameter's buffers.
  #
  # The two fns below are the two sides of that, and they take DIFFERENTLY
  # NAMED parameters so the emitted frees can be told apart by name. Note a
  # PARAMETER keeps its own name in the emitted code — only declarations are
  # mangled — so these match `p.items`, not `tuck_p.items`:
  #   rebuild(p)  allocates a new seq        -> frees p.items
  #   passthru(q) returns the seq it got     -> must NOT free q.items
  #
  # `passthru` is the case that matters: freeing there frees the value the
  # caller is about to bind. An earlier version of the provenance pass
  # reported BOTH as returning fresh values, because it assumed the binding
  # `var keep = q.items` copied — which inside a twin the emitter
  # deliberately suppresses (the Odin backend).
  #
  # THE `omitsOdin` IS THE GUARD, NOT THE EXIT CODE. Tried it: making the
  # emitter free unconditionally fails the omits assertion and the program
  # still exits 7. Reading a freed `[dynamic]T` is undefined and here it
  # simply returns the old bytes, so a use-after-free of this shape does not
  # reliably show up as a wrong answer. `hostRuns` is kept because it pins
  # the arithmetic across three backends, but it is not what would catch a
  # bad free — nothing at runtime dependably is, which is the whole reason
  # the decision has to be asserted on the emitted text.
  t.src """
import seq

type Pair:
  items: Seq[int]
  n: int

fn rebuild({p: Pair, v: int}) -> Pair:
  var fresh = [0]
  fresh = {items: fresh, value: v} push
  return {items: fresh, n: p.n + 1} Pair

fn passthru({q: Pair, v: int}) -> Pair:
  var keep = q.items
  return {items: keep, n: q.n + v} Pair

fn main() -> int:
  var a = {items: [1, 2], n: 0} Pair
  a = {p: a, v: 5} rebuild
  var b = {items: [7, 8, 9], n: 0} Pair
  b = {q: b, v: 1} passthru
  return a.items.len + b.items.len + a.n + b.n
"""
  t.okCheck "both twin shapes check"
  # Rule P: `rebuild` only reads `p`, so it borrows it, and the caller frees
  # the value the call rebuilt from, once the new one exists.
  t.emitsOdin "the caller frees what a borrowing call rebuilt from",
              r"tuckNext1 := tuckˑfnˑrebuild_moved\(tuckˑvˑa, 5\)\n\s*tuckˑtypeˑPair_drop\(tuckˑvˑa\)"
  t.omitsOdin "...and the twin that hands its own back does not",
              r"tuckFree\(q\.items\)"
  # 2 + 3 + 1 + 1, pinned on all three backends.
  t.hostRuns("a freed parameter is never one the caller still reads", 7)

  # A `let` that is only read is a VIEW of what it reads (#213): no copy where
  # it is bound, no drop at the end. regex-redux's VM did `let ins = prog[pc]`
  # on every instruction, a deep copy of a record owning a Seq.
  t.src """
type Inst:
  op: int
  ranges: Seq[int]

fn weigh({prog: Seq[Inst], at: int}) -> int:
  let ins = prog[at]
  return ins.op + ins.ranges.len

fn main() -> int:
  let prog = [{op: 1, ranges: [1, 2]} Inst, {op: 2, ranges: [3]} Inst]
  return {prog: prog, at: 1} weigh
"""
  t.okCheck "a read-only let of an element checks"
  t.emits "...is the element's own bits, not a copy",
          r"tuckˑvˑins = tuckBits\(tuck_rt\.tuckAt\(prog"
  t.omits "...and nothing frees it", r"tuckDrop\(tuckˑvˑins"
  t.omitsOdin "...nor does the Odin body", r"(delete|tuckFree)\(tuckˑvˑins"
  t.hostRuns("...and it computes the same", 3)

  # The view ends where the source may change: a write to the source while the
  # binding is still read keeps the copy.
  t.src """
type Inst:
  op: int
  ranges: Seq[int]

fn old({prog: Seq[Inst]}) -> int:
  var p = prog
  let ins = p[0]
  p[0] = {op: 9, ranges: [7, 7, 7]} Inst
  return ins.op + ins.ranges.len

fn main() -> int:
  let prog = [{op: 1, ranges: [1, 2]} Inst]
  return {prog: prog} old
"""
  t.emits "a write to the source while the binding is read keeps the copy",
          r"tuckˑvˑins = tuckCopy\(tuck_rt\.tuckAt\(tuckˑvˑp"
  t.hostRuns("...and the binding sees the old value", 3)

  # A source handed to a consuming parameter is gone after the call.
  t.src """
type Inst:
  op: int
  ranges: Seq[int]

fn keep({p: Seq[Inst]}) -> Seq[Inst]:
  return p

fn after({prog: Seq[Inst]}) -> int:
  var p = prog
  let ins = p[0]
  let kept = {p: p} keep
  return ins.op + ins.ranges.len + kept.len

fn main() -> int:
  let prog = [{op: 1, ranges: [1, 2]} Inst]
  return {prog: prog} after
"""
  t.emits "a source consumed while the binding is read keeps the copy",
          r"tuckˑvˑins = tuckCopy\("
  t.hostRuns("...and the binding outlives it", 4)

  # A view that leaves the function is copied at the one place it leaves.
  t.src """
type Inst:
  op: int
  ranges: Seq[int]

fn first({prog: Seq[Inst]}) -> Inst:
  let ins = prog[0]
  return ins

fn main() -> int:
  let prog = [{op: 4, ranges: [1, 2, 3]} Inst]
  let got = {prog: prog} first
  return got.op + got.ranges.len
"""
  t.hostRuns("a view that is returned is copied there", 7)

  # A counted loop that pushes once per iteration reserves first (#210), and
  # its pushes store without asking. The loop below qualifies; the ones after
  # it each break one condition, and keep the plain push.
  t.src """
import seq

fn fill({n: int}) -> Seq[int]:
  var out: Seq[int] = []
  for i in 0 ..< n:
    out = {items: out, value: i * 2} push
  return out

fn main() -> int:
  let xs = {n: 5} fill
  return xs.len + xs[4]
"""
  t.emits "a counted loop that pushes reserves its room first",
          r"tuckReserve\(tuckˑvˑout, \(n - 0\)\)"
  t.emitsD "...and on D its pushes store without asking",
           r"rt\.tuckPushFilled\(tuckˑvˑout"
  t.emitsOdin "...and Odin reserves too",
              r"rt\.tuckReserve\(&tuckˑvˑout, \(n - 0\)\)"
  t.hostRuns("...and the filled Seq is what the loop made", 13)

  # An early exit means not every iteration pushes: no reservation.
  t.src """
import seq

fn some({n: int}) -> Seq[int]:
  var out: Seq[int] = []
  for i in 0 ..< n:
    if i == 3:
      break
    out = {items: out, value: i} push
  return out

fn main() -> int:
  let xs = {n: 10} some
  return xs.len
"""
  t.omits "a loop that can leave early reserves nothing", r"tuckReserve"
  t.hostRuns("...and still pushes only what it pushed", 3)

  # `for x in xs` knows its trip count too: xs.len.
  t.src """
import seq

fn doubled({xs: Seq[int]}) -> Seq[int]:
  var out: Seq[int] = []
  for x in xs:
    out = {items: out, value: x * 2} push
  return out

fn main() -> int:
  let d = [1, 2, 3] doubled
  return d.len + d[2]
"""
  t.emits "a for over a Seq reserves its length", r"tuckReserve\(tuckˑvˑout, len\(xs\)\)"
  t.emitsD "...and on D", r"rt\.tuckReserve\(tuckˑvˑout, xs\.length\)"
  t.emitsOdin "...and Odin", r"rt\.tuckReserve\(&tuckˑvˑout, len\(xs\)\)"
  t.hostRuns("...and the result is right", 9)

  # Many shapes of fill loop, one program: whichever get a reserve, the
  # answer is the same (610 mod 256) on every backend.
  t.src """
import seq

type P = { a: int, b: Seq[int] }

fn range1({n: int}) -> Seq[int]:
  var o: Seq[int] = []
  for i in 0 .. n:
    o = {items: o, value: i} push
  return o

fn fromField({p: P}) -> Seq[int]:
  var o: Seq[int] = []
  for x in p.b:
    o = {items: o, value: x + p.a} push
  return o

fn twoPush({xs: Seq[int]}) -> Seq[int]:
  var o: Seq[int] = []
  for x in xs:
    o = {items: o, value: x} push
    o = {items: o, value: x * 10} push
  return o

fn twoTargets({xs: Seq[int]}) -> int:
  var a: Seq[int] = []
  var b: Seq[int] = []
  for x in xs:
    a = {items: a, value: x} push
    b = {items: b, value: x * 3} push
  return a.len + b[2]

fn condPush({xs: Seq[int]}) -> Seq[int]:
  var o: Seq[int] = []
  for x in xs:
    if x > 1:
      o = {items: o, value: x} push
  return o

fn nested({xs: Seq[int]}) -> Seq[int]:
  var o: Seq[int] = []
  for x in xs:
    for y in xs:
      o = {items: o, value: x * y} push
  return o

fn prefilled({xs: Seq[int]}) -> Seq[int]:
  var o: Seq[int] = [100, 200]
  for x in xs:
    o = {items: o, value: x} push
  return o

fn readsSelf({xs: Seq[int]}) -> Seq[int]:
  var o: Seq[int] = [0]
  for x in xs:
    o = {items: o, value: o.len + x} push
  return o

fn emptyIter() -> int:
  let e: Seq[int] = []
  var o: Seq[int] = []
  for x in e:
    o = {items: o, value: x} push
  return o.len

fn sum({xs: Seq[int]}) -> int:
  var s = 0
  for x in xs:
    s = s + x
  return s

fn main() -> int:
  let xs = [1, 2, 3, 4]
  let p = { a: 5, b: [1, 2, 3] } P
  let r = {n: 3} range1
  let f = {p: p} fromField
  let t = {xs: xs} twoPush
  let c = {xs: xs} condPush
  let n = {xs: xs} nested
  let pf = {xs: xs} prefilled
  let rs = {xs: xs} readsSelf
  let tt = {xs: xs} twoTargets
  let e = emptyIter
  let s1 = {xs: r} sum
  let s2 = {xs: f} sum
  let s3 = {xs: t} sum
  let s4 = {xs: c} sum
  let s5 = {xs: n} sum
  let s6 = {xs: pf} sum
  let s7 = {xs: rs} sum
  return s1 + s2 * 2 + s3 + s4 + s5 + s6 + s7 + tt + e
"""
  t.hostRuns("every fill-loop shape computes the same", 98)

  # An empty list passed as an argument is lifted to a temp, which Nim cannot
  # type from `@[]`: the temp carries its type.
  t.src """
import seq

fn count({xs: Seq[int]}) -> int:
  return xs.len

fn main() -> int:
  return {xs: []} count
"""
  t.hostRuns("an empty list argument builds on every backend", 0)

  # `s = s + a + b` appends in place too (the chain is regrouped as
  # `s + (a + b)`): a loop of them was quadratic.
  t.src """
import str

fn main() -> int:
  var s = ""
  for i in 0 ..< 5:
    s = s + "a" + "," + "-"
  return {t: s} byteCount
"""
  t.emits "a chained concat onto the target appends in place", r"tuckStrAppend\(tuckˑvˑs"
  t.hostRuns("...and builds the same string", 15)
  t.src """
import str

fn main() -> int:
  var s = "ab"
  s = s + s + "c"
  var u = "x"
  u = "p" + u + "q"
  return {t: s} byteCount + {t: u} byteCount
"""
  t.hostRuns("a chain that reads the target elsewhere is left alone", 8)

  # `a.items = {items: a.items, value: v} push` grows the field IN PLACE, like
  # a local: it was a copy of the whole Seq per push (a graph builder that
  # kept its edge lists in a record took over a minute for 150k edges).
  t.src """
import seq

type Acc:
  items: Seq[int]
  n: int

fn build({n: int}) -> Acc:
  var a = {items: [], n: 0} Acc
  for i in 0 ..< n:
    a.items = {items: a.items, value: i} push
    a.n = a.n + 1
  return a

fn main() -> int:
  let a = {n: 100000} build
  return (a.items.len + a.items[99999] + a.n) % 200
"""
  t.emits "a push onto a field of a local appends in place", r"tuckPush\(tuckˑvˑa\.items"
  t.emitsD "...on D too", r"rt\.tuckPush\(tuckˑvˑa\.items"
  t.emitsOdin "...and Odin", r"rt\.tuckPush\(&tuckˑvˑa\.items"
  t.hostRuns("...and the field holds what was pushed", 199)

  # A loop whose accesses are proved in range once (bounds_guard): an unchecked
  # copy under the guard and the checked original otherwise. `sumTo` is run
  # with a bound inside the Seq (the unchecked copy) and one past it (the
  # guard fails, the checked copy runs, and the author's own `if` keeps it in
  # range); `shifted` has offsets; `writes` stores through the guarded copy.
  t.src """
import seq

fn sumTo({xs: Seq[int], n: int}) -> int:
  var s = 0
  for i in 0 ..< n:
    if i < xs.len:
      s = s + xs[i] * 2
  return s

fn shifted({xs: Seq[int]}) -> int:
  var s = 0
  for i in 1 ..< xs.len - 1:
    s = s + xs[i - 1] + xs[i] + xs[i + 1]
  return s

fn writes() -> int:
  var xs = [0, 0, 0, 0]
  for i in 0 ..< 4:
    xs[i] = i * 3
  return xs[3]

fn main() -> int:
  let xs = [1, 2, 3, 4, 5]
  let a = {xs: xs, n: 3} sumTo
  let b = {xs: xs, n: 9} sumTo
  let c = {xs: xs} shifted
  let d = {} writes
  return a + b + c + d
"""
  t.emits "a loop with provable accesses prints an unchecked copy", r"tuckAtU\("
  t.emitsD "...on D", r"\.ptr\["
  t.emitsOdin "...and Odin", r"raw_data\("
  t.hostRuns("...and both the unchecked and the checked copy compute the same", 78)

  # The loop may read what it has built: a push counts the length whether or
  # not it asked for room. And the Seq grows as fast as the index does, so one
  # guard before the loop answers for every read of it.
  t.src """
import seq

fn running({n: int}) -> Seq[int]:
  var out: Seq[int] = [1, 2]
  for i in 2 ..< n:
    out = {items: out, value: out[i - 2] + 2} push
  return out

fn main() -> int:
  let xs = {n: 6} running
  return xs[5]
"""
  t.emits "a loop that reads the elements it has pushed reserves its room",
          r"tuckReserve\(tuckˑvˑout, \(n - 2\)\)"
  t.emits "...and is guarded by the first turn's read",
          r"if \(0 >= 0\) and \(1 <= len\(tuckˑvˑout\)\):"
  t.emits "...so the read is unchecked", r"tuckAtU\(tuckˑvˑout, \(tuckˑvˑi - 2\)\)"
  t.hostRuns("...and the reads see the pushes so far", 6)
  t.odinTracked("...and Odin's", 6)
  t.dTracked("...and D's", 6)

  # A loop whose body grows or replaces the list it walks goes over what it was:
  # the rules hand it a copy, so the runtime's iterator need not ask each turn.
  t.src """
import seq
fn grow({xs: Seq[int]}) -> int:
  var ys = xs
  var s = 0
  for y in ys:
    s = s + y
    ys = {items: ys, value: y * 10} push
  return s + ys.len
fn swap({xs: Seq[int]}) -> int:
  var ys = xs
  var s = 0
  for y in ys:
    s = s + y
    ys = []
  return s + ys.len
fn main() -> int:
  let a = [1, 2, 3]
  let g = {xs: a} grow
  let w = {xs: a} swap
  return g * 10 + w
"""
  t.emits "a loop over a Seq asks nothing between turns", r"in tuckItems\(tuckWalk1\):"
  t.hostRuns("...and one that changes its own Seq walks the old one", 126)
  t.odinTracked("...without losing a block on Odin", 126)

  # A variant smaller than the largest is built whole on Nim (tuckSum), so an
  # arm's value stays out of memory; one that owns a text is built as before.
  t.src """
type Job:
  | Idle({ticks: int})
  | Pair({a: int, b: int})
  | Named({name: str, n: int})

type Small:
  | One({x: int})
  | Two({x: int, y: int})
  | Off

fn step({s: Small, i: int}) -> Small:
  match s:
    One:
      let t = Small.Two {x: s.x + 1, y: i}
      return t
    Two:
      let t = Small.One {x: s.x + s.y}
      return t
    Off:
      let t = Small.One {x: i}
      return t

fn weigh({j: Job}) -> int:
  match j:
    Idle: return j.ticks
    Pair: return j.a + j.b
    Named: return j.n + j.name.len

fn main() -> int:
  var s = Small.Off
  for i in 0 ..< 6:
    s = {s: s, i: i} step
  let same = Small.Two {x: 7, y: 5}
  if s != same: return 1
  let half = "ab"
  let word = half + "cd"
  let j1 = Job.Idle {ticks: 1}
  let j2 = Job.Pair {a: 2, b: 3}
  let j3 = Job.Named {name: word, n: 30}
  let w1 = {j: j1} weigh
  let w2 = {j: j2} weigh
  let w3 = {j: j3} weigh
  return w1 + w2 + w3
"""
  t.emits "a variant is built through the runtime", r"tuckSum\(tuckˑtypeˑSmall, Two, "
  t.hostRuns("...with the fields, equality and text it was given", 40)
  t.odinTracked("...without losing a block on Odin", 40)

  # Odin: a store over an element drops the old one, unless the compiler knows it
  # owns nothing. An imported type's body is looked up, not assumed plain.
  t.src """
import label
import seq

type Point = {x: int, y: int}

type Mark:
  | Blank
  | Text({words: Label})

fn main() -> int:
  let p = {x: 1, y: 2} Point
  let q = {x: 30, y: 4} Point
  var ps: Seq[Point] = [p, p]
  ps[1] = q
  var ls: Seq[Label] = []
  var ms: Seq[Mark] = []
  for i in 0 ..< 3:
    let l = {n: i} makeLabel
    ls = {items: ls, value: l} push
    let k = {n: i} makeLabel
    let m = Mark.Text {words: k}
    ms = {items: ms, value: m} push
  let fresh = {n: 7} makeLabel
  ls[1] = fresh
  let other = {n: 8} makeLabel
  let again = Mark.Text {words: other}
  ms[2] = again
  ms[0] = Mark.Blank
  let l1 = ls[1]
  let p1 = ps[1]
  return p1.x + p1.y + l1.text.len
"""
  t.addFile "label.tuck", """
import str

type Label = {text: str}

fn makeLabel({n: int}) -> Label:
  let s = n.toStr
  let t = "no " + s
  return {text: t} Label
"""
  t.emitsOdin "a store over plain elements is only a store", r"tuckPutAt\(tuckˑvˑps"
  t.emitsOdin "...and one over an imported type that owns text drops it", r"tuckSetAt\(tuckˑvˑls"
  t.emitsOdin "...inside a sum too, by the sum's own drop (#427)",
              r"tuckOld := rt\.tuckSwapAt\(tuckˑvˑms, .*tuckˑtypeˑMark_drop\(tuckOld\)"
  t.hostRuns("...with the same answer everywhere", 38)
  t.odinTracked("...and every block freed", 38)

  # `==` on Odin comes from the type (`odinEq`): each field here differs in one
  # row only, so a field the comparison skips changes the answer.
  t.src """
import label
import seq

type Kind:
  | Plain({n: int})
  | Tagged({tag: Label, more: Seq[Label]})

type Row = {id: int, w: f64, tag: Label, kinds: Seq[Kind], grid: Seq[Seq[int]], own: Kind}

fn row({id: int, w: f64, name: int, last: int, cell: int}) -> Row:
  let tag = {n: name} makeLabel
  let l1 = {n: 1} makeLabel
  let l2 = {n: last} makeLabel
  let l3 = {n: 5} makeLabel
  let k1 = Kind.Plain {n: 3}
  let k2 = Kind.Tagged {tag: l1, more: [l2]}
  let own = Kind.Tagged {tag: l3, more: []}
  return {id: id, w: w, tag: tag, kinds: [k1, k2], grid: [[1], [2, cell]], own: own} Row

fn differ({a: Row, b: Row, bit: int}) -> int:
  let apart = a != b
  if a == b: return 0
  if apart: return bit
  return 100

fn main() -> int:
  let a = {id: 1, w: 0.5, name: 2, last: 3, cell: 4} row
  let same = {id: 1, w: 0.5, name: 2, last: 3, cell: 4} row
  let b = {id: 9, w: 0.5, name: 2, last: 3, cell: 4} row
  let c = {id: 1, w: 0.75, name: 2, last: 3, cell: 4} row
  let d = {id: 1, w: 0.5, name: 9, last: 3, cell: 4} row
  let e = {id: 1, w: 0.5, name: 2, last: 9, cell: 4} row
  let f = {id: 1, w: 0.5, name: 2, last: 3, cell: 9} row
  let r0 = {a: a, b: same, bit: 64} differ
  let r1 = {a: a, b: b, bit: 1} differ
  let r2 = {a: a, b: c, bit: 2} differ
  let r3 = {a: a, b: d, bit: 4} differ
  let r4 = {a: a, b: e, bit: 8} differ
  let r5 = {a: a, b: f, bit: 16} differ
  let rows = [a, b]
  let twin = [same, b]
  let r6 = if rows == twin: 32 else: 0
  return r0 + r1 + r2 + r3 + r4 + r5 + r6
"""
  t.addFile "label.tuck", """
import str

type Label = {text: str, marks: Seq[int]}

fn makeLabel({n: int}) -> Label:
  let s = n.toStr
  return {text: s, marks: [n]} Label
"""
  t.emitsOdin "Odin: a record's == is a procedure of its own", r"tuckˑtypeˑRow_eq\("
  t.omitsOdin "...and asks no type information", r"rt.tuckEqual\(a.(tag|own|kinds)"
  t.hostRuns("...that sees every field, at every depth", 63)
  t.odinTracked("...and frees what it compared", 63)

  # The element pushed last is kept in a local (fill_last): through the Seq,
  # each turn waited for the store of the one before it. Only where the text
  # says the index is the last one, and nothing writes an element.
  t.src """
import seq

type P:
  x: int
  y: int

fn total({xs: Seq[int]}) -> int:
  var s = 0
  for x in xs:
    s = (s * 31 + x) % 1000003
  return s

fn row({n: int}) -> int:
  var cur: Seq[int] = [7]
  for j in 1 ..< n:
    cur = {items: cur, value: (cur[j - 1] * 3 + j) % 101} push
  return {xs: cur} total

fn fibs({n: int}) -> int:
  var f: Seq[int] = [0]
  f = {items: f, value: 1} push
  for i in 2 .. n:
    f = {items: f, value: (f[i - 1] + f[i - 2]) % 10007} push
  return {xs: f} total

# starts at 0: the last element is at i + 1
fn ahead({n: int}) -> int:
  var f: Seq[int] = [1, 2]
  for i in 0 ..< n:
    f = {items: f, value: (f[i + 1] + f[i]) % 10007} push
  return {xs: f} total

# read after the push: i - 1 is not the last one then
fn after({n: int}) -> int:
  var f: Seq[int] = [5]
  var s = 0
  for i in 1 ..< n:
    f = {items: f, value: (f[i - 1] + i) % 97} push
    s = s + f[i - 1] * 2 + f[i]
  return s

# an element written in the loop
fn written({n: int}) -> int:
  var f: Seq[int] = [5]
  for i in 1 ..< n:
    f[i - 1] = 3 * i
    f = {items: f, value: f[i - 1] + 1} push
  return {xs: f} total

# longer than the loop's start says: i - 1 is not the last
fn behind({n: int}) -> int:
  var f: Seq[int] = [1, 2, 3]
  for i in 1 ..< n:
    f = {items: f, value: (f[i - 1] + 1) % 97} push
  return {xs: f} total

fn records({n: int}) -> int:
  let one = {x: 1, y: 2} P
  var f: Seq[P] = [one]
  for i in 1 ..< n:
    let q = f[i - 1]
    let y = f[i - 1].y
    let r = {x: q.y % 1009, y: (q.x + y) % 1009} P
    f = {items: f, value: r} push
  var s = 0
  for p in f:
    s = s + p.x * 3 + p.y
  return s

# two Seqs, each reading the other's last and its own, inside branches
fn pair({n: int}) -> int:
  var a: Seq[int] = [1]
  var b: Seq[int] = [2]
  for i in 1 ..< n:
    var v = a[i - 1]
    if v % 2 == 0:
      v = v + b[i - 1]
    a = {items: a, value: (v + 1) % 997} push
    b = {items: b, value: (b[i - 1] + v) % 991} push
  return ({xs: a} total) + ({xs: b} total)

# the inner loop's name hides the outer's
fn hidden({n: int}) -> int:
  var f: Seq[int] = [1]
  for i in 1 ..< n:
    var s = 0
    for k in 0 ..< i:
      s = s + f[k] + f[i - 1]
    f = {items: f, value: s % 89} push
  return {xs: f} total

fn main() -> int:
  var s = 0
  for k in 0 ..< 4:
    let n = k * k * 7 + k
    let r1 = {n: n} row
    let r2 = {n: n} fibs
    let r3 = {n: n} ahead
    let r4 = {n: n} after
    let r5 = {n: n} written
    let r6 = {n: n} behind
    let r7 = {n: n} records
    let r8 = {n: n} pair
    let r9 = {n: n} hidden
    for r in [r1, r2, r3, r4, r5, r6, r7, r8, r9]:
      s = (s * 31 + r) % 1000003
  return s % 113
"""
  t.emits "a loop's read of what it pushed last is a local",
          r"tuckLast1 = tuckModI\[int\]\(tuckArith\(tuckArith\(tuckLast1, 3"
  t.emits "...which starts as the last element before it",
          r"var tuckLast3: int = tuck_rt.tuckAt\(tuckˑvˑf, 1\)"
  t.emits "...not after the push, where the index is another's",
          r"tuckArith\(tuckAtU\(tuckˑvˑf, \(tuckˑvˑi - 1\)\), 2, ovMul"
  t.emits "...not with an element written in the loop",
          r"tuckPush\(tuckˑvˑf, tuckArith\(tuckAtU\(tuckˑvˑf, \(tuckˑvˑi - 1\)\), 1"
  t.emits "...nor in a Seq longer than the loop's start says",
          r"tuckPush\(tuckˑvˑf, tuckModI\[int\]\(tuckArith\(tuckAtU\(tuckˑvˑf, \(tuckˑvˑi - 1\)\), 1"
  t.hostRuns("...and every one computes what it did", 47)

  # A read the pushes have not reached is still an error, and one that only
  # the first turns get wrong too.
  for (index, start) in [("i", "[1]"), ("i - 2", "[1]"), ("i + 1", "[1, 2]")]:
    t.src """
import seq

fn main() -> int:
  var out: Seq[int] = """ & start & """

  for i in 1 ..< 6:
    out = {items: out, value: out[""" & index & """] + 1} push
  return out[5]
"""
    t.hostRuns("a read of its own Seq at `" & index & "` stops the program", 1,
               r"index -?\d+ out of bounds for seq of length")

  # Its length is not its elements: that loop asks for room at each push.
  t.src """
import seq

fn main() -> int:
  var out: Seq[int] = []
  for i in 0 ..< 6:
    out = {items: out, value: out.len} push
  return out[5]
"""
  t.omits "a loop that reads its own Seq's length reserves nothing", r"tuckReserve"
  t.hostRuns("...and sees the length so far", 5)

  # A bound that calls something is evaluated once, ahead of the loop (A406),
  # and the room is reserved from what it gave.
  t.src """
import seq

fn bound({k: int}) -> int:
  return k + 2

fn calls({k: int}) -> Seq[int]:
  var out: Seq[int] = []
  for i in 0 ..< {k: k} bound:
    out = {items: out, value: i} push
  return out

fn main() -> int:
  let xs = {k: 3} calls
  return xs.len
"""
  t.emits "a bound that is a call reserves from its one answer",
          r"var (tuck\w+) = [^\n]*bound\([\s\S]*tuckReserve\([^\n]*\1"
  t.omits "...and does not call it to reserve", r"tuckReserve\([^\n]*bound"
  t.hostRuns("...and the loop still runs it once", 5)

  # Odin drops a payload sum by a procedure derived from the type (#206), not
  # by reading type information on every drop, and builds a Seq literal with
  # one exact allocation.
  t.src """
type Tree:
  | Leaf
  | Node({left: Tree, right: Tree})

fn count({t: Tree}) -> int:
  match t:
    Leaf: return 0
    Node: return 1 + {t: t.left} count + {t: t.right} count

fn build({d: int}) -> Tree:
  if d == 0:
    return Tree.Leaf
  let l = {d: d - 1} build
  let r = {d: d - 1} build
  return Tree.Node {left: l, right: r}

fn main() -> int:
  let t = {d: 3} build
  return {t: t} count
"""
  t.emitsOdin "a payload sum gets a drop derived from its type",
              r"tuckˑtypeˑTree_drop :: proc\(x: tuckˑtypeˑTree\)"
  t.emitsOdin "...its edge is dropped by calling it", r"tuckˑtypeˑTree_drop\(v\.left\.at\^\); rt\.tuckEdgeFree\(v\.left\.at\)"
  t.emitsOdin "...and a value of the sum by calling it",
              r"defer tuckˑtypeˑTree_drop\(tuckˑvˑt\)"
  t.omitsOdin "...with no walk of type information left for it",
              r"rt\.tuckDrop\(tuckˑvˑt\)"
  t.emitsOdin "an edge is one block of its element", r"rt\.tuckEdge\(tuckˑtypeˑTree, "
  t.emitsD "...on D too, a pointer and not a slice (#205)", r"rt\.TuckEdge!\(tuckˑtypeˑTree\) left;"
  t.emitsD "...built as one block", r"rt\.tuckEdge!\(tuckˑtypeˑTree\)\("
  t.hostRuns("...and the tree is built, counted and freed", 7)

  # One drop plan per type, printed by each backend (#427): a str is freed
  # straight, a record spelled out field by field, a sum's live variant by the
  # fields that own, and none of it by a walk over type information.
  t.src """
import str

type Msg:
  | Text({t: str, n: int})
  | Pair({a: str, b: str})
  | Empty

fn make({i: int}) -> Msg:
  if i == 0: return Msg.Empty
  if i == 1: return Msg.Pair {a: "a" + i toStr, b: "b"}
  return Msg.Text {t: "t" + i toStr, n: i}

fn main() -> int:
  var total = 0
  for i in 0 ..< 3:
    let m = {i: i} make
    let r = {name: "r" + i toStr, m: m}
    total = total + r.name.len
  return total
"""
  t.emitsOdin "a str inside a value is freed straight (#427)", r"rt\.tuckStrFree\("
  t.emitsOdin "...and a sum by the drop derived from its type",
              r"defer tuckˑtypeˑMsg_drop\(tuckˑvˑr\.m\)"
  t.emitsD "a sum's live variant drops only the fields that own",
           r"case tuckˑtypeˑMsgKind\.Text: rt\.tuckDrop\(tuckˑvariantˑtext\.t\); break;"
  t.emitsD "...and a variant that owns nothing falls to the default",
           r"Kind\.Pair: rt\.tuckDrop\(tuckˑvariantˑpair\.a\); rt\.tuckDrop\(tuckˑvariantˑpair\.b\); break;\n\s*default: break;"
  t.hostRuns("...and every backend frees it all", 6)

  # The commonest bound of all, `xs.len`, qualifies: reading a length is not a
  # side effect, so evaluating it for the reservation and again for the loop is
  # unseen.
  t.src """
import seq

fn doubled({xs: Seq[int]}) -> Seq[int]:
  var out: Seq[int] = []
  for i in 0 ..< xs.len:
    out = {items: out, value: xs[i] * 2} push
  return out

fn main() -> int:
  let ys = {xs: [1, 2, 3]} doubled
  return ys[0] + ys[1] + ys[2]
"""
  t.emits "a bound that is a Seq's length reserves its room", r"tuckReserve\(tuckˑvˑout, \(getLength\(xs\) - 0\)\)"
  t.hostRuns("...and the doubled Seq is right", 12)

  t.src """
fn main() -> int:
  let xs = [3, 4]
  return xs[0] + xs[1]
"""
  t.emitsOdin "a Seq literal is one exact allocation", r"rt\.tuckSeqFrom\(\[2\]int\{3, 4\}\)"

  # Odin's `append`, `delete` and `make` reach a block through the allocator
  # interface, and a drop read off type information walks it: a push, a Seq's
  # release, a text and an optional go straight to the runtime's own. The Seqs
  # here grow past the arena's largest block (4096 bytes).
  t.src """
import seq
import str

type Named = {name: str, tags: Seq[str]}

fn named({i: int}) -> Named?:
  if i % 3 == 0:
    return none
  var tags: Seq[str] = []
  for j in 0 ..< i % 5:
    let t = "t" + j.toStr
    tags = {items: tags, value: t} push
  return {name: "n" + i.toStr, tags: tags}

fn total({n: int}) -> int:
  var xs: Seq[int] = []
  var sum = 0
  for i in 0 ..< n:
    if i % 2 == 0:
      xs = {items: xs, value: i} push
  for x in xs:
    sum = sum + x
  return sum

fn main() -> int:
  var all: Seq[Named] = []
  var text = ""
  for i in 0 ..< 1500:
    let one = {i: i} named
    if one.ok:
      text = text + one.value.name
      all = {items: all, value: one.value} push
  let empty = "" + ""
  let sum = {n: 3000} total
  let bytes = {t: text} byteCount
  let line = all.len.toStr + " " + bytes.toStr + " " + sum.toStr + empty
  return if line == "1000 4262 2248500": 7 else: 1
"""
  t.emitsOdin "a push is the runtime's own", r"rt\.tuckPush\(&tuckˑvˑxs, tuckˑvˑi\)"
  t.emitsOdin "...and so is releasing a Seq of plain values", r"defer rt\.tuckFree\(tuckˑvˑxs\)"
  t.emitsOdin "an optional record is dropped by the record's own drop",
              r"tuckˑtypeˑNamed_drop\(tuckˑvˑone\.value\)"
  t.omitsOdin "...with no walk of type information left for it", r"rt\.tuckDrop\(tuckˑvˑone\)"
  t.hostRuns("...and texts, optionals and long Seqs come out right", 7)
  t.odinTracked("...with every block given back once", 7)

  # A block freed on another thread than the one that made it: main makes each
  # message's text and the actor's thread frees it. The release allocators kept
  # such blocks for the freeing thread, which makes none (issue #334): 40 MB here,
  # and more with every message.
  t.src """
import str

actor Sink:
  total: int = 0
  on take({s: str}):
    total += s.len

fn done() -> bool:
  return Sink.total >= 18888890

fn main() -> int:
  for i in 0 ..< 2500000:
    let s = "n" + i.toStr
    Sink send take {s: s}
  Sink.waitUntil {pred: :done}
  return 0
"""
  t.hostPeakRss("texts made on one thread and freed on another are used again", 26624)
  t.finish()
