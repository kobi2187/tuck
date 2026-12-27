## One Tuck module using another — the thing a standard library is.
##
## `stdlib-project` designs 72 modules across five tiers, explicitly layered so
## the lower ones are used by the higher ones. Nothing had ever done it with a
## TYPE, and two of three backends could not:
##
##     import cmp
##     let f = {o: Order.Before} flipped
##
## emitted `tuck_type_Order.Before` — a bare name — beside a correctly qualified
## `cmp.tuck_fn_flipped` on the same line. Odin reported "Undeclared name" and D
## "undefined identifier". Nim never showed it: `import cmp` merges names, so
## the bare form resolves there.
##
## The mechanism to fix it already existed on both sides and was simply not
## reached from VALUE position. `injectImportedTypes` inserts a copy of the
## imported decl into the importer, stamped with its origin module, so asking
## `findDecl` whether a type is local answers "yes" for both kinds — the
## marker is the only thing that tells them apart. D already qualified foreign
## CALLABLES (importDeclaring) and Odin already qualified foreign types in TYPE
## position (importedTypeQualifier); neither qualified a type used as a value
## receiver or as a match-arm label.

import os
import ../harness

proc run*(t: var T) =
  ## Registers the multi-module assertions: imports, qualified calls, imported
  ## types and consts, `public:` visibility, and the signature cache.
  # A sum declared in one module, constructed and matched in another.
  t.src """
import cmp

fn main() -> int:
  let s = {a: 3, b: 9} smaller
  let f = {o: Order.Before} flipped
  match f:
    After: return s - 3
    Before: return 1
    Same: return 2
"""
  t.addFile("cmp.tuck", """type Order:
  | Before
  | Same
  | After

fn flipped({o: Order}) -> Order:
  match o:
    Before: return Order.After
    Same: return Order.Same
    After: return Order.Before

fn smaller[T]({a: T, b: T}) -> T:
  if a < b:
    return a
  return b
""")
  t.okCheck "a type and a generic fn cross a module boundary"
  t.emitsOdin "Odin reaches the imported type through its package",
              r"tuckˑmodˑcmp\.tuckˑtypeˑOrder\.Before"
  t.emitsD "D reaches it through its import alias", r"tuckˑmodˑcmp\.tuckˑtypeˑOrder\.Before"
  t.hostBuilds "...and every backend's host compiler accepts the pair"
  t.runs "...and the imported flip and generic min both work", 0

  # The match-arm labels are a second value position, reached by a different
  # path (enumTagOwner, which answers a bare owner name), and were bare too.
  t.emitsOdin "an imported sum's match labels are qualified as well",
              r"case tuckˑmodˑcmp\.tuckˑtypeˑOrder\."
  t.emitsD "...on D as well", r"case tuckˑmodˑcmp\.tuckˑtypeˑOrder\."

  # --- a fn reference filling an imported module's fnsig slot ---------------
  # Four separate gaps, each hiding the next. The parser dropped the module
  # from `:provider::firstWins`, leaving a bare `:firstWins`; synthQualified
  # typed a module-qualified reference Unknown; Unknown satisfies every slot,
  # so the call checked clean; and Nim's and Odin's own scope merge then
  # emitted a bare name that linked anyway. Only D said anything, because it
  # decides "reference, not call" from the checker's type and so emitted
  # `provider.tuck_fn_firstWins` where `&provider.tuck_fn_firstWins` was meant.
  # Under it all, an imported `fnsig` was not recognised as a signature type
  # at all: fnSigNames never crossed the import boundary.
  t.src """
import verbs
import provider

fn main() -> int:
  let r = {a: 3, b: 9, better: :provider::firstWins} pick
  return r - 3
"""
  t.addFile("verbs.tuck", """fnsig Better[T] = {x: T, y: T} -> bool

fn pick[T]({a: T, b: T, better: Better[T]}) -> T:
  let ok = {x: a, y: b} better
  if ok:
    return a
  return b
""")
  t.addFile("provider.tuck", """fn firstWins({x: int, y: int}) -> bool:
  return x < y
""")
  t.okCheck "a fn reference fills an imported module's generic fnsig slot"
  t.emitsD "D takes the address of the qualified fn, not a no-arg call",
           r"&tuckˑmodˑprovider\.tuckˑfnˑfirstWins"
  t.hostBuilds "...and every backend builds it"
  t.runs "...and the imported callback is the one invoked", 0

  # --- two imports exporting one name -------------------------------------
  # The name gives up its BARE form and stays reachable qualified; the error
  # moves from import time to use. This is what makes an implementation
  # swappable: two modules implementing one contract share their internal
  # helper names by nature, and Tuck has no way to mark a name private, so
  # failing at the import meant a program could not use two implementations
  # at once — an ordinary thing to want (a str-keyed map and an int-keyed one).
  t.src """
import alpha
import beta

fn main() -> int:
  return {n: 1} alpha::step - 2
"""
  t.addFile("alpha.tuck", """fn step({n: int}) -> int:
  return n + 1
""")
  t.addFile("beta.tuck", """fn step({n: int}) -> int:
  return n + 100
""")
  t.okCheck "two imports may export one name, reached qualified"
  t.hostBuilds "...and every backend builds it"
  t.runs "...and the qualified one is the one called", 0

  t.src """
import alpha
import beta

fn main() -> int:
  return {n: 1} step
"""
  t.addFile("alpha.tuck", """fn step({n: int}) -> int:
  return n + 1
""")
  t.addFile("beta.tuck", """fn step({n: int}) -> int:
  return n + 100
""")
  t.badCheck "...but writing it bare names both owners and asks which",
    "'step' is exported by 2 imports"


  # --- the signature index must not hide an imported type ------------------
  # An IndexEntry carries a module's fn signatures and NOTHING else, so a
  # module served from the index contributed no type declarations:
  # injectImportedTypes found none to copy and the importer could not see the
  # name at all. The same hole swallows imported groups, their bounds, and
  # fnsig names, all of which are gathered from fully loaded modules only.
  #
  # It stayed invisible because the missing name resolved to Unknown, which is
  # compatible with everything — the program checked clean on a warm cache and
  # failed on a cold one, or the reverse, depending on which ran first.
  # Removing Unknown turned it into the hard error it always was.
  #
  # Pinning it needs TWO checks in one directory: the first writes the index,
  # the second reads it. Every other assertion here runs `tuck ch` once, which
  # is exactly why the suite never caught this.
  t.src """
import base

fn main() -> int:
  let o = Order.Before
  match o:
    Before: return 0
    _: return 1
"""
  t.addFile("base.tuck", """type Order:
  | Before
  | Same
  | After
""")
  t.addFile("second.tuck", """import base

fn main() -> int:
  let o = Order.After
  match o:
    After: return 0
    _: return 1
""")
  let cold = t.needCmd @[tuckExe, "ch", t.cur / "t.tuck", "--root:" & t.root]
  let warm = t.needCmdAfter(@[tuckExe, "ch", t.cur / "second.tuck",
                              "--root:" & t.root],
                            cold, proc (dir: string) = discard, t.cur, vCheck)
  if t.phase == pReport:
    let (rc1, out1) = t.resultOf(cold)
    if rc1 == 0: t.ok "an imported sum resolves on a cold index"
    else: t.no "an imported sum resolves on a cold index", out1
    if t.skippedCmd(warm):
      t.ok "...and on a warm one (skipped)"
    else:
      let (rc2, out2) = t.resultOf(warm)
      if rc2 == 0: t.ok "...and still resolves once the index is warm"
      else: t.no "...and still resolves once the index is warm", out2

  # M10b: a module that renames at an import was checked against an index
  # entry on the warm run, which holds no declarations, and the second
  # `tuck ch` said kv "exports no fn 'put'" where the first had passed.
  t.src """
import kv {put -> putEntry}
import files

fn main() -> int:
  let a = {k: 1, v: 2} putEntry
  let b = {p: "x"} files::put
  return a + b
"""
  t.addFile("kv.tuck", "fn put({k: int, v: int}) -> int:\n  return k + v\n")
  t.addFile("files.tuck", "fn put({p: str}) -> int:\n  return 1\n")
  let coldR = t.needCmd @[tuckExe, "ch", t.cur / "t.tuck", "--root:" & t.root]
  let warmR = t.needCmdAfter(@[tuckExe, "ch", t.cur / "t.tuck",
                               "--root:" & t.root],
                             coldR, proc (dir: string) = discard, t.cur, vCheck)
  if t.phase == pReport:
    let (rc1, out1) = t.resultOf(coldR)
    if rc1 == 0: t.ok "an import rename checks on a cold index"
    else: t.no "an import rename checks on a cold index", out1
    if t.skippedCmd(warmR):
      t.ok "...and on a warm one (skipped)"
    else:
      let (rc2, out2) = t.resultOf(warmR)
      if rc2 == 0: t.ok "...and still checks once the index is warm (M10b)"
      else: t.no "...and still checks once the index is warm (M10b)", out2

  # --- `public:` — the module's export list --------------------------------
  # Bare names, whitespace-separated. Tuck has no overloading, so a name IS
  # the signature: an export list repeating parameters would be a second copy
  # to keep in step with the declaration, and the first thing to go stale.
  #
  # The case it exists for: two modules implementing ONE contract share their
  # internal helper names by nature. Before this, importing both collided on
  # a helper neither meant to share.
  t.src """
import lib

fn main() -> int:
  let m = {v: 7} Box
  return {self: m} get - 7
"""
  t.addFile("lib.tuck", """public:
  get Box

type Box = {v: int}

fn get({self: Box}) -> int:
  return self.v

fn helper({n: int}) -> int:
  return n + 1
""")
  # Check-level only: CONSTRUCTING an imported record is broken on the D
  # backend independently of `public:` (without a public block the same
  # program fails as "undefined identifier tuck_type_Box"), so building this one
  # would assert someone else's bug.
  t.okCheck "an exported name and type are visible to the importer"
  t.src """
import lib

fn main() -> int:
  return {n: 1} helper - 2
"""
  t.addFile("lib.tuck", """public:
  get

fn get({n: int}) -> int:
  return n

fn helper({n: int}) -> int:
  return n + 1
""")
  t.badCheck "a name left out of the list is not visible", "'helper' is not a declared callable"

  # `public:` reaches the EMITTED ARTIFACT, not just the checker. A private
  # helper appearing as a public symbol in a library someone links against is
  # wrong on its own terms, and is a link-time collision waiting to happen.
  # Each backend in its own spelling: Nim's `*`, D's `private`, Odin's
  # `@(private)` — file scope, the closest thing Odin has to module-private
  # and exactly the scope one Tuck module occupies.
  t.src """
public:
  shown

fn shown({n: int}) -> int:
  return n + 1

fn hidden({n: int}) -> int:
  return n + 2

fn main() -> int:
  let a = {n: 1} shown
  let b = {n: 1} hidden
  return a + b - 5
"""
  t.okCheck "a module may export some of its own names"
  t.emits "Nim stars the exported name", r"proc tuckˑfnˑshown\*"
  t.omits "...and leaves the unexported one unstarred", r"proc tuckˑfnˑhidden\*"
  t.emitsD "D marks the unexported one private", r"private long tuckˑfnˑhidden"
  t.emitsOdin "Odin marks the unexported one private", r"@\(private\)"
  t.hostBuilds "...and every backend still builds it"
  t.runs "...and a private name is still callable from inside its module", 0

  # Private means private: qualifying does not reach past the list.
  t.src """
import lib

fn main() -> int:
  return {n: 1} lib::helper - 2
"""
  t.addFile("lib.tuck", """public:
  get

fn get({n: int}) -> int:
  return n

fn helper({n: int}) -> int:
  return n + 1
""")
  t.badCheck "...not even qualified", "module 'lib' has no function 'helper'"

  # A name in the list that nothing declares is a typo, and a silent one: the
  # module would simply export less than its author believes.
  t.src """
import lib

fn main() -> int:
  return 0
"""
  t.addFile("lib.tuck", """public:
  get nosuch

fn get({n: int}) -> int:
  return n
""")
  t.badCheck "an exported name the module does not declare is refused",
    "'nosuch' is exported by the `public:` block"

  # The payoff: two implementations of one contract, each with its own
  # internal `step`, both imported.
  t.src """
import alpha
import beta

fn main() -> int:
  let a = {n: 1} alpha::run
  let b = {n: 1} beta::run
  return a + b - 103
"""
  t.addFile("alpha.tuck", """public:
  run

fn step({n: int}) -> int:
  return n + 1

fn run({n: int}) -> int:
  return {n: n} step
""")
  t.addFile("beta.tuck", """public:
  run

fn step({n: int}) -> int:
  return n + 100

fn run({n: int}) -> int:
  return {n: n} step
""")
  t.okCheck "two implementations sharing a private helper name both import"
  t.hostBuilds "...and every backend builds it"
  t.runs "...and each reaches its own helper", 0

  # --- an actor declared in an IMPORTED module -----------------------------
  #
  # This SEGFAULTED. The library emitted a perfectly good
  # `registerActor<Name>`, and nobody called it: tuck.nim collected actor and
  # task names from the ENTRY module's decls only, so a program whose actors
  # all live in libraries looked like a program with no actors. The scheduler
  # was never initialised, the drain coroutine never started, and the first
  # `send` ran tuckNotifySend against an uninitialised runtime.
  #
  # Both halves were individually valid, which is why it compiled clean; the
  # defect lived in the gap between them. Same shape as #61 (a fact about the
  # program derived from one place while another place derived it differently)
  # and the same scope error as #73 (`m.decls` is the entry module, imports
  # invisible), but the symptom here is a crash rather than a diagnostic.
  t.src """
import lib

fn main() -> int [io]:
  return {n: 6} stash
"""
  t.addFile("lib.tuck", """import scheduler

actor Tally [queue: 4]:
  last: int = 0

  on put({v: int}):
    last = v

fn ready() -> bool:
  return Tally.last > 0

fn stash({n: int}) -> int [io]:
  Tally send put {v: n}
  Tally.waitUntil {pred: :ready}
  return Tally.last
""")
  t.okCheck "an actor may be declared in an imported module"
  # Asserted by RUNNING, not by reading the emitted module: the entry prologue
  # that boots the runtime and calls registerActor is appended by `tuck b`,
  # so `tuck c` output does not contain it and an `emits` here would be
  # checking the wrong file.
  t.runs "...and the message is delivered", 6

  # Odin and D build the same program but do not run it correctly: their entry
  # builders have the identical entry-module-only scope, and fixing them needs
  # more than collecting names — an imported actor's drain is in another
  # package, so the call has to be QUALIFIED. Odin hangs, D returns 0.
  t.quietly: t.hostRuns("an imported actor runs on every backend", 6)
  t.bugFixed "an imported actor runs on every backend"

  # --- the msgpack AST cache (.tuck-cache) ---------------------------------
  #
  # Incremental compilation, and nothing covered it. The cache stores a module
  # ALREADY REWRITTEN and, since 2026-09-17, already generic-actor-expanded, so
  # a stale entry does not merely cost time — it would serve a tree built by a
  # different compiler.
  #
  # Two keys guard that: `srcHash` (this file's text) and `buildStamp` (the
  # compiler's own build time). These assert the first; the second cannot be
  # exercised without rebuilding the compiler mid-suite.
  t.src """
import lib

fn main() -> int:
  return {} answer
"""
  t.addFile("lib.tuck", """fn answer() -> int:
  return 1
""")
  t.runs "a cold build of an imported module", 1

  # ...now EDIT the library and build again in the same directory. A cache
  # keyed only on the compiler's stamp would serve the old tree and answer 1.
  let coldRun = t.needCmd @[tuckExe, "b", t.cur / "t.tuck", "--root:" & t.root]
  let edited = t.needCmdAfter(@[tuckExe, "b", t.cur / "t.tuck",
                                "--root:" & t.root],
                              coldRun,
                              proc (dir: string) =
                                writeFile(dir / "lib.tuck",
                                          "fn answer() -> int:\n  return 2\n"),
                              t.cur, vBuild)
  if t.phase == pReport:
    if t.skippedCmd(edited):
      t.ok "editing a module invalidates its cache entry (skipped)"
    else:
      let (rc, outp) = t.resultOf(edited)
      if rc == 0: t.ok "editing a module invalidates its cache entry"
      else: t.no "editing a module invalidates its cache entry", outp

  # --- a const declared in an IMPORTED module ------------------------------
  #
  # `constIntOf` resolved against the CURRENT module only, so an imported const
  # named a size that could not be evaluated — and the three callers disagreed
  # about what that meant. Two reported "must be a whole number the compiler
  # knows", a false error about a const that plainly is one. The third,
  # failIfArrayLengthMismatched, DECLINED TO CHECK.
  #
  # That third one is why this mattered: the same source, with one line moved
  # across a module boundary, went from correctly rejected to silently
  # accepted, and a wrong array length rode to the backend. It is the same
  # failure #59 fixed for an UNDECLARED size, reappearing for a size that is
  # declared, just not here (#73).
  t.src """
import lim

fn main() -> int:
  let a: Array[Cap, int] = [1, 2, 3]
  return 0
"""
  t.addFile("lim.tuck", """const Cap = 4

type Point:
  x: int
""")
  t.badCheck "a wrong Array length is caught when the size is an IMPORTED const",
             "needs exactly 4"

  t.src """
import lim

pool Slots = Point [count: Cap]

fn main() -> int:
  return 0
"""
  t.addFile("lim.tuck", """const Cap = 4

type Point:
  x: int
""")
  t.okCheck "...and a pool count takes one, rather than a false rejection"

  t.src """
import lim

actor Sink [queue: Cap]:
  n: int = 0

  on go():
    n = 1

fn main() -> int:
  return 0
"""
  t.addFile("lim.tuck", """const Cap = 4

type Point:
  x: int
""")
  t.okCheck "...and so does an actor queue"

  # The local module is consulted FIRST, so a module's own const shadows any
  # other's. Asserted by VALUE — the list has 4 elements and the LOCAL Cap is
  # 2, so an answer of "needs exactly 2" proves which one was read. A test
  # that merely checked "no error" would pass on a lookup that resolved
  # nothing at all.
  t.src """
import lim

const Cap = 2

fn main() -> int:
  let a: Array[Cap, int] = [1, 2, 3, 4]
  return 0
"""
  t.addFile("lim.tuck", """const Cap = 4

type Point:
  x: int
""")
  t.badCheck "a module's own const shadows an imported one of the same name",
             "needs exactly 2"

  # --- `mod::Type` in a type position (#36) ---------------------------------
  # `geo::mk` worked in an expression; `geo::Point` in a type was a parse
  # error. The parser now keeps the qualifier and the checker confirms the
  # module declares the type; every later stage reads the bare name, which
  # already resolves to the imported type.
  t.src """
import geo

fn main() -> int:
  let p: geo::Point = {x: 5} geo::mk
  return p.x
"""
  t.addFile("geo.tuck", """type Point:
  x: int

fn mk({x: int}) -> Point:
  return {x: x} Point
""")
  t.hostRuns "a module-qualified type in a binding builds and runs", 5
  t.src """
import geo

type Wrap:
  inner: geo::Point

fn bump({p: geo::Point}) -> geo::Point:
  return {x: p.x + 1} geo::mk

fn main() -> int:
  let first = {x: 5} geo::mk
  let w = {inner: first} Wrap
  let b = {p: w.inner} bump
  return b.x
"""
  t.addFile("geo.tuck", """type Point:
  x: int

fn mk({x: int}) -> Point:
  return {x: x} Point
""")
  t.hostRuns "...as a field, a parameter and a return type", 6
  t.src """
import geo

fn main() -> int:
  let p: nope::Point = {x: 5} geo::mk
  return p.x
"""
  t.addFile("geo.tuck", """type Point:
  x: int

fn mk({x: int}) -> Point:
  return {x: x} Point
""")
  t.badCheck "a qualifier naming the wrong module is refused", "comes from 'geo', not 'nope'"
  t.src """
import geo

fn main() -> int:
  let p: geo::Nope = {x: 5} geo::mk
  return p.x
"""
  t.addFile("geo.tuck", """type Point:
  x: int

fn mk({x: int}) -> Point:
  return {x: x} Point
""")
  t.badCheck "...and one naming a type the module lacks", "declares a public type 'Nope'"


  # --- R11: every construct across a module boundary (scan 2026-09-28) -----
  #
  # Ruled 2026-09-28: "importing anything from other modules should work as
  # well as same module". Each construct was built declared in `lib` and used
  # from the importer, on Nim, Odin and D, against a one-module control that
  # passes. These are the ones that did not; each states the CORRECT result.

  t.src """
import lib

fn main() -> int:
  let c = {n: 7} Counter
  return c.read
"""
  t.addFile("lib.tuck", """object Counter:
  n: int
  fn read({self: Counter}) -> int:
    return self.n
""")
  t.quietly: t.hostRuns("R11: an imported object is constructed and its member called", 7)
  t.bugFixed "R11: an imported object is constructed and its member called"
  # FIXED 2026-09-28: modules.injectImportedTypes injected only `type`s. An
  # object is now copied into the importer as its SHAPE — fields, `satisfies`
  # lines, members as body-less signatures under fresh ids — codegen skips
  # the copy, and Odin and D qualify its type and member procs with the
  # defining module. A member that changes `self` must still take it by
  # reference on the importer's side: the copy's signatures take the
  # original members' writer status (typecheck.copyWriters).
  t.src """
import lib

fn main() -> int:
  var c = {n: 7} Counter
  c.bump
  var b = {n: 1} Counter
  b ..grown
  return c.n + b.n
"""
  t.addFile("lib.tuck", """object Counter:
  n: int
  fn bump({self: Counter}):
    self.n = self.n + 1
  fn grown({self: Counter}) -> Counter:
    return self with {n: self.n + 1}
""")
  t.hostRuns "R11: an imported object's changing member, called and chained, on every backend", 10

  t.src """
import lib

fn total({a: Shape, b: Shape}) -> int:
  return a.area + b.area

fn main() -> int:
  let x: Shape = {s: 3} Sq
  let y: Shape = {w: 2, h: 5} Rc
  return {a: x, b: y} total
"""
  t.addFile("lib.tuck", """interface Shape:
  fn area({self: Self}) -> int

object Sq:
  satisfies Shape
  s: int
  fn area({self: Sq}) -> int:
    return self.s * self.s

object Rc:
  satisfies Shape
  w: int
  h: int
  fn area({self: Rc}) -> int:
    return self.w * self.h
""")
  t.quietly: t.hostRuns("R11: a call through an imported interface value reaches the satisfier's member", 19)
  t.bugFixed "R11: a call through an imported interface value reaches the satisfier's member"

  t.src """
import lib

object Sq:
  satisfies Shape
  s: int
  fn area({self: Sq}) -> int:
    return self.s * self.s

fn main() -> int:
  let x: Shape = {s: 4} Sq
  return x.area
"""
  t.addFile("lib.tuck", """interface Shape:
  fn area({self: Self}) -> int
""")
  t.quietly: t.hostRuns("R11: an object satisfies an interface declared in another module", 16)
  t.bugFixed "R11: an object satisfies an interface declared in another module"

  # The interface's module calls through its own value: the satisfier's members
  # are in the importer, which the interface's module cannot import, so the
  # call goes through a function reference the importer hands over at start-up.
  t.src """
import lib

object Sq:
  satisfies Shape
  s: int
  fn area({self: Sq}) -> int:
    return self.s * self.s

fn main() -> int:
  let x: Shape = {s: 4} Sq
  return {s: x} describe
"""
  t.addFile("lib.tuck", """interface Shape:
  fn area({self: Self}) -> int

fn describe({s: Shape}) -> int:
  return s.area + 1
""")
  t.hostRuns "A27: the interface's own module dispatches to a satisfier it cannot import", 17

  # Two satisfiers in two modules, a field of a user type that has to move with
  # its object, and a contract member with an argument.
  t.src """
import lib
import rects

object Sq:
  satisfies Shape
  s: int

  fn area({self: Sq}) -> int:
    return self.s * self.s

  fn scaled({self: Sq, by: int}) -> int:
    return self.s * by

fn main() -> int:
  let a: Shape = {s: 4} Sq
  let b = {w: 2, h: 3} makeRect
  return {s: a} describe * 100 + {s: b} describe
"""
  t.addFile("lib.tuck", """interface Shape:
  fn area({self: Self}) -> int
  fn scaled({self: Self, by: int}) -> int

fn describe({s: Shape}) -> int:
  return s.area + s.scaled {by: 2}
""")
  t.addFile("rects.tuck", """import lib

type Dim:
  w: int
  h: int

object Rect:
  satisfies Shape
  d: Dim

  fn area({self: Rect}) -> int:
    return self.d.w * self.d.h

  fn scaled({self: Rect, by: int}) -> int:
    return self.d.w * self.d.h * by

fn makeRect({w: int, h: int}) -> Shape:
  return {d: {w: w, h: h}} Rect
""")
  # (4 * 4 + 4 * 2) * 100 + (2 * 3 + 2 * 3 * 2), low byte
  t.hostRuns "A27: satisfiers in two modules, a type that moves with them, a member with an argument", 114
  t.odinTracked "A27: ...and it leaks nothing on Odin", 114

  # A member that changes its object.
  t.src """
import lib

object Tally:
  satisfies Counter
  n: int

  fn bump({self: Tally}):
    self.n = self.n + 5

  fn read({self: Tally}) -> int:
    return self.n

fn main() -> int:
  let t: Counter = {n: 1} Tally
  return {c: t} twice
"""
  t.addFile("lib.tuck", """interface Counter:
  fn bump({self: Self})
  fn read({self: Self}) -> int

fn twice({c: Counter}) -> int:
  var k = c
  k.bump
  k.bump
  return k.read
""")
  t.hostRuns "A27: a satisfier's member that changes its object, called from the interface's module", 11

  t.src """
import lib

fn side({v: Shape}) -> int:
  match v:
    | Sq q -> return q.s
    | _ -> return 0

fn main() -> int:
  let x: Shape = {s: 6} Sq
  return {v: x} side
"""
  t.addFile("lib.tuck", """interface Shape:
  fn area({self: Self}) -> int

object Sq:
  satisfies Shape
  s: int
  fn area({self: Sq}) -> int:
    return self.s * self.s

object Rc:
  satisfies Shape
  w: int
  h: int
  fn area({self: Rc}) -> int:
    return self.w * self.h
""")
  t.quietly: t.hostRuns("R11: a type test on an imported interface's value", 6)
  t.bugFixed "R11: a type test on an imported interface's value"

  t.src """
import lib

object Num:
  n: int
  + Doubler

fn main() -> int:
  let x = {n: 21} Num
  return x.double
"""
  t.addFile("lib.tuck", """mixin Doubler:
  fn double({self: Self}) -> int:
    return self.n * 2
""")
  t.quietly: t.hostRuns("R11: a mixin composed from another module", 42)
  t.bugFixed "R11: a mixin composed from another module"

  t.src """
import lib

fn main() -> int [io]:
  let r = {p: 0} open
  if not r.ok:
    match r.err:
      NotFound: return 4
      _: return 5
  return r.value
"""
  t.addFile("lib.tuck", """type FsError:
  | NotFound
  | Denied

fn open({p: int}) -> !int [io, error: FsError]:
  if p == 0:
    err FsError.NotFound
  return p
""")
  t.quietly: t.hostRuns("R11: match on the error of an imported fallible fn", 4)
  t.bugFixed "R11: match on the error of an imported fallible fn"

  t.src """
import lib

fn main() -> int:
  let t = {c: -300} Temp
  return 0
"""
  t.addFile("lib.tuck", """type Temp:
  c: int
  invariant:
    c >= -273
""")
  t.quietly: t.hostRuns("R11: an imported invariant type validates without crashing the compiler", 1)
  t.bugFixed "R11: an imported invariant type validates without crashing the compiler"

  t.src """
import scheduler
import lib

fn done() -> bool:
  return Acc.total > 0

fn main() -> int:
  Acc send add {n: 6}
  Acc.waitUntil {pred: :done}
  return Acc.total
"""
  t.addFile("lib.tuck", """actor Acc [queue: 8]:
  total: int = 0
  on add({n: int}):
    total += n
""")
  t.quietly: t.hostRuns("R11: an imported actor's fields and handlers are visible to the importer", 6)
  t.bugFixed "R11: an imported actor's fields and handlers are visible to the importer"

  # The actor's starting field value is the package's to set (Odin) or a
  # module constructor (D), and a program that reaches the actor only through
  # a middle module still starts it. A18 and A32 together.
  t.src """
import scheduler
import lib

fn done() -> bool:
  return Acc.total > 40

fn main() -> int:
  Acc send add {n: 2}
  Acc.waitUntil {pred: :done}
  return Acc.total
"""
  t.addFile("lib.tuck", """actor Acc [queue: 8]:
  total: int = 40
  on add({n: int}):
    total += n
""")
  t.hostRuns "an imported actor's starting field value is in place", 42

  t.src """
import mid

fn main() -> int:
  {x: 0} mid::bump
  return {x: 0} mid::current
"""
  t.addFile("lib.tuck", """actor Acc [queue: 8]:
  total: int = 40
  on add({n: int}):
    total += n
""")
  t.addFile("mid.tuck", """import scheduler
import lib

fn bump({x: int}):
  Acc send add {n: 2}

fn ready() -> bool:
  return Acc.total > 40

fn current({x: int}) -> int:
  Acc.waitUntil {pred: :ready}
  return Acc.total
""")
  t.hostRuns "an actor only a middle module imports is still started", 42

  t.src """
import lib

fn main() -> int:
  let a: Array[Cap, int] = [5; Cap]
  return a[0] + a[3]
"""
  t.addFile("lib.tuck", """const Cap = 4
""")
  t.quietly: t.hostRuns("R11: an imported const sizes and fills an Array", 10)
  t.bugFixed "R11: an imported const sizes and fills an Array"

  t.src """
import lib

type Blob:
  n: int

fn size({self: Blob}) -> int:
  return self.n

fn main() -> int:
  let b = {n: 20} Blob
  if {x: b} big:
    return 1
  return 0
"""
  t.addFile("lib.tuck", """group Sized:
  fn size({self: Self}) -> int

fn big[T: Sized]({x: T}) -> bool:
  return {self: x} size > 10
""")
  t.quietly: t.hostRuns("R11: a group's provider in another module is found on every backend", 1)
  t.bugFixed "R11: a group's provider in another module is found on every backend"

  t.src """
import lib

fn main() -> int:
  let l = {value: 300} Level
  return l ^int
"""
  t.addFile("lib.tuck", """type Level = u8 [saturating]
""")
  t.quietly: t.hostRuns("R11: an imported saturating type constructs on every backend", 255)
  t.bugFixed "R11: an imported saturating type constructs on every backend"

  t.src """
import lib

fn main() -> int:
  let h = Cells.acquire
  if not h.ok:
    return 0
  Cells.write {h: h.value, value: 5}
  let v = Cells.read {h: h.value}
  if v.ok:
    return v.value
  return 1
"""
  t.addFile("lib.tuck", """pool Cells = int [count: 2]
""")
  t.quietly: t.hostRuns("R11: an imported pool works on every backend", 5)
  t.bugFixed "R11: an imported pool works on every backend"

  # The registry and its handler live in lib; the importer raises. The raise
  # proc is lib's, so Odin and D must qualify the call, and the handler runs.
  t.src """
import lib

fn main() -> int [io]:
  AppEvents.raise Low {left: 3}
  return 0
"""
  t.addFile("lib.tuck", """import console

registry AppEvents:
  | Low({left: int})

on AppEvents.Low({left: int}) [io]:
  {text: "low"} console::printLine
""")
  t.quietly: t.hostRuns("R11: an imported registry is raised on every backend", 0, "low")
  t.bugFixed "R11: an imported registry is raised on every backend"

  # The handler in the IMPORTER: the raise proc is lib's and cannot call into
  # a module that imports lib, so it reaches the handler by a link symbol the
  # importer exports (handlerLinkSymbol).
  t.src """
import console
import lib

on AppEvents.Low({left: int}) [io]:
  {text: "low"} console::printLine

fn main() -> int [io]:
  AppEvents.raise Low {left: 3}
  return 0
"""
  t.addFile("lib.tuck", """registry AppEvents:
  | Low({left: int})
""")
  t.quietly: t.hostRuns("A47: a registry handler in a module other than the registry's runs", 0, "low")
  t.bugFixed "A47: a registry handler in a module other than the registry's runs"

  # Handlers on both sides of the module boundary: both run.
  t.src """
import console
import lib

on AppEvents.Low({left: int}) [io]:
  {text: "importer"} console::printLine

fn main() -> int [io]:
  AppEvents.raise Low {left: 3}
  return 0
"""
  t.addFile("lib.tuck", """import console

registry AppEvents:
  | Low({left: int})

on AppEvents.Low({left: int}) [io]:
  {text: "lib"} console::printLine
""")
  t.hostRuns "A47: handlers in the registry's module and in an importer both run", 0, "(?s)lib.*importer|importer.*lib"

  # --- a module is reached by its id, so no name can meet the host's -------
  # Modules called after a package or module of the host (Odin's core:os,
  # core:math, core:strings; Nim's os, math, strutils; D's std) are imported
  # under a generated alias, never under their own name (#149).
  t.src """
import os
import math
import strings

fn main() -> int:
  let a = {x: 3} os::twice
  let b = {x: a} math::twice
  let c = {x: b} strings::twice
  return c
"""
  t.addFile("os.tuck", """fn twice({x: int}) -> int:
  return x + x
""")
  t.addFile("math.tuck", """fn twice({x: int}) -> int:
  return x + x
""")
  t.addFile("strings.tuck", """fn twice({x: int}) -> int:
  return x + x
""")
  t.okCheck "modules named like host packages check"
  t.emitsOdin "Odin imports each under its generated alias", r"import tuckˑmodˑos "
  t.emitsD "D imports each under its generated alias", r"import tuckˑmodˑmath = mod_math;"
  t.emits "Nim imports each under its generated alias", r"import strings as tuckˑmodˑstrings"
  t.hostBuilds "...and every backend's host compiler accepts them"
  t.runs "...and they compute through the right module", 24

  # --- renaming at the import (ruled 2026-10-27) -----------------------------
  #
  # Two imports exporting `find`: one is renamed where it comes in, the other
  # is written qualified. A renamed fn is reachable as a call and as a `:fn`
  # value, on every backend; nothing downstream knows the rename existed.
  t.src """
import a {find -> findIn, twice -> double}
import b

fnsig Step = {n: int} -> int

fn apply({f: Step, n: int}) -> int:
  return {n: n} f

fn main() -> int:
  let xs: Seq[int] = [1, 2]
  let i = {xs: xs, x: 2} findIn
  let j = {t: "x"} b::find
  return i + j + {f: :double, n: 5} apply
"""
  t.addFile "a.tuck", "fn find({xs: Seq[int], x: int}) -> int:\n  return 7\n\n" &
                      "fn twice({n: int}) -> int:\n  return n * 2\n\n" &
                      "type Box:\n  v: int\n"
  t.addFile "b.tuck", "fn find({t: str}) -> int:\n  return 1\n"
  t.okCheck "import {old -> new} renames a fn where it comes in"
  t.hostRuns "...as a call and as a fn value, on every backend", 18
  for (rename, why) in [("nope -> x", "exports no fn or type 'nope'"),
                        ("Box -> b", "start it with a capital"),
                        ("twice -> main", "already a name in this module")]:
    t.src "import a {" & rename & "}\n\nfn main() -> int:\n  return 0\n"
    t.addFile "a.tuck", "fn twice({n: int}) -> int:\n  return n * 2\n\n" &
                        "type Box:\n  v: int\n"
    t.badCheck "a rename that cannot mean anything is refused: " & rename, why

  # A372 (#203): a type is renamed where it comes in, as a fn is: an alias, a
  # record, a sum, a generic, an object and an actor, in every place one is
  # named. The importer may declare its own type by the old name.
  for (file, own) in [("r1", ""), ("r2", """
type Box = {z: int}

type Color = {Blue, Red}

object Lamp:
  w: int

actor Tally:
  q: int = 100

  on zed({}):
    q += 1
""")]:
    t.src """
import boxes {Box -> B, Color -> C, Shape -> S, Pair -> P, Lamp -> L, Tally -> T}
""" & own & """
fn size({b: B, c: C}) -> int:
  return match c:
    Red: b.n
    Green: 0

fn area({s: S}) -> int:
  return match s:
    Circle: s.r
    Dot: 0

fn done() -> bool:
  return T.n == 2

fn main() -> int [io]:
  let b: B = {n: 30, s: "a"}
  let b2 = {n: 1, s: "a"} B
  var all: Seq[B] = [b]
  let c = C.Red
  let sh = {r: 4} S.Circle
  let p: P[int] = {a: 1, b: 1}
  let l = {lum: 0} L
  let m: B = {n: 3} make
  T send add {k: 2}
  T.waitUntil {pred: :done}
  let k = if c is Red: 1 else: 0
  return {b: b, c: c} size + b2.n + all.len + {s: sh} area + p.a + l.lit + m.n + T.n + k
"""
    t.addFile "boxes.tuck", """
type Box = {n: int, s: str}

type Color = {Red, Green}

type Shape:
  | Circle({r: int})
  | Dot

type Pair[T]:
  a: T
  b: T

object Lamp:
  lum: int

  fn lit() -> int:
    return self.lum + 1


actor Tally:
  n: int = 0

  on add({k: int}):
    n += k

fn make({n: int}) -> Box:
  return {n: n, s: "m"} Box
"""
    t.hostRuns "A372: `import m {Box -> B}` renames a type (" & file & ")", 44
  for (body, why) in [("  let b: Box = {n: 1}\n  return b.n\n", "'Box' is renamed where a is imported"),
                      ("  let b = {n: 1} Box\n  return b.n\n", "'Box' is renamed where a is imported")]:
    t.src "import a {Box -> B}\n\nfn main() -> int:\n" & body
    t.addFile "a.tuck", "type Box = {n: int}\n"
    t.badCheck "A372: ...the old name leaves the importer's scope", why
  t.src "import a {Box -> Color}\nimport c\n\nfn main() -> int:\n  return 0\n"
  t.addFile "a.tuck", "type Box = {n: int}\n"
  t.addFile "c.tuck", "type Color = {n: int}\n"
  t.badCheck "A372: ...and a new name another import provides is refused",
             "'Color' is already a type of c"

  # Several modules on one line, as a `public:` list names several names.
  # `alpha` also exports `twice`, so the rename has to reach `beta` and no other.
  t.src """
import console alpha beta {twice -> double} gamma

fn main() -> int [io: console]:
  let a = {n: 1} twice
  let b = {n: 10} double
  let c = {n: 100} gamma::plusOne
  {text: "all three"} printLine
  return a + b + c
"""
  t.addFile "alpha.tuck", "fn twice({n: int}) -> int:\n  return n + 1\n"
  t.addFile "beta.tuck", "fn twice({n: int}) -> int:\n  return n * 2\n"
  t.addFile "gamma.tuck", "import alpha beta {twice -> double}\n\n" &
    "fn plusOne({n: int}) -> int:\n  return {n: n} twice\n"
  t.hostRuns "an import line names several modules, one of them renamed", 123, "all three"

  t.src "# what this file is\n\nimport seq   # lists\n\n# and\nimport str\n\n" &
        "fn main() -> int:\n  return 0\n"
  t.okCheck "comments and blank lines may stand above imports and among them"

  for (line, name, why) in [
      ("import seq, str", "a comma between modules is refused, and why", "a space between them, and no comma"),
      ("import seq nosuch", "each module on the line has to be there", "nosuch"),
      ("import seq const X = 3", "nothing but modules stands on an import line", "`const` is a reserved word"),
      ("import", "an import names a module", "Expected module name after 'import'")]:
    t.src line & "\n\nfn main() -> int:\n  return 0\n"
    t.badCheck name, why

  t.finish()
