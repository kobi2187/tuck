# Tuck — language overview

*Ground-truth snapshot, 2026-08-05.*

**Every claim here is backed by a test or a run-gated example, cited by
`file:line`.** Where a feature is declared but unverified, it says so. Where a
feature does not exist, it says that too — this document is written against a
work-in-progress compiler, and the most useful thing it can do is be honest
about the edges.

**How to check any claim:** `./run-all-tests.sh`, or `tests/run <suite>` for
one of them. The suite is the source of truth; this file explains it.
Assertion vocabulary (`tests/harness.nim`):

| Assertion | Means |
|---|---|
| `okCheck` / `badCheck` | `tuck ch` must pass / must fail with a matching message |
| `runs NAME, CODE` | build and execute; **exit code must equal CODE** — the real gate |
| `emits` / `emitsOdin` | grep the emitted Nim / Odin |
| `frozen NAME` | the emitted Nim must match `tests/golden/<suite>/` byte for byte |
| `bugOpen` | the assertion is *expected to fail*; if it starts passing the suite FAILS and demands you flip it |

---

## 0. Read this first: what will surprise you

Tuck features that behave differently from what a reader of C, Go, Rust, Nim
or Python would assume. Each one has bitten someone — including an AI agent
auditing this compiler, who read a payload binding as a checker bug and nearly
"fixed" a working feature. Skim this table before deciding anything is broken.

| # | It looks like… | It actually is | Where |
|---|---|---|---|
| 1 | `{wrong: 1} f` should fail — the name is wrong | **Legal.** A payload field claims a parameter BY TYPE when unambiguous, so a producer's output feeds a consumer with different names, no `alias()` needed. Wrong *types* still fail. | §2 |
| 2 | Extra payload fields are an error | **Ignored.** Subset matching: pass a big struct to a small signature. | §2 |
| 3 | `getFive` is a function reference | **A call.** A bare name invokes. `:getFive` is the reference. | §2 |
| 4 | Records are copied when passed | **Passed without copying** — but with value semantics enforced: a callee cannot write through a parameter (`TK-TY15`). Every backend emits a pointer (D spells it `ref`); the guarantee is in the checker, not a copy. | §3, §7.1 |
| 5 | `..` is a range | **`..name` mutates** a `var`; a range is spaced (`0 .. n`). Whitespace distinguishes them. | §16 |
| 6 | `/` divides | **Not an operator.** `/i` is integer divide, `/f` float. Bare `/` is a parse error. | §7 |
| 7 | Interfaces are pointers/vtables | **A copying tagged variant.** An interface value OWNS its data; dispatch is a switch on a tag. | §5 |
| 8 | Actors are objects you construct | **Singletons.** One instance per declared type, no construction, no reference. | §10 |
| 9 | `[io]` propagates automatically | **You declare it at every level.** An undeclared effect is an error, not an inference: the compiler works out what is required, names the call that needs it and says what to write (`TK-EF01`), and warns about a declared `[io]` nothing needs (`TK-EF02`). Guide to all the markers: `docs/safety-and-effects.md`. | §11 |
| 10 | An unhandled event is fine | **Compile error.** Every registry event needs a handler (`TK-RG03`). One registry per module, names unique program-wide; `tuck audit --events` is the whole surface. | §10, Part 10 |
| 11 | `self ..field` is banned like any parameter | **Legal for object members and actor fields** — state the callee OWNS. A plain fn whose param is merely NAMED `self` gets no exemption. | §5.1, §7.1 |
| 12 | Concurrency targets microcontrollers | **Both, by mode.** Hosted: stackful minicoro coroutines over `mmap`, epoll/kqueue reactor (spec §7.1). Bare metal (`--board:NAME`): stackless tasks and actors on one core, each actor a ring mailbox plus its state (`tests/metal/actor_ring.tuck` under QEMU; `docs/bare-metal/`). | §10 |
| 13 | A line break inside brackets is a parse error | **Lines wrap, two ways.** Inside `(`/`{`/`[` indentation is not structure, so a wrapped payload may align under its opening brace, and a line break there reads as a comma — the last comma on a line is optional. Separately, a line ending in a **binary operator, comma or `=`** continues, inside brackets or not, because it cannot have ended. A trailing `:` still opens a block and `...` still ends its line. Ruled 2026-09-15, reversing the earlier ceiling. | §0 |
| 14 | `t + if hot: 1 else: 2` works, since `if` is an expression | **A value-`if` is a whole right-hand side, never an operand.** `let add = if hot: 1 else: 2` then use `add`. Also a ruled ceiling. On one line with STATEMENT branches — `if n > 9: n = 0 else: n = n + 1`, a `return`, void calls — it is the statement `if` (R3, 2026-09-28; `syntax_ceilings`). Branches and `match` arms in value position are inline; an indented block is the statement form and has no value, and a value `if` needs an `else` (2026-11-24). | §0, and `examples/39` for the forms that DO work |
| 15 | `a and b or c` means `(a and b) or c` | **Refused (`TK-PA16`).** `and`, `or` and `xor` do not rank against each other, so mixing two of them needs parentheses: `(a and b) or c`. One operator repeated (`a and b and c`) needs none. Ruled 2026-09-27. | `tests/suites/diagnostics.nim` |

**If something here looks like a bug:** read the cited section first, then
`grep` for a suite named after it (`tests/suites/auto_alias.nim` exists
entirely for #1). A dedicated suite is strong evidence the behaviour is
intended.

---

## 1. The shape of a program

A module is **declarations only**. Top-level statements are rejected —
`top-level statements` (`tests/suites/typecheck.nim`). A file with no `fn main` builds as
a library and produces no binary (`tests/suites/cli_smoke.nim`).

`const` is the exception, and it evaluates at compile time:

```tuck
const maxRetries = 3
const defaults = {port: 80, host: "local"}
const timeout = 5.ms
const sum = {a: 2, b: 3} plus        # pure computation, folded
```

A `const` initializer must be pure — an `[io]` call is rejected with `pure`
(`tests/suites/typecheck.nim`), and a record construction with `record` (`:976`).

---

## 2. Calls: one convention, several spellings

Tuck has one calling convention — **a payload struct flows into a function** —
with several equivalent surface forms. From `examples/41-tostr-concat.tuck:8`:

> `x doSth`, `x.doSth` and `{value: x} doSth` are the same call.

```tuck
{a: 5, b: 10} plus          # payload-prefix, the canonical form
n.toStr                     # postfix on a variable
n toStr                     # the same, no dot
bump {x: 41}                # prefix-name + braces
getFive                     # a bare name IS a call, for a nullary fn
:plus                       # a REFERENCE to plus, not a call
{8080} double               # bare braces = {value: 8080}
9 addOne                    # bare scalar receiver
```

All verified (`tests/suites/cli_smoke.nim` exits 12 through two nullary call forms;
`tests/suites/typecheck.nim`; `tests/suites/end_to_end.nim`).

Chaining is the idiom for data flow:

```tuck
let response = request fetch parse selectEpisodes   # examples/01:15
```

### How arguments actually bind

Three passes, in order (`tests/suites/typecheck.nim`, run-verified in
`tests/suites/auto_alias.nim`):

1. **Subset** — extra payload fields are ignored.
2. **By name** — `{id: 1, byteCount: 999}` into `{id: int, size: int}` binds
   `id` by name, giving `n1/999` not `n999/1` (`tests/suites/auto_alias.nim`).
3. **By type**, for whatever is left — `{trackId: 42, title: "Slow Jam",
   active: true}` binds cleanly into `{id: int, name: str, ok: bool}`.

Position is irrelevant; scrambled field order still binds (`tests/suites/auto_alias.nim`).
A member call's payload binds the same way — `b.grow {n: 7, text: "x"}` into
`{count: int, label: str}`, as does a mutator's (`s.withPort {p: 80}`).
Ambiguity is an error, not a guess: two unmatched fields of the same type →
`missing required field` (`tests/suites/typecheck.nim`).

**Implementation note.** The checker records the mapping it decided, and
lowering *uses that record* rather than re-deriving it. `tests/suites/cli_smoke.nim`
asserts the emitted Nim is literally `tuck_pick(42, "x", true)` — proof the
by-type mapping survives to codegen.

### `input` — the whole payload

```tuck
fn header({episode: Episode, n: int}) -> str:
  return input.episode.title      # examples/17:17
```

### Returns

Explicit `return`, or an **implicit tail return** — the last expression is the
result (`tests/suites/typecheck.nim`). A trailing `match` is the result and gets wrapped
(`tests/suites/cli_smoke.nim`, exit 9), and so is a trailing `if` with its values
inline: `if n > 0: 1 elif n < 0: 2 else: 0` (ruled 2026-12-24). An `if` or an arm
written as an indented block is a statement and has no value. An arm of either
may be `err X` instead of a value.

### `.name` resolution

- A declared **field wins over a same-named fn** — and the clash is caught at
  *declaration* time: declaring `fn port()` beside `type Server: port: int` is
  an error, `rename` (`tests/suites/typecheck.nim`).
- `.name` with no such field becomes a **call** with the receiver as first
  param (`tests/suites/typecheck.nim`).
- `.fn {args}` — receiver first, braces fill the rest.
- A brace after `.name` is **always** a call; an undeclared callee is a clean
  error, not a silent field read (`tests/suites/known_bugs.nim`).

### `..` — the mutation operator

```tuck
server ..withDefaults ..port {8080} ..timeout {60}     # examples/02:22
```

Either sets a field or calls a mutator whose first param is the receiver; the
result is reassigned. On a `let` → `declared with 'let'` (`tests/suites/typecheck.nim`).

Its real meaning is the BUILDER pattern — setting up fields, which a
record-centric language does constantly — so it gets a construct of its own.

### `with` — the copy-modify-return shortcut

```tuck
fn complete({self: Task}) -> Task:
  return self with {done: true}
```

A copy of the receiver with the named fields replaced, as one expression. It
exists because value semantics makes `..` illegal on a parameter (TK-TY15), so
every "mutating" fn used to spell the dance by hand:

```tuck
var s = self          # what `with` replaces
s ..done {true}
return s
```

From the outside `.complete` reads as mutation; inside, the fn works on a copy
and returns it, and the caller's binding is untouched. `with` keeps the
receiver's TYPE, which is what lets the result satisfy `-> Task` — so it
cannot introduce a field (`TK-TY21`); widening a record is `merge`'s job. It
is a soft keyword: only `with {` makes it the combinator, so `with` is still
usable as an ordinary name. (`tests/suites/with_update.nim`)

---

## 3. Types

### A local may state its type

```tuck
var acc: Seq[int] = []                       # inference has nothing to go on
let rooms: Table[str, int] = {entries: []} Table
let n = 3                                     # ...and usually it does
```

Inference is the normal case. The annotation exists for values that carry no
type of their own: an empty list is `TK-TY20` on its own, and a generic
construction with nothing in its payload to infer from takes its type
parameters from the annotation. A value that does not match the stated type is
rejected (`tests/suites/generics.nim`).

### Records — `type`, value semantics

```tuck
type ServerConfig:
  port: int
  timeout: u32

type Feed = {episodes: int}       # inline
type Box[T] = {value: T}          # generic
```

Construction is postfix: `{port: 80} Server`.

**Records are values.** `tests/suites/cli_smoke.nim` (exit 17) verifies `==` compares
fields, a copy is independent of its source, and the emitted Nim says
`= object`, not `ref object`.

`let {port: p, timeout: t} = config` binds copies of fields to names of your
own, and `config` stays whole (spec 2.2). Every name is written out, a field
and a name appear once, and fields left out are not bound (TK-PA23). A value
that is handed over is taken apart with `@`: `let {conn: @c} = @s`.

A record var passed as a whole payload **explodes into params** — emitted Nim
is `advance(p.position, p.step)` (`tests/suites/cli_smoke.nim`).

### Objects — `object`, with members and contracts

```tuck
object Dog:
  satisfies Speaker
  name: str
  fn speak({volume: int}) -> str:
    return self.name
```

`satisfies` comes FIRST, before any field — state the contract, then the
data. A field above it is a parse error (`TK-PA06`).

**A member that changes its object needs a `var`** (ruled 2026-09-28;
values, not references). `c.bump`, where `bump` writes `self`, is refused on
a parameter (`TK-TY15`) and a `let` (`TK-TY13`), the same as `c ..bump`; copy
first (`var mine = c`). A member that only reads may be called on anything
and takes `self` by value (`tests/suites/value_semantics.nim`). In
`k.absorb {other: k}`, `other` is `k` as it was at the call; the compiler
copies it before the statement.

Objects carry fields, `+ Composed` entries, `satisfies` lines, member fns, and
`self`. A member reads and writes its object's fields bare (`return name`,
`n = n + 1`) as well as through `self`, the way an actor's handlers read its
fields. A param or `let` of the same name shadows the field, and inside that
scope `self.name` is the only way to reach the field
(`tests/suites/owner_fields.nim`). Two objects may share a member fn name — Nim overloads on `self`, Odin
cannot, so the emitter mangles to `tuckˑobjectˑDogˑnoise` (`tests/suites/member_names.nim`,
gated by a real `odin build`).

### Mixins — `mixin`, fns only, never fields

```tuck
mixin Helpers:
  fn double({self: Self}) -> int:
    return self.x + self.x
```

Asserted to contribute **no field named after the mixin**
(`tests/suites/object_composition.nim`). `+ Helpers` gives each composing
object its own copy of the mixin's fns, with `Self` read as that object, before
the checker runs. `p.double` is an ordinary member call, and the body is
checked against each composer's fields: an object without an `x` is refused
(`tests/suites/known_bugs.nim`). Only a mixin declared in the same module
composes this way. `Self` in an object's own member means that object too.

`+ Helpers {double -> twice}` brings the mixin's `double` in as `twice`, and
the mixin's own `self.double` calls follow it; `+ Pos {y -> height}` does the
same for a record's field. Renaming a name that is not there is `TK-CO04`
(`tests/suites/object_composition.nim`).

### Composition `+` is set union

For both records and objects: `object O: + A` emits `x*: int` directly, and
*omits* any nested `tuck_A*: tuck_A` field (`tests/suites/object_composition.nim`). Same
for `type M = A + B`.

### Sum types

```tuck
type PlayerState:
  | Unloaded({config: Config})
  | Loading({config: Config, progress: int})
  | Ready({config: Config, feed: Feed})

type Door:                              # payloadless
  | Closed
  | Open
  | Locked

type Color = {Red, Green, Blue}         # on one line
```

An enum always has a name: `state: {Red, Green}` is refused (TK-PA20, ruled
2026-12-25). Declare the type and write `state: Color`.

Construction:

```tuck
let p = {config, feed} PlayerState.Ready   # {config, feed} is field shorthand
let fresh = MqttSession.Disconnected       # bare
return Red                                 # bare, unqualified — carries its sum type
```

> ⚠️ **OPEN BUG — cross-sum-type assignment is unchecked.** Returning a `Light`
> variant where `Colour` is declared is currently *accepted*
> (`tests/suites/bare_variant.nim`). The fix belongs in `compatible`, which does not
> compare sum types nominally.

#### A sum may contain ITSELF

```tuck
type Expr:
  | Num({value: int})
  | Neg({operand: Expr})            # one child
  | Add({left: Expr, right: Expr})  # two
```

Written literally this has no finite size — a field IS its value, so every
`Expr` would hold two more. The compiler gives each recursive edge a **handle**
(`compiler/lowering_recursive.nim`): the field becomes `Seq[Expr]`, a
construction wraps its value, a read unwraps it. None of that is visible —
`e.left` is an `Expr`, and `match` is unchanged.

It works because a sum's variants END the chain: the ones that do not recur are
the base cases. A **record** containing itself has no such base case and is
still `TK-TY17`; so is `Array[N, Self]` anywhere in the cycle, which stores N
values inline and is not a handle at all.

A handle rather than a pointer, and that is the whole point: **a subtree is a
value.** Two parents holding "the same" child hold two children, and editing
one cannot reach the other — the aliasing that value semantics exists to
prevent does not come back in through trees. The cost is that a subtree cannot
be SHARED, and replacing one copies it.

Mutual recursion works the same way, in either declaration order:

```tuck
type Stmt:
  | Nop
  | Wrap({inner: Expr})

type Expr:
  | Num({value: int})
  | Block({body: Stmt})
```

`examples/44-recursive-tree.tuck` builds and evaluates one, run-gated on all
three backends; `tests/suites/recursive_types.nim` carries the rest.

### match

Two arm styles, both real (`examples/39:13`):

```tuck
let code = match c:
  Red:   1
  Green: 2

let name = match c:
  | Red   -> 10
  | Green -> 20
```

One arm takes several values when they stand in brackets; any of them picks it
(#196, `tests/suites/match_alternatives.nim`):

```tuck
match verb:
  ["GET", "DEL"]: return 1
  "SET": return 2
  _: return 3
```

The brackets hold literals, variants, constants and error names, two or more,
and each counts towards covering the subject. A name there is tested, never
bound, and `_` is an arm of its own. A payload field every named variant has can
be read in the arm. Decision table rows do not take brackets.

**An arm reads its variant's fields only while nothing may have replaced the
subject** (TK-SC05, ruled 2026-12-23). After a store to it, a member that writes
it, or a call that may change the slab cell it is in, the arm no longer knows the
variant. Read what you need first, or `match` again:

```tuck
match k.sh:
  Box:
    let w = k.sh.w       # before the call
    let n = k.turn       # may store another variant in k.sh
    return w.len + n     # `k.sh.w` here is refused
  Num: return 0
```

**Exhaustiveness is enforced** over any closed domain: a missing variant errors
naming it (`tests/suites/typecheck.nim`); `_` satisfies it. A `bool` is closed too:
`true:` and `false:` cover it. `match` is an expression and nests. An arm does
not test the fields of a record (`{a: 1}:` is `TK-TY55`): use `if`, or a decision
table.

**`is` asks for one variant** (ruled 2026-12-24):

```tuck
if s is Circle: s.r * 3 elif s is Box: s.w * s.h else: 0
```

An `if` whose condition is one `is`, or `not (s is Circle)`, is a `match` with
that arm and a `_:` arm, so the variant's fields are read under the rules above.
`for d is Open:` knows it in the loop's body. Anywhere else `s is Circle` is a
`bool`. A name that is no variant is `TK-TY54`.

### Generics

```tuck
fn identity[T]({x: T}) -> T
fn firstOf[T]({xs: Seq[T]}) -> T
type Box[T] = {value: T}
```

Inference flows through calls and construction: `{value: 5} Box` infers the
instantiation (`tests/suites/typecheck.nim`); `{} Box` → `cannot infer` (`:1372`). A
binding conflict — `{a: 1, b: "s"} pair` — errors naming `'T'` (`:1327`).

A sum takes parameters too, and its variants are built and read at the
instance's types (#407):

```tuck
type Either[L, R]:
  | Left({l: L})
  | Right({r: R})

let e: Either[int, str] = {l: 40} Either.Left    # R from the declared type
```

A variant's payload binds the parameters it mentions; the rest come from the
type the value is declared with or returned as. `let e = {l: 1} Either.Left`
cannot tell `R` and is refused, saying so (`tests/suites/generics.nim`).

A bound is a `group` (§5.5 of the spec) or, since 2026-09-27, an
**interface**: `fn join[T: AudioSource]({a: T, b: T})` takes two values of
ONE object type satisfying `AudioSource`. Each object type it is called with
gets its own copy of `join`, checked again as plain code; a Flac and an Mp3
together, or an interface value, are refused (`tests/suites/interfaces.nim`).

> **Attribute words are reserved words** (`error`, `stack`, `align`,
> `priority`, `urgent`, `volatile`, `io`, and the rest of the lexer's attribute list).
> They name nothing: not a field, a parameter (a decision column included),
> a local, a fn, a member, a handler, a variant, a module, or a type
> argument (`Box[error]` is refused; type arguments are Capitalized). A name
> can land inside brackets, where the word reads as an attribute:
> `xs[stack]` would lose its index. Ruled 2026-09-27; a field was the one
> exception until 2026-09-28. The refusal is `TK-PA08`, made by the parser
> (`tests/suites/known_bugs.nim`, `tests/suites/diagnostics.nim`). The one
> place such a word is read outside a bracket is a closed vocabulary's value,
> `[on_full: error]`, which names nothing.

> **So are the keywords, and a host's keywords for a parameter or field.**
> Tuck's own keywords (`lexer.nim`'s table: `task`, `distinct`, `actor`,
> `select`, `pending`, `when`, ...) name nothing either. A **parameter or a
> field** also may not take a keyword of a language Tuck emits (`new`,
> `context`, `with`, `out`, ...: `compiler/host_keywords.nim`, measured against
> dmd, nim and odin), because those two keep their names in the emitted code;
> the refusal is `TK-PA12`. A local may, since locals are renamed. The ones
> the weekend apps met, ruled reserved 2026-10-22: **`task`, `distinct`,
> `new`, `context`**.

---

## 4. The error model

### Constructors

`!T` fallible, `?T` optional, `!?T` both. Postfix forms also parse:
`{amount: int}?` and `{amount: int}?!` (`tests/suites/typecheck.nim`).

**A fallible fn must be `[io]`** — otherwise `must be marked [io]`
(`tests/suites/typecheck.nim`). `?T` carries no such requirement.

**`none` is the absent `T?`** (ruled 2026-09-29). It names no T of its own,
so it takes one from where it is written:

```tuck
let n = {data: 1, next: none} Node   # a `next: int?` field
return none                          # in a `-> T?` fn
n.next = none                        # into a `T?` place
var m: int? = none                   # a stated binding type
```

Anywhere nothing expects a `T?` it is `TK-TY38`. A field LEFT OUT of a
construction is still a hole (`TK-TY16`) — `none` is how a construction says
"absent" on purpose. A plain value goes into a `T?` field, argument or
binding as it is (`{data: 1, next: 7} Node`) and is present there.

An `if` or `match` with a `T?` in one branch and a `T` in another is `TK-TY59`:
they are two types, and neither becomes the other on its own. Where the type is
written, both may stand: `let x: int? = if c: found else: 7`.

A branch that is `err X` gives no value: it leaves the fn. So in
`let x = if n < 0: err Bad.Neg else: n` the name is a plain `int`. Storing one by
hand, `let r = err Bad.Neg` or `{r: err Bad.Neg} f`, is `TK-TY61`.

`T!` is what a fn that can fail gives. A name can hold one that came from such a
fn; `let x: int! = 5` is `TK-TY60`. A `T?` never goes where a `T!` is wanted, nor
a `T!` where a `T?` is: nothing there is no error, and an error is not nothing.

### Handling

```tuck
let r = {n} mightFail
if r.ok:
  return r.value.amount
```

Accessing `.value` without a guard → `guard it first`. A guard that *falls
through* does not narrow (`tests/suites/typecheck.nim`). The **else of `if not r.ok:`**
does (A87). An **early-return guard does**
narrow — `if not r.ok: return 0` then `r.value.v` (`tests/suites/known_bugs.nim`, exit 5).
So does a **loop** on it — `for up.ok:` narrows `up` in the body, so a chain
of `?` links is walked with `up = up.value.parent` (#98). Assigning a `?T` to a
narrowed name ends its narrowing there: the guard held for the old value.
A guard narrows a **field path** of a record too — `if not b.n.ok: return`
then `b.n.value` (A78, `known_bugs`). Re-binding or assigning the root (or a
prefix), and a `..n` update, forget it, and so does a call that may replace the
field: another member of its object, or a fn given a reference to its slab cell
(`TK-SC05`, #290). Copy it first (`let it = r.last`, `if it.ok:`) or test it
again after the call. Another actor may replace its own field at any moment, so
there the copy is the only way. **A guard stands alone in its
condition**: `if x.ok and y > 0:`, `if not a.ok or not b.ok:` and the like are
refused (`TK-TY46`, ruled 2026-10-22), in an `elif` and a conditional `for`
too, because a guard mixed into `and`/`or` reads as one and narrows nothing.
Nest the tests, or give each guard its own early return. A presence test may
still be combined where it guards nothing: `let both = a.ok and b.ok`.

**`match` names the cases** (ruled 2026-12-24). The three types are one sum,
`ok | none | err`: a `T?` has no `err`, a `T!` no `none`, a `T?!` all three.

```tuck
match r:
  ok: r.value
  none: 0
  err: 1
```

Every case is covered, or `_` takes the rest (it does not answer the error of a
`T?!`: name `err`). The subject is a name or a field of one, so `let r = ...`
comes first. An arm that is none of the cases is `TK-TY53`. `match r.err:`
asks which error it is. The match IS those tests: `.value` in `ok:` follows
the rules of a guard. `r is ok`, `r is none` and `r is err` ask one case each.

Every unhandled shape is rejected with `unhandled`: arithmetic on `!T`, payload
access, `or`-defaulting, a bare statement drop, an unhandled pool `acquire`.
Multiple sites are all listed at once: `2 unhandled` (`tests/suites/typecheck.nim`).

### Raising

```tuck
err Empty                        # shorthand
return err FsError.NotFound      # qualified
err r.err                        # re-raise — THIS is propagation
```

> **There is no `?` propagation operator.** Do not look for one; propagation is
> `err r.err` (`examples/14:12`). Nothing in the tests or examples uses `?` in
> that position.

### Error enums

```tuck
fn fetchIt({url: str}) -> !{content: str} [io, error: FsError | NetError]:
```

`match r.err:` validates arms against the declared enums; a typo errors with
`not a variant of ParseError` (`tests/suites/typecheck.nim`). Run-verified through the
`Empty` arm, exit 42 (`tests/suites/cli_smoke.nim`).

### errors policy

```tuck
errors [policy: continue]:
  on unhandled({code: u32, site: str}):
    ...
```

Three policies (`examples/22:1`): `strict` (default — compile error listing all
sites), `continue` (handler runs, execution continues, no value fabricated),
`exit` (handler runs at the first site, program exits).

`code` is the error's 32-bit id, the same number on every backend and, from a
`--lib` build, the positive `int` the C function returns (0 is success, -1 an
absent result). Refer to errors by name (`match r.err`), not by number.

`continue` legalizes **statement drops only** — not value positions
(`tests/suites/typecheck.nim`). Declaring a policy with no handler → `needs an 'on
unhandled'`.

**One policy per application; `strict` libraries are finished** (ruled
2026-11-22, `tests/suites/error_policy.nim`). A site in a module that declares
`errors [policy: strict]` is strict; every other site follows the ENTRY
module's policy. So a library without a block, or with its own `continue`, is
*partial*: imported, its drops go to the application's `on unhandled` (on all
three backends, through the runtime's `tuckRouteUnhandled`) and appear in the
application's SHORTCUTS report as `lib::...`, and its own block is inert (the
POLICY report says so). A finished library may hold no stub (TK-PO02) and may
import only finished ones (TK-PO03); every module in `std/` and
`stdlib-project/modules/` is finished. Code reachable from an `[irq]` handler
is strict and stub-free under any policy (TK-PO04).

**A stub follows the policy too** (ruled 2026-12-23, #237). Calling a `pending:`
fn, or reaching a `...`, names it on stderr and then: under a written `strict`
it never compiled (TK-PO02); with no `errors` block the program stops with exit
code 1; under `exit` the handler runs and it stops; under `continue` the handler
runs and it carries on, a `!T` stub giving `Error.NotImplemented`, a `?T` stub
nothing, and a plain `T` stub a made-up zero, warned of at compile time
(TK-PO05). A stub that owes a fn value always stops: there is no zero to give.

> **Test coverage caveat:** `continue` and the cross-module rules are tested;
> `strict` is exercised as the default; **`exit` is untested.**

---

## 5. Interfaces — the most thoroughly specified feature

```tuck
interface Animal:
  fn noise({self: Self}) -> int

object Dog:
  satisfies Animal
  name: str
  fn noise({self: Dog}) -> int:
    return 1

fn hear({a: Animal}) -> int:
  return a.noise
```

### Conformance rules (`tests/suites/interfaces.nim`)

- Params and return match **exactly, names included** — payload fields bind by
  name, so a renamed param is an error (`:122`).
- **Effects may be a subset** — an impl may declare fewer effects than the
  contract (`:62`), never more (`:172`).
- `Self` in the receiver `{self: Self}` is the object running; anywhere
  else it is the **interface** (ruled 2026-09-27): `next: Self` is
  implemented as `next: AudioSource`, so any satisfier may be passed. A
  `-> Self` may be implemented as the object's own type; through an
  interface value the result is the interface.
- A call through an interface value checks its payload against the
  contract like any call.
- **Which object does it hold?** `match next: | Flac f -> f.bits | _ -> 0`
  binds `f` as the `Flac` a value of the interface holds. The match needs an
  arm per satisfier or a `| _ ->`; `| Flac ->` without a name is `TK-TY34`
  (`tests/suites/interfaces.nim`).
- "The same object type as `self`" is a type parameter bounded by `Self`:
  `fn splice[A: Self, B: Self]({self: A, other: A, next: B})` is implemented
  as `{self: Flac, other: Flac, next: AudioSource}`. Compile-time only:
  through an interface value such a member is `TK-TY33`.
- An object may satisfy several interfaces (`:38`). When two of them require
  a member of the same name, `satisfies Machine {noise -> hum}` implements
  `Machine`'s `noise` as the object's `hum`; a call through a `Machine`
  reaches `hum`. The same `old -> new` spelling as `alias(...)` and `+`;
  renaming a member the interface lacks is `TK-CO04`.
- An unsatisfied interface is legal (`:96`); a body-less member does not
  implement (`:202`).

**Conformance is explicit, never structural.** An object with all the right
members but no `satisfies` line is *rejected* (`tests/suites/interface_wrap.nim`).

### How dispatch actually works

**A tagged variant that copies — not a vtable, not a fat pointer.**
`tests/suites/interface_dispatch.nim` asserts the emission shape directly:

```
emits  'AnimalTag'                    # a tag enum
emits  'case tag'                     # the value is a variant over its types
emits  'tuckˑobjectˑDogVal'                  # the payload is the object itself
omits  'AnimalVT'                     # NO function table
omits  'Animal_tuckˑobjectˑDogˑnoise'        # NO thunks
```

Every satisfying type is a branch, whether or not anything wraps it (`:88`).
Because the value **copies**, an interface value may be returned from a local,
stored in a field (`object Keeper: pet: Animal`), and collected into a
`Seq[Animal]` — all three were illegal under the old pointer design
(`tests/suites/interface_seq.nim`).

Run-verified: two objects through one param → 1 + 41 = **42**, a number neither
implementation reaches alone (`tests/suites/interface_dispatch.nim`).

> ⚠️ **OPEN (Odin)** — a list literal cannot reach a `Seq` parameter:
> "Compound literals of dynamic types are disabled by default". Affects
> `Seq[Record]` identically; needs statement hoisting in the Odin emitter
> (`tests/suites/interface_seq.nim`).

---

## 6. State machines: transitions

```tuck
type PlayerState:
  | Unloaded({config: Config})
  | Loading({config: Config, progress: int})
  | Ready({config: Config, feed: Feed})

  transitions:
    Unloaded -> Loading
    Loading  -> Ready
    Loading  -> Unloaded     # cancel
```

**In three sentences**, for a type with `transitions:`:

1. **It only changes the ways you listed.** (`transitions:`, below)
2. **It stays the same one.** (`identity:`)
3. **Its story is its own.** You can't give one connection's login to another.

Look at it, print it and pass it around as you like. A type that has neither line
has none of these rules.

**Reassignment IS the transition, and it is checked statically.** This is real
flow analysis (`tests/suites/typecheck.nim`):

| Situation | Result |
|---|---|
| declared edge | ok |
| undeclared edge | error `Open -> Locked` |
| same-variant reassignment | ok (payload refresh) |
| branch merge, edge legal from both | ok |
| branch merge, edge missing from one | error |
| a **parameter** starts at the FULL variant set | error |
| `match` narrowing unlocks the edge | ok |
| a fn returning a construction narrows its caller | ok |
| a loop body ending where its start has no edge from | error (the body is checked to a fixpoint) |
| a reassignment in `defer:` | checked where it runs: its block's end, a `return`, a `break` |
| a state given just before a `break` or `continue` | kept for what follows the loop, and for the next round |

### No state, no data (TK-SC01)

A field of a type with `transitions:` may be used only where **every** state the
value can be in has that field:

```tuck
type User:
  id: int

type Conn:
  | Connected({fd: int})
  | Authed({fd: int, user: User})
  | Closed
  transitions:
    Connected -> Authed
    Connected -> Closed
    Authed -> Closed

fn whoIs({c: Conn}) -> int:
  match c:
    Authed: return c.user.id     # the only state with `user`
    Closed: return 0
    _: return c.fd               # what is left has `fd`
```

`return c.user.id` straight from the parameter is refused, and the message
names the way out (`tests/suites/state_fields.nim`):

```
`c.user` exists only in Conn.Authed, and here `c` can also be Connected or
Closed. Fix: `match c` and use `user` in the Authed arm
```

- **What is known follows the place, not just the name**: `match b.c:` over a
  record's field, `match self.c:` in an actor. It is lost when the place, or
  anything holding it, is written, and when a member of its owner runs.
- **An element has no known state**: `cs[0].user` is refused; bind it and
  `match` it. A call's result is known when the fn is this module's, or its
  signature states its result (below).
- **Writing a field is using it**: `c.user = u` needs the state too.
- A field several states share is one field if it has the same type in each.
  At two types, a use that could be either is refused.
- A sum type **without** `transitions:` is not covered yet (ruling S1).

### Every move, wherever the state lives (TK-TR01)

A record's field and an actor's or object's own field move by the table too
(`tests/suites/state_moves.nim`). A field starts a handler in any state, so a
move not every state allows goes in a `match` arm:

```tuck
type Conn:
  | Fresh
  | Live({user: int})
  | Closed
  transitions:
    Fresh -> Live
    Fresh -> Closed
    Live -> Closed

fn step({c: Conn}) -> Conn:
  match c:
    Fresh: return {user: 1} Conn.Live
    _: return c

actor Server:
  c: Conn = Conn.Fresh
  on login({user: int}):
    match self.c:
      Fresh: self.c = {user: user} Conn.Live
      _: discard
  on advance({n: int}):
    self.c = {c: self.c} step     # followed from each state on its own
  on hangUp({n: int}):
    self.c = Conn.Closed          # every state may close
```

- **One state at a time.** `c = {c: c} step` is legal when, from *each* state
  `c` can be in, `step` gives that state back or one an edge leads to. It holds
  through a `let` (`let next = {c: c} step`, then `c = next`) until `c` is
  written, through a decision table, and as `c ..step`. It is followed through
  fns of the same module, and through any fn whose signature states its result.
- **Another value is not a step**: `c = {c: other} step`, and putting a saved
  `c` back after it closed, are checked from every state both can have.
- `b ..c {v}` is the same move as `b.c = v`. A field's first value, on a record
  built without it, is not a move.
- **Replacing a record replaces the states in it**, at any depth: `b = saved`
  is refused if it could take `b.c` from `Closed` back to `Live`. `b = b with
  {n: 2}`, `{c: b.c, n: 2} Box`, and a fn of this module that takes `b` and
  gives it back (`b ..bump`) are followed. An unrelated record goes in a new
  name, or under a `match` of both. A fn of another module is not followed;
  keep the state over it: `b = next with {c: b.c}`.
- **Not checked**: an element of a collection (`cs[0] = v`), and a field reached
  through a slab reference. No state is kept for these places.

### States in signatures (TK-SC02, TK-SC03)

A fn can say which states it takes and which it gives. `Conn.Authed` is one
state, `Conn.Connected | Conn.Authed` is either, plain `Conn` is any
(`tests/suites/state_signatures.nim`):

```tuck
type User:
  id: int

type Conn:
  | Connected({fd: int})
  | Authed({fd: int, user: User})
  | Closed
  transitions:
    Connected -> Authed
    Connected -> Closed
    Authed -> Closed

fn login({c: Conn.Connected, id: int}) -> Conn.Authed | Conn.Closed:
  if id == 0:
    return Conn.Closed
  let user = {id: id} User
  return {fd: c.fd, user: user} Conn.Authed

fn sendText({c: Conn.Authed, text: str}) -> int:
  return c.user.id                        # no `match`: it can be nothing else

fn talk({c: Conn.Connected}) -> int:
  let d = {c: c, id: 7} login
  match d:
    Authed: return {c: d, text: "hi"} sendText
    _: return 0
```

`{c: d, text: "hi"} sendText` outside that arm is refused, from any module and
however the call is written:

```
`sendText` takes `c` only as Conn.Authed, and here `d` can also be Closed.
Fix: `match d` and call it in the Authed arm
```

- **The caller** must show that every state the argument can be in is one the
  parameter takes. It then counts on the stated result, across modules too.
- **The body** starts with its parameter in the stated states, and every
  `return`, and the body's last value, must be in a stated one (TK-SC03).
- **Returning a state is a move from the parameter's** (TK-TR01), when one
  parameter is of the type: `login` may not return `Authed` for a `Connected`
  if that edge is not in the table, even by way of a state between. A `[sealed]`
  state may be returned this way without `[unsafe]`. With no such parameter, or
  two, only the state names are held to.
- A fn that returns nothing leaves the connection as it was. An `extern`'s
  signature is trusted.
- **States go on a whole parameter or result of a fn or decision table**, or on
  a task's parameter, not inside `?Conn`, `!Conn` or `Seq[Conn]`, and not on a
  field or a variable. Handlers, `fnsig`s and interface or group members take
  none, and a fn that asks for a state is not usable as a value (`:sendText`):
  whoever calls through these cannot see what is asked (TK-SC04).
- A `match` on a parameter still names every state, or ends in `_`.

### Edges that name who may take them (TK-TR02)

An edge may name the fns that take it, one or several. Without names, anyone
may (`tests/suites/state_edges.nim`):

```tuck
type User:
  id: int

type Conn:
  | Authing({fd: int})
  | Authed({fd: int, user: User})
  | Closed
  transitions:
    Authing -> Authed: finishAuth, resume
    Authing -> Closed
    Authed -> Closed

pending:
  fn resume({c: Conn.Authing, token: str}) -> Conn.Authed

fn finishAuth({c: Conn.Authing, ok: bool}) -> Conn.Authed | Conn.Closed:
  if not ok:
    return Conn.Closed
  let user = {id: 7} User
  return {fd: c.fd, user: user} Conn.Authed

fn logged({c: Conn.Authing}) -> Conn.Authed | Conn.Closed:
  let d = {c: c, ok: true} finishAuth     # a wrapper needs no naming
  return d
```

- **Only those fns build the state** such an edge leads to, and **only they
  write its fields**: a new `user` on a logged-in connection is a login too.
  Where an unnamed edge leads to the same state, anyone may build it, as a move
  along that edge.
- **They are fns of the type's own module**: written, a decision table,
  `extern`, or a `pending:` stub. A fn of the same name elsewhere is not one.
- **Everyone else calls one**, directly or through a fn that passes the result
  on, **with the very value that moves**: `c = {c: c, ok: ok} finishAuth`.
  `c = {c: other, ok: ok} finishAuth` is refused: one connection's login does
  not land in another. Keep a result in a `let`, which is followed.
- A place may be given another value in the state it is in (`c = other`, both
  `Authed`): that value was made by who may.
- `Conn.Authed [unsafe]` builds the state anywhere, for a test or for data read
  back. The move still has to be a listed edge.
- Comparing builds the state (`c == Conn.Authed`), as with `[sealed]`: use `match`.

### A state stays with its object (TK-TR03)

What is stored where a type with `transitions:` is kept, in a field, an element,
a whole object, must **come from that same place or be newly made**
(`tests/suites/state_owner.nim`):

```tuck
type Conn:
  | Open({link: int})
  | Authed({link: int, user: str})
  transitions:
    Open -> Authed

type Session:
  c: Conn
  id: int

fn login({c: Conn}) -> Conn:
  match c:
    Open: return {link: c.link, user: "ann"} Conn.Authed
    Authed: return c

fn enter({all: Seq[Session], i: int}) -> Seq[Session]:
  var xs = all
  var s = xs[i]              # taken out
  s.c = {c: s.c} login       # changed: from its own state
  xs[i] = s                  # put back where it was
  # xs[0] = xs[1]            refused: another session's login
  # s.c = xs[0].c            refused
  # {c: xs[0].c, id: 9} Session   refused: a new object with an old state
  return xs
```

- **Reading is free**: `match`, a local copy, passing it to a fn that looks. So is
  copying plain data out of a state (`xs[1].c.link`).
- **Something newly made is kept once.** Two sessions need two connections.
- **Helpers are followed**, in other modules too. One that stores the connection
  it is given is checked where it is called.
- **Only types with `transitions:`.** Any other type is copied as before.

### `[sealed]`

Only the initial variant may be constructed directly; every other variant must
be reached through a transition (`examples/12:24`). A variant unreachable from
the initial one → `unreachable from initial`.

The escape hatch, for deserialization:

```tuck
let session = {socket, keepalive: 60} MqttSession.Connected [unsafe]
```

---

### Which one it is: `identity:` (TK-TR04, TK-TR05)

A type can name the fields that say **which one** a thing is
(`tests/suites/identity.nim`):

```tuck
type Conn:
  identity: link            # which one it is: never changes
  | Open({link: int})
  | Authed({link: int, user: str})
  | Closed
  transitions:              # what can happen to it
    Open -> Authed
    Authed -> Closed
    Closed -> Open

fn login({c: Conn}) -> Conn:
  match c:
    Open: return {link: c.link, user: "ann"} Conn.Authed   # carried over
    _: return c

fn step({c0: Conn}) -> Conn:
  var c = c0
  c = {c: c} login
  match c:
    Authed:
      # c.link = 5                          refused: it says which one this is
      # c = {link: 5, user: "x"} Conn.Authed    refused: that is another one
      c = Conn.Closed                       # this one ends
      c = {link: 5} Conn.Open               # and a new one starts
    _: discard
  return c
```

- **Set once.** A field that first appears in a later state is set there, and
  stays from then on. A state without it (`Closed`) ends that thing.
- **Carried over from the same place**: `c.link`, a `let` of it, or a fn that is
  given `c` or `c.link` and does so. Another object's field of the same name is not
  it, and nor is a number that happens to be equal.
- **Several fields** go on the one line: `identity: link, session`.
- **A plain record may have one too.** Its field can't be written
  (`m.id = 4`, `m = m with {id: 4}`); copying it, whole or as
  `let k = m with {id: 4}`, is free.
- **You say so; nothing is guessed**, neither from a field's name nor from its
  being in every state. Without the line nothing changes.
- `{link: 5} Conn.Open [unsafe]` is for data read back.
- An element is a slot, not a thing: `xs[i] = {link: 9} Conn.Open` puts a new one
  in it. Take it out (`var c = xs[i]`) and it is followed.
- It does not stop two things from being made with one number, and does not tie one
  type to another: `session` in a `Login` and in a `Conn` are two fields.

### Moving a whole thing: `takeOut` and `@` (TK-TR06)

`takeOut` takes an element out of a list and leaves `none` in its place, so the
list is a `Seq[T?]`. `@` marks the thing itself on the move; the name without it
only looks (`tests/suites/take_out.nim`):

```tuck
import seq

type Conn:
  | Open({link: int})
  | Closed
  transitions:
    Open -> Closed

type Session:
  conn: Conn
  id: int

object Server:
  waiting: Seq[Session?]
  active: Seq[Session]

  fn admit({self: Self, i: int}) -> void:
    let @s = {items: self.waiting, index: i} takeOut
    if s.ok:
      self.active = {items: self.active, value: @s.value} push
      let id = s.value.id        # looking is free, before and after
```

- **`@s` (or `@s.value`) hands it over, once**: stored, sent, returned, or given
  to a fn that keeps it. A second time is refused.
- **It is not lost by accident.** On every way through where there is something
  in `s`, it is handed over, or let go with `discard @s`. Where `s.ok` is false
  there is nothing to do.
- **Plain `s` only looks.** Storing it is refused where `T` holds a type with
  `transitions:`. A `Seq[int?]` has the same marks, but its `n` may be copied.
- **`var @s`** may be changed on the way: `s.value.conn = {c: s.value.conn} login`.
- **What you have just made needs no `@`**, and nor does a fn's result.
- **From a copy, it moves within the copy**: `var r = room`, take from
  `r.waiting`, store in `r.active`, and put the whole of `r` back.
- `{items: xs, a: 0, b: 1} swap` trades two elements in place.
- Drop the empty places with a loop that keeps what is `.ok` and stores the new
  list back.
- **Not checked**: that a fn given `@n`, a plain value, does anything with it.

The reasons for all of this, and how the parts work together:
`docs/safer-logic.md`.

## 7. Numeric behaviour is always named

### Division (ruling R1)

**There is no bare `/`.**

```tuck
let q = 7 /i 2       # 3, truncating
let r = 7.0 /f 2.0   # 3.5
budget /i= 8
```

Why (`examples/38:1`): Nim's `/` returns float even for two ints; Odin's
follows the operand type. Leaving it to inference meant *the same source could
produce different arithmetic per backend*. Mixed operands are a type error, not
a silent widen. Run-gated 0 on every backend.

### Overflow attributes

```tuck
type SafeRPM    = u16 [saturating]   # clamps at 65535
type PacketSeq  = u8  [wrapping]
type ErrorCount = u32 [trapping]
```

**Arithmetic is checked** (issue #16, step 3). `+ - *` and unary `-`
on every integer — `int`, `i8`..`i64`, `u8`..`u64`, `usize`, or a type over one —
**trap by default**:
the program stops at the site with exit 1 and `Arithmetic overflow on <type>: <op>`,
in release builds too, on every backend. `[wrapping]` makes a type wrap
(`65535 + 1` is 0) and `[trapping]` says the default out loud. `+=` is checked
like the `+` it stands for. `int` and `i64` are checked too (ruling 2026-12-23,
#246, replacing 2026-08-25's "64 bits is enough"), so a hash that means to wrap
is written over a `[wrapping]` type: `type Hash = u64 [wrapping]`.

`[saturating]` is fully run-gated on every backend: `70000 SafeRPM` → 65535
(wrapping would give 4464). **The clamp is a store-guard, not per-operator** —
`a + b - c` with all 60000 yields 60000, not 5535, because clamping runs on a
wider intermediate (`tests/suites/known_bugs.nim`). A 64-bit base has no wider
one, so there each operator saturates (`tests/suites/overflow.nim`).

An overflow attribute **implies `distinct`** — `distinct uint16` in Nim,
`distinct u16` in Odin (`tests/suites/known_bugs.nim`). D emits
`alias tuckˑtypeˑSafeRPM = ushort`, which is not a distinct type there; the
separation is enforced by Tuck's checker either way, so no program means
something different, but the emitted D does not carry it.

> `[wrapping]` and `[trapping]` are run on every backend by `tests/suites/overflow.nim`.

### Converting between numeric types

No numeric type becomes another by itself; the source says where, and whether
the value can suffer (`tests/suites/numeric_cast.nim`):

```tuck
let small = n ~u16      # ~ : may lose (narrower, a sign crossing, float to integer)
let wide = small ^u32   # ^ : cannot lose
```

The compiler refuses the wrong sigil (`TK-TY40`), and a constant that does not
fit (`TK-TY41`). `tuck ch --report-narrowing` lists every `~`.

Calling the type converts only a value the compiler knows, which has to fit:
`5 u8`, `{value: Limit} u8`. For a variable it says nothing about loss, so
`{value: n} u8` is refused (`TK-TY57`, ruled 2026-12-25). A type *declared* over
a number is always built by a call, `{value: n} Milliseconds`.

What a value that does not fit becomes, the same on every backend:

| Into | An integer | A float |
|---|---|---|
| `~T`, a plain integer type | its low bits: `300 -> 44` | the program stops |
| a `[wrapping]` type | its low bits | the program stops |
| a `[saturating]` type | the nearest value: `300 -> 255`, `-7 -> 0` | the nearest value; NaN stops |
| a `[trapping]` type | the program stops | the program stops |

A float drops its fraction first: `-2.7 ~int` is -2.

**`int` is the target's word**: 64 bits on a host, where `int` and `i64` are one
type and need no conversion; 32 on a board, where they are two (ruled
2026-12-25, #322). There `w ~int` and `n ^i64` are required, and a range's bound
may not be an `i64`. A host build accepts both forms, so one source serves both:
`~` may be written wherever either kind of target can lose.

### distinct and units

```tuck
distinct Milliseconds = u32 [trapping]
fn ms(value: u32) -> Milliseconds:
  value Milliseconds
```

A `distinct` integer names its overflow rule, `[trapping]`, `[wrapping]` or
`[saturating]` (`TK-TY56`, ruled 2026-12-25); text, floats and handles need none.

`5.ms` is **not compiler magic** — `ms` is an ordinary fn and `5.ms` is postfix
application (`examples/23:1`). The type system does the rest:

- `{ms: 5.us}` into a `Milliseconds` param → rejected
- `{ms: 5}` (bare int) → rejected
- `Milliseconds + Microseconds` → rejected, `arithmetic`

> **Known codegen gap:** distinct→base readback (u32 vs uint32). Example 32
> proves construction and typing, then returns a hardcoded value rather than
> reading back (`examples/32:11`).

---

### The text of a float

`{value: x} toStr` on an `f64` or `f32` is the same text on every backend,
written by the runtime rather than the host's formatter: Python's `repr`.
The shortest digits that read back as the same value; a whole number keeps
`.0` (`1.0`, `100.0`); fixed notation for a decimal exponent from -4 to 15,
else `1e+16`, `1.2e-05`; `nan`, `inf`, `-0.0`. An `f32` gets the shortest
digits that read back as that `f32` (`0.1`, not `0.10000000149011612`).
Ruled 2026-10-22 (A67, `tests/suites/known_bugs.nim`).

### The text of a value made of parts

`toStr` and `echo` print a list, a record or a sum the way Tuck writes it, the
same on every backend and on a board (ruled 2026-12-25, #365,
`tests/contract/contract_text.tuck`):

| Value | Text |
|---|---|
| a list or an array | `[1.0, 2.5]` |
| a record or an object | `{name: "Ann", age: 3} Person` |
| a record with no name | `{x: 1, y: "q"}` |
| a variant | `Shape.Dot`, `{r: 2} Shape.Circle` |
| an option | its value, or `none` |
| an interface's value | the object it holds |

Inside another value a `str` is in quotes, with its escapes, and an enum's tag
has its type's name (`Color.Red`); alone, they print bare (`Ann`, `Red`). A
`distinct` number prints as the number. Tuck has no literal for these, so they
are marked: an error `<err 7>`, a reference `<ref 0.1>` (its cell, and which
tenancy of it), a fn `<fn>`, a host's address `<raw>`. A `!void` that succeeded
is `ok`.

## 8. Invariants

```tuck
type Temperature:
  celsius: f32
  invariant:
    celsius >= -273.15
```

**Run-verified aborting in four positions** (`tests/suites/cli_smoke.nim`), each with
`Invariant violated`:

1. at construction
2. at a `..` mutation site — validated *after* the chain completes
3. inside a `!T`-wrapped return — the payload validates before `tok()` wraps it
4. at an **extern call site** returning an invariant-carrying type

They **survive release builds** (ruling 2026-08-25). A violation prints
`Invariant violated on <type>: <cond>` and exits 1 on all three backends, and
the one opt-out is the `tuckNoInvariants` define, which each backend guards its
checks with (`tests/suites/invariants.nim`). `tuck build --no-invariants` sets
it on every backend (`cli_smoke`).

---

## 9. Decision tables

```tuck
decision classifyPacket({urgency: Priority, size: SizeClass, encrypted: bool}) -> Action:
  | high    big   true  -> QueueSecure
  | high    big   false -> QueueFast
  | high    small _     -> QueueImmediate
  | low     _     _     -> QueueDefer
```

When every column is an enum, **the compiler proves completeness and
reachability exactly — no catch-all needed** — and emits a single `case` over a
packed integer key, so the running program does zero comparisons.

A column may be a sum whose variants **carry data**. A row names the variant
(`Auth`), not its fields, and the table answers with data, usually an enum that
the caller `match`es to pick the handler:

```tuck
type Msg:
  | Auth({name: str})
  | Text({text: str})
  | Ping

type Phase:
  | Fresh
  | Live

type Act:
  | Login
  | Say
  | Pong
  | Drop

decision route({p: Phase, m: Msg}) -> Act:
  | Fresh Auth -> Login
  | Live  Text -> Say
  | _     Ping -> Pong
  | _     _    -> Drop
```

| Case | Result |
|---|---|
| enum domain, complete, no catch-all | ok |
| enum domain with a gap | error `has a gap` |
| non-enum domain, no catch-all | error `catch-all` |
| unreachable row | error `unreachable` |
| enum symbol typo, also beside an `int` or `str` column | error `not a value of` |

First-match-wins, run-verified: row `| 2 64 _ -> 3` is the first match for
`(2, 64, false)`, exit 3 (`tests/suites/end_to_end.nim`).

**Implementation:** a decision table is a `dkFn` carrying `isDecision`, not its
own AST node kind (`tests/suites/end_to_end.nim`). It is **lowered before any
backend sees it** (`compiler/lowering_decisions.nim`): a `match` over a packed
integer key when every column is enumerable — the combinations resolved and
grouped at compile time, so the program does no comparisons — or an `if` chain
ending in the catch-all otherwise. The backends print an ordinary `match`; the
one thing each spells its own way is an enum or bool's ordinal (`exkOrdinal`).
The combinatorics live in `compiler/decision_table.nim`, shared with the
checker (`tests/suites/decision_tables.nim`).

---

## 10. Concurrency: actors and tasks

The model is **cooperative tasks on one scheduler per thread, plus an
epoll/kqueue reactor.** There is no preemption and no OS thread in the
scheduler. Two implementations carry the same semantics, and a flag picks
one:

* **Stackless, the default** (`--concurrency:stackless`, #216). A fn that
  can pause becomes a frame plus stages, split once by the compiler for all
  three backends.
  * A pause returns to a driver loop: there is no stack per task.
  * A statement that waits inside the runtime (I/O, a timer, `on select`,
    a send into a full mailbox) borrows a pooled helper stack while it
    waits, so it parks exactly as stackful does.
  * Under `--actors:single`, an actor whose handlers wait only on mailboxes
    runs as a frame.
  * Under `--actors:pool` (#222, every backend, and the default for a program
    under stackless: `thread` under stackful, `single` with `--c` or `--lib`), such an actor runs in TURNS on
    N worker threads (`--workers:N`, one per core by default). A worker
    handles what is in its mailbox and takes the next actor, so a hop between
    two actors stays on one warm core while the other cores take whatever
    else is ready. An actor whose handlers can pause is PINNED to one worker,
    in a coroutine of its own: a handler that waits parks there, and the
    worker runs other actors meanwhile. `TUCK_ACTORS` sets the default mode.
  * `tuck frames f.tuck` shows which fns become frames.
* **Stackful** (`--concurrency:stackful`). A minicoro coroutine per task,
  with its own `mmap`'d stack. It is the one to debug with, since a
  debugger shows a task's real call stack.

`TUCK_CONCURRENCY` sets the default. See `docs/stackless-concurrency.md`.

### Actors — global singletons

```tuck
actor Counter [queue: 128]:
  total: int = 0                 # public: main's predicate reads it

  on add({n: int}):
    total += n
```

No construction, no reference. The scheduler auto-registers every declared
actor and runs it as a daemon alongside `main`; `main` owns the lifecycle.

**An actor's `fn` is a member; its `on` is a message** (2026-09-28). A `fn`
declared in an actor reads and writes its fields and is called by the actor's
own handlers, `on select` arms and member fns (`{n: n} addIt`, or bare
`finishIt`); it may return a value. It runs on the actor's thread, so a call
from anywhere else is refused (`TK-AC04`), and a `send` cannot name one
(`TK-AC05`). An `on` handler is only ever sent, never called (`TK-AC03`).

**A handler that would wait starts a task instead** (#339). The actor goes on
with its next message while the task waits for a socket or a timer, and the task
reports back with a `send`. A task cannot write the actor's fields (`TK-AC14`)
and takes its arguments by value, so the two never write the same thing; under
`--actors:pool` it may run on any worker, beside the actor, and the tasks one
handler starts spread over the cores (#222). So do the tasks `main` starts,
unless one of them reaches memory of main's thread (a top-level slab, arena,
pool or buffer, which has no lock) or declares IO other than `console` and
`clock` (a socket's wait lives in one thread's reactor, and a signal raised goes
to one thread): then they all take turns on main's thread, as under
`--actors:thread`. Main runs the workers' tasks whenever it waits. Only
an `await` waits for its task and goes on in order; which of two tasks running
beside each other prints first is theirs to settle. The program ends when every
task has finished.

```tuck
task pushOut({fd: int, data: str}) -> void [io: net]:
  let sent = {fd: fd, data: data} send
  Hub send wrote {ok0: sent.ok}

actor Hub [queue: 64]:
  failed: int = 0

  on heard({fd: int, data: str}):
    {fd: fd, data: data} pushOut       # does not wait

  on wrote({ok0: bool}):
    if not ok0:
      failed += 1
```

**Every field has an initialiser or is `T?`** (`TK-TY35`, ruled 2026-09-28,
#85). A field is what the singleton starts with, before any message arrives;
without one it was the host's zero, read as data. A `T?` field starts absent
(`last: int?`), and a plain value assigned into it is stored as present. A
record field starts from a construction (`st: Book = {bids: [], depth: 0}
Book`).

```tuck
Counter send add {n: i}          # send
Counter.total                    # read public state
```

**Only the actor writes its fields** (TK-AC14, ruled 2026-12-23). `Counter.total
= 0` from outside is refused: give the actor a handler that does it, and send.

**A text, list or record is read by asking the actor** (ruled 2026-12-23, #282).
`Counter.total` is a number: it is read directly and never waits. The read is
an atomic load and the actor's own store to that field an atomic store (#424),
so on another thread it sees the old number or the new one, never a torn one;
on x86-64 and ARM64 each is the plain move it was. For `Log.name`
the actor makes the copy itself, between two messages, so the reader waits until
the message being handled is done and never sees one half-way through. It passes
the messages still in the queue. A task that waits this way lets other tasks run,
and two actors may read each other. To follow the progress of a long handler, read
a number. Each read is a copy of its own, so an arm of `match Log.sh:` may not go
back to `Log.sh.r` (TK-SC05): `let it = Log.sh` first, and match on `it`.

**A send into a full mailbox WAITS, unless the actor says otherwise**
(`[on_full: wait | drop | assert]`, ruled 2026-09-28, #7). Every send used to
drop silently. `wait` holds the sender until the actor has made room; `drop`
loses the message; `assert` stops the program, naming the actor. A send that
fits costs the same under all three. The one send that cannot wait is an
actor's send to ITSELF — it is the one that would make room — so under `wait`
it stops the program with a message saying so. Any other word is `TK-AC06`,
and an attribute other than `queue` and `on_full` is `TK-AC07`.

A handler may not declare a value return type: a message is fire-and-forget
(spec §9.1) and there is no reply channel yet — correlation tokens are
designed, not implemented. `-> void` is fine (it claims nothing). A caller
reads a public field instead (`Counter.total`), or the actor sends a message
back. Rejected as `TK-AC02`.

There is no `result`. It used to be bound inside a handler to the declared
return type, with nothing checking it was ever assigned and nothing collecting
it — the emitted `handleMsg` returns nothing, so it became a discarded local.
A fn returns with `return`.

`on select` gives an actor its message arms. An arm is **one line or one call**
(the call may sit on the next line), void, and cannot `return` (`TK-AC11`,
`TK-AC12`): several statements belong in a member `fn` the arm calls. An actor is
a singleton server that lives as long as the program, so it has no shutdown,
stop or resume (`TK-AC10`); the `shutdown` arm and `send shutdown` are gone. Like
any handler it lives inside its actor (or task); at the top level only a registry handler,
`on Registry.Event({...}):`, may start with `on` (`TK-PA15`):

```tuck
actor Tally [queue: 16]:
  total: int = 0
  done: bool = false

  on select:
    | add -> {n: int}:  total += n
    | finish -> {}:     done = true
```

Run-verified 55 on every backend.

Both of the gaps this section used to flag are closed: an undeclared
assignment target is caught (in actors and plain fns alike), and `result` is
gone entirely (`tests/suites/actor_result.nim`).

> ⚠️ **OPEN — a generic `fnsig` does not parse.** `fnsig Mapper[T, U] = {x: T} -> U`
> fails with `Expected 'Assign' here, found '['` — `fnsig` has no
> type-parameter slot, though `fn`/`type` both do. Writing the params bare
> (`fnsig Mapper = {x: T} -> U`) *appears* to typecheck, but only because
> gradual typing reads the unbound `T`/`U` as `Unknown` — it is not real
> generic binding, and is the trap §0 warns about (sketch code and a broken
> tree both read `Unknown`). Blocks every higher-order generic API
> (`map`/`fold`/`keep` over `Seq[T]`), since `bake` needs a `fnsig`-typed
> field to fill. Same family as the generic-actor gap below.

> **A generic actor is one actor per instantiation** (ruled 2026-09-17, #18).
> `actor Box[T] [queue: 4]:` declares it; `Box[int] send put {v: 1}` and
> `Box[int].last` use it. An expansion pass before typecheck clones the actor
> once per instantiation with `T` substituted, so every later stage sees
> plain actors: `Box[int]` and `Box[str]` are two singletons with two
> mailboxes. A generic actor nobody instantiates is refused (`TK-TY28`), not
> dropped (`tests/suites/declarations.nim`).

### Message priority — `on reset() [urgent]:`

A handler marked `[urgent]` receives messages that jump the queue: the actor
takes every waiting urgent message before its next ordinary one, so a `reset`
or `cancel` is not stuck behind a backlog of sends. Two levels only, normal
and urgent, and the marker is on the HANDLER — the message, not the actor.

```tuck
actor Worker [queue: 64]:
  queued: int = 0

  on job({n: int}):
    queued += n

  on cancel() [urgent]:      # runs before any job already waiting
    queued = 0
```

An actor with an urgent handler carries a second mailbox, sized by its
`queue` and governed by its `on_full`; one without pays nothing. The order
promise narrows to "one sender's messages are handled in order WITHIN a
level". Only an actor's `on` handler may be urgent (TK-AC13). Run-verified on
every backend and in every `--actors:` mode, and across a module boundary
(`tests/suites/mailbox_full.nim`).

### Liveness — `Actor.alive` and `Actor.pingUs`

Every actor answers two built-in calls, from any client, with no code in the
actor and nothing to declare:

```tuck
if not Worker.alive {withinMs: 200}:        # bool: did it answer in time?
  ...
let d = Worker.pingUs {withinMs: 200}       # ?int: the delay, in microseconds
if d.ok: ...
```

A ping is **not a message.** It is a word in the actor's slot, so it does not
wait behind the mailbox and runs no handler; the actor's loop answers it at the
next message boundary (or at once if idle, waking it if parked) with the
actor's own clock. So an answer at all means the loop is turning, and a late one
means the actor was inside a handler: the difference between *stuck* and *slow*.
`pingUs` is that delay; absent means no answer within `withinMs`, and
`alive` is "an answer arrived in time". The client chooses the deadline.

Measured on a long handler (a billion-iteration loop): `alive {withinMs: 100}` is
false while it runs and true after, on all three backends
(`tests/suites/actor_heartbeat.nim`). Notes:

- The cost to the actor is one relaxed load and one compare per message; the
  clock is read only to answer.
- An actor that declares its own `alive` or `pingUs` keeps it; the built-in
  steps aside.
- `--actors:single` runs the actor on the caller's thread, so a blocked
  handler delays the reply rather than letting the call time out; the reply's
  timestamp still decides, so `alive` is false and `pingUs` absent when it
  came late.
- Progress is not a member: expose the field and test it
  (`Worker.processed > n` in a `waitUntil`).
- A `waitUntil` predicate may read other actors than the one it is called on:
  it is tested again after a message to any actor it reads.
- A queue-depth reading (how far behind the mailbox is) and a timeout on
  `Actor.waitUntil` are not built; see issue #74.

### Tasks — async that looks synchronous

```tuck
task compute({base: int}) -> {r: int} [io]:
  let a = {n: base} stepIo      # [io] -> may pause here
  let b = {n: base} stepIo      # [io] -> may pause here
  return {r: a.v + b.v}

fn main() -> int:
  let res = {base: 21} compute  # schedule AND await
  return res.r                  # 42
```

From `examples/28:1`:

> A task is an async coroutine: `[io]` calls are implicit yield points — the
> effect marker IS the async annotation, no async/await keyword. Calling a task
> schedules it; **binding its result awaits completion.** It looks exactly like
> a synchronous call.

**A call pauses the task only when it cannot finish now:** nothing has arrived on
the socket, the sleep is longer than 0, the mailbox is full. Otherwise the task
runs straight on. After 16 such calls in a row that did not wait, the task goes to
the back of the queue once, so the others are not starved. Do not count on two
tasks taking turns call by call. Spec §9.2 has the whole rule.

**Fire-and-forget vs awaited is decided by binding:**

```tuck
{lfd: fd} serve        # not bound => scheduled, not awaited
let r = {base: 21} compute   # bound => awaited
```

> ⚠️ **This is a design sharp edge.** Binding a server task before starting a
> client deadlocks: the server parks on `accept` waiting for a client that
> cannot run. It is spec §9.2 working as designed, but the failure mode is a
> silent hang.

**An `[io]` call does not need a task.** Any fn that declares the effect —
`[io]`, or the kind, `[io: net]` for the network — may make one, `main`
included (ruled 2026-10-22). Inside a task the call suspends that task; from
`main`, which is not a coroutine, the thread runs the scheduler — ready tasks,
the reactor, timers — until the call's fd is ready. So `main` may accept a
connection a task of the same program makes, and a `sleepMs` in `main` lets
the tasks run (A94, `tests/suites/known_bugs.nim`). The effect is checked: a
net call from a fn without `[io]` or `[io: net]` is `TK-EF01`.

### Timeouts — `on select` in a task

```tuck
task readOrGiveUp({fd: int}) -> {code: int} [io]:
  var code = 0
  on select:
    | read fd          -> {}:  code = 1
    | timeout {30.ms}  -> {}:  code = 2
  return {code: code}
```

An arm is one line or one call and is void, in a task as in an actor
(`TK-AC11`, `TK-AC12`); a value out of the race is a local the arm sets and the
task returns after the select.

**Both race outcomes are run-verified**, which is the real evidence of genuine
non-blocking I/O: source at 500ms vs a 30ms deadline → exit 2; source at 5ms vs
100ms → exit 1 (`tests/suites/cli_smoke.nim`).

Working arm sources are `read <fd>` and `timeout {N.ms}`.

> ⚠️ **Task select is Nim-only so far** — examples 29 and 30 are not in the Odin
> gate. Example 16's *dotted* sources (`resp.ok`, `timer.1s`) parse as opaque
> strings and do not work at all; that is why 16 is ungated.

> ⚠️ **OPEN (Odin)** — a task **with arguments** is not spawned as a coroutine.
> Odin proc literals cannot capture, so the args need a heap context. Nullary
> tasks are fixed.

### Blocking I/O

Files cannot be epolled — a regular file is always "ready" — so the reactor is
structurally incapable of awaiting one. Blocking externs (`readFile`,
`readLine`, …) run on a **single offload worker thread** and park the calling
coroutine on a completion pipe the reactor already watches.

Measured (`thoughts/async-endgame-measurements.md`): 300ms of blocking work
beside a 10ms ticker gives **1 tick on-thread, 30 offloaded**. Sockets go
through the reactor instead and scale flat — **32 concurrent connections in
108ms** where serial would be 3200ms.

`sleepMs` is *not* offloaded: it is a reactor timer, which suspends only the
calling task.

---

## 11. Effects

Markers that appear in working code: `[io]`, `[irq_safe]`, `[stack: N]`,
`[unsafe]`, `[priority]`, `[error: E]`, `[emit: "..."]`.

**`[io]` is enforced, and so are its kinds.** A pure fn calling an `[io]` fn →
`requires effect [io]` (`tests/suites/typecheck.nim`); a fn calling an `[io: net]`
one must declare `[io: net]` or plain `[io]` (`TK-EF01`). Effects cross module boundaries
from source *and from the cache* — `tests/suites/cli_smoke.nim` runs the check twice,
cold and warm, and both must reject identically.

**An effect-free fn runs at build time** (#62). A `const` may be computed by
calling a fn that declares no capability (`[pure]` and the other restrictions
are fine), so a size can be worked out rather than written:
`const Cap = {users: 4} slots`, then `[queue: Cap]` or `Array[Cap, int]`. The
evaluator knows `let`/`var`, assignment, `if`/`elif`/`else`, `return`,
arithmetic, comparisons and calls, recursion included, over integers, and
nothing else (no loops); outside that the const is "not a number the compiler
knows", as before. A fn declaring `[io]` is refused ("must be pure"). The const
becomes its number before any backend sees it (`tests/suites/typecheck.nim`).

**The effect manifest** (#63) makes effect creep a diff. `tuck effects FILE
--write:effects.txt` lists every callable in the program, its imports included,
with its DECLARED effects and resource kinds, one sorted line each, with no
positions and no timestamps. `--check:effects.txt` prints each line that
changed (`- lib.step  fn  []` / `+ lib.step  fn  [io: console]`) and exits 1, so a
dependency that gained IO fails CI. Declared, not inferred: the file restates
the source and cannot drift from it (`tests/suites/cli_smoke.nim`, case_manifest).

**The protocol manifest** does the same for state machines. `tuck protocol FILE`
lists, over the whole program, each state and its data, each edge and the fns it
names, each field a state is kept in, each fn that takes or gives a state, each
answer of each decision table (`default` where only the catch-all row gives it),
and each state built with `[unsafe]`. `--write:PATH` saves it and `--check:PATH`
exits 1 on any difference:

```
- fn      login.sendText  ({c: Conn.Authed})
+ fn      login.sendText  ({c: Conn})
```

The checker refuses what the declarations forbid; this is how a reviewer sees the
declarations themselves change (`tests/suites/protocol_manifest.nim`). It reads
signatures: a fn that reaches a state only through a field shows as the field's
`holds` line, not as a line of its own.

**The mock surface** (#70) answers "what do I have to stub to test this?"
mechanically. Effects originate only at declared signatures, and the only
signatures with no Tuck body behind them are externs, so `tuck mock FILE`
(`--from:FN` for one fn) lists exactly the externs reachable on the call graph,
nothing declared-but-unused. `tuck build FILE --mock` builds with each of the
program's OWN reachable externs (not the stdlib's) turned into a `pending`
stub: the call is logged (`TUCK PENDING: dial invoked`) and returns the zero
value, whatever the error policy. So an app whose C header does not exist yet still builds and runs, and
its log is the record of what it asked the world for. The web-downloader runs
this way on all three backends (`tests/suites/cli_smoke.nim`, case_mock).

> **`[no_alloc]` and `[may_block]` appear in NO example and NO test.** They
> parse and propagate; they have no checker meaning. Do not rely on them.

> **`[irq_safe]` and `[stack: N]` are compile-gated only** — the comment in
> `examples/11:17` states an intent ("compiler verifies worst-case stack usage
> ≤ 128 bytes") that **nothing tests**.

---

## 12. Modules

```tuck
import fs
import console

let w = {path: "/tmp/x", content: "hi"} fs::writeFile   # qualified
{text: "hi"} printLine                                  # unqualified — idiomatic
```

Both forms work. Unqualified is idiomatic (`examples/41:5`). An unknown module
prefix stays **gradual** — `{volume: 3} audio::play` typechecks
(`tests/suites/typecheck.nim`), so a sketch compiles before its modules exist.

Module resolution needs `--root:`.

One line may name several modules, with a space between them as in a `public:`
list, and no comma. Each is imported as if it had a line of its own, and a
rename list belongs to the module right before it:

```tuck
import console env fs net seq str
import iter kvmap {put -> putEntry} files
```

Imports open the file: only comments and blank lines may stand above them, and
one below another declaration, or inside a `when` or a `mixin`, is refused
(`TK-PA22`, ruled 2026-12-27).

**A fn two imports both export is written qualified, or renamed at the
import** (ruled 2026-10-27; there is no overloading). The rename is Tuck's
one rename spelling, `{old -> new}`:

```tuck
import kvmap {put -> putEntry}
import files                     # also exports a `put`

fn main() -> int:
  return 0
```

In the importing module `putEntry` means `kvmap::put` everywhere, calls and
`:putEntry` references alike, and `x.putEntry` (`compiler/import_renames.nim`).
The old name leaves the scope (ruled 2026-12-22): a bare `put` is then
`files`'s, or not declared, and `kvmap::put` still names this one. Renaming a name the module does not export,
or onto a name the importer already declares, is refused. A type is renamed
the same way: after `import shapes {Box -> Crate}`, `Crate` is `shapes::Box`
wherever a type is named, and `Box` is free for the importer's own.

**Two names Nim reads as one are refused** (`TK-TY50`). It ignores case and
`_`, so `mapSet` and `Map_set` may not be in one scope, and names two imports
bring in share one (ruled 2026-12-22). Rename the fn at its import:
`import haxe {Map_set -> hxSet}`. A type or a const is renamed where it is
declared (Nim still sees a renamed type by its own name).

**Nothing may follow a `return`, `break`, `continue` or `sys::exit` in its
block** (`TK-ST03`, ruled 2026-12-22 and 23): it would never run.

**`sys::exit` never returns** (ruled 2026-12-23, as Nim's `quit`), so it may end
a fn that owes a value, and `if not r.ok: {code: 1} exit` narrows `r` as a
`return` does. `return {code: 1} exit` is refused: there is no value to return.
A fn of your own that only calls `exit` does return as far as its `-> void`
says.

**A fn that owes a value gives one on every path** (`TK-TY52`, ruled
2026-12-23). Tuck has no default values, so a path that reaches the end without
one is refused: an `if` with no `else`, a match arm that does not return, a loop
that can end, or a last call that gives nothing (`printLine`). A path may also
end in `err` or `sys::exit`. A body ending in `...` is not written yet and is
let through.

**A type two modules declare is two types** (ruled 2026-10-22, A88). Each is
its module's own: `cli::Entry` and `map::Entry` have their own fields, and a
value of one is a value of the other only when the two match entirely (below). A module that declares the name
means its own by the bare name; a module that imports exactly one of them
means that one; a module that imports both writes `cli::Entry`, in a type
(`{e: cli::Entry}`), a construction (`{key: k, value: v} map::Entry`) or a
variant. The bare name there is refused, naming both (`TK-TY47`). Internally
the name carries its module from load on (`compiler/type_identity.nim`), so
the checker and every backend tell them apart by name, and the emitted
identifier is `tuckˑtypeˑcliˑEntry`. Only a name that does collide is
touched.

**Two record types that match entirely are one type** (ruled 2026-12-23): the
same field names and types, in any order, and the same attributes, invariants
and members, in one module or across two. A value of one goes anywhere the
other does: a binding, a parameter, a `Seq`, a type parameter. When they do not
match, the error says how (`Q has a field 'c: int', P does not`; `P is
[packed], Q is not`). Order counts only under `[packed]`, `[align]` or
`[volatile]`. `distinct` types, objects, sums and types with member fns are only
ever themselves. A wider record still fills a fn's separate parameters by name;
it does not become the narrower type. Internally the first time one is used as
the other, `compiler/type_merge.nim` renames one to the other through the
program and the check starts again, so the emitted code holds a single struct.

### Name mangling

A whole-program pass before either backend (`tests/suites/mangle.nim`): every
emitted name is `tuckˑ<kind>ˑ<name>`, the kind exactly what it is — `fn`,
`task`, `decision`, `type`, `object`, `actor`, `fnsig`, `const`, `pool`,
`register`, `registry`, `v` for a local, `variant` for a sum's tag field
(`compiler/name_prefix.nim`). Nim ignores case and `_` after an identifier's
first character, which folded `type Order` into `fn order` under one `tuck_`
prefix (#78) and `fnsig Handler` into `fn sigHandler` with `_` between the
parts; the separator `ˑ` (U+02D1) is a letter to every host and never part of
a Tuck name, so no two kinds can meet. A member fn joins its object's name
by the same separator (`tuckˑobjectˑOrderˑbook`), so it cannot meet an object
`OrderBook` either. **Fields and
params stay bare** (namespaced by their record, and a param is a contract); **externs are never mangled** — they bind foreign symbols by
name. Idempotent, since each backend lowers its own deep copy.

What the prefix cannot separate is two names of ONE kind that Nim folds
together: `my_val` and `myVal`, `Foo_bar` and `FooBar`. In one scope — the
top-level declarations of a kind, one record's fields, one fn's params, one
body's locals — the checker refuses the pair (TK-TY50,
`compiler/name_fold.nim`), on every backend, so a program does not build on
Odin and D and fail on Nim.

---

## 13. Externs and C FFI

Four flavours, all run-gated.

**(a) Runtime extern** — implemented by `tuck_rt`; all of `std/*`:

```tuck
extern:
  fn readFile({path: str}) -> !{content: str} [io, error: FsError]
```

**(b) `[impl:]`** — bind a backend-language module, no compiler edit:

```tuck
extern [impl: nim "std/strutils", odin "core:strings"]:
  fn startsWith({s: str, prefix: str}) -> bool
```

`./` or `../` marks a path relative to the .tuck source and gets rebased off
the output dir; anything else is a backend module name passed through. For
`--c`, `c "./shim/x"` is the C file `shim/x.c`, which includes `tuck_shim.h`
and defines `tuck_<name>` for each fn.

**(c) `[c, header:, lib:]`** — direct C FFI:

```tuck
extern [c, header: "zlib.h", lib: "z"]:
  fn compressBound({sourceLen: u64}) -> u64 [emit: "compressBound"]
```

`lib:` is a library or a C file of the program's own (`lib: "shim/x.c"`,
beside the .tuck), compiled for every backend. Such a file says which
libraries it needs itself, with `#pragma comment(lib, "sqlite3")` lines: every
backend links what they name (compiler/c_sources.nim). `std.db`'s sqlite
driver is one: a plain C file keeping sqlite's pointers in tables, declared
with guarded buffers for its text, the same C on Nim, Odin, D and C. Such a
file keeps a library's pointers in `tuck_handles.h` tables (locked, since tasks
and actors may run on other threads; `compiler/tuckrt_c/`, on every backend's
include path for these files), and Tuck holds the handles. The stdlib-project's
secret buffers, ALSA playback, disk calls and zlib formats are shims of this
kind too.

Types declared *inside* an extern block are foreign. Structs by value both
directions, C enums with explicit values (`= 10` is load-bearing — a
mis-numbered tag is silently the wrong constant at the ABI boundary), and
callbacks all run-gated on every backend.

**(d) Opaque handles** — a fieldless extern type:

```tuck
type Counter = {}
```

Nothing to read, size unknown, so it can only ever be a pointer. Nim emits
`{.incompleteStruct.}` + a `ptr` alias; Odin emits `rawptr`. **Lifetime is
manual — C allocated it, C frees it, and nothing in Tuck tracks that yet.**

### The pointer rule

> A pointer may be produced by an extern and consumed by another extern, but it
> **may never be stored.**

Three rules, not one — the distinction is about **memory**, not pointers
(`tests/suites/pointer_containment.nim` is the authority):

| | `cstring` / `Buf` | opaque handle (`type C = {}`) |
|---|---|---|
| extern **parameter** | legal | legal |
| extern **return** | **illegal** — *"never returned out of it"* | **legal** (exempt) |
| **stored** anywhere | illegal | illegal |

The exemption exists because a fieldless extern type has no definition:
"there is nothing to dereference and no memory Tuck can read. It is a token
the library hands out and takes back — every real C API works this way
(`FILE*`, `sqlite3*`). Barring it left `counterNew` unwritable in ANY form,
since a handle has no by-value equivalent to copy out." A returned
`cstring`, by contrast, points at bytes whose lifetime is C's and
unknowable here — so that binding must return a safe type and copy in the
impl module (`examples/34-ffi-cstring.tuck`, build-and-run gated).

`tests/suites/pointer_containment.nim` is the most systematic negative test in the
suite (196 lines). Pointer-kinds are `cstring`, `Buf`, and any fieldless extern
type. Legal as an extern *parameter*; illegal as an extern *return* — even
buried in a wrapper (`-> !cstring`) — and illegal in a record field, a plain fn
signature, a `Seq` element, a mixin member, or an actor field.

**Bytes go to C in guarded buffers** (`BufRead`, `BufWrite`; ruled
2026-12-30). A C fn's buffer names the parameter carrying its size, and the fn
says how its bytes come back:

```tuck
extern [c, header: "zstd.h", lib: "zstd"]:
  fn ZSTD_compress({dst: BufWrite [size: dstCapacity], dstCapacity: usize,
                    src: BufRead [size: srcSize], srcSize: usize,
                    compressionLevel: i32}) -> usize [gives: dst, length: result]
```

The caller writes neither pointers nor sizes: `{dst: room, src: data,
compressionLevel: 3} ZSTD_compress` gives `{result: usize, dst: Seq[u8]}`. The
runtime maps each buffer for the call alone (`compiler/tuckrt_c/tuck_region.c`,
one file for all four backends): read-only pages for what C reads, fresh pages
for what it writes, an unmapped page on each side, all access gone when the
call returns. A write past the room, a write to the input, a step back past
the start or a pointer used after the call is stopped by the processor at that
access, with a line naming the buffer, its fn and what C did; a length past
the room brings back no bytes. `compiler/extern_bufs.nim`
checks a declaration (`TK-PA24`); a board or kernel module is refused
(`TK-TG01`); `tests/suites/guarded_buffers.nim` holds a C library that
misbehaves each way, on every backend. `std.compress` binds libzstd this way.

### fnsig — named function signatures

```tuck
fnsig Adder = {a: int, b: int} -> int
type Calc = {add: Adder}

let c = {add: :plus} Calc
let r = {a: 40, b: 2} c.add
```

Run-gated 42 on every backend.

A fn stored in a `fnsig` slot is checked against the signature (shape, and
effects). The **effect bracket is part of the signature**: a slot declares what a
call through it may do, the same way a fn does.

```tuck
fnsig Say = {text: str} -> void [io]     # a call through it may do I/O
fnsig Rule = {x: int} -> bool [pure]     # only pure fns may be stored
```

- A fn may be stored when it does **no more** than the bracket permits (`[io]`
  capabilities are a ceiling) and makes **every promise** in it (`[pure]`,
  `[no_alloc]`, `[irq_safe]` are a floor). A `fnsig` with no bracket holds only
  fns that do no I/O. The same rule applies to an interface member against its
  contract, and to an inline fn type `(int) -> int`, which takes no bracket and
  so holds only fns that do no I/O: name a `fnsig` to store an `[io]` one. An
  actor's `waitUntil` predicate is such a type, so it may not do I/O.
- A call through the slot is charged with the bracket: calling a `Say` slot
  needs `[io]` in the caller, and is a suspend point in a task. Without this an
  `[io]` fn stored in a plain slot did I/O from a fn that declared none (audit
  E1, pinned in `known_bugs.nim`).
- Every call through a slot is recorded with its contract, and the build fails
  (`assertCallEdges`) if one is not.

---

### What an extern does with what it is given

The compiler cannot read an extern's body, so an extern says on its own
declaration what it does with what it is given. By default it follows the C
convention: it only **reads** every argument, and an owning **result** (a
`Seq`, a `str`, a record holding one) is **fresh**, the caller's to drop.
Three attributes, in the signature's trailing brackets, say otherwise:

- `[keeps: p]`: it **takes** parameter `p`, storing it or freeing it. The
  caller hands it over: it moves a value it no longer needs and copies one
  it still reads.
- `[view: p]`: the result is **part of** parameter `p`, not a new value. The
  caller copies it wherever it keeps it, and never drops it.
- `[writes: p]`: it **changes** parameter `p` in place. The argument must be
  a place rooted at a `var` (a `let` or a parameter is refused, as an
  assignment to it is); an object member that passes `self` there changes its
  object; and a view of that place does not outlive the call.

```tuck
extern:
  fn at[T]({items: Seq[T], index: int}) -> T [view: items]
  fn setAt[T]({items: Seq[T], index: int, value: T}) -> void [writes: items, keeps: value]
  fn push[T]({items: Seq[T], value: T}) -> Seq[T] [keeps: value]
```

So `push` reads `items` (it returns a new Seq) and takes `value`; `setAt`
changes `items` and takes the value it stores; `at` returns a view of the
element. Before `[writes:]`, `setAt` on a `let` checked clean (audit O1b). A name that
is not one of the extern's parameters is a parse error. Nothing in the
compiler names a runtime function: a new extern, in the runtime or in a
program, states its contract or keeps the default.
(`compiler/ownership_elab.nim`, "What a body-less callee does".)

**Nothing collects.** No backend has a garbage collector or a reference
count: Nim is built `--mm:none -d:useMalloc`, D runs with its collector off,
Odin never had one. A value is freed exactly where the ownership rules drop
it, so a program's memory is the same on all three. What the rules decide
(copy, move, drop, reset, grow in place) is one tree, made before the
backends split; each backend prints it as calls into its own runtime
(`tuckDrop`, `tuckCopy`, `tuckMove`, `tuckPush`). Two consequences you can
observe: a `for` or `match` binding is a *view* of what it walks (using it
somewhere that keeps it copies it), and a task owns the parameters it is
given and frees them when it ends.

## 14. Composition helpers

```tuck
let withOp = x bake {op: :plus}    # compile-time partial application
let ctx = {episode, prefs} merge   # flatten member structs into one
let t = ext alias(trackId -> id, title -> name)   # explicit rename; PARENS, old -> new
```

`bake` slots emit as generic params, so calls through a baked slot are direct —
no boxing, no runtime dispatch. `merge` rejects a field-name collision
(`collides`) and a non-struct member (`must be a struct`).

> **`bake` is checked and emitted but never run** — example 03 is compile-gated
> on every backend with no run gate.

---

## 15. Memory: pools, slabs, arenas

```tuck
type Reading:
  value: u16

pool Readings = Reading [count: 16]

fn record({v: u16}) -> int:
  let h = Readings.acquire         # ?ReadingsHandle — a handle, not a value
  if not h.ok:
    return 0                       # exhausted: the caller decides
  let r = {value: v} Reading
  Readings.write {h: h.value, value: r}
  let back = Readings.read {h: h.value}   # ?Reading — absent until written
  Readings.release {h: h.value}
  if back.ok:
    return 1
  return 0
```

A slot is reached only through its **handle**, and every operation goes
through the pool: `acquire`, `release`, `read`, `write`, and `addr` for
hardware (`tests/suites/pools.nim`, all three backends). A cell **starts
absent** — `read` is a `?T` until something writes it — so zeroed memory is
never read as a value, and a written value is a construction, validated where
it is built (#42). `Pool.addr {h}` gives the cell's bytes as a `Buf` to an
**extern only** (a DMA controller, an ISR; TK-TY08 anywhere else), and is
refused for an element type carrying an invariant (TK-TY31). `Pool.address
{h}` is the same cell's address as a `u32` for a DMA register, like
`buffer.address`: a number any code may hold, under the same TK-TY31 rule.
Pools, slabs and arenas build and run on a board (`tests/metal/pool_dma.tuck`;
the slab and arena examples under QEMU, `metal_runtime`). A stale or
released handle stops the program (`TUCK POOL:`), identically on every
backend. Pool operations are their own node (`exkPoolOp`), so a program's own
`fn read` cannot be mistaken for one.

From `examples/25:3`, worth quoting:

> A pool moves an allocation decision from runtime to compile time. You are not
> caching and you are not reusing for speed: you are declaring "at most N of
> these can exist at once", so the memory is fixed at link time and malloc
> never appears. The count is always a REAL-WORLD FACT, never a guess.

**Exhaustion is absence (`?T`), not an error** — the caller decides what running
out means. Run-verified exhaustion cycle: acquire 2 of 2, third fails, release
one, fourth succeeds, exit 42 (`tests/suites/cli_smoke.nim`).

> **`registry` runs on all three backends** (`tests/suites/event_registry.nim`):
> `Reg.raise V {...}` calls every `on Reg.V` handler synchronously, in
> declaration order and across modules; an actor's `on Reg.V` receives it as a
> message in its own context; `Reg.latest is V` asks for the most recent event.
> A module declares at most one registry (TK-RG06), so a driver declares the
> events it raises; `tuck audit FILE --events` lists every registry, raiser
> and handler. An event raised from interrupt code needs a delivery kind,
> `[stream]` (with the driver's `overflow:`), `[signal]` or `[latest]`
> (TK-RG08..10). The application wires lines with `bind LINE -> module.fn
> [priority: N, queue: N]` (TK-BD01..06); on a board build a kinded raise
> posts and its handlers run after the interrupt returns, from the scheduler
> (`tests/metal/bind_irq.tuck`, `bind_systick.tuck` under QEMU;
> `docs/bare-metal/DESIGN-interrupt-events.md` §5). MMIO `register` read-only
> enforcement is compile-gated only. `buffer NAME: Array[N, T] [at ADDR]`
> is memory a DMA stream can be handed: indexed like an array, and
> `NAME.address` is a `u32` (a number for a register, never a pointer; there
> is still no address-of in Tuck). `T` is `u8`, `u16` or `u32` (TK-BF01..04:
> element, alignment, overlap, count). With `at`, a board build places it at
> ADDR and keeps the heap and the stack out of it, or fails the link saying
> which; without, the linker places it word-aligned. A hosted build makes it
> an ordinary global (`tests/metal/buffer_dma.tuck` under QEMU).

### Slabs — references, for what values cannot say

Everything above is a value: a child in a parent is the parent's alone. A
**slab** gives back identity, sharing and cycles — a parent pointer, a doubly
linked list, a graph — without a pointer:

```tuck
type Node:
  data: int
  next: NodesRef?

slab Nodes = Node                  # grows in chunks; cells never move

fn main() -> int:
  let a = Nodes.new {data: 1, next: none}   # NodesRef: a cell and a tenancy
  let b = Nodes.new {data: 2, next: a}
  a.next = b                       # a cycle; `r.field` reads and writes the cell
  Nodes.free {r: a}                # every copy of `a` is stale from here
  Nodes.free {r: b}
  return 0
```

A reference is 8 bytes (a 32-bit cell, a 32-bit tenancy), an ordinary value,
and a per-slab type: an `EdgesRef` is not a `NodesRef`. The operations are
`new`, `free`, `live`, `get`, `set`, `reset` (every cell at once, O(1)) and
`count`; `none` is "no link yet" in a `NodesRef?` field (Q4). A stale
reference stops the program (`TUCK SLAB [Nodes]: stale reference to cell N`,
exit 1) rather than reading a reused cell; cells never freed are reported at
exit unless the slab says `[leaks: ok]`. `[count: N]` makes a fixed slab
whose `new` is `?NodesRef`; `[storage: contiguous]` one growable array.
The element may be a generic record, `slab Ints = Link[int, IntsRef]`; its
type arguments come from the declaration.
Identical on all three backends (`tests/suites/slabs.nim`); on Odin, a value
that owns a `Seq` is deleted by the slab's own `free`/`set`/`reset`. Replacing a
field (`r.name = ..`) frees what it held.

**A value read from a cell is the value as it was when it was read.** In
`{t: r.name, r: r} show`, `show` may replace `r.name` and still read `t`; a loop
over `r.items` walks the list it started with. The compiler copies such a value
only where that field may change meanwhile, by a call or by another task during
a wait, so walking a structure costs no copies.
`examples/48-slab-references.tuck` sets a doubly linked list, a tree with
parent links and a graph with a cycle against their C and Rust forms.

**A slab belongs to where it is declared** — at top level to main's thread
(`main`, the fns it calls, tasks), inside an actor (`slab Items = Item` in
its body) to that actor, whose fields may then hold its references. Under
`--actors:thread` a slab is plain shared memory with no lock, so only its
owner may touch it: an owner reaching another's slab through any chain of
calls, a callback included, is `TK-AC08`, and the message names the chain
(`on add → helper → record → Nodes.new`). A reference never crosses an actor
boundary — not in a handler's payload, not in another owner's field
(`TK-AC09`); send the value (`Nodes.get {r}`). An object or mixin cannot
declare a slab (`TK-ME03`): it is a value, and each copy would need its own.
Not yet: generic code over slabs (§12 of
`thoughts/shared/plans/2026-09-29-slab-proposal.md`; a proposal awaits a
ruling, `2026-10-04-generic-slabs-proposal.md`). Until then a generic fn
over a reference type, `fn length[R]({head: R?})`, checks clean and builds
on no backend: a field read through `R` is emitted on the bare reference.

### Arenas — one lifetime over many slabs

```tuck
type Header:
  len: int

type Body:
  bytes: int
  head: FrameRef[Header]          # a reference into the arena

arena Frame [size: 4096]          # a byte budget; omit it for none

fn main() -> int:
  let h = {len: 3} Header
  let hr = Frame.new {value: h}   # ?FrameRef[Header]: absent once spent
  if not hr.ok:
    return 0
  let b = {bytes: 10, head: hr.value} Body
  let br = Frame.new {value: b}
  if not br.ok:
    return 0
  let total = br.value.bytes + br.value.head.len
  Frame.reset                     # everything, gone at once
  return total
```

An arena keeps one slab per element type its `new`s name and resets them all
together: `Frame.new {value: v}` (bind the value first; its type picks the
slab), `r.field` through a `FrameRef[T]`, `Frame.live/get/set {r, ...}` and
`Frame.reset` — **no per-cell `free`**, which is what makes it an arena. A
reference kept past a reset is stale and stops the program
(`TUCK SLAB [Frame]: stale reference`). `[size: N]` is a byte budget the
compiler counts from each Tuck type by fixed rules — the same on every
backend, so `new` turns absent at the same point on all three — and `reset`
gives it back. A reference names its element type nominally: a
`FrameRef[A]` is not a `FrameRef[B]` even when A and B have the same fields,
since the element picks the slab. An arena is a declaration, not a block
(`TK-PA18` refuses the old form); declared inside an actor it is that
actor's, under the same ownership rules as a slab. Run-gated:
`examples/13-arena-mem.tuck` (55 on all three), and the arena section of
`tests/suites/slabs.nim`.

### The resource registry — for OS handles, not memory

A pool bounds MEMORY. The registry (§7.4) bounds OS HANDLES, and it exists
because scope-based RAII is the wrong model for one: a hot loop that opens and
closes a file per iteration thrashes on syscalls. The model the OS itself uses
is a global table — the process fd table — so Tuck makes that table explicit,
one per user-declared KIND.

```tuck
resources [policy: lazy]:            # the default for the kinds below
  net  = Socket [cap: 10_000, on_full: error, sweep_batch: 100]
  file = File [cap: 8, policy: strict]
  udp  = Socket                      # no cap: the OS ulimit is the bound

fn open({port: u16}) -> UdpHandle [io, resource: udp]:
  ...
```

Three things to know:

- **`[resource: k]` is an effect.** It propagates like one: a fn calling an
  acquirer must declare the kind itself (TK-RS03), across module boundaries
  too. An unknown kind is TK-RS01, the same rule an undeclared error enum
  follows. A kind declared twice is TK-RS02 — its cap and policy belong to one
  table, so two blocks cannot both own it.
- **The table holds the object; you hold a handle.** A `UdpHandle` is a small
  ticket naming its table entry, a plain value copied like an int: store it,
  pass it, send it to an actor, keep a list of them (ruled 2027-01-02). `@h`
  on one is refused (TK-TR06: "write `h`"). `h.sent = 5` changes the one
  object, seen through every copy. `h discard` lets one go on purpose.
  Where `h is Open` is false the table has closed the object under the
  handle: it is not read there (TK-RS14). After your own `finish`, asking
  `h is Open` is TK-RS14 too: the answer is known.
  A handle whose object is gone answers `Closed`, never another object, which
  closes the fd-reuse bug class by construction. Two kinds' handles are
  different types.
- **`finish` ends YOUR connection; the last one out closes.** Main, each actor
  and each task that uses a handle is connected to its object: on `acquire`,
  and on receiving it (a task's argument, an actor's message). `finish h, k`
  ends the running one's connection; the object closes when none is left. A
  task's end ends its connections, finished or not. Giving a handle to a task
  at your last use of it passes your connection on, so the task holds it
  alone (`docs/design/2027-01-02-resources-as-connections.md`).
- **One table per kind, for the whole program.** Main, actors and library code
  all use it, each on its own thread (the runtime locks what changes it).
- **The three policies differ only in WHEN the closing fn runs.** The handle
  dies at `finish` under all of them, so buggy code behaves the same way in
  every mode. `strict` closes there; `lazy` at a ~75% watermark sweep, INLINE,
  from inside a `finish`, or from an `acquire` that finds the
  table full — no thread, no actor; `exit` at the program's end,
  newest first.

At exit a debug build prints `OPEN RESOURCES (n)` — what was never finished,
and where it was acquired — then closes every table.

**`acquire` takes the object in, `finish` ends it, each naming its kind:**

```tuck
type Socket:
  fd: int
  sent: int

fn closeSocket({s: Socket}) -> void! [io, error: NetError]:
  ...

fn openUdp({port: u16}) -> ?UdpHandle [io, resource: udp]:
  let fd = {port: port} rawOpenUdp
  return acquire {fd: fd, sent: 0} Socket, udp, :closeSocket
```

`acquire <object>, <kind>, :<closing fn>`: the closing fn is always named, by
a plain `:name`, and takes the object as it is when it is closed (TK-RS16 if it
does not fit). A kind with nothing to close names an empty fn. Exhaustion is
absence, so the result is `?<Kind>Handle`; an object that was not taken is still
the caller's, and its closing fn does not run. The acquire *site* is filled in by the compiler,
which is what lets the leak report say where a handle came from.

**`finish` releases — and names the kind:**

```tuck
fn serve({port: u16}) -> int [io, resource: udp]:
  let sock = {port: port} openUdp     # -> UdpHandle
  defer:
    finish sock, udp                  # the handle dies, closeSocket runs
  ...
```

The handle's type already decides which table is touched, so `udp` is
redundant — and **checked**: `finish sock, file` on a `UdpHandle` is TK-RS04
at compile time. The redundancy is there because a release is read far more
often than written, and the reader should not have to find the declaration of
`sock` to learn which registry this touches. It costs nothing at runtime: the
kind names the table directly.

The closing fn runs **once**. An error it returns goes to the program's `on
unhandled`, and the object is finished whatever it said; a retry belongs inside
the closing fn. Finishing a second time does nothing where the compiler cannot
see it (TK-RS13 where it can), and any other use of a finished handle stops the
program. An actor may not use the table, which is main's (TK-AC08).

**A handle is followed on every path** (since 2026-11-30, on the same flow
walk as the system layer's checks). Each local holding a handle — from
`acquire`, from a call returning one, or a parameter its fn takes over — is
open, absent (`.ok` false), finished or handed on, path by path; `if h.ok:`
narrows it.

- **A handle that can reach an exit open** (its `defer:` blocks run) is
  TK-RS12, a warning: the leak OPEN RESOURCES would list at exit, named at its
  binding. A handle finished on one branch only, or left open by an early
  return, is caught.
- **Finishing a handle that can be finished already** is TK-RS13, an error:
  the second one does nothing, so it was not meant.
- **Using one** — reading, passing or storing it — is TK-RS14, an error.
- **Returning it, storing it, or passing it to a fn that takes it over**
  (finishes, stores, returns or passes it on; a body-less one declaring
  `[keeps: p]`) hands it on; passing it to any other fn lends it for the call.
- **Asking a kept handle**: `match h:` with `Open:` and `Closed:` arms, or `if h
  is Open:`, says whether its object is still there to be used.

`defer: finish h.value, kind` right after the `if h.ok:` guard is the idiom:
a `defer:` runs when its block ends, on every path out of it.

**A kind may NAME its protocol** — a sealed sum type, declared separately:

```tuck
# the library knows what a db connection can do
type DbState:
  | Open
  | InTransaction
  | Closed
  transitions:
    Open          -> InTransaction
    InTransaction -> Open
    Open          -> Closed
    InTransaction -> Closed
```

```tuck
resources:
  file = File [cap: 8]                   # no protocol — a kind needs none
  db   = Conn [cap: 4096, states: DbState]
```

A file is open or finished and the registry already tracks that. A database
connection is `Open`, `InTransaction` or `Closed`, and only the library knows.

**The two halves are decoupled because they have different owners.** A
`resources:` block is a deployment decision — which tables exist, how large,
which policy — and a library cannot answer it: it knows `db` has three states,
not that this box wants 4096 connections. The protocol is the reverse, and no
app should restate it, because an app that *can* restate it can restate it
differently.

The library writes only the **states**, never the handle — an ordinary §4.4 sum
type the compiler already validates, with no shape to get right and no second
handle layout to keep in step. `<Kind>Handle` is still generated, so **you
still cannot fail to conform to a type you did not write**.

Two things are DERIVED rather than declared, so the two cannot disagree:
**initial** is the first state (§4.4's convention), where `acquire` starts;
**terminal** is the state with no outgoing edge, where `finish` leaves the
handle. What is checked is that the machine is well formed, with the rules a
*resource* protocol needs rather than generic graph hygiene: `states:` names a
sum type that actually carries edges (TK-RS10), every edge names a real state
(TK-RS06), there is exactly one closing state (TK-RS07), every state is
reachable from the initial one (TK-RS08), and — the one that earns the feature
— **the closing state is reachable from every state** (TK-RS09). A live cycle
with no exit is a handle that cannot be closed from where it is, which is the
leak the declaration promised to prevent.

It costs the **registry** nothing: the emitted handle is still a slot and a
tenancy, the table is unchanged, and no backend learns anything about states.
The state type emits as the ordinary sum type it is — which is what the
decoupling buys, a normal declaration instead of a special one.

**A kind may be declared by BOTH, one knob each.** The library that wraps the
service knows its protocol and what the table holds; the app knows how many and
under which policy:

```tuck
# dblib.tuck
resources:
  db = Conn [states: DbState]
```

```tuck
# app.tuck
import dblib
resources:
  db [cap: 4096, policy: lazy]
```

The rule is **per knob, and a later site overrides an earlier one**: a library
ships a working default, and whoever deploys it gets the last word. That is not
file order — `mods` is dep-first, so "later" means the **importer** overrides
the **imported**, and adding an unrelated import cannot move the answer.
Nothing declares `cap` app-only: whoever knows the answer writes it, and
whoever is closer to the deployment wins.

**`states` and the held type are the exceptions** and refuse a second setting (TK-RS02) — a
protocol is what the service *does*, not a default an app could know better.

Because the *combination* is what is checked, coherence is judged on what the
overrides left (TK-RS11): `on_full` with no `cap` at either site is refused,
a library's `[on_full: error]` becomes correct once an app adds a cap, and a
library's `sweep_batch` stops meaning anything if an app overrides the
`policy: lazy` that sized it.

> **The protocol is validated, not yet TRACKED.** `acquire` starts at the
> initial state and `finish` leaves at the terminal one, but a handle is not
> narrowed *through* the machine — because there is no way to walk an edge yet.
> §4.4b changes a tracked variant by reassignment, and a handle has the state
> erased, so there is nothing to assign; a state change is a library
> *operation* (`begin`, `commit`), so the surface for walking belongs on those
> fns. Until then the protocol is a well-formedness contract on the
> declaration, which is what makes libraries look alike.

### `defer` — a block that runs at scope exit

Not a registry construct, though §7.4 is what asked for it:

```tuck
fn work({n: int}) -> int:
  var total = n
  defer:
    total = 0        # runs AFTER the return value is taken
  return total + 1   # ...so this is n+1, not 1
```

LIFO, and an indented block only — never `defer: stmt` on one line, because a
construct whose whole job is to run somewhere other than where it is written is
the last one that should be easy to miss on a skim. Each backend emits its own
native form: Nim `defer:`, Odin `defer { }`, D `scope(exit)`.

---

## 16. Loops

```tuck
loop:                # infinite
for n > 0:           # while-style
for i in 0 .. 3:     # inclusive
for i in 0 ..< 3:    # exclusive; both ends are read once, before the loop
for idx, item in xs: # indexed
```

`break` / `continue` target the innermost loop; there are **no labels, ever**
(a ruling). Run-verified exit 17 through every form (`tests/suites/cli_smoke.nim`).

Loop variables carry real types — a field typo on a loop var is caught, in both
the plain and indexed forms, and nested loops keep separate element types
(`tests/suites/loop_var_type.nim`).

List literals and indexing:

```tuck
let xs = [10, 20, 30]
xs[1] = 5
xs[0] += 5
```

Bracket sugar desugars to `seq::at` / `seq::setAt`. **Bounds are a
precondition, not a result** — out of range aborts with `out of bounds for seq
of length 3`, reported at the caller's line.

**An Array of N copies is `[v; N]`** (ruled 2026-09-28): `txBuf: Array[256, u8]
= [0; 256]`. N is a literal or a `const`, as an Array's size is, and must match
the destination's (`TK-TY36`); v is a literal or a name, and a scalar — a
number, bool, char or enum — so the copies share nothing (`TK-TY37`). A zero
fill is the host's zeroed storage, not a loop. `;` means nothing anywhere else.

---

## 17. What does NOT exist

Listed because their absence is easy to assume away:

| Not a thing | Use instead |
|---|---|
| `?` propagation operator | `err r.err` |
| bare `/` | `/i` or `/f` |
| `async` / `await` keywords | `[io]` IS the annotation |
| `[no_alloc]`, `[may_block]` semantics | parse and propagate; no checker meaning |
| loop labels | innermost only, by ruling |
| dotted select sources (`resp.ok`, `timer.1s`) | parse as opaque strings; example 16 is ungated |

---

## 18. Open bugs (3)

Each has a failing test pinning the *correct* behaviour. Fixing one means
flipping `bug_open` → `bug_fixed`, which locks it in permanently.

| # | Bug | Test |
|---|---|---|
| 1 | A **bare** attribute marker cannot be a type argument (`Box[sealed]`) — genuinely ambiguous, since a bare `sealed` is a real attribute | `tests/suites/known_bugs.nim` |
| 2 | A member fn shadows a top-level fn of the same name — needs a change to call resolution, not just emission | `tests/suites/member_names.nim` |
| 3 | Odin: a list literal cannot reach a `Seq` parameter — needs statement hoisting in the emitter | `tests/suites/interface_seq.nim` |

Plus, tracked without a test yet: on Odin a **task with arguments** is not
spawned as a coroutine (proc literals cannot capture).

Fixed earlier the same day, listed because older notes still name them: an
undeclared assignment target is now caught (this also fixed the void-handler
`result` case), sum types are nominal, and `Box[error]` parses.

---

## 19. Backend parity

Nim is the reference; Odin is the second backend, not a port target. The rule,
from `codegen.nim`'s header:

> **Share the logic, never share the syntax.**

Queries that ask the AST a question live in `codegen_common.nim` and are shared.
Emitters, which interleave traversal with target syntax, stay twinned and
diffable.

Current coverage: **48 compile-gated** examples, 45 Odin compiles, 47 D compiles, 24 Odin runs and 23 D runs pinned to exact exit codes. (Every number here is checked against the suite's own gate lists by `tests/suites/examples.nim`, so they cannot drift silently.)

Nim-only so far: `42-net-echo` and `14-task`. Task select/timeouts (29, 30)
are no longer on that list — both are run-gated on Odin and D as well.

> **The gate lists ARE the coverage.** Anything off a list is unchecked — that
> is how an Odin actor emitting undefined send procs, and a `24-stdlib` whose
> file round-trip never actually ran, both survived for weeks.

---

## 20. Bare metal (experimental)

`tuck build FILE --board:NAME` builds a program freestanding for a Cortex-M
board under `boards/`; `tuck sim FILE` builds it and boots it under QEMU; `tuck sim FILE --host` runs it against host shims on all three backends.
The programs that pin it are in `tests/metal/`, the plan in
`docs/bare-metal/`. Nim is the only backend on metal so far.

```tuck
register FLAG at 0x20000100:
  VALUE: bits 0..7 [read, write]

fn isr() [irq, irq_safe, no_alloc]:
  FLAG.VALUE = 1
  return

fn main() -> int:
  critical:
    FLAG.VALUE = 2
  return 0
```

- **`critical:`** saves the interrupt mask and restores it on every exit, so it
  nests and a `return` inside one is safe (`tests/suites/metal_runtime.nim`).
  On a board it raises BASEPRI to the ceiling of the bound handlers sharing
  its state, so an unrelated, more urgent handler still runs; when that is
  unknowable (an extern call, an unbound sharer) it masks everything
  (`tests/metal/crit_ceiling.tuck`).
- **`[irq]`** marks a handler. What it reaches is checked: no allocation, send
  or wait; no error left to the `errors` policy and no stub, whatever the
  policy (TK-PO04). `tuck audit --isr` lists state shared with normal code
  (tasks included); `--isr-check:error` refuses it unprotected (TK-EF10),
  and refuses two handlers at different bound priorities sharing state
  unprotected (TK-EF13). `bind LINE -> fn` makes it the line's vector entry.
- **Failures:** a failed check prints `PANIC: ...` and traps, `tuck sim`
  decodes the fault to the Tuck line and exits 1; otherwise the exit status
  is `main`'s return value, and 124 means still running, never a pass.
- **DMA buffers are lent, affinely.** `let lease = B.lend` gives the buffer to
  the DMA engine; `lease.address` is the u32 the stream register takes;
  `lease.release` gives it back. Touching `B` while it is lent, lending it
  twice, or reaching any exit with the lease unreleased (and not handed on)
  is an error, TK-SY16, in every program.
- **System declarations.** `device`, `system NAME [strict]:` and `fulfils`
  declare the parts, their wiring, register and pin ownership, operation
  order (`protocol:`) and latency budgets beside the code; `tuck check`
  compares them like effects (TK-SY01..25, warnings unless `[strict]`) and
  `tuck system FILE [--mermaid | --suggest | --manifest]` shows the result. The three programs in
  `tests/metal/devices/` are written this way (`docs/design/SYSTEM-DECLARATIONS.md`).
  Beyond the wiring, all checked:
  - every edge lists what it carries, and the compiler suggests the list;
  - every protocol move is written, `enter rtc: Armed`, and `rtc is Armed` tests a run-time
    shadow of the state;
  - `handle T` with `protocol per T:` gives each value its own state (sessions, `[exclusive]`).
    T is a sum type with `transitions:` and a value's state is its variant: it moves by
    reassignment (`s = {s: s} close`) and is narrowed by `match`, as any sum value is. `enter`
    is for parts only: hardware can change behind the code, a value cannot. A
    value taken out of a collection can be in any variant, so it is `match`ed first;
  - buffers pass between parts explicitly, `lend Ping to stream` and `take Ping from stream`
    (`owns:`, `lends`, `borrows … until`);
  - parts share a value only through `share x … between a, b` and `lock x:`;
  - a supervisor actor `owns:` parts and restarts them (`fails on`, `reset`, `restart x`).

  Registers, pins, interrupt lines, bare edges, shares and supervision are errors even
  without `[strict]`.
- **Not yet:** real interrupts, a timed `sleep` that parks a task, w1c
  register fields, `--frames:static` for spawned tasks, Odin and D on metal.
