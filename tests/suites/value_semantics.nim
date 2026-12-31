## Value semantics: a callee can never write through to its caller.
##
## Spec §7.1 says every Tier 1 record is a value. That is the claim the whole
## concurrency story rests on — no aliasing means a data race cannot be
## SPELLED, so there is no race checker to build, no `Send`/`Sync`, no borrow
## rules to memorise. It is also the claim that was quietly false: the Nim
## backend emitted `var T` for every record parameter, which in Nim is a
## by-reference pass, so this compiled and returned 70:
##
##   fn afterFee({acct: Account, fee: int}) -> int:   # reads like a preview
##     acct ..balance {acct.balance - fee}
##     return acct.balance
##
## The Odin backend never did this (its fnParamList passes records by value
## and says why), so the same program was a hard compile error there — a
## backend divergence hiding a semantic hole.
##
## These cases state the guarantee POSITIVELY, so they keep holding rather
## than merely recording that a bug was once fixed. If one fails, the language
## has stopped being value-semantic, whatever the emitted text looks like.

import std/strutils
import ../harness

proc run*(t: var T) =
  ## Registers the value-semantics assertions: a callee can never write
  ## through to its caller's value, on any backend.
  # --- the guarantee, end to end -------------------------------------------
  #
  # `afterFee` is the shape that motivated the rule: a name that reads as a
  # question ("what WOULD the balance be?") must not be able to answer it by
  # changing the caller's account.

  t.src """
type Account:
  balance: int
  frozen: bool

fn afterFee({acct: Account, fee: int}) -> Account:
  var s = acct
  s ..balance {acct.balance - fee}
  return s

fn main() -> int:
  var savings = {balance: 100, frozen: false} Account
  let preview = {acct: savings, fee: 30} afterFee
  if preview.balance == 70 and savings.balance == 100:
    return 1
  return 0
"""
  t.runs "a preview does not spend the caller's money", 1

  # The conditional variant is worse than the plain one: it only corrupts on
  # SOME inputs, so it reads as a heisenbug rather than a wrong answer.
  t.src """
type Reading:
  celsius: int

fn clamped({r: Reading}) -> Reading:
  var s = r
  if r.celsius > 100:
    s ..celsius {100}
  return s

fn main() -> int:
  var sample = {celsius: 150} Reading
  let once = {r: sample} clamped
  let twice = {r: sample} clamped
  if sample.celsius == 150 and once.celsius == 100 and twice.celsius == 100:
    return 1
  return 0
"""
  t.runs "a validator does not clamp its caller's reading", 1

  # --- the rule that makes it hold: EVERY way to write, not just `..` -------
  #
  # `..` is one door. Plain assignment is another, and it was unguarded — the
  # checker said OK and NIM rejected it, with a message naming generated code
  # ("'c.n' cannot be assigned to") that the user never wrote. Every case
  # below must be caught HERE, by Tuck, with a code, so none of them reach a
  # backend. Any that regresses will show up as a clean check followed by a
  # backend error, which is the failure mode the codes exist to prevent.

  const paramWrites = [
    ("'..' on the parameter",        "  c ..port {99}\n"),
    ("assigning the parameter",      "  c = {port: 99} Cfg\n"),
    ("assigning one of its fields",  "  c.port = 99\n"),
    ("compound-assigning a field",   "  c.port += 99\n"),
  ]
  for (what, body) in paramWrites:
    t.src """
type Cfg:
  port: int

fn bump({c: Cfg}) -> int:
""" & body & """  return c.port

fn main() -> int:
  return 0
"""
    t.badCheck what & " is rejected", "TK-TY15"

  # A scalar parameter is a value too — the rule is about ownership, not size.
  t.src """
fn bump({n: int}) -> int:
  n = 99
  return n

fn main() -> int:
  return 0
"""
  t.badCheck "assigning a scalar parameter is rejected", "TK-TY15"

  # INDEXED assignment writes through the receiver just as surely as `..`
  # does, so it is bound by the same rule. This path used to slip past the
  # check entirely: it typechecked clean and then failed in the Nim backend
  # with an error about generated code the author never wrote.
  t.src """
import seq

fn zeroFirst({items: Seq[int]}) -> Seq[int]:
  items[0] = 0
  return items

fn main() -> int:
  return 0
"""
  t.badCheck "indexed assignment into a parameter is rejected", "TK-TY15"

  # The same path must respect immutability, not only ownership.
  t.src """
import seq

fn main() -> int:
  let a = [7, 8, 9]
  a[0] = 50
  return 0
"""
  t.badCheck "indexed assignment into a let is rejected", "TK-TY13"

  # ...and must not over-reach: a local `var` is exactly what indexing is for.
  t.src """
import seq

fn main() -> int:
  var a = [7, 8, 9]
  a[0] = 50
  return a[0]
"""
  t.okCheck "indexed assignment into a local var still works"

  # A value-returning call whose result nothing consumes needs an explicit
  # `discard` (TK-TY18, 2026-09-05 — silence used to be legal). The emission
  # path this guards is unchanged: it used to emit Nim that would not compile
  # ("has to be used (or discarded)"). RUN rather than checked, because the
  # bug was in emission and a clean check proved nothing.
  t.src """
object Counter:
  total: int

  fn bump({self: Counter}) -> int:
    self ..total {self.total + 1}
    return self.total

fn main() -> int:
  var c = {total: 0} Counter
  {self: c} bump discard
  return c.total
"""
  t.runs "a dropped value-returning call compiles and still runs", 1

  # Depth does not launder it: writing through `o.inner` still writes through
  # `o`, so the check follows a field path to its root binding.
  t.src """
type Inner:
  n: int
type Outer:
  inner: Inner

fn bump({o: Outer}) -> int:
  o.inner ..n {99}
  return 0

fn main() -> int:
  return 0
"""
  t.badCheck "mutating a NESTED field of a parameter is rejected", "TK-TY15"

  t.src """
type Inner:
  n: int
type Outer:
  inner: Inner

fn bump({o: Outer}) -> int:
  o.inner.n = 99
  return 0

fn main() -> int:
  return 0
"""
  t.badCheck "assigning a nested field of a parameter is rejected", "TK-TY15"

  # The message has to name the fix, not just the rule.
  t.src """
type Cfg:
  port: int

fn bump({c: Cfg}) -> int:
  c ..port {99}
  return c.port

fn main() -> int:
  return 0
"""
  t.badCheck "...and the message says to copy it first", "copy it first"

  # --- the `let` rule, which shares the machinery ---------------------------
  #
  # The rejections must not be confused: a `let` becomes a `var`, but a
  # parameter can never become one, so "use 'var'" would send the user
  # somewhere that does not exist. Both directions are asserted so a future
  # refactor cannot collapse them into one message.

  const letWrites = [
    ("'..' on a let",                 "  c ..port {99}\n"),
    ("reassigning a let",             "  c = {port: 99} Cfg\n"),
    ("assigning a let's field",       "  c.port = 99\n"),
  ]
  for (what, body) in letWrites:
    t.src """
type Cfg:
  port: int

fn main() -> int:
  let c = {port: 1} Cfg
""" & body & """  return c.port
"""
    t.badCheck what & " reports the let rule, not the param one", "TK-TY13"

  # --- independence of copies, at runtime -----------------------------------
  #
  # The rules above are the checker's half. These run the program, because a
  # rule that is enforced but emits aliasing code would still be wrong — and
  # the original bug was exactly that shape (checker silent, emitter aliasing).

  # A copy taken from a parameter is independent of the caller's value, and a
  # nested record copies with it (records are values all the way down, not a
  # shallow header over shared innards — the Go trap).
  t.src """
type Inner:
  n: int
type Outer:
  inner: Inner
  tag: int

fn deepen({o: Outer}) -> Outer:
  var s = o
  s.inner ..n {99}
  s ..tag {7}
  return s

fn main() -> int:
  let seed = {n: 1} Inner
  var orig = {inner: seed, tag: 0} Outer
  let changed = {o: orig} deepen
  let origOk = orig.inner.n == 1 and orig.tag == 0
  let newOk = changed.inner.n == 99 and changed.tag == 7
  if origOk and newOk:
    return 1
  return 0
"""
  t.runs "a nested record copies deeply, not shallowly", 1

  # Passing the same record to two functions gives each its own value — no
  # order dependence, no shared state between calls.
  t.src """
type Cfg:
  n: int

fn plus({c: Cfg, by: int}) -> Cfg:
  var s = c
  s ..n {c.n + by}
  return s

fn main() -> int:
  var base = {n: 10} Cfg
  let a = {c: base, by: 1} plus
  let b = {c: base, by: 2} plus
  if base.n == 10 and a.n == 11 and b.n == 12:
    return 1
  return 0
"""
  t.runs "two calls on one record do not see each other's changes", 1

  # A record round-tripped through a call comes back as a value, so mutating
  # the RESULT cannot reach back into what produced it.
  t.src """
type Cfg:
  n: int

fn identity({c: Cfg}) -> Cfg:
  return c

fn main() -> int:
  var orig = {n: 1} Cfg
  var back = {c: orig} identity
  back ..n {99}
  if orig.n == 1 and back.n == 99:
    return 1
  return 0
"""
  t.runs "a returned record is a value, not a view of the argument", 1

  # A record stored into a collection is copied in; mutating the local
  # afterwards must not reach the stored element.
  t.src """
import seq

type Cfg:
  n: int

fn main() -> int [io]:
  var one = {n: 1} Cfg
  var xs = [one]
  one ..n {99}
  let stored = {items: xs, index: 0} seq::at
  if stored.n == 1 and one.n == 99:
    return 1
  return 0
"""
  t.runs "a record put in a collection is copied in", 1

  # A record crossing an actor boundary is copied into the mailbox ring, so
  # the sender's value is not shared with the handler. This is the property
  # the whole concurrency story rests on (spec Part 1: a data race needs two
  # references to one location, and there is only ever one).
  t.src """
import scheduler

type Sample:
  v: int

actor Sink [queue: 8]:
  seen: int = 0

  on take({s: Sample}) -> void:
    seen = s.v

fn done() -> bool:
  return Sink.seen == 42

fn main() -> int [io]:
  var mine = {v: 42} Sample
  Sink send take {s: mine}
  Sink.waitUntil {pred: :done}
  {} scheduler::stop
  if mine.v == 42 and Sink.seen == 42:
    return 1
  return 0
"""
  t.runs "a record sent to an actor is copied into the mailbox", 1

  # --- what stays legal ------------------------------------------------------
  #
  # The corpus idiom. Every mutator in examples/ and std/ already looked like
  # this, which is why the ruling broke no real code.

  t.src """
type Cfg:
  port: int
  timeout: int

fn withDefaults({self: Cfg}) -> Cfg:
  var s = self
  s ..port {80}
  s ..timeout {30}
  return s

fn main() -> int:
  var cfg = {port: 0, timeout: 0} Cfg
  cfg ..withDefaults
  return cfg.port + cfg.timeout
"""
  t.runs "a builder that copies first still works", 110

  # An object member mutating its own `self` is the stated exception (§5.1):
  # that is state the object OWNS, not a caller's value.
  t.src """
type Sound = {volume: int}

object Player:
  + Sound

  fn louder({self: Self}) -> Self:
    self ..volume {11}
    return self

fn main() -> int:
  return 0
"""
  t.okCheck "an object member may still mutate its own self"

  # ...and an actor mutating its own fields, likewise (§9.1).
  t.src """
actor Counter [queue: 8]:
  total: int = 0

  on add({n: int}) -> void:
    total += n

fn main() -> int:
  return 0
"""
  t.okCheck "an actor handler may still mutate its own fields"

  # --- the emitted shape, on both backends ----------------------------------
  #
  # The Nim assertion is the fix itself: no `var` on a record parameter. Odin
  # never had one, so asserting it there guards the parity rather than the fix.

  t.src """
type Big:
  a: int
  b: int

fn total({v: Big}) -> int:
  return v.a + v.b

fn main() -> int:
  let x = {a: 1, b: 2} Big
  return {v: x} total
"""
  t.omits     "the Nim backend passes a record param without 'var'", "v: var tuckˑtypeˑBig"
  t.emits     "...as a plain value parameter", "v: tuckˑtypeˑBig"
  t.omitsOdin "the Odin backend agrees (it always did)", "v: \\^tuckˑtypeˑBig"

  # --- actor isolation, pinned deliberately ---------------------------------
  #
  # A handler binds its payload `let s = msg.s` — a COPY out of the mailbox
  # ring (tuck_rt's Mailbox is `array[Cap, T]`, values, not pointers). Nothing
  # crosses the actor boundary by reference, which is why "messages race" is
  # not a sentence this language can form.
  #
  # This held even while parameters were leaky, but it held BY ACCIDENT: Nim
  # refused to pass a `let` to the `var` param the old emitter produced. The
  # accident is now a rule, and this pins it so it stays one.
  t.src """
type Sample:
  v: int

actor Collector [queue: 8]:
  last: int = 0

  on take({s: Sample}) -> void:
    last = s.v

fn main() -> int:
  return 0
"""
  t.emits "an actor handler binds its payload as an immutable copy",
          "let s = msg\\.s"

  # --- the MOVED twin -------------------------------------------------------
  # A threaded-container fn (`f(c, ...) -> c`) is emitted twice on the
  # backends with no move analysis of their own: the real body as `f_moved`,
  # free to read its container param without a defensive copy, and a one-line
  # `f` that copies and delegates. Only `x = f(x, ...)` — an immediate
  # overwrite, so the old value is provably dead — calls the twin.
  #
  # These assertions are the CORRECTNESS half. The speed half is measured,
  # not asserted: 50k iterations went 1.26s -> 0.00s on D and 7.64s -> 0.00s
  # on Odin, where an append from a shared buffer CLOBBERS (verified against
  # raw Odin: two appends off one source both wrote index 3).
  t.src """
import seq

type Bag:
  items: Seq[int]

fn addTo({b: Bag, value: int}) -> Bag:
  var xs = b.items
  xs = {items: xs, value: value} push
  return {items: xs} Bag

fn setFirst({b: Bag, value: int}) -> Bag:
  var xs = b.items
  xs[0] = value
  return {items: xs} Bag

fn main() -> int:
  var bag: Bag = {items: [1, 2]} Bag
  # NOT a self-assign: `bag` stays live, so every one of these must COPY.
  let other = {b: bag, value: 9} addTo
  if other.items.len != 3:
    return 1
  if bag.items.len != 2:
    return 2
  let changed = {b: bag, value: 99} setFirst
  if changed.items[0] != 99:
    return 3
  if bag.items[0] != 1:
    return 4
  # Two calls from ONE live source must not share a buffer.
  let a1 = {b: bag, value: 10} addTo
  let a2 = {b: bag, value: 20} addTo
  if a1.items[2] != 10:
    return 5
  if a2.items[2] != 20:
    return 6
  # ...and the self-assign takes the moved path.
  bag = {b: bag, value: 7} addTo
  if bag.items.len != 3:
    return 7
  if bag.items[2] != 7:
    return 8
  return 0
"""
  t.okCheck "a threaded-container fn checks"
  t.emitsD "D emits the moved twin", r"tuckˑfnˑaddTo_moved\(tuckˑtypeˑBag b"
  t.emitsD "...and the wrapper copies before delegating", r"b = rt\.tuckCopy\(b\);"
  t.emitsOdin "Odin emits it too", r"tuckˑfnˑaddTo_moved :: proc"
  t.omits "Nim needs no twin — it has sink", r"_moved"
  t.hostBuilds "...and every backend builds them"
  t.runs "a live source still copies; only the self-assign moves", 0

  # The BUILDER spelling `x ..f {...}` is the one TUCK-TRANSLATION.md
  # recommends, and the chain emitter writes its own assignment rather than
  # routing through genAssign — so it missed the twin entirely and measured
  # 3.5x on Odin / 3.3x on D while the plain form was already linear.
  t.src """
import seq

type Bag:
  items: Seq[int]

fn addTo({b: Bag, value: int}) -> Bag:
  var xs = b.items
  xs = {items: xs, value: value} push
  return {items: xs} Bag

fn main() -> int:
  var bag: Bag = {items: []} Bag
  for i in 0 .. 2:
    bag ..addTo {value: i}
  if bag.items.len != 3:
    return 1
  if bag.items[2] != 2:
    return 2
  return 0
"""
  t.okCheck "the builder form checks"
  t.emitsD "D routes the builder step to the twin", r"tuckˑfnˑaddTo_moved\("
  t.emitsOdin "so does Odin", r"tuckˑfnˑaddTo_moved\("
  t.hostBuilds "...and every backend builds it"
  t.runs "...and the chain still appends each step", 0

  # The record dup at a binding site is LOAD-BEARING, on a value that came
  # back from a CALL. `lowering_seqcopy` says a construction's Seq fields are
  # "already fresh, so marking it costs one redundant dup rather than a wrong
  # one" — which invites exactly the optimisation this forbids.
  #
  # It is not redundant. `wrap` builds its record from a PARAMETER and uses
  # the same one twice, so without the dup both fields view the caller's
  # buffer and each other's. Removing the mark for `exkCall` was tried:
  # nim stayed 17, odin and D both returned 106. Silently, and only on the
  # two backends whose container aliases.
  #
  # `hostRuns` and not `emitsD`, because the existing coverage here is a
  # regex over generated text — it asserts the shape of a STRING, and the
  # failure being guarded against is a program that computes the wrong
  # number while emitting perfectly plausible code.
  t.src """
import seq

type Pair:
  a: Seq[int]
  b: Seq[int]

# Two fields, ONE parameter: the fields alias each other AND the argument.
fn wrap({xs: Seq[int]}) -> Pair:
  return {a: xs, b: xs} Pair

# Returns its SECOND parameter. Twinnable on the first, so the wrapper
# copies `p` and hands `q` straight back.
fn pick({p: Seq[int], q: Seq[int], which: int}) -> Seq[int]:
  if which == 0:
    return p
  return q

fn main() -> int:
  var src = [10, 20]
  var r = {xs: src} wrap
  r.a[0] = 99
  var other = [7, 8]
  var got = {p: src, q: other, which: 1} pick
  got[0] = 55
  return r.b[0] + other[0]
"""
  t.okCheck "a record returned from a call does not alias its argument"
  t.hostRuns("a record returned from a call does not alias its argument", 17)

  # A Seq SENT to an actor is the actor's, not still the sender's.
  #
  # The message envelope holds the container by value, and `Msg{xs = xs}`
  # copies only the header on D and Odin — so the sender's next write landed
  # in the actor's mailbox. It breaks two guarantees at once: value semantics
  # (a Seq binding copies) and actor isolation ("state nobody else touches"),
  # and under `--actors:thread` it is two OS threads on one buffer with no
  # synchronisation. KNOWN-BUGS-EVENTS.md EV-13.
  #
  # `markSeqCopies` never saw it because that pass walks `exkAssign` and a
  # send payload is not an assignment. The copy now happens in the generated
  # send helper, which is the one place every send goes through.
  #
  # Single mode is the deterministic phrasing: the actor is a coroutine on
  # main's thread and does not run until `waitUntil`, so main's mutation
  # provably happens first. In thread mode the same program is a race, which
  # is the bug, not a way to test for it.
  t.src """
import seq

actor Sink [queue: 8]:
  got: int = 0

  on take({xs: Seq[int]}):
    got = xs[0]

fn ready() -> bool:
  return Sink.got != 0

fn main() -> int:
  var payload = [42, 1]
  Sink send take {xs: payload}
  payload[0] = 99
  Sink.waitUntil {pred: :ready}
  return Sink.got
"""
  t.okCheck "a Seq sent to an actor is copied, not shared"
  t.hostRuns("a Seq sent to an actor is copied, not shared", 42)

  # --- which defensive copies are actually needed -------------------------
  #
  # The copy pass used to answer "all of them", because a call MIGHT hand
  # back its own argument. `analysis_provenance` asks the callee instead.
  # Four shapes, and the suite pins all four, because two of them are what a
  # shortcut gets wrong:
  #
  #   fresh   allocates and returns it       -> no copy
  #   keep    returns its argument           -> copy
  #   seed    copies at its own binding      -> no copy (the subtle one)
  #   twin    returns ONE buffer as TWO fields -> copy (the dangerous one)
  #
  # `seed` is subtle because the construction inside it names the parameter,
  # so it reads as aliasing until you account for the copy the binding itself
  # inserts — and getting that wrong costs every caller a second copy of a
  # value the callee had already made private.
  #
  # `twin` is dangerous in the other direction: both fields are genuinely
  # fresh, and `oFresh` alone cannot tell one allocation under two names from
  # two allocations. Exempting it would make `d.a[0] = 5` write `d.b[0]`.
  t.src """
import seq

type Box:
  items: Seq[int]
  n: int

type Pair2:
  a: Seq[int]
  b: Seq[int]

fn fresh({k: int}) -> Seq[int]:
  var out = [0]
  out = {items: out, value: k} push
  return out

fn keep({xs: Seq[int]}) -> Seq[int]:
  return xs

fn seed({xs: Seq[int]}) -> Box:
  var b = {items: xs, n: 0} Box
  return b

fn twin({xs: Seq[int]}) -> Pair2:
  var one = xs
  one = {items: one, value: 1} push
  return {a: one, b: one} Pair2

fn main() -> int:
  let a = {k: 9} fresh
  let b = {xs: a} keep
  let c = {xs: a} seed
  var d = {xs: a} twin
  d.a[0] = 5
  return a[1] + b[1] + c.items[1] + d.b[0]
"""
  t.okCheck "the provenance cases check"
  t.omitsOdin "a freshly allocated result is not copied again",
              r"tuckSeqCopy\(tuckˑfnˑfresh\("
  # `keep` hands back its argument — but `keep` has a MOVED twin, and a call
  # whose argument is still needed reaches the WRAPPER, which copies `xs`
  # before handing it over. So `b` is already a private buffer, and copying
  # it again was the waste #77 measured (EV-12). The test that matters is
  # the aliasing one below: mutate `b`, and `a` must not see it.
  t.omitsOdin "...nor a result the callee's wrapper already copied",
              r"tuckSeqCopy\(tuckˑfnˑkeep\("
  t.omitsD "the same elision on D", r"tuckDupSeq\(tuckˑfnˑfresh\("
  t.omitsD "...and the wrapper's copy is not repeated on D",
           r"tuckDupSeq\(tuckˑfnˑkeep\("
  # 9 + 9 + 9 + 0. The last term is the one that matters: `d.b[0]` is 0 only
  # if `twin`'s two fields were separated. Sharing one buffer makes it 5.
  t.hostRuns("one buffer returned as two fields is still two buffers", 27)

  # THE ALIASING HALF of eliding a copy after a wrapper: `b` came back from a
  # fn that returns its own argument, uncopied at the call site. If the
  # wrapper had NOT copied, `b[0] = 77` would write `a[0]`. Asserted on every
  # backend, because Nim has value semantics and passes either way.
  t.src """
import seq

fn keep({xs: Seq[int]}) -> Seq[int]:
  return xs

fn main() -> int:
  let a = [9, 9]
  var b = {xs: a} keep
  b[0] = 77
  return a[0] + b[1]
"""
  t.hostRuns("a result the wrapper copied does not alias the argument", 18)

  # A MOVED TWIN'S PARAMETER, READ INTO A LOCAL AND MUTATED. The emitters
  # skipped the copy for any read through the moved parameter, on the theory
  # that the parameter belongs to the call. It does — and it is also what
  # the twin returns, so writing through the uncopied alias rewrote the
  # result: D returned 99 and Odin read freed memory (111), while Nim, with
  # real value semantics, returned 1.
  t.src """
fn poke({xs: Seq[int]}) -> Seq[int]:
  var t = xs
  t[0] = 99
  return xs

fn main() -> int:
  var a = [1, 2, 3]
  a = {xs: a} poke
  return a[0]
"""
  t.hostRuns("a twin's local copy of its parameter is a copy", 1)

  # ...and the other side: at the parameter's LAST read the local TAKES the
  # buffer, uncopied (`var out = xs` is the move path). The twin returns
  # something fresh, so it would free its parameter at exit — while the
  # local, owning what it took, frees it too. The copy pass records the
  # transfer and the twin leaves that slot alone; without that record the
  # emitted Odin frees one buffer twice.
  t.src """
fn drop({xs: Seq[int]}) -> Seq[int]:
  let t = xs
  let n = t.len
  return [n, n]

fn main() -> int:
  var a = [1, 2, 3]
  a = {xs: a} drop
  a = {xs: a} drop
  return a[0] + a.len
"""
  t.hostRuns("a local that takes a twin's parameter is its only owner", 4)

  # AN OVERWRITE FREE MUST WAIT FOR THE NEW VALUE. Step 5 frees a loop-
  # overwritten local's old buffer, and Odin emitted the free BEFORE the
  # assignment — so a right-hand side that reads the old value read freed
  # memory: 57 here where Nim and D compute 8.
  t.src """
fn fresh({k: int}) -> Seq[int]:
  return [k, k + 1]

fn main() -> int:
  var xs = [5, 6, 7]
  var i = 0
  for i < 3:
    xs = {k: xs[0] + 1} fresh
    i = i + 1
  return xs[0]
"""
  t.hostRuns("an overwritten value is freed after its replacement is built", 8)

  # A CALL WRITTEN AS A FIELD IS STILL A READ OF ITS RECEIVER. `a.total` is
  # `{xs: a} total`, but the SSA graph recorded it as a read of a PLACE
  # `a.total` — a field of `a` — so the read of `a` itself before it looked
  # final, `mark` got `a` by move, and wrote 99 into the caller's `a`:
  # D and Odin returned 203, Nim 105. (valgrind: an invalid read, when the
  # moved callee grows the buffer instead.)
  t.src """
fn mark({xs: Seq[int]}) -> Seq[int]:
  var out = xs
  out[0] = 99
  return out

fn total({xs: Seq[int]}) -> int:
  var t = 0
  for x in xs:
    t = t + x
  return t

fn main() -> int:
  let a = [1, 2, 3]
  let r = {xs: a} mark
  let s = a.total
  return s + r[0]
"""
  t.hostRuns("a method-style call reads its receiver", 105)

  # --- EV-15: a last use at ARGUMENT position reaches the MOVED twin -------
  #
  # `movedCallInto` recognised `x = f(x, ...)` and `f(b.ask, ...)`. It did
  # not recognise a plain local that is dead after the call, which is the
  # shape a CHAIN of threading calls takes — and chains are what container
  # code is made of. `world_server` paid 2.9 s and 4.9 GB on Odin for it.
  t.src """
import seq

type Acc:
  xs: Seq[int]
  n:  int

fn step({a: Acc}) -> Acc:
  var it = a.xs
  it = {items: it, value: a.n} push
  return {xs: it, n: a.n + 1} Acc

fn twice({a: Acc}) -> Acc:
  let b = {a: a} step
  return {a: b} step

fn main() -> int:
  let seed = {xs: [7], n: 1} Acc
  let out = {a: seed} twice
  return out.xs[1] + out.xs[2] + out.n
"""
  t.okCheck "a chain of threading calls checks"
  t.emitsOdin "a dead local reaches the twin", r"tuckˑvˑb := tuckˑfnˑstep_moved\(a\)"
  # RETURN POSITION, which is the one no emitter used to ask about: the
  # assignment emitters caught their own two shapes and nothing caught this.
  t.emitsOdin "...and so does one in return position",
              r"return tuckˑfnˑstep_moved\(tuckˑvˑb\)"
  t.emitsD "the same on D", r"tuckˑfnˑstep_moved\(tuckˑvˑb\)"
  # 7,1,2 and n=3.
  t.hostRuns("...and the chain still computes what it did", 6)

  # THE OTHER HALF, and the one that makes this an ownership question rather
  # than a liveness one. `xs` is dead after the call — and `peek` is NOT a
  # twin, so it never owned `xs`: on D and Odin a container parameter IS the
  # caller's buffer. `reshape` returns a fresh buffer, so its twin is
  # eligible to free what it was handed; reaching it here would free `src`
  # out from under main.
  t.src """
import seq

fn reshape({xs: Seq[int]}) -> Seq[int]:
  var out = [0]
  out = {items: out, value: xs[0]} push
  return out

fn peek({xs: Seq[int]}) -> int:
  let o = {xs: xs} reshape
  return o[1]

fn main() -> int:
  var src = [4, 5]
  let p = {xs: src} peek
  return p + src[0] + src[1]
"""
  t.okCheck "a borrowed parameter checks"
  # Asserted as the CALL SITE and not as the twin's absence: `_moved` is
  # named inside the wrapper's own one-line body, so `omits` matched that
  # and failed on emitted code that was already correct.
  # Rule P: `reshape` only reads `xs`, so even its twin borrows it, and a
  # parameter `peek` only borrows may be handed to it uncopied: nothing frees it.
  t.emitsOdin "a fn that does not own its parameter hands it only to a reader",
              r"tuckˑvˑo := tuckˑfnˑreshape_moved\(xs\)"
  t.omitsOdin "...which frees nothing of it", r"tuckFree\(xs\)"
  t.emitsD "...and the same on D", r"tuckˑvˑo = tuckˑfnˑreshape_moved\(xs\)"
  # 4 + 4 + 5. Freeing src makes the last two terms read freed memory, which
  # is why this is asserted by VALUE and on every backend.
  t.hostRuns("...so the caller's buffer survives the call", 13)

  # --- a member that changes its object (ruled 2026-09-28) ---------------
  #
  # Values, not references: a parameter is the caller's value, and a `let`
  # never changes. A member that changes `self` — `bump` — is refused on
  # either, as `..` and assignment already are; one that only reads — `peek`
  # — is allowed anywhere, and takes `self` by value in every backend.
  const counterSrc = """
interface Tally:
  fn bump({self: Self})

object Counter:
  satisfies Tally
  n: int
  fn bump({self: Counter}):
    self.n = self.n + 1
  fn peek({self: Counter}) -> int:
    return self.n
"""
  t.src counterSrc & """
fn useIt({c: Counter}) -> int:
  c.bump
  return c.n

fn main() -> int:
  return 0
"""
  t.badCheck "a changing member on a parameter is TK-TY15", "TK-TY15"

  t.src counterSrc & """
fn main() -> int:
  let k = Counter{n: 10}
  k.bump
  return k.n
"""
  t.badCheck "...and on a `let` is TK-TY13", "TK-TY13"

  t.src counterSrc & """
fn make() -> Counter:
  return Counter{n: 1}

fn main() -> int:
  make.bump
  return 0
"""
  t.badCheck "...and on a temporary is refused: the change would be lost",
             "cannot call 'bump' on a temporary value"

  t.src counterSrc & """
object Outer:
  inner: Counter
  fn poke({self: Outer}):
    self.inner.bump

fn useIt({o: Outer}) -> int:
  o.poke
  return 0

fn main() -> int:
  return 0
"""
  t.badCheck "a member changing a field's object changes its own (transitive)",
             "cannot call 'poke' on parameter 'o'"

  t.src counterSrc & """
fn useIt({t: Tally}) -> int:
  t.bump
  return 0

fn main() -> int:
  return 0
"""
  t.badCheck "through an interface parameter too", "cannot call 'bump' on parameter 't'"

  t.src counterSrc & """
fn look({c: Counter}) -> int:
  return c.peek

fn main() -> int:
  var k = Counter{n: 10}
  k.bump
  let r = {c: k} look
  return r + k.peek
"""
  t.okCheck "a reading member on a parameter or `let`; a changing one on a `var`"
  t.hostRuns "...on every backend, with no copy of the parameter", 22

  # Through an interface value held in a `var`, the change sticks: each
  # dispatch arm works on a copy of the payload and stores it back. It was
  # lost before (found 2026-09-28), as was `var t: Tally = Counter{...}`
  # ("expects Tally but got Counter") and `t.bump` on a member with no `->`
  # (resolved to Counter's own `bump`).
  t.src counterSrc & """
fn main() -> int:
  var t: Tally = Counter{n: 10}
  t.bump
  t.bump
  match t:
    | Counter c -> return c.n
"""
  t.hostRuns "a changing member through a `var` interface value sticks, on every backend", 12

  # One object as a changing member's `self` (by reference) and as a
  # by-value argument: the argument is the object as it was at the call.
  # Nim and Odin passed it as a hidden pointer to the object being changed
  # (A23); it is now copied into a `let` before the statement
  # (lowering_alias) — through a `..` step as well, and deeply for a Seq.
  t.src """
object Big:
  a: int
  b: int
  c: int
  d: int
  e: int
  fn absorb({self: Big, other: Big}) -> Big:
    self.a = self.a + 100
    self.b = other.a
    return self

fn main() -> int:
  var k = Big{a: 1, b: 2, c: 3, d: 4, e: 5}
  k ..absorb {other: k}
  return k.b
"""
  t.hostRuns "a `..` step's argument is the receiver as it was, on every backend", 1

  t.src """
import seq

object Bag:
  xs: Seq[int]
  fn grow({self: Bag, other: Bag}) -> int:
    self.xs = {items: self.xs, value: 9} push
    self.xs[0] = 50
    return other.xs.len * 10 + other.xs[0]

fn main() -> int:
  var k = Bag{xs: [1, 2]}
  let r = k.grow {other: k}
  return r + k.xs.len
"""
  t.hostRuns "...and a Seq inside it is copied too, on every backend", 24

  # `let {a: x, b: y} = p` binds fields to new names (ruled 2026-12-30). Each
  # is a copy: `p` stays whole, and changing one changes nothing else.
  t.src """
import console seq
type P:
  a: int
  xs: Seq[int]
  name: str
fn make({n: int}) -> P:
  return {a: n, xs: [n, n], name: "made"} P
fn main() -> int [io]:
  let p = {a: 1, xs: [1, 2, 3], name: "p"} P
  let {a: x, name: who} = p
  var {xs: ys} = p
  ys[0] = 40
  ys = {items: ys, value: 9} push
  if x == 1:
    let {a: m} = {n: 5} make
    {text: who} printLine
    return ys[0] + ys.len + m + p.xs[0] + p.xs.len + p.a
  return 0
"""
  t.hostRuns "`let {a: x, b: y} = p` binds copies of fields, and `p` stays whole", 54, "^p"
  let tp = "type P:\n  a: int\n  b: int\nfn main() -> int:\n  let p = {a: 1, b: 2} P\n"
  t.src tp & "  let {a: x, b: y} = @p\n  return x + y\n"
  t.badCheck "...and a copied value is not handed over to it", "TK-TR06.*`p` is copied.*write `= p`"
  t.src tp & "  let {a: x, a: y} = p\n  return x + y\n"
  t.badCheck "...a field is taken out once", "field `a` is taken out twice"
  t.src tp & "  let {a: x, b: x} = p\n  return x\n"
  t.badCheck "...a name is bound once", "`x` is bound twice"
  t.src tp & "  let {} = p\n  return 0\n"
  t.badCheck "...and at least one field is named", "takes out nothing"
  t.src tp & "  let {a: x, c: y} = p\n  return x\n"
  t.badCheck "...that the type has", "TK-TY02.*no field 'c'"

  t.finish()
