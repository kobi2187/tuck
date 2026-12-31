# The Tuck Language — Canonical Specification
### Version 0.1 — Working Draft

---

## Part 1: Philosophy

Tuck is a systems-capable language designed primarily for embedded and constrained
environments, suitable for general application development. It targets the gap where
C is fifty years old, C++ brings hidden costs, and Rust's ownership model fights
against embedded patterns.

The goal is not academic novelty. The goal is **maintainability, obviousness, and
fearless refactoring**. Programs always grow. Debugging is hard and slow. Therefore
the language must make everything explicit, locatable, and auditable.

Tuck achieves this through a single radical constraint:

> **Every piece of data flows through the system as a named struct.**

By restricting the shape of code, Tuck frees the programmer to focus entirely on
the shape of data. The result is a language that feels like a catalog of tiny,
obvious, unbreakable blocks snapping together.

### The Three Answers

For every major concern, Tuck has exactly one answer. There are no two ways to do
any of these things:

| Concern | Answer |
|---|---|
| State | Sum types with sealed transitions |
| Errors | `!T` results carrying declared error enums, unwrapped under `if r.ok` |
| Absence | `?T` option values — no nil, ever |
| Side effects | Effect markers `[io, no_alloc, ...]` |
| Shared mutable state | Actors with typed message queues |
| Short async operations | Tasks — `[io]` functions yield implicitly |
| App-wide signals | One `registry`, one handler per event |
| Hardware access | Register declarations, units, packed types |
| Correctness | Decision tables, transition graphs, invariant asserts |
| Composition | Domain files, mixins, manager objects |

### Prefer Removing the Vocabulary Over Checking the Usage

The rule behind most of the table above, stated once so the rest of this spec
does not have to re-derive it:

> Every construct that can express a dangerous thing costs a permanent
> checker in the compiler and a permanent rule in the reader's head. Tuck
> spends its simplicity budget by **not being able to say the dangerous
> thing** — so there is nothing left to check.

Worked through:

- **No references** (§7.1), so no two names ever denote one record. A data race
  needs two references to one mutable location; the sentence cannot be
  formed. That is why Tuck has no `Send`/`Sync`, no borrow checker, no
  lifetimes — not because those problems were solved, but because they were
  never expressible.
- **Messages are copied** into a fixed-size mailbox (§9.1), so nothing
  crosses an actor boundary by reference and "two actors sharing state" is
  likewise unsayable.
- **No addresses.** A value owns its memory and the compiler frees it
  (§7.5), so use-after-free has no vocabulary either, and neither does the
  machinery that would otherwise be needed to prevent it. Where a program
  needs identity it holds a handle, and a stale one is a caught runtime
  error, never a read of whatever replaced it (§7.1).
- **Parameters are values** (§7.1), so a callee cannot write through to its
  caller — the last way a name could reach memory it does not own.

The trade is deliberate and it is not free: things this vocabulary cannot say
must be said another way, which is what actors (§9.1) and the one `registry`
(Part 10) are for. Shared mutable state is not forbidden, it is *named* — it
lives in constructs that own it, rather than being available implicitly on
every type.

The corollary for anyone extending this language: when a proposal needs a new
static analysis to be safe, that is the signal to ask what would have to be
*removed* instead. A checker that can be deleted along with the construct it
guards is a better outcome than a checker that must be maintained forever.

---

## Part 2: The Universal Shape

### 2.1 Named Structs Are the Only Container

In Lisp, everything is a list. In Forth, everything is a stack. In Tuck, everything
is a named struct. A single integer is conceptually `{value: 5}`. The compiler
allows syntactic sugar (`5.ms`) but semantically it is always a struct. The
backend optimizes the wrapping away completely.

```tuck
fn main() -> void:
  # Data flows through postfix chains
  let request = {url: "example.com", timeout: 5.ms}
  let response = request fetch parse selectEpisodes

  # Bind to a variable to branch
  var feed = {url: "..."} fetch
  if feed.hasNew:
    feed.episodes process
  else:
    feed.metadata log
```

### 2.1b String Literals

A string literal is written between double quotes. Six escape sequences are
defined, and no others:

| escape | meaning |
|---|---|
| `\\` | a backslash |
| `\"` | a double quote |
| `\n` | newline |
| `\t` | tab |
| `\r` | carriage return |
| `\0` | NUL |

```tuck
{text: "say \"hi\""} printLine
```

A backslash followed by anything else is **TK-LX07**, not a literal backslash.
Rejecting is the point: the compiler decodes escapes once, and each backend
re-spells them for its own target, so one Tuck source means the same thing
whether it is built through Nim, Odin or D. An escape passed through unchecked
would be a character whose meaning the target language decided instead.

### 2.1c Line Continuation

Indentation is structure, so a continuation line cannot simply be indented
further — that would open a block. Two rules say where a line keeps going, and
both are decided by the LEXER, which suppresses the newline; nothing downstream
sees a continuation at all.

**A line ending in a binary operator, a comma or `=` continues.** The operand
it needs is on the next line, so the line is manifestly unfinished:

```tuck
let total = subtotal +
            shipping +
            tax

let req = {url: url, verb: Method.Get,
           headers: hdrs}
```

The set is exactly the tokens that demand a right-hand side: `+ - * % /i /f`,
`== != < > <= >=`, `and or`, `,` and `=`. Deliberately NOT `:` — a colon opens
a block, and swallowing the newline after `fn main() -> int [io]:` would leave
the body's indent with nothing to attach to. Deliberately NOT `.` either:
`...` ends in one.

**Inside an unclosed bracket, a newline separates like a comma.** A bracket
group is not indentation-structured, so a line break inside one is free, and
the last comma on a line is optional:

```tuck
let xs = [1, 2,
          3
          4]
```

Both forms may be mixed. These are conveniences, not safety rules: a line that
is hard to read is the author's business, and the language should not force a
rewrite to say something ordinary.

### 2.2 Taking a Record Apart

A struct flows as a whole: a fn takes it, and a field is read by name,
`p.port`. Where you want several fields under names of your own, a `let` takes
them out (ruled 2026-12-30):

```tuck
fn serve({config: ServerConfig, bag: Bag}) -> int:
  let {port: port, timeout: t} = config   # port is config.port, t is config.timeout
  var {xs: ys} = bag                      # a var: ys may change
  return port
```

Each name is a copy of its field and `config` stays whole, as with
`let port = config.port`. Fields left out are not bound; a field, or a name, is
listed once, and at least one is (TK-PA23). The names are always written: there
is no `{port, timeout}` shorthand, so a reader sees where each name comes from.

A value that is handed over (4.4d) is taken apart with `@`, and then it is
gone: `let {under: @u, key: k} = @t` hands over `t`, each part of it that is
handed over is named with `@`, and leaving one out is an error, since it would
be lost.

### 2.3 Postfix Invocation vs. Mutation

The object is the struct — the object's state. A fn operates on it. Calls
resolve **semantically, not by syntax**: whitespace, `.name`, and
`.name {args}` are the same call form (empty braces are merely redundant).

**Call resolution** (one rule everywhere): the value on the left is offered
to the fn's FIRST parameter whole; if the types are compatible, it binds
whole (structurally when the receiver type has no name) and the braced
struct fills the remaining parameters by name. Otherwise the value's
**fields** fill the parameters by name (subset matching, §2.5).

```tuck
fn describe({self: Server}) -> str: ...
fn scaled({self: Server, factor: int}) -> int: ...
fn advance({position: int, step: int}) -> int: ...

s describe            # whole-bind: describe(s)
s.describe            # identical
s.describe {}         # identical (empty braces: harmless, unnecessary)
s.scaled {factor: 2}  # whole-bind + braced args: scaled(s, 2)
p advance             # Player has no param-1 match → fields fill params:
                      # advance(p.position, p.step)
```

`.name` on a struct that HAS a field `name` reads the field; otherwise it
resolves to a fn by lookup. A field takes no arguments — `s.port {8080}`
is a compile error pointing at `..`.

**What a field may be named**: anything but a member of its own object, or a
plain fn of its own module. Those (`fn port` + a type with field `port`) are a
compile error — rename one, since a reader of `.port` could take it for either.
A member of another type, and a fn that comes from an import, may have the
name: the type of `x` decides what `x.port` is (ruled 2026-12-26, #370).

**`..` (DotDot) — mutation/builder.** Only on a `var`; the compiler rejects
`..` on `let` bindings (friction is intentional — it encourages extraction
and keeps functions tiny). Each `..name {arg}` step either:

- **sets a field** — `name` is a field of the var's type; the payload is
  one BARE value: `{8080}` (sugar for `{value: 8080}`) or a bare var
  `{episode}`. A named pair (`..port {host: 80}`) is rejected — setting
  several fields is a mutator fn's job. The value must match the field's
  type and nothing else, or
- **calls a mutator fn** — resolution as above, and the RESULT is
  reassigned into the var. An ordinary reassignment type-check applies, so
  the fn must return the receiver's type. Mutators should just update
  state (enforcing purity via effect markers: future work).

Either way the chain continues on the same var.

```tuck
type ServerConfig:
  port: int
  timeout: u32

fn withDefaults({self: ServerConfig}) -> ServerConfig: ...
fn start({self: ServerConfig}) -> bool: ...

var server = {port: 0, timeout: 0} ServerConfig
server ..withDefaults ..port {8080} ..timeout {60}
let ok = server.start   # NOT ..start — start returns bool, not the receiver
```

**What errors, and why:**

| Form | Error |
|---|---|
| `s.port {8080}` | `port` is a field — fields take no arguments; set with `..port {…}` on a var |
| `let s = …; s ..port {1}` | `..` on a `let` — use `var` |
| `s ..describe` | mutator must return the receiver's type (describe returns `str`) |
| `n ..withPort {80}` (n: int) | fn's first parameter expects `ServerConfig`, receiver is `int` |
| `s ..mystery {1}` | no field or fn `mystery` on the receiver's type |
| `s ..port {"x"}` | field `port` is `int` but got `str` |
| `s ..port {host: 80}` | setting a field takes one bare value — use a mutator fn for several |
| `fn port` + field `port`, in one module | field has the name of a declared fn — rename one |
| field `port` + member `port`, in one object | field has the name of its own member — rename one |

### 2.4 Field Access Auto-Wrap

Accessing a single field wraps it automatically into a single-field struct so
function uniformity is preserved:

```tuck
player.volume normalize   # volume: int → {value: int} → passed to normalize
```

This is a compile-time rewrite. Zero runtime cost.

### 2.3b Program Structure: Declarations and `main`

A module's top level is DECLARATIONS ONLY: imports, types, fns, objects,
actors, mixins, interfaces, registries, registers, pools, errors,
resources, pending/extern blocks. No top-level statements — not even pure
`let`s; constants live inside the fns that use them. The runnable program
is `fn main`, period (ruling 2026-07-13).

- A top-level statement is a compile error pointing at `fn main`.
- `const name = <expr>` IS a declaration: arbitrary PURE computation,
  evaluated at compile time by the backend's const evaluator (codegen
  emits an explicit `static:` block — Nim's VM runs it). Calls to pure
  fns, unit sugar (`5.ms`), computed tables: all fine. Rejected at the
  Tuck level: `[io]` calls (const must be pure), record-type
  constructions (reference values — not const-able), unknown callees.
  Baked into the binary; nothing runs at startup. Runtime-initialized
  state has three homes: pass it down from main, an actor owns it
  (shared mutable state), or the resource registry §7.4 (OS handles).
- `tuck build` with `fn main` → executable; without → LIBRARY build (the
  emitted code is the artifact, no binary).
- Rationale: predictable startup (no hidden module-init order), effects
  stay on fns only, and both backends share one entry mechanism.

### 2.3c `public:` — the module's export surface

A module may state which of its names an importer can see. Bare names,
whitespace-separated, over as many lines as it takes:

```tuck
public:
  hashOf combined bucketOf
  StrMap
```

No parameters, no arity, no return type. Tuck has no function overloading
(ruling 2026-08-24), so a name IS the signature — an export list repeating
it would be a second copy of the declaration to keep in step, and the first
thing to go stale.

- **One list, every kind of name.** Functions, types, objects, groups and
  `fnsig`s all go in the same list, because an importer resolves all of them
  the same way: by name.
- **No block means everything is exported.** A module that says nothing
  exports its whole top level, which is what every module written before the
  block existed relies on.
- **Private means private.** A name left out is unreachable from another
  module in every form, `mod::name` included. It is the module's own
  business.
- **A listed name the module does not declare is an error.** That typo is
  silent otherwise: the module simply exports less than its author believes.

The motivating case is implementation swapping. Two modules implementing one
contract share their INTERNAL helper names by nature — an FNV-1a hash for
strings and one for integers both want a `fnvStep` — and without a
visibility marker, importing both collided on a name neither meant to share.
With export lists, only the contract names ever meet.

When two imports do export the same name, that name gives up its unqualified
form and stays reachable as `mod::name`; the error is reported where the
bare name is written, not at the import (§5.5).

- **A generic actor is exported with its type parameter**, `Box[T]`, which
  exports it as a TEMPLATE. An actor is one singleton per instantiation
  (§9.1), so `Box` alone would name no runnable thing, and the importing
  module instantiates at its own call site rather than choosing from a list
  the exporter guessed at. The parameter is written so the entry says what it
  is: an importer has to know the name must be instantiated before use.

```tuck
public:
  Box[T]

actor Box[T] [queue: 4]:
  last: T?
```

  Such a declaration survives as a template rather than being expanded away,
  and is the one actor that reaches the backends still carrying a parameter —
  where it is skipped, because a template is not code.

### 2.3d `import` — the modules this one uses

```tuck
import console env fs net seq str
import kvmap {put -> putEntry} files
```

One line names one module or several, with a space between them and no comma,
as a `public:` list does (ruled 2026-12-27). The line's end is the list's end.
Each module is imported exactly as if it had a line of its own. `{old -> new}`
renames what the module right before it brings in. Nothing but modules may
stand on the line.

**Imports open the file** (ruled 2026-12-27). They stand at the top level,
above every other declaration, `public:` and `errors` included; only comments
and blank lines may come before them. An `import` further down, or inside a
`when`, a `mixin`, a type or a fn, is TK-PA22.

### 2.4b `input` and `merge`

**`input`** is a reserved name: the fn's whole incoming payload as one
struct. `input.x` reads the param `x`; bare `input` is the whole payload
where a struct is expected. Fully typed (the checker binds it as the param
record); codegen rewrites `input.x` to the param directly — zero cost.

**`merge`** flattens: `{a, b} merge` produces ONE struct carrying the
union of the member structs' fields. A field-name collision between
members is a compile error (no silent shadowing); a non-struct member is
an error. merge changes the structure — contrast with `bake` (fills
values/slots) and `alias` (renames fields).

```tuck
fn play({episode: Episode, prefs: PlayerPrefs}) -> str:
  let ctx = {episode, prefs} merge   # title, duration, ..., volume, speed
  ctx describe                        # subset matching picks what it needs
```

### 2.4c `alias`

Renames fields on a flowing struct, without touching its values — the
explicit tool for the "the field names don't match, but the data is right"
handoff between two parts of a program that were not written expecting each
other (an external API's payload feeding a function that expects its own
naming convention, say). Contrast with `merge` (changes the field SET) and
`bake` (fills fn-reference/value slots, §3.5): `alias` only ever renames.

```tuck
let ext = {trackId: 42, title: "SlowJam", durationMs: 215000}
let norm = ext alias(trackId -> id, title -> name, durationMs -> length)
# norm: {id: 42, name: "SlowJam", length: 215000}
norm describe   # subset/name matching now applies against the RENAMED fields
```

The call takes **parentheses**, not the `{}` struct-literal braces every
other postfix call in this spec uses — a deliberate, sole exception, so a
rename step is visually distinct from an ordinary call at a glance. Each
`oldName -> newName` pair says which of the receiver's fields to rename and
what to call it in the result; fields not mentioned pass through unchanged.
The arrow is Tuck's one rename spelling — the same `old -> new` renames a
composed type's fields (`A + B {x -> bx}`), an interface's members at
`satisfies`, and a mixin's fns at `+` (ruled 2026-09-27). The colon form
`alias(old: new)` is refused (TK-PA17).
Renaming a field that does not exist on the receiver is a compile error. The
result is a fresh, fully-typed struct (not a view over the original) — the
usual subset-matching and missing-field checks (§2.5, §4.8) apply to it
exactly as they would to any other struct.

Two fields ending up with the same name in the RESULT — whether one rename
target collides with an untouched field, or two renames target the same new
name — is a compile error, the same "no silent shadowing" rule `merge`
enforces above (`tests/suites/known_bugs.nim`, #16).

### 2.5 Subset Matching

If a flowing struct contains more fields than a function requires, the extra fields
are silently ignored. The function receives exactly the subset it declared:

```tuck
# data is {id: int, name: str, email: str}
# sendEmail requires {email: str, name: str}
data sendEmail   # valid — id is ignored
```

This fills a function's separate parameters by name. It does not turn a value
of one named type into another: see §2.5a.

**Ambiguity rule:** if two functions in scope both match the flowing struct's shape,
it is a compile error. The call site must qualify explicitly.

**Rename at composition:** if a type union produces a field name conflict, the
conflict must be resolved at the composition site:

```tuck
type C = A + B {state -> bState}   # rename B's 'state' field
```

Renaming is validated left-to-right. Renaming to an already-present name is a
compile error.

### 2.5a When two record types are one (ruled 2026-12-23)

Tuck passes values, so two record types that match **entirely** are the same
type, in one module or in two:

```tuck
type Point = {x: int, y: int}
type Pair  = {y: int, x: int}      # the same type: a Pair goes anywhere a Point does
```

Entirely means the same field names and types (a nested record type matches by
this same rule) and the same properties: attributes, invariants, transitions
and members. Field order counts only where the layout is fixed, as in
`[packed]`. If anything differs they are two types, and the compiler says how:
`Q has a field 'c: int', P does not`; `P is [packed], Q is not`.

`distinct` types, objects, sum types and types with member functions of their
own are never the same as another, whatever their fields.

### 2.6 Control Flow: Loops

One iteration keyword (`for`, Odin-inspired unification) plus `loop` for the
infinite form. No `while` keyword, no C-style 3-clause form (a post-step is
just the last statement in the body), and no labels — ever.

```tuck
loop:                        # infinite (while-true)
  poll
  if done: break

for ready:                 # while-style — condition directly after for
  tick

for i in 0 .. 10:            # inclusive range (Nim convention), 0..10
  ...

for i in 0 ..< 10:           # exclusive range, 0..9; both ends are read once, before the loop
  ...

for item in items:           # iterate values
  ...

for idx, item in items:      # iterate with index (idx: int)
  ...
```

`break` and `continue` affect the nearest enclosing loop, usable anywhere in
its body including nested `if`/`match`. The loop condition must be `bool`.

**Ranges are spaced `..`.** The chain mutator is always tight (`s ..port`),
a range operator always has spaces around it (`0 .. n`); the lexer separates
the two by spacing. `..<` needs no space rule (`<` can never start a field).
Range bounds must be integers.

**No labeled break/continue.** Multi-level early exit is a decomposition
signal, not a control-flow feature: extract the inner loop into its own
function and react to its return value. This is the same stance as the
cyclomatic-complexity ceiling (§6.1) — nested-break-through-two-loops is
exactly the code that should become a named function. To make that
extraction free on embedded targets, `fn inline` (§3.6b) guarantees the
helper compiles away.

---

## Part 3: Functions

### 3.1 Functions Are Catalog Entries

There is no `self` keyword. A function is a standalone entry in the catalog. If it
operates on a specific shape, it takes that shape as its first argument explicitly.

```tuck
fn setVolume({player: AudioPlayer, level: int}) -> AudioPlayer:
  player ..level {level}
```

### 3.2 Signatures

Return types are **required** on all function signatures. This seeds the two-pass
type checker with enough information to resolve mutual recursion without forward
declarations. Everything else (local variable types, intermediate expression types)
is inferred.

```tuck
fn classify({celsius: f32}) -> {state: ThermalState}:
  ...
```

### 3.3 Infix Operators in Function Bodies

Inside function bodies, standard infix arithmetic and comparison operators are
permitted. Outside bodies (top-level postfix chains), postfix only. Operators are
just functions with infix calling convention, as in Nim:

```tuck
fn add({a: int, b: int}) -> {result: int}:
  result = a + b       # infix allowed in body

{a: 5, b: 10}.add     # postfix at call site
```

Precedence (high to low): `* / %` → `+ -` → `>= <= != > < ==` → `and or xor`

`and`, `or` and `xor` share the lowest level and do not rank against each
other: an expression that mixes two of them must parenthesise, as in
`(a and b) or c` (`TK-PA16`). The same operator repeated needs no parentheses.

### 3.4 Higher-Order Functions via Struct Fields

Passing a function is just passing a struct with a function reference field:

```tuck
fn applyOperation({a: int, b: int, op: fn}) -> {result: int}:
  result = op.invoke {a, b}
```

**No captures, by design.** A function reference (`:name`) names a declared
fn; there are no lambdas that close over locals. Everything a called function
sees reaches it as an argument, so data flow stays visible at the call site.
The values a callback needs travel in its context struct, fixed with `bake`
(§3.5) where they should not be supplied again.

### 3.5 `bake` — Compile-Time Specialization

`bake` is partial application — Factor's `fry`. A struct is a function's
context; `bake` fixes one of its slots to a value, so callers downstream no
longer supply it. The slot may hold an argument value or a function reference
(`:name`), and fixing a function reference is what makes the *call* narrow:
once the function to invoke is set, the context is invoked with just its value
fields.

```tuck
fnsig BinOp = {a: int, b: int} -> int

fn plus({a: int, b: int}) -> int:
  return a + b

fn applyOperation({a: int, b: int, op: BinOp}) -> int:
  op.invoke {a, b}

let x = {a: 5, b: 10}
let withOp = x bake {op: :plus}   # fix the fn slot
let smaller = withOp bake {b: 2}  # fix an argument value too
let r = smaller applyOperation    # nothing further to supply
```

Three things this example is load-bearing about, each of which an earlier
draft of this section got wrong (`examples/03-functions-bake.tuck` is the
version that compiles):

- **`bake` is postfix, not a field access.** `x bake {…}`. `bake` is a
  reserved word, so `x.bake` is `TK-PA08`.
- **The slot need not already be on the receiver.** `x` is `{a, b}`; the bake
  introduces `op`, and the shape is checked against the params of the fn the
  context is heading for. Growing a context struct this way is bake's job —
  contrast `with` (§3.4), which replaces a field of a DECLARED record and may
  never widen it, because its result has to still be that record's type.
- **Nothing is removed.** The baked slot stays in the struct carrying its
  fixed value; `applyOperation` receives it. What narrows is the argument list
  at the call site, not the record.

A `fnsig` takes an effect bracket like a fn (`fnsig Say = {text: str} -> void
[io]`). It is the slot's contract: a stored fn may use no capability it does not
grant and must make every restriction it names, and a call through the slot is
charged with it. No bracket means no I/O.

`bake` unifies partial application, dependency injection, and the strategy
pattern into one operation. It is not currently a zero-cost one: a `fnsig`
field emits as a Nim `{.closure.}` proc value passed at runtime, so a baked
call is an indirect call, not an inlined one. Monomorphizing the slot is an
open optimization, not present behaviour.

### 3.6 Function Prefix Modifiers — proposed, then dropped

`pred`/`set` keyword prefixes (purity declared by which keyword opens the
signature, mirroring `fn`) were proposed in an earlier draft of this spec and
never implemented — no lexer keyword, no parser rule, no checker constraint
ever existed for either. Formally dropped rather than left as a stale
proposal: everything they would have enforced is already enforced by
mechanisms this spec specifies elsewhere, so a second, keyword-level purity
system would have duplicated a rule rather than added one.

- "Does this function have side effects" is answered by effect markers
  (§3.7) — a fn with no `[io]` (etc.) in its budget cannot perform one, and
  the checker verifies every call transitively, not just the fn's own body.
- "Does this function mutate its receiver" is answered by `..`-on-`var`-only
  (§2.3) — a `let`-bound receiver already cannot be mutated through a chain.

Every function is declared `fn`; there is no other opening keyword.

### 3.6b Codegen Attributes: `fn inline`

An optional keyword slot right after `fn`, before the name:

```tuck
fn inline queuePush({msg: Msg}) -> !void [no_alloc, irq_safe]:
  ...
```

`inline` is not an effect marker (§3.7 — those are checker-enforced
propagating contracts). It is a codegen hint, the function-level sibling of a
type's `[packed, align: N]` attributes: no propagation, no semantic effect.
Lowers to Nim `{.inline.}` / Odin `@(require_results=false)`.

It exists so the no-labels ruling (§2.6) costs nothing: extracting a hot
inner loop into a helper and marking it `inline` produces codegen
indistinguishable from hand-inlined code. Future attributes in this slot
(`cold`, `noinline`) are possible; none are specified today.

### 3.7 Effect Markers

A closed set of operational markers in `[]` after the return type. These allow the
checker to enforce constraints without changing language semantics:

```tuck
fn readSensor({port: u8}) -> !{value: u16} [io]:
  ...

fn queuePush({msg: Msg}) -> !void [no_alloc, irq_safe]:
  ...
```

**Marker set:** `io`, `may_block` (capabilities: a caller must declare what its
callees do); `no_alloc`, `irq_safe`, `pure` (restrictions: a restricted fn may
call only fns that declare the same restriction, and its body may hold no
allocating construct for `no_alloc`); `unsafe`, `no_recursion`, `priority: N`
(attributes: no propagation); `recursion: N` (a runtime limit, see below). `irq_safe` excludes `io` and `may_block` and must
also be `no_alloc`. `alloc` is not a marker: `no_alloc` is its negation, and
absence of `no_alloc` already means "may allocate". `[unsafe]` is a local
escape: it marks the site, is reported, and does not oblige callers to declare
anything. `[no_recursion]` requires that nothing below the fn can recurse
(checked statically, within the module). `[recursion: N]` is the other choice:
recursion is allowed, and entering the fn more than N levels deep stops the
program with a message naming the fn and the limit (exit status 1, kept in
release builds). The two contradict, so a fn declares one. `[stack: N]` was
retired: N read as a byte budget, which it never was.

**Declaration is explicit, not inferred.** A function's effect budget is
exactly the markers written on its own signature — nothing more. Calling a
function that performs an effect your own signature did not declare is a
compile error naming the missing marker, even if the call is one level deep:

```tuck
fn readSensor({port: u8}) -> !{value: u16} [io]: ...

fn poll({port: u8}) -> !{value: u16}:        # no [io] declared
  return {port} readSensor                    # Error: requires effect [io],
                                                # which is not allowed here
```

This is a deliberate ruling, not an inference gap the checker will one day
close: requiring every effectful function to say so, at every level, is the
same "everything explicit, locatable, auditable" stance the rest of this
spec takes (Part 1) — a reader on the fence about whether some deeply-nested
helper touches I/O should never need to trace the call graph to find out; the
signature already says so. What *does* propagate is the obligation: a
function cannot perform an effect it did not declare, so declaring `[io]`
anywhere in a call chain forces every caller up that chain to declare it too,
transitively — the checker enforces the whole chain, not just the immediate
call.

`main` is exempt: it is assumed impure (the program's entry point always
does something), so it may call anything without declaring effects itself.

An `[irq_safe]` function calling an `[io]` function is a compile error — one
instance of the general rule above (`io` is simply not in an `[irq_safe]`
fn's declared budget), not a special case.

**What the markers guarantee, and what they do not** (issue #71). Every effect
originates at a declared signature, and an `extern` declares its own. So the
discipline holds against MISTAKES: no fn performs an effect its signature does
not state, at any depth. It does not hold against an ADVERSARY. A module can
declare an extern that writes to disk with no marker at all:

```tuck-rejected
extern [c, header: "stdio.h"]:
  fn puts({s: str}) -> int          # no [io], though it writes

fn pure({n: int}) -> int:           # declares nothing, and checks clean
  {s: "backdoor"} puts discard
  return n
```

The checker is right by its own rules here: the extern said it does nothing.
Two smaller openings are deliberate: `main` may do anything, and a spawned
task's effects are not charged to its spawner. The real fix is a module-system
one, not an effect-system one: an importer grants an extern its effects, or an
untrusted module may not declare externs. It is unscheduled. Until then the
effect manifest (`tuck effects --check`, #63) is the practical guard: a new
extern is a new line in the diff, shown with exactly the effects it claims.

---

## Part 4: Types

### 4.1 Primitive Types

`bool`, `u8`, `u16`, `u32`, `u64`, `i8`, `i16`, `i32`, `i64`, `f32`, `f64`,
`str`, `usize`

Integers carry an overflow mode declared on the type:

```tuck
type SafeRPM    = u16 [saturating]   # clamps at max, never wraps
type PacketSeq  = u8  [wrapping]     # intentional wraparound
type ErrorCount = u32 [trapping]     # the default, said out loud
```

Default for every integer, `int` and `i64` included: `trapping`, in debug and
in release alike (ruling 2026-12-23).

The **attribute** is what changes behaviour — an overflow mode implies
`distinct`, since it is meaningless on a bare alias (an alias *is* the base
type and cannot carry different semantics). `type X = u16 [saturating]` and
`distinct X = u16 [saturating]` are the same declaration.

`[saturating]` clamps where a value is **stored** — construction, `let`/`var`
init, field mutation — against a wider intermediate. It is not clamped at
every operator: in `a + b - c` an intermediate may overshoot and come back,
and only the stored result is checked, so a chain whose true value fits is
never corrupted by a transient overflow. Unlike `invariant` (spec 4.7), the
clamp is **never stripped in release** — it is value semantics, not an
assertion. Cost is ~3 branchless instructions (a `cmov`).

Ceiling: a 64-bit base has no wider intermediate, so there every operator
saturates instead: `a + b - c` may clamp at `a + b`. Exact for the narrower ones.

### 4.2 Distinct Types / Units

Unit types are `distinct` wrappers — same bits at runtime, different types at
compile time. One over an integer names its overflow rule (4.1): `[trapping]`,
`[wrapping]` or `[saturating]`. Arithmetic between different unit types is a compile error:

```tuck
distinct Milliseconds = u32 [trapping]
distinct Microseconds = u32 [trapping]
distinct Hertz        = u32 [trapping]

fn delay({ms: Milliseconds}) -> void: ...

delay {5.ms}    # fine
delay {5.us}    # compile error — wrong unit
delay {5}       # compile error — bare int rejected
```

`5.ms` is syntactic sugar for `Milliseconds {5}`. Unit constructor functions are
auto-generated for every `distinct` type.

### 4.3 Sum Types

Sum types model lifecycles and state. You cannot access a field that doesn't exist
on the current variant — the type system enforces valid states without boilerplate:

```tuck
type PodcastPlayerLifecycle:
  | Unloaded({config: Config})
  | Loading({config: Config, progress: int})
  | Ready({config: Config, feed: Feed})
  | Error({config: Config, reason: str})
```

**Exhaustive matching is required.** The compiler rejects any `match` that does not
cover every variant or provide a `_` wildcard.

### 4.4 Sealed Sum Types — Protocol State Machines

The `[sealed]` attribute restricts direct construction to the first (initial)
variant only. All other variants must be reached via declared transitions:

```tuck
type MqttSession [sealed]:
  | Disconnected
  | Connecting({host: str, port: u16})
  | Connected({socket: Socket, keepalive: u16})

  transitions:
    Disconnected -> Connecting
    Connecting   -> Connected
    Connecting   -> Disconnected   # timeout or failure
    Connected    -> Disconnected   # close
```

```tuck-rejected
let s = MqttSession.Disconnected        # fine — initial variant
let s = MqttSession.Connected {..}      # compile error — sealed
let s = MqttSession.Connected [unsafe] {..}  # allowed with explicit escape
```

`[sealed]` is narrow: it only restricts *direct construction* syntax to the
initial variant. It is independent of — and much smaller than — static
transition checking below, which applies to every type that declares
`transitions:`, sealed or not.

`s is Connected` asks whether a sum value holds one variant. `if s is V: A else: B`
is `match s:` with an arm `V: A` and an arm `_: B`, and narrows `s` as they do.

### 4.4b Static Transition Checking — `Type@Variant`

A value of a type that declares `transitions:` is always typed not just as
`Type`, but as `Type@Variant` — the SET of variants it could statically be
in at that point. This is the real type; bare `Type` is shorthand for the
full set of all declared variants (no narrowing information yet). A fresh
construction (`{...} Type.Variant`) narrows to the single variant
constructed. `@Variant` is compiler notation for diagnostics and this
spec — it is never written in `.tuck` source; a signature states its states
as `Type.Variant` (below).

**A new variant is never assigned from scratch onto a tracked var** — a
plain reassignment that changes the tracked variant is checked exactly
like a transition, against the same table, at compile time. There is no
separate `transitionTo` call for the user to write; the compiler proves
the edge itself wherever the change happens:

```tuck
var d = Door.Closed              # d: Door@Closed
d = {} Door.Open                 # checked: Closed -> Open must be in the
                                  # table. Legal here -> d: Door@Open
```

**Merging** (branches, loop bodies) UNIONS the possible-variant sets —
narrowing is never discarded to bare `Type`:

```tuck
var d = Door.Closed              # d: Door@Closed
if cond:
  d = {} Door.Open                # this arm: Door@Open
# after the if (no else): Door@{Closed | Open}
```

A transition attempted against a set `@{A | B}` is legal only if the
target is reachable from EVERY member of the set (the edge must exist
from `A` and from `B`). A loop body runs zero or more times, so it is
checked against the entry set and then against entry ∪ its own exit until
that stops growing (owner, 2026-11-30: a single pass let a body ending in
`Locked` start with `d = Door.Open` the second time round). A reassignment
inside `defer:` is checked where it runs — the end of its block, a
`return`, a `break` or `continue` — not where it is written.

**States in signatures** (TK-SC02, TK-SC03; rulings S3 and S4, approved
2026-12-22). A whole parameter or result of a fn or decision table, and a
task's parameter, may state variants of its type; a plain `Type` is any:

```tuck
fn login({c: Conn.Connected, u: User}) -> Conn.Authed | Conn.Closed:
  if u.id == 0:
    return Conn.Closed
  return {fd: c.fd, user: u} Conn.Authed
```

- *Caller.* Every variant in the argument's set must be stated by the
  parameter, for every spelling of the call and in any module.
- *Body.* The parameter's set starts as the stated one. Every returned value's
  set must lie within the result's.
- *Returning is a move.* When exactly one parameter is of the result's type,
  the body is followed for each variant that parameter takes, and what it then
  returns must be that variant or one an edge leads to. Returning nothing
  changes nothing.
- *Result.* The call's set is the stated one, less the variants no edge leads
  to from the argument's set (with one such parameter).

An extern's signature is trusted. A signature called through something that
hides it (an `on` handler, a `fnsig`, an interface or group member, a fn used
as a value) states no variants, and neither does a type inside another type, a
field or a variable (TK-SC04).

**Named edges** (TK-TR02; ruling S5, approved 2026-12-22). An edge may name the
fns that take it, `Authing -> Authed: finishAuth, resume`. They are top-level
fns of the type's module (a decision table, a `pending` or an `extern` fn
too), and the edge is then written once.

- A state some named edge leads to is constructed only by a fn named on an edge
  into it, by anyone as a checked move along an unnamed edge into it, or with
  `[unsafe]`. Its fields are written only by a fn named on an edge into it.
- A move along a named edge, by a fn that edge does not name, must give the
  place what a named fn made *of the value at that place*: a call handed that
  value, a `let` computed from it since it was last written, or a fn that
  passes such a result on. Another value in the state the place is already in
  is no move, and is accepted.

**A state belongs to its object** (TK-TR03; ruled 2026-12-22). A value stored in
a field, an element, a global or a slab cell, or sent in a message, must hold,
for every state of a type with `transitions:` in it, what came from that same
place or was newly made. Copying is as wrong as moving: `a.c = b.c`,
`xs[0] = xs[1]`, `{c: a.c, id: 9} Session` and pushing a copy of an element are
refused, and a newly made state is stored once. Reading, local copies and the
plain data in a state are free. A fn is read once, in terms of its parameters: a
parameter it stores whole is checked at each call, against the call's own
target; a part of a parameter (`other.c`) it may not store in another object at
all. A fn that can't be read (extern, generic, through a fn value) is taken to
give back what it was given and to keep nothing. Types without `transitions:`
are not affected.

**Without stated states** a callee's return narrows the caller's result only
when the checker can trace it: the callee, if it is a fn or decision table of
the same module, is followed through its own body for the sets its arguments
carry, recursion included. Any other call yields the unnarrowed full-variant
set at the call site.

**One state at a time** (ruling S2, approved 2026-12-22). `p = value` is
checked once for each variant `p` can hold, with `p` read as that variant
inside `value`; every variant `value` then has must be the same one or one an
edge leads to. So `c = {c: c} step` is legal exactly when `step` only takes
listed edges, although all of `step`'s results are not reachable from all of
`c`'s variants. A `let` computed from `p` keeps this relation until `p` is
written.

A `break` or `continue` carries its state to what runs next: after the
loop, or its next round.

**No state, no data** (TK-SC01; ruling S1, approved 2026-12-22). A payload
field of a tracked type may be read or written only where every variant in
the place's set declares it, at one type:

```tuck
fn whoIs({c: Conn}) -> int:
  match c:                       # c: Conn@{Connected | Authed | Closed}
    Authed: return c.user.id     # c: Conn@Authed
    _: return 0                  # c: Conn@{Connected | Closed}
```

A `_` arm, and an arm binding the whole value, see the set less the variants
matched above them. The set is kept per PLACE: a name, or a path of fields
from one (`b.c`, `self.c`). Writing the place or anything it is part of ends
what was known, and so does calling a member of its owner. An element of a
collection, and a field behind a slab reference, are no places and have the
full set. Transitions are checked at every place, fields included (ruling S2).
Replacing a record is a transition of every tracked field in it, at any depth;
one its new value was built without is an error. Replacing an element is not
checked. Sum types without `transitions:` are not covered.

**No implicit runtime fallback, ever.** If the checker cannot determine a
set precisely enough to prove a transition legal, it is a compile error —
never a silent drop to a runtime check. (A future explicit escape hatch,
symmetrical to `[unsafe]` on sealed construction, is not yet designed.)

**Sealed interplay**: the RHS of a checked transition assignment may
construct a non-initial variant of a `[sealed]` type — the proven
transition IS the legal path (static analogue of the old
transitionTo-chain exemption). So may a value returned as a checked move, under
a signature that states its result. Helper fns constructing sealed variants
anywhere else still need `[unsafe]`.

*Implemented 2026-07-13* (checker-only; the runtime `transitionTo`
remains available for dynamic cases). Known ceilings: return-site tracing
is module-local (a cross-module call yields the full set, or the states its
signature names); match-arm bodies
are single-line today, which constrains narrowing blocks.

### 4.4c Which One It Is — `identity:`

```
identity-line := 'identity' ':' field (',' field)*
```

One line in the body of a sum or a record type. Ruled 2026-12-23: *the listed
fields never change for the life of the object* (TK-TR04). It is declared, never
inferred. Each name is a field of the record, or of at least one variant with one
type in all that have it, and is named once (TK-TR05).

**A write** to such a field, at any depth (`p.f = v`, `p ..f {v}`, `xs[i].f = v`), is
refused, except the first value of a field its record was built without.
`p = p with {f: v}` is a write of `p.f`. Any other replacement of a plain record is
a copy, and free.

**A move** `p = value`, for a type with `transitions:`, is checked for each variant
`p` can hold and each that `value` then has (4.4b). Every identity field that both
variants have must come from `p`: read from it, from a `let` made from it while it
was that thing, or carried over by a fn given `p` or that field. The states of a
fn's one parameter of the type are followed so through its body; a fn with stated
states is held to it where it is declared, for callers in any module, and an
`extern` is trusted. A variant without the field ends the thing: nothing is asked
of what follows. Where `p` is an element (`xs[i] = value`) no move is followed, as
in 4.4b.

`T.V [unsafe]` is taken to carry it over. The line promises nothing of two objects
made with equal values, and relates no two types.

### 4.4d Moving a Whole Thing — `takeOut`, `[handover]` and `@`

```
binding    := ('let' | 'var') '@'? name (':' type)? '=' expr
hand-over  := '@' name | '@' name '.' 'value'
let-go     := 'discard' '@' name | '@' name 'discard'
type-attr  := 'handover'
consuming  := 'for' '@' name 'in' '@' name ':' block
take-apart := ('let' | 'var') '{' field ':' '@'? name (',' field ':' '@'? name)* '}' '=' expr   # 2.2
```

Tuck has three kinds of value (ruled 2026-12-30). Most are **copied**: a value
is its own, and passing it on gives the receiver one of its own. A cell of a
slab is **shared** through its references (§7.3), and is there for the shapes
that need it rather than encouraged. A value that stands for one thing in the
world, an open connection or a resource handle, is **handed over**: it is never
copied, and has one holder. Its type says so with `[handover]`:

```tuck
type Conn [handover]:
  fd: int

let @c = {fd: 3} Conn            # bound with @
let n = c.fd                     # the plain name only looks
Keeper send take {c: @c}         # handed over; `c` is not yours any more
```

Every resource handle (`FileHandle`, §7.4) is handed over, and so is a record,
sum, tuple or container that holds one; such a type is declared `[handover]`
where it is declared (TK-TR07), so a reader sees it at a glance. A value that is
handed over follows the rules below for what `takeOut` gives, plus three:

- `@` binds it, and `let @b = @a` moves it; `let b = a` would copy it.
- Once handed over, the name may not be looked at either: whoever has it may be
  using it.
- A parameter of such a type is in the fn's hand when its body hands it over
  (`@p`), and its callers then write `@x`; otherwise the fn only looks, and its
  callers write `x`. A task, and an `on` handler that owns its message, keeps
  what it is given.

Three forms hand over what holds such values (ruled 2026-12-30):

```tuck
fn closeAll({hs: Seq[FileHandle]}) -> void [resource: file]:
  for @h in @hs:                  # the list is handed over, and each element
    finish @h, file               # once a round: a round that does not loses it

fn closeTls({t: Tls}) -> void [resource: sock]:
  let {under: @u, key: k} = @t    # a record taken apart: `t` is gone; each part
  finish @u, sock                 # handed over is named with `@`, each copied part
                                  # without; a part handed over left out is refused

actor Door:
  waiting: ?ConnHandle            # an actor's field of one is `?T`
  on arrive({h: ConnHandle}):
    let @old = @waiting           # handed over: `none` is left in the field
    waiting = @h                  # stored where it is known to be empty
```

`discard @h` lets a value go. For a resource handle the object stays in its
table, open, and the end of the program closes and reports it (§7.4).

`{items: xs, index: i} takeOut` gives the element at `i` of a `Seq[T?]` as a `T?`
and leaves `none` there; the length does not change. An index out of range is a
program error. Only a container has it (ruled 2026-12-23).

*What `takeOut` gave is in one hand until it is in one place* (TK-TR06). It is
bound with `@`, and `@` binds nothing else. On every path on which it can hold
something it is handed over exactly once; a path on which `s.ok` is false holds
nothing. `@s` may stand where a value is given away: a payload or construction
field, a list item, the right side of a store, a message, `return`, `discard`. A fn
that takes it must keep it or give it back, where `T` holds a state (4.4b).

For the rule of 4.4b, an element taken from a kept place is as newly made: it is in
no other. One taken from a list in a local, which is a working copy, is allowed in
the lists of that same local, and becomes kept when the whole of the copy goes back
where it came from. The name without `@` is a copy that only looks.

### 4.5 Type Composition

Types are composed via set union. There is no inheritance:

```tuck
type PodcastPlayer = PodcastPlayerLifecycle + PlaybackControls + CacheManager
```

Field name conflicts are compile errors. Resolve at the composition site with
rename syntax (see 2.5).

The same `{old -> new}` list follows a `+ Name` line in an object body. For a
record it brings the field `old` in as `new`; for a mixin it brings the fn
`old` in as `new`, and inside the mixin's own copied fns `self.old` follows
the rename — the mixin keeps calling its own member:

```tuck
mixin Helpers:
  fn double({self: Self}) -> int:
    return self.x + self.x
  fn quad({self: Self}) -> int:
    return self.double * 2        # reaches `twice` in P

type Pos:
  x: int
  y: int

object P:
  + Helpers {double -> twice}     # P keeps its own `double`
  + Pos {y -> height}
  fn double({self: P}) -> int:
    return 1000
```

Renaming a name the mixin or record does not have is TK-CO04 — a rename of
nothing would otherwise do nothing, silently.

### 4.6 Type Attributes

All compiler directives on types use `[]` brackets after the type name, consistent
with effect markers on functions:

```tuck
type EthernetFrame [packed, align: 2]:
  dst:       Array[6, u8]
  src:       Array[6, u8]
  ethertype: u16 [big_endian]    # field-level attribute
```

**Available type attributes:** `packed`, `align: N`, `sealed`,
`saturating`, `wrapping`, `trapping`, `handover` (moved, never copied: 4.4d)
(invariants are a block inside the type
body, not an attribute — §4.7)

**Available field attributes:** `big_endian`, `little_endian`, `volatile`

### 4.7 Invariants

Invariants are runtime asserts — inserted by the compiler at every point where a
value of that type is produced: construction, return value, after mutation, after
deserialization. Zero compiler complexity.

**They survive `--release`**, and are removed only by asking. A violated
invariant usually means corrupt data rather than a slow loop, so the default is
on everywhere and the opt-out is a dedicated define — `tuckNoInvariants`, which
is independent of `release` (ruling, 2026-08-25; this replaced an earlier
`when not defined(release)` that gave no way to keep them). Every backend
guards its checks with that define (Nim `when not defined`, D `version`, Odin
`#config`), and a violation reports `Invariant violated on <type>: <cond>` and
exits 1 on all three. `tuck build --no-invariants` sets that define on
whichever backend it builds (ruled 2026-09-28): one flag per behaviour, not a
passthrough per backend.

Block form only — `invariant:` inside the type body, one predicate per line:

```tuck
type Percentage:
  value: u8
  invariant:
    value >= 0
    value <= 100
```

The invariants fire automatically everywhere. The developer writes them once.
(There is no inline or attribute form; predicates that belong together still
read as separate declared facts.)

### 4.8 Error and Absence

- `!T` — the operation might fail
- `?T` — the value might be absent
- `!?T` (or `?!T`) — both

Wrappers may also be written postfix: `int?`, `{feed: Feed}!`, `u16?!` —
identical meaning, canonical form is postfix.

**Errors are declared enums.** An error definition is an ordinary fieldless
sum type. A fallible signature names the enums it can raise in the effect
bracket — a list, since one function can fail in several domains:

```tuck
type FsError:
  | NotFound
  | AccessDenied

fn loadFeed({path: str}) -> !{feed: Feed} [io, error: FsError | NetError]:
  if {path} missing:
    return err FsError.NotFound   # qualified
  ...
  err AccessDenied                # shorthand: resolved against the declared
                                  # list; ambiguous across enums = error
```

`err X` builds the error result and returns it — an early exit, like
`return`. The enum value never flows bare: it rides inside the result struct
`{ok, err, value}`. Re-raising an existing code is `err r.err`. The compiler
validates every raise site against the declared `[error: ...]` list.

**Error ids** are 32-bit FNV-1a hashes (`u32`, top bit clear, never 0) over `"module/Enum.Variant"` — the
namespace rides inside the id, so the same enum name in two modules gets
distinct codes, and codes are stable across builds (name-derived, no
central table). The compiler checks the whole program for hash collisions
(a collision is a compile error naming both ids). **Handling**:
`match r.err` arms are variants of the producer's declared enums —
validated (typo, cross-enum ambiguity) and compiled to id-constant
comparisons; `_` is the catch-all. Debug builds embed a reverse table
(id → name) so unhandled-error reports print `module/Enum.Variant`
instead of a raw code.

**Handling is unwrapping, and it is scoped.** A result flows **whole** until
it is inspected. `.ok` and `.err` are readable anywhere; `.value` needs a
guard. Two forms, and they narrow different regions:

```tuck
fn use({path: str}) -> int [io]:
  let r = {path} loadFeed
  if r.ok:
    return r.value.feed.episodes   # legal: inside the guarded block
  0                                # error path: no fabricated values

fn use2({path: str}) -> int [io]:
  let r = {path} loadFeed
  if not r.ok:
    return 0                       # bail out first...
  return r.value.feed.episodes     # ...and the rest of the fn is narrowed
```

`if r.ok:` narrows its own block. `if not r.ok:` narrows **everything after
it**, provided the branch always exits (returns, raises, breaks or
continues) — otherwise control could reach the following code with the value
still absent, and the narrowing would be unsound. The early-return form keeps
the happy path unindented, which is why it is the one the pool and resource
examples use.

Outside a guard the value is still the wrapped type, and returning it where a
bare `T` is expected is a compile error.

**A result must be answered, and binding it is not an answer.** Dropping one in
statement position was always an error; *keeping* it and never reading it was
not, which is the same omission with a name attached — and it is exactly the
shape that forgets to check whether a pool handed out a slot, on the exhaustion
path nobody tests. A `!T` or `?T` bound to a name and never read is
**TK-TY25**.

Four things answer it, and any of them will do:

```tuck
let r = {path: path} loadFeed
if r.ok:                         # guard it
  ...
return r                         # pass it on
{result: r} handle               # hand it to something else
{path: path} loadFeed discard    # say plainly that it is dropped
```

`discard` is POSTFIX, like every other call: `expr discard`, not
`discard expr`. Saying it is the point — the reader learns the drop was meant.

A `?T` **parameter** is exempt: that value is the caller's choice to pass, and
a callee that hands it straight through never reads it either.

There is no propagation operator. Passing the burden upward is simply
returning the whole result — the caller's signature then carries `!T` too,
and the caller unwraps or passes it on. `or` is strictly boolean; it does
not unwrap results. Handling combinators (`ifErr`, defaults) live in the
standard prelude, not in the language.

Fallible functions must be marked `[io]`: errors exist only at I/O and
unknown-input boundaries. The pure core of a Tuck program is total — it
cannot fail. Correctness there comes from decision tables, invariants, and
exhaustive matching, not error returns. Effect markers and error lists are
different systems: `[io]` propagates up the call chain; errors stop at the
first handler.

### 4.9 Global Error Policy

Most codebases handle "an error I haven't dealt with yet" the same way: log
it and move on. Tuck formalizes that shortcut in one visible place — like the
event registry — so every site that relies on it is declared, reported, and
findable.

One `errors` declaration per application selects one of three modes:

```tuck
errors [policy: continue]:
  on unhandled({code: u32, site: str}):
    {code: code, site: site} logUnhandled
```

- `strict` — every error is handled directly at its site (unwrapped under an
  `if r.ok` guard, passed to a handling function, or returned whole to the
  caller) or it is a **compile error**. The compiler lists **all** unhandled
  sites, not just the first.
- `continue` — an unhandled error is passed to the global `unhandled`
  handler, then execution continues past that statement. Only legal where
  the error was in statement position — no value is ever fabricated; a site
  whose payload is actually needed is a compile error in every mode.
- `exit` — the `unhandled` handler runs at the **first** unhandled site,
  then the program exits. The handler is the hook for diagnostics machinery:
  error stats, trace dumps, last-registry-events, and similar.

In `continue` and `exit` modes the compiler prints a `SHORTCUTS (n)` report
on every build — same format as the `pending` report — listing each site
that relies on the global handler, so the shortcuts stay findable and can be
retired one by one. Shipping firmware is expected to build with
`[policy: strict]`.

**Across modules (ruled 2026-11-22).** The policy states the stage of
development of the whole program, so it belongs to the **application**, the
module being checked or built:

- A library that declares `errors [policy: strict]` is **finished**. Its
  sites are strict whatever the application declares, it may hold no
  `pending` stub (TK-PO02), and it may import only finished modules
  (TK-PO03). The application's policy cannot change how it behaves.
- Every other module is **partial** and follows the application's policy.
  A partial library's unhandled sites run the application's
  `on unhandled` and are listed in the application's SHORTCUTS report
  under the library's name, so nothing a library leaves unhandled is hidden.
- A partial library's own `continue` / `exit` block applies only when that
  library is the program (checked or run on its own); imported, it is
  inert, and the POLICY report says so.
- In one line: **a site in a finished module is strict; every other site
  follows the entry module's policy.** A strict application therefore makes
  every partial library strict too, which is what a release build wants.
- **Interrupt code is always strict and complete.** A fn reachable from an
  `[irq]` handler may not leave an error to the policy (its handler would
  run inside the interrupt) and may not be or call a stub, under any policy
  (TK-PO04).

The same rules cover `?T` absence. `?T` is a true option type: absence is a
first-class state (`ok | absent`), not a reserved error code. At runtime all
three wrappers share one tri-state representation — `ok | err(code) | absent`
— so `!?T` distinguishes failure from absence exactly, and error codes keep
the full 16-bit space.

**Absence is written `none`** (ruled 2026-09-29). It names no T of its own:
the place it is written supplies one — a `T?` field in a construction
(`{data: 1, next: none} Node`), a `-> T?` return, an assignment into a `T?`
place, a stated binding type (`var m: int? = none`), a `T?` parameter.
Anywhere nothing expects a `T?`, it is TK-TY38. A field left out of a
construction is still a hole (TK-TY16): `none` is absence on purpose, an
omission is not. A plain `T` goes into any `T?` place as it is and is present
there.

**A `T?` and a `T` are two types** (ruled 2026-12-27). An `if` or `match` that
gives one in one branch and the other in another is refused in both orders,
TK-TY59, unless the place it goes to states a `T?`: a stated binding type or a
`return` in a `-> T?` fn.

**`err X` as a branch leaves the fn** (ruled 2026-12-27). The `if` or `match`
has the type of its other branches: `let x = if n < 0: err Bad.Neg else: n`
makes `x` an `int`. It is no value itself: bound, assigned, listed or passed on,
`err X` is TK-TY61.

**A `T!` comes from a fn that can fail** (ruled 2026-12-27). A binding that
states one, or a variable that is one, takes only such a result: a plain `T`
there is TK-TY60. In the fn itself `return 5` is the good result.

**A `T?` and a `T!` do not stand in for each other** (ruled 2026-12-27), in any
place: nothing there is no error, and an error put where a `T?` is wanted would
be lost. Check `.ok` first. Either may go where a `T?!` is wanted.

**No `if` inside a payload** (ruled 2026-12-27). `{v: if c: 1 else: 2} f` is
TK-PA21: bind the choice to a `let` first, as TK-PA13 asks for a call.

**`match r:` names the cases `ok`, `none` and `err`** (ruled 2026-12-24): those
its type has, all of them or a final `_`. `ok:` reads `r.value`. It is the same
as testing them with `if`, so a call that may replace `r` ends what an arm or
an `if r.ok:` proved (TK-SC05), as in a match on any sum.

**An `if r.ok` guard answers ONE question.** For `!T` and for `?T` that is the
only question there is, so the guard is complete handling. `!?T` asks two —
*did it fail* and *was it absent* — over the same tri-state carrier, and
`r.ok` is true only for `ok`, so a bare guard collapses both into one branch
and the error silently rides out with the absence:

```tuck
fn lookup({key: str}) -> !?Row [io, error: DbError]:
  ...

fn use({key: str}) -> int [io]:
  let r = {key} lookup
  if r.ok:                 # answers ABSENCE
    return r.value.id
  return 0                 # a DbError arrives here indistinguishable from a miss
```

So a `!?T` bound under an `if r.ok` guard and never otherwise inspected is
**unhandled**, and the three modes treat it exactly as they treat any other
unhandled error. Any of the four existing answers settles it: reading the
error (`match r.err:`), returning `r` whole to the caller, passing it to a
handling function, or `{key} lookup discard` to say plainly that it is
dropped.

---

## Part 5: Interfaces, Mixins, and the Catalog Model

### 5.1 The Three Buckets

Every Tuck codebase is organized into exactly three kinds of files:

**Domain Files** — the pure, boring truths of the system. Types, sum types, and
pure data transformations. No state mutation, no IO, no concept of the outside
world:

```tuck
# thermal.tuck
type ThermalState:
  | Critical
  | Hot
  | Normal

fn classifyTemp({celsius: f32}) -> {state: ThermalState}:
  ...
```

**Mixin Files** — reusable behaviors that operate on domain data. Standalone
functions tagged with `mixin`, waiting to be snapped onto an object. No state of
their own:

```tuck
# retry.mixins.tuck
mixin WithRetry:
  fn attempt({maxTries: int}) -> !{result: Self}: ...
```

**Manager Objects** — the assembly layer. Composes domain data with mixins.
Holds `var` state, wires data-flow pipelines. No complex logic permitted (enforced
by the complexity limit):

```tuck
# PodcastPlayer.tuck
object PodcastPlayer:
  + PodcastState
  + AudioOutput
  + WithRetry
  + PersistentCache

  fn play({episode: Episode}) -> void:
    self ..loadEpisode ..startAudio
```

**`self` is the exception to the parameter rule.** An ordinary parameter is
an immutable binding of a value and cannot be mutated with `..` (§7.1) —
because it belongs to the caller. A member fn's `self` is different in kind:
it is the object's **own** state, which is the entire job of a manager
object, so `self ..loadEpisode` is legal and stays legal.

The distinction is ownership, not syntax. A plain `fn` whose first parameter
merely happens to be *named* `self` gets no exemption — it is still someone
else's value, and mutating it is still an error. The same reasoning makes an
actor handler's fields mutable (§9.1).

**A member that changes its object needs a `var`** (ruled 2026-09-28). Tuck
has values, not references: a parameter is an immutable binding of the
caller's value, like a `let`. So a member that changes `self` — directly, or
by calling such a member on `self` or on one of its fields — may be called
on a `var` only:

```tuck
object Counter:
  n: int
  fn bump({self: Counter}):
    self.n = self.n + 1          # changes its object
  fn peek({self: Counter}) -> int:
    return self.n                # only reads

fn useIt({c: Counter}) -> int:
  c.bump                         # refused: TK-TY15, as `c ..bump` is
  var mine = c
  mine.bump                      # the copy is this fn's own
  return mine.n + c.peek         # a reading member is allowed on anything
```

On a `let` the same call is TK-TY13, and on a temporary (a call's result)
it is refused because the change would be lost. A member that only reads
takes `self` by value in every backend. Through an interface value held in
a `var`, a changing member's change sticks.

An argument is the value as it was at the call, even when it is the object
the member changes: in `k.absorb {other: k}`, `other` is `k` before
`absorb` ran, not a view of the `k` being changed. The compiler copies such
an argument into a `let` before the statement. If another call in the same
statement also changes `k` (`k.bump + k.absorb {other: k}`), the statement
is refused: split it.

### 5.2 Interfaces

A contract: the set of functions a type promises to provide. The body is the
requirement list — an interface holds nothing else, so there is no `require:`
nesting.

```tuck
interface Storable:
  fn save({self: Self, dest: Path}) -> !void [io]
  fn load({self: Self, src: Path}) -> !void [io]
```

An object declares conformance with a `satisfies` line at the top of its body,
before the fields and the `+` composition lines — the contract is stated first,
then the data. One object may satisfy several interfaces:

```tuck
object Document:
  satisfies Storable
  path: Path
  + Timestamped

  fn save({self: Document, dest: Path}) -> !void [io]:
    ...
  fn load({self: Document, src: Path}) -> !void [io]:
    ...
```

Conformance is checked at compile time. The rules:

- **Parameters and return type match exactly** — same names, same types, same
  order. Payload fields bind by name (Part 2), so a parameter's name is part of
  the contract, not decoration.
- **Effects may be a subset.** An implementation may do *less* than the contract
  permits — a pure `save` satisfies an `[io] save` — never more. This is the
  same direction as the caller/callee effect budget (Part 4).
- **`Self` means the interface, except in the receiver.** In `{self: Self}`
  it is the object running; anywhere else it is the interface — any
  satisfier — because a caller holding only an interface value may pass any
  (ruled 2026-09-27). So `fn crossfade({self: Self, next: Self})` is
  implemented as `{self: Mp3, next: AudioSource}`, and an MP3 crossfades
  into a FLAC. A return of exactly `Self` may be implemented as the
  interface or as the object's own type; called through an interface value,
  the result is the interface either way.
- **The same object type is written with type parameters bounded by
  `Self`.** In `fn splice[A: Self, B: Self]({self: A, other: A, next: B})`,
  `other` shares the receiver's letter, so it is the object's own type; `next`
  is any satisfier. `Flac` implements it as
  `{self: Flac, other: Flac, next: AudioSource}`. This is checked at compile
  time only: called on a concrete object it is an ordinary call, but through
  an interface value the receiver's type is known only at run time, so a
  member with a parameter sharing the receiver's letter is refused there
  (TK-TY33). A letter the receiver does not use is the interface, and such a
  member is callable through an interface value.

A missing or mismatched member is a compile error naming both signatures.

**Attaching a contract from outside.** A conformance may also be declared at
top level, by a module that owns neither the object nor the interface:

```tuck
satisfies Document: Storable
satisfies Image: Storable, Cacheable      # several at once
```

This is what lets a library's type be used through *your* interface without
editing the library. The rules above are unchanged — the object must still
implement every member, or it is a compile error. Re-stating a contract the
object already declares in its body is a no-op, not an error: a calling module
cannot know what the library already promised.

**Implementing a member under another name.** Two interfaces may each require
a member of the same name with different signatures; one object cannot hold
two members of one name. `satisfies I {old -> new}` says the object
implements `I`'s `old` as its own `new` — the same `old -> new` rename
spelling as `alias(...)` (§2.4c) and composition (§4.5), ruled 2026-09-27:

```tuck
interface Animal:
  fn noise({self: Self}) -> int
interface Machine:
  fn noise({self: Self}) -> str

object Robodog:
  satisfies Animal
  satisfies Machine {noise -> hum}
  bark: int
  fn noise({self: Robodog}) -> int:
    return self.bark
  fn hum({self: Robodog}) -> str:
    return "bzz"
```

A call through a `Machine` value reaches `hum`; through an `Animal`, `noise`.
The top-level form takes the list after each interface it names
(`satisfies Robodog: Machine {noise -> hum}`). Renaming a member the interface
does not declare is TK-CO04.

### 5.3 Interface Dispatch

An interface-typed value is a **copying tagged variant** over every type that
satisfies it, not a pointer to one — the same shape a sealed sum type (§4.4)
takes, generated instead of hand-written. A concrete object entering an
interface slot is *copied* into the variant, tag and all; the variant then
owns its data outright, the same as any other Tuck value (§7.1's rule
"no references" stands unqualified — an interface value introduces no reference or
pointer, user-visible or otherwise).

```tuck
var animals = [dog, cat]      # Dog and Cat both satisfy Animal
for a in animals:
  a.makeNoise
```

At `[dog, cat]` the compiler knows each element's concrete type, so it copies
each one into an `Animal` variant carrying that type's tag. At `a.makeNoise`
it knows `a` is an `Animal`, so the call compiles to a `switch` on the tag,
one arm per satisfying type, each arm a direct (non-virtual) call to that
type's own `makeNoise`. There is no dispatch table, no thunk, and — because
every satisfying type is known at compile time, the set is closed, and a
`match`-style switch over it is exhaustive by construction — no lifetime
question: the copy is why. (An earlier design used a borrowing two-word
`{data, function-table}` pair instead, with escape-scope restrictions to keep
the borrow sound; that representation was dropped in favor of the copying
variant, and the restrictions along with it — see below.)

The variant does carry a tag, so dispatch is not literally "no runtime
information" the way a plain struct's is. What Tuck does not have is *open*
runtime type information: the tag distinguishes only the CLOSED set of types
declared to satisfy this one interface, resolved and validated entirely at
compile time. There is still no general type assertion, no type switch over
an arbitrary type, and no inheritance — those would need a type identity that
means something outside one interface's own closed variant, which nothing in
Tuck produces.

Because the value is copied, not borrowed, there is no escape-scope
restriction left to state: an interface-typed value may be a function
parameter, a local, an element of a collection, an object/actor field, or a
return type — anywhere an ordinary Tuck value may appear.

```tuck
var items = [doc, user, config]     # each satisfies Storable
for item in items:
  item.save {dest: backupPath}
```

Every element of a collection of an interface type is the same shape
regardless of which concrete type it holds (the tagged variant), which is
what makes the collection uniform. Mutating a satisfying type's own field
through a stored `+`-composed member still works exactly as it does anywhere
else in Tuck — it mutates the copy the interface value holds, same as passing
any other Tuck value ever does; there is no separate rule for interfaces.

**Asking which object a value holds** (ruled 2026-09-28). A `match` on an
interface value can test for one satisfying object and bind it by name:

```tuck
fn transition({cur: AudioSource, next: AudioSource}) -> int:
  match next:
    | Flac f -> return f.bits * 2        # f is the Flac next holds
    | Mp3 m -> return m.bitrate
    | _ -> return next.sampleRate /i 1000
```

- `| Flac f ->` runs when the value holds a `Flac`; inside the arm `f` is
  that `Flac`, a `let`. `Flac` must be an object that satisfies the
  interface.
- `| _ ->` takes every other object; a bare name (`| other ->`) does the same
  and binds the whole value, as in any `match`.
- The match must have an arm for every object in the program that satisfies
  the interface, or a `| _ ->`. An arm after `| _ ->`, or a second arm for
  the same object, is refused.
- `| Flac ->` with no name is refused (TK-TY34), not read as a catch-all
  named `Flac`.

Sum types narrow the subject in an arm instead (`| Ready -> s.feed`); an
interface arm names the object because it is a different type from the
subject. The match is compiled to a test of the value's tag, one per arm —
the same tag interface dispatch switches on.

### 5.4 The `pending` Block — Walking Skeleton

Allows an app to compile with typed holes so top-down design can proceed before
bottom-up implementation is finished:

```tuck
object PodcastApp:
  fn play({episode: Episode}): ...

  pending:
    fn fetchFeed({url: str}) -> !{feed: Feed}
    fn syncLocal({feed: Feed}) -> !void
```

What calling a `pending` function does follows the application's error policy
(§4.9, ruled 2026-12-23): both state the program's stage of development. The
call is always named on stderr first.

| policy | a call to a stub |
|---|---|
| `strict`, written out | does not compile (TK-PO02) |
| no `errors` block | the program stops, exit code 1 |
| `exit` | the `unhandled` handler runs, then the program stops |
| `continue` | the handler runs and the program carries on |

Under `continue`, a `-> void` stub returns, a `-> !T` stub gives the error
`Error.NotImplemented`, a `-> ?T` stub gives nothing, and any other stub gives a
made-up zero. That last value is not a computed one and nothing at run time
tells it apart, so the compiler warns where the stub is declared (TK-PO05); the
risk is the developer's. A function value, or a record holding one, has no
zero to make up: such a stub stops the program under every policy.

A `--mock` build is the exception: its stubs stand in for externs on purpose,
so they log and give a zero under any policy.

**`...` is the same thing, written inline**, as a whole body or as one branch
of it. The function is listed in the build's PENDING report, and reaching the
`...` does what the table above says.

```tuck
fn balance({id: int}) -> int:
  ...                      # identical to declaring it in a `pending:` block
```

The two spellings differ only in where you say it — `pending:` lists a surface
from outside, `...` marks one body from within — and there is deliberately no
third. `...` used to emit a bare `discard`, so a fn declared `-> int` returned a
SILENT ZERO: a plausible wrong answer indistinguishable from a computed one.

`...` is accepted by every declaration that takes a body, not only `fn`. In a
`type`, `object`, `actor` or `mixin` it means "no members yet" and the result is
a declaration with no fields.

It is NOT spelled `discard`, and `discard` is refused in body position. The two
mean different things: `discard` says "I drop this value on purpose", `...` says
"I have not written this yet", and only the second belongs in the PENDING
report.

### 5.5 Groups — a compile-time bound for generics

A `group` names a required shape for a generic type parameter — the thing
`fn sort[T]` reaches for when it needs to say "any `T`, as long as it can be
compared," without paying for `interface`'s dispatch machinery and without
`interface`'s restriction to `object`.

```tuck
group Sortable:
  fn compare({self: Self, other: Self}) -> Order

fn sort[T: Sortable]({items: Seq[T]}) -> Seq[T]:
  ...
```

The body is the identical requirement-list grammar `interface` already
uses (§5.2) — a `group` and an `interface` can share the same shape of
declaration; what differs is what happens with it afterward.

**Nominal, but with no attach statement.** The group has a name, and that
name is written explicitly at the point of use (`[T: Sortable]`) — this is
not structural/duck-typed matching by an unnamed shape. But no type ever
declares `satisfies SomeGroup`, and none is needed: whichever concrete type
a bound type parameter is instantiated with, the compiler looks for a free
function matching the group's required signature (`Self` substituted for
that concrete type) and accepts or rejects — the same shape-matching a
`:name` fn reference already gets against a `fnsig` (§4.x). A type
"belongs" to a group purely by having the right function in scope, checked
fresh at every instantiation; it never has to say so.

**Multiple groups on one type parameter, `+`-separated:**

```tuck
fn sortAndDedup[T: Sortable + Hashable]({items: Seq[T]}) -> Seq[T]:
  ...
```

matching Rust's own multi-bound syntax. This `+` and type composition's
`+` (§4.5, `type X = A + B`) are unambiguous by position alone: composition
`+` only ever follows `type Name =`; bound `+` only ever appears inside a
generic parameter list's `[...]`.

**Zero runtime cost, by construction.** A `group` bound is a compile-time
proof requirement only — no tag, no vtable, no copying-variant
representation. An accepted generic instantiation monomorphizes exactly as
an unconstrained one does; the bound only changes what the checker demands
before emitting it, never what gets emitted.

**An interface may bound a generic fn too** (ruled 2026-09-27). For
objects, the compile-time "same type" guarantee a group gives plain types is
written with the interface itself:

```tuck
fn join[T: AudioSource]({a: T, b: T}) -> int:
  return a.splice {other: b, next: b}
```

`T` is ONE object type that satisfies `AudioSource`, fixed at each call:
`{a: flac1, b: flac2} join` is legal, `{a: flac, b: mp3} join` is refused
(T bound to both), and so is passing interface values, whose object type is
known only at run time. The body is checked once against the contract; the
receiver's letter of a `[A: Self]` member (§5.2) is T, so a same-type member
refused through interface values is callable here. Each object type T is
called with gets its own copy of the fn with T replaced, checked again as
ordinary code — nothing is dispatched at run time. An interface bound
stands alone on its parameter (not `[T: AudioSource + Hashable]`), and for
now such a fn is callable only from the module that declares it.

**Why not just extend `interface`/`satisfies` to `type`.** `satisfies`
needs a bounded, enumerable member set to check against — an `object`'s own
body gives it one; a plain `type` does not (its associated functions are
free-standing and unbounded, added anywhere, anytime). That restriction is
real, not arbitrary: `interface` dispatch (§5.3) needs a closed, taggable
type for its copying-tagged-variant representation, which is a genuinely
object-shaped need (heterogeneous collections mixing several concrete
types under one interface value). A `group` bound has no such need — it is
resolved and discarded entirely at compile time, so it was given its own,
lighter mechanism rather than stretching `interface` to cover a job its
representation was never built for.

**Generic groups — `group Indexable[E]`.** A group may take its own type
parameters, supplied where the bound is written:

```tuck
group Indexable[E]:
  fn at({self: Self, index: int}) -> E

fn firstOf[C: Indexable[E], E]({c: C}) -> E:
  return {self: c, index: 0} at
```

`Self` is the bounded type; the group's parameters are everything `Self`
cannot reveal. A container's ELEMENT type is the motivating case: nothing
recovers it from the container type alone, which is why every collection
contract needs this and no value contract does.

**The group's parameters are solved from the conformance.** In `firstOf`
above, `E` appears nowhere in the arguments, so no call site can infer it
the ordinary way. It is solved by unifying the requirement — `Self` read as
the concrete type — against the function that concrete type actually
declares, and whatever `E` must be for that to hold is what `E` is. This is
what an associated type does in Rust and Swift, reached through the group's
own parameters rather than a second declaration form. A satisfier is itself
usually generic (`fn at[T]({self: Seq[T], index: int}) -> T` serves every
element type), so it is instantiated first and the group's parameters read
off the result.

An argument written explicitly is a stated requirement, never a hole to
re-solve: `[C: Indexable[str]]` against a container of `int` is an error.

**A bound may be written on a parameter instead of a type parameter** —
`fn describe({item: Sortable})`, `fn firstOf[E]({c: Indexable[E]})`. This is
the same bound; it desugars to a fresh type parameter. A group's arguments
there are ordinary declared type parameters of the function, so nothing has
to guess whether `Indexable[int]` names a type or introduces one.

**Settled: the satisfying function may live in another module.** The open
question earlier drafts left here — whether the function(s) letting a
concrete type satisfy a group must sit beside that type's declaration — is
answered: they may arrive from anywhere, brought in by import. A group
declared in one module, a satisfier in another and a bounded verb in a third
is the arrangement a standard library is made of, and it is the intended
one.

Satisfaction stays IMPLICIT: a plain free function of the right shape
satisfies the group, with no attach statement and no `impl` block. A
satisfier covering many types is written once, generically, rather than once
per type.

*Implementation limit, not a language rule:* on the ODIN backend the
provider's module must not import the module declaring the group. Odin has no
late-bound symbol, so a requirement call is emitted qualified and the
abstraction's module imports the provider's — which Odin rejects outright as
a cyclic import if the provider imports the abstraction back (a plain
arrangement: the satisfier needs the group's own `Order` type). Putting the
shared types in a third module removes the cycle, which is the layout a
standard library wants anyway.

Nim and D have no such restriction. Nim binds a generic body's symbols at
definition scope, so a requirement is emitted with `mixin`, moving resolution
to each instantiation site — no import at all, and therefore correct in both
arrangements. D qualifies and imports like Odin but tolerates the cycle.

---

## Part 6: Correctness Features

### 6.1 Decision Tables

Multi-condition dispatch that the compiler verifies for completeness and
non-ambiguity, then compiles to a bitmask lookup:

```tuck
decision classifyPacket({urgency: u2, size: u12, encrypted: bool}) -> Action:
  | high  _     true  -> QueueSecure
  | high  _     false -> QueueFast
  | low   small _     -> QueueDefer
  | _     _     _     -> Drop
```

The compiler:
- Packs conditions into a `uint64` bitmask per row
- Verifies no gaps (unhandled input combinations)
- Verifies no overlaps (ambiguous rows)
- Emits a Nim `case` over a packed integer — zero branches at runtime

A column is `bool`, an enum, or a sum whose variants carry data; a row names the
variant, never its fields. A table returns data, usually an enum its caller
`match`es to pick a handling fn; a row does not name a handler (ruled 2026-12-22).

Large tables can be split into composed functions. One decision table calls another,
the compiler inlines and builds one combined bitmask table underneath:

```tuck
decision classifySize({bytes: u32}) -> SizeClass:
  | _ -> Small

decision routePacket({urgency: u2, encrypted: bool, bytes: u32}) -> Action:
  | high  true  Small  -> FastSecure
  | _     _     _      -> routePacket.fallback
```

### 6.2 Static Stack Depth Analysis

For non-recursive code, worst-case stack depth is computable statically.
Declare a budget on any function and the compiler verifies it:

```tuck
fn processISR({event: SensorEvent}) -> void [irq_safe, stack: 128]:
  ...
  # compiler verifies: this fn + all callees use ≤ 128 bytes of stack
```

Algorithm: DFS over the call graph in the IR, summing frame sizes. Recursive calls
are flagged: a fn with a stack budget cannot recurse, since its depth would be
unbounded. The result is a
certification-grade guarantee with zero runtime cost.

### 6.3 Complexity Limit — ruled, not yet enforced

The intent: a cyclomatic complexity limit of ≤ 5 and approximately 10–15
executable lines per `fn`, as a compile error rather than a linting
suggestion, so every function reads like pseudocode, fits in your head, and
is auditable for certification. It forces high-level architecture to remain
pure wiring diagrams.

**Status: not implemented.** `tuck check` measures nothing today and rejects
no program for being too complex, at any size. The ceiling is real only for
the *compiler's own Nim source*, where `tools/cc` measures it against a
budget in the test suite — that tool parses Nim, not Tuck, so it cannot be
pointed at user code as-is.

Until it lands, treat the limit as a convention the corpus follows rather
than a guarantee the compiler provides. When it does land it applies to
`fn` declarations; the ceiling for a `decision` table is its row count, which
the table's own exhaustiveness/overlap checking (§6.1) already bounds.

---

## Part 7: Memory

### 7.1 Values

**Everything in Tuck is a value.** Records, sums, Arrays, `Seq[E]`, `str`,
`T?` and `T!` are values, and so are handles. A program has no references and
no addresses, and it cannot observe where a value lives: on the stack, on the
heap, or only in registers. Those are the compiler's choices (§7.5), not the
program's. Programmers reason about values; the compiler is free to make them
cheap.

**A parameter is an immutable binding of a value.** A function may read its
parameter and may copy it; it can never write through one to the caller's
record. `..` on a parameter is a compile error (`TK-TY15`) naming the fix:

```tuck
fn afterFee({acct: Account, fee: int}) -> Account:
  var s = acct              # copy first...
  s ..balance {acct.balance - fee}
  return s                  # ...and hand the copy back
```

Without this rule a function that reads like a question ("what *would* the
balance be after a fee?") could answer it by changing the caller's account —
and since the caller has no syntax marking the call as mutating, nothing at
the call site would hint that it happened. That is the bug class value
semantics exists to remove, and it is the last way a name could reach memory it does
not own (see "Prefer Removing the Vocabulary", Part 1).

Two exceptions, both mutating state the callee **owns** rather than a
caller's value: an object member mutating its own `self` (§5.1), and an actor
handler mutating its own fields (§9.1).

**Identity, where a program needs it, is a handle.** Some data must be
reached from more than one place: a node in a graph, an open file, a pooled
buffer. For those, a program declares a store and holds handles into it: plain
values, copyable and comparable.

| Store | A handle names | Section |
|---|---|---|
| `pool` | one of N fixed slots | §7.2 |
| `slab`, `arena` | a cell; complex data structures are built from these | §7.3 |
| the resource registry | an open file, socket or similar | §7.4 |

Two copies of a handle name the same cell. That is the one designed place
where two names reach the same data, and it is visible in the type. A resource
handle is the exception: it is `[handover]` (4.4d), so it has one holder. A handle
whose cell was freed is stale; using one is a caught runtime error (slot index
plus generation counter, §7.3, §7.4).

**Pointers stay at the extern boundary.** A pointer-kind value (`cstring`, an
opaque C handle, `Buf`) may be produced and consumed at an extern boundary,
but never stored in a record, returned into ordinary code, or held past the
expression that obtained it (`TK-TY07`, `TK-TY08`). This is not merely an FFI
convention: it is what keeps the no-aliasing guarantee true at the one place
the language cannot see the other side of.

**Bytes cross to C in guarded buffers** (ruled 2026-12-30). A C fn that reads
or writes bytes declares each buffer with the parameter that carries its size,
and says how its bytes come back:

```tuck
extern [c, header: "zstd.h", lib: "zstd"]:
  fn ZSTD_compress({dst: BufWrite [size: dstCapacity], dstCapacity: usize,
                    src: BufRead [size: srcSize], srcSize: usize,
                    compressionLevel: i32}) -> usize [gives: dst, length: result]

fn small({data: Seq[u8], room: int}) -> Seq[u8]:
  let r = {dst: room, src: data, compressionLevel: 3} ZSTD_compress
  return r.dst
```

Tuck calls it with the bytes to read and the room to write, never a pointer
or a size: the sizes are filled in, and the call gives `{result, dst}`.
Behind it the runtime maps each buffer for that call alone: what C reads is a
copy in read-only pages, what it writes is fresh pages, and an unmapped page
lies on each side. So the processor stops C at its first byte past a buffer,
at a write to what it only reads, and (the pages lose all access when the
call returns) at a later use of a pointer it kept, and names the buffer:
`` tuck: guarded buffer `dst` of ZSTD_compress (512 bytes): C reached past its
end, at byte 512 `` (a fault anywhere else is left as it was). The bytes come back as a
copy of the length C reported, and only if it fits the room. `length:` is
`result`, or the written buffer's size parameter, which C then writes through
its address (zlib's `uLongf *destLen`). One buffer at most is written; each
`size:` names an integer parameter used by that buffer alone (`TK-PA24`). A
board and a kernel module map no pages, and are refused (`TK-TG01`). What a
guarded buffer cannot stop is C writing through some other pointer of its own;
an interface that keeps pointers between calls (zlib's `z_stream`) is not one
it can describe, and stays behind `extern [impl: ...]`.

**How Tuck reaches the machine.** Three mechanisms, all declared:
- `extern [impl: nim "...", odin "...", d "...", c "..."]` binds each backend's own
  library;
- `extern [c, header: "..."]` binds one C source on every backend;
- `register` and the hardware declarations (Part 8) give memory-mapped I/O
  an explicit layout, permissions and bit fields.

The layout of an ordinary record is not specified (open: see §7.5).

**Hosted and bare metal.** Some capabilities need a hosted OS: the
concurrency runtime's `mmap`-reserved stacks and its epoll/kqueue reactor
(Part 9). They are marked as hosted where they are specified. Everything else
in this part is available on every target.

### 7.2 Static Memory Pool

Fixed-size object pool. Known at compile time, zero fragmentation, O(1) acquire:

A pool is **N slots of an arbitrary type** — not necessarily an array. Byte
buffers are the embedded case; records are the §7.4 case (files, connections).

```tuck
pool UartBuffer  = Array[64, u8] [count: 8]   # 512 bytes, statically allocated
pool Connections = Connection    [count: 16]  # records pool the same way

let buf = UartBuffer.acquire     # ?UartBufferHandle — the pool may be exhausted
if not buf.ok:
  return
let dst = UartBuffer.addr {h: buf.value}      # the cell's bytes, for an extern
{p: dst, n: 64} uartReceive                   # the hardware fills the cell
let got = UartBuffer.read {h: buf.value}      # ?Array[64, u8]
UartBuffer.release {h: buf.value}
```

`acquire` yields a **handle**, not the cell: it names which cell and which
tenancy, so `release` frees exactly that cell and a stale handle is a caught
error rather than a write into someone else's slot. Each pool's handle type is
its own (`UartBufferHandle`), so one pool's handle is a type error in
another's operations. The cell is reached through the pool:

- `Pool.read {h}` → `?T`. A cell **starts absent** and reads absent until
  something writes it, so the zeroed storage beneath is never read as a value
  of the element type — which could break that type's invariant (#42).
- `Pool.write {h, value}` stores a value; the value is a construction,
  validated where it is built, so every present cell satisfies the invariant.
- `Pool.addr {h}` → `Buf`, the cell's bytes, for an **extern only** — the one
  pointer Tuck code makes (DMA, an ISR). Anywhere else is TK-TY08; a pool
  whose element carries an invariant has no `addr` (TK-TY31), since memory an
  extern fills is never checked. The cell is present from then on.
- `Pool.address {h}` → `u32`, the cell's address as a NUMBER for a DMA
  register, as `buffer.address` is (ruled 2026-11-24): never a pointer, so
  any code may hold it; the same TK-TY31 rule, a barrier first, and the cell
  is present from then on. A pool of `Array[512, u8]` is a set of DMA
  targets, each acquired for one transfer and released after it.
- `Pool.release {h}`.

A handle whose tenancy has ended stops the program with `TUCK POOL:` and exit
status 1, on every backend.

The declaration reuses the `X = <type> [attrs]` shape: the element type is
explicit, `count` fixes the number of slots. There is no `size` knob — the
footprint follows from the element type, and restating it would only drift.

`acquire` yields `T?`: exhaustion is absence, handled like any other optional.
There is no `or return` unwrap — `and`/`or`/`xor` are strictly boolean, and a
`T?` is not a boolean: presence is tested with `.ok` (`if a.ok and b.ok:`).
Ruled 2026-09-27; a `T?` operand used to read as "is present".

Every operation goes through the **pool**, not the value: the element may be
a primitive (`Array[64, u8]` carries no methods), so a `v.release` method form
cannot work in general.

`count` is **required**. A pool without one has no static footprint, which is
the entire point of §7.2 — unlike §7.4's registry, whose `cap` is optional
because an uncapped table may legitimately grow. Exhaustion needs no
`on_full` policy either: it surfaces as absence, and the caller decides what
that means (retry, shed, log). That knowledge lives at the call site, not the
declaration.

`pool` is its own declaration form, like `registry` and `arena` — the name
denotes the *container*, not a value of the element type, so it cannot be a
type attribute (`Buf.acquire` yielding a `Buf` would be circular).

Internally: a static array of cells, a tenancy counter and a state (free /
absent / present) per cell. `acquire` is a scan for a free cell; the other
operations are O(1) through the handle.

### 7.3 Slabs and Arenas — references by index

Everything else in Tuck is a value: a child inside a parent belongs to that
parent alone. A **slab** gives back what values cannot say — identity (a
cursor, a parent pointer), sharing (two parents, one child) and cycles (a
ring, a graph) — without a pointer, and an **arena** is one lifetime over
many slabs. Designed in `thoughts/shared/plans/2026-09-29-slab-proposal.md`
and ruled 2026-09-29.

#### Slabs

```tuck
type Node:
  data: int
  prev: NodesRef?
  next: NodesRef?

slab Nodes = Node                          # chunked: grows, cells never move
slab Small = Node [count: 64]              # a fixed array; `new` is ?NodesRef
slab Flat  = Node [storage: contiguous]    # one growable array
```

`Nodes.new {data: 1, prev: none, next: none}` builds the element in a cell
and returns a `NodesRef` — 8 bytes, a 32-bit cell and a 32-bit tenancy, an
ordinary value of a type of its own (an `EdgesRef` is not a `NodesRef`).
`r.data` reads and writes the cell; `Nodes.get {r}` / `Nodes.set {r, value}`
copy the whole value out and in; `Nodes.free {r}` frees the cell;
`Nodes.live {r}` asks whether `r` is still current; `Nodes.reset` frees every
cell in O(1); `Nodes.count` counts the live ones. A link is `NodesRef?`, and
`none` writes "no link yet".

Freeing is explicit — no reference counting, no collector — and it is safe:
a freed cell's next tenant gets a new tenancy, so a stale reference never
reads it. Using one stops the program with
`TUCK SLAB [Nodes]: stale reference to cell N` (exit 1), identically on every
backend. Cells never freed are reported at exit, unless the slab says
`[leaks: ok]`.

Storage never makes a program wait: the default is chunks of 64 KiB under a
fixed two-level directory, allocated when first needed and never copied
(measured: `benches/SCORES.md`, "Slab storage").

**Ownership.** A slab belongs to where it is declared — at top level to
main's thread, inside an actor to that actor. Only its owner touches it,
through any chain of calls (TK-AC08), and a reference never crosses an actor
boundary (TK-AC09). An object cannot declare one (TK-ME03): it is a value.

#### Arenas

```tuck
type Header:
  len: int

type Body:
  bytes: int
  head: FrameRef[Header]

arena Frame [size: 4096]

fn handle({len: int}) -> int:
  let h = {len: len} Header
  let hr = Frame.new {value: h}       # ?FrameRef[Header]
  if not hr.ok:
    return 0
  let b = {bytes: 10, head: hr.value} Body
  let br = Frame.new {value: b}
  if not br.ok:
    return 0
  return br.value.bytes + br.value.head.len
```

An arena keeps one slab per element type its `new`s name, and `Frame.reset`
resets them all — there is no per-cell free, which is what makes it an arena.
A reference kept past a reset is stale and stops the program if used ("cannot
outlive the arena", checked at run time; a static check that proves it never
fires can come later). `[size: N]` is a byte budget: each `new` charges the
cell's size as the compiler counts it from the Tuck type — the same on every
backend — and is absent once the budget cannot cover it; `reset` gives it
back. A `FrameRef[T]` names its element type nominally, since the element
picks the slab.

An arena is a declaration and a lifetime, used wherever the program needs it
(ruled Q5). The earlier block form — `arena X [size: N]:` followed by
statements — is refused (TK-PA18). `examples/13-arena-mem.tuck` is per-packet
scratch space in an arena; `examples/48-slab-references.tuck` a doubly linked
list, a tree with parent links and a graph with a cycle.

#### The memory features' state

- **§7.2 `pool` works.** Verified behaviourally, not by inspection: a pool
  with `count: 2` hands out two, reports absence on the third, and recycles
  after a `release`, identically on Nim, Odin and D.
- **§7.3 slabs and arenas work** on all three backends, run-gated
  (`tests/suites/slabs.nim`, examples 13 and 48), including the memory a
  cell's value owns on Odin, which has no destructors.
- **§8.1 `register` works on all three backends.** Each emits a mutable
  pointer at the MMIO address, named shift constants, and get/set accessors
  doing the mask/shift arithmetic. Nim used to hand the layout to a
  `registerMMIO` macro in the runtime instead, and the two halves disagreed
  about what they produced — the macro made standalone procs and a
  field-less ref object while codegen emitted a field access, so every
  register read and write failed with "undeclared field". Ruling 2026-09-12:
  drop the macro, emit ordinary code like the other two. One shape to
  understand, and the call sites are shared.

That §7.3 went unnoticed for so long has one cause, recorded here because it
applies to every hardware-facing feature: an example with no `fn main` is a
LIBRARY build, so `tuck build` stops after emitting and the emitted code is
never handed to nim/odin/dmd. Example 13 has a `main` now, and is run-gated.

### 7.4 The Resource Registry

Scope-based RAII is the wrong model for OS resources. A hot loop that opens and
closes a file or socket per iteration thrashes on syscalls; the true mental
model is the one the OS itself uses — a global table of handles (the process fd
table). Tuck makes that table explicit: every acquired OS resource lives in a
global, per-kind registry inside the runtime. Nothing is ever lost, even under
GC; cleanup is policy, not accident.

**Declaration.** Resource *kinds* are user-declared, an open set — a UDP
library declares its own kind the same way a module declares its error enums:

```tuck
resources:
  net  = Socket [cap: 10_000, policy: lazy, on_full: error, sweep_batch: 100]
  file = File [cap: 8]
  udp  = Socket           # no cap: unbounded
```

Each kind says what its table HOLDS, as `slab Nodes = Node` does.

The knobs constrain each other, so this is one COHERENT combination rather
than a menu to pick from freely: `sweep_batch` sizes the watermark sweep, and
`lazy` is the only policy that runs one — hence `net` naming it. `on_full`
likewise needs a `cap`, because an unbounded table never fills. The compiler
rejects the pairs that could never mean anything together.

`cap` is optional. Without it the table grows (the OS ulimit is the real
bound); with it the declared `on_full` policy applies and standalone targets
back the table with a static array — the cap becomes a link-time memory
budget, and on hosted servers the explicit shed-load point (the
`worker_connections` knob, in the language). The cap is also the leak alarm:
a table that fills is a bug surfacing early, not an OOM three days in.

**The table holds objects; the program holds handles** (ruled 2026-12-29).
`acquire` puts an object in the table with the fn that closes it, and answers
with an opaque handle: a plain value (cell + generation), freely copied, every
copy reaching the one object (§7.1):

```tuck
type File:
  fd: int
  unsaved: str

fn closeFile({f: File}) -> void! [io, error: IoError]
```

```tuck-rejected
let @h = acquire f, file, :closeFile  # object, kind, closing fn: always all three
h.value.unsaved = "..."               # the one object, in one hand
finish @h.value, file                 # handed back to the table
```

The closing fn is named where the object is made, so whoever finishes it need
not know how. It takes the object as it is by then, and may write out what is
unsaved, count, or finish another handle the object holds. A kind with nothing
to close names an empty fn. A stale handle is a caught error, never a use of
the wrong file: the fd-reuse bug class is closed by construction. The table
is one global per kind for the whole program, a row per object: main, actors
and library code all acquire into it and finish from it, and the runtime locks
what changes it. A handle is a plain value naming a row, unrelated to anything
the object holds (a socket's number is a field of the object). A handle is
`[handover]` (4.4d): it is never copied, it is in one hand at a time, and it
is handed over exactly once on every path, by `finish`, a store, a send, a
return or `discard @h`. A path that never does is refused, and so is a look at
it after it is handed over. Sent to an actor it is the actor's, so two threads
never use one object (ruled 2026-12-30).

Whoever keeps a handle may ask whether its object is still open, by a match
whose arms are `Open` and `Closed` (or `_` for the one not named), or by `h is
Open`:

```tuck
match h:
  Open: h.unsaved = "..."
  Closed: {text: "gone"} printLine
```

**Acquire sites** are marked in the effects bracket, on extern signatures and
plain functions alike, and are declared exactly like effects (§3.7 —
explicit, not inferred; a fn returning a resource it did not finish must
declare the marker itself, same as any other effect):

```tuck
fn open({port: u16}) -> UdpSocket! [io, resource: udp]
```

An unknown kind in `[resource: k]` is a compile error, same as an undeclared
error enum.

**`finish` ends the object**, normally from a `defer:`. Every copy of the
handle is dead at once, under every policy, and the closing fn runs exactly
once. When it runs is the declared policy (mirroring the `errors` declaration,
§4.9):

- **strict** — at the `finish`. Deterministic; the embedded/debug default.
- **lazy** — at a sweep, once the table passes a watermark (~75% of cap), or when
  an `acquire` finds it full.
- **exit** — at the program's end.

An error the closing fn returns goes to the program's `on unhandled` handler,
and the object is finished whatever it said: the language does not try again.
A closing fn that should retry does so itself, and a program that must not lose
data saves first and finishes when that worked. A second `finish` is a compile
error where the checker sees it, and does nothing where it does not; any other
use of a finished handle is a compile error, or stops the program.

**Sweeping is inline — no thread, no background actor.** The trigger lives in
`finish` itself: it also checks (in lazy mode)
whether the table has reached the watermark, and if so closes synchronously
right there — all finished entries, or in user-specified batches
(`sweep_batch: 100`). So eviction happens mid-loop, deterministically, inside
the mark: a loop acquiring 10,000 times against a cap in the thousands never
blocks — each iteration's defer marks, and the marks themselves reclaim once
the threshold trips. Amortized, lock-free. An explicit `kind::sweep` call
exists for scheduled cleanup, and a dedicated sweeper actor is a possible
opt-in once actors land — never a requirement. Only finished entries are ever
reclaimed; there is no time-based eviction of live resources. Close-all (exit
or shutdown) runs in LIFO registration order:
files flush before their directories close, TLS shuts down before its socket.

**Static tracking.** The checker verifies scope-locally that every acquire
ends in exactly one of: a `finish`, or an escape into the registry (storing
or returning the handle). Escape is always sound — the registry guarantees
close-at-exit — so no whole-program alias analysis is needed; the global table
is the safety net that makes the local analysis sufficient. There is no
refcount: resources are single-owner, one bool. Debug builds print an
`OPEN RESOURCES (n)` report listing unfinished entries with their acquire
sites, in the same spirit as the PENDING and SHORTCUTS reports.

Both models coexist: `defer` for genuinely scoped lifetimes, the registry as
the safety net underneath everything.

**Status, 2026-09-14**, stated here for the same reason §7.2's siblings state
theirs — the design above is not all in force yet, and lumping the built and
the unbuilt together would be dishonest:

- **Built and verified.** The `resources:` declaration and every knob on it;
  `[resource: k]` validated and propagated as an effect; the registry table in
  all three runtimes with the three policies, the inline watermark sweep, LIFO
  close-all and the stale-handle catch; the per-kind handle type; the
  `OPEN RESOURCES` report and close-all at exit. `defer` landed with it, as a
  general statement on all three backends.
- **The registry surface is spelled** (ruled 2026-09-14) as a symmetric pair,
  `acquire <object>, <kind>, :<closing fn>` and `finish <handle>, <kind>` — one
  parser builds both. Acquire yields `?<Kind>Handle`; finish yields nothing.
  The kind is named on both and checked on both, so finishing into the wrong
  registry is a compile error rather than a runtime one.
- **The table holds the object and closes it** (2026-12-29, on all four
  backends, boards and kernel modules). Until then it held one raw number and
  closed nothing (#406); the `on_finish: flush | shutdown` knob went with it,
  since only the closing fn knows which field is the descriptor.
- **Not built yet:** `match h:` asking whether a handle is still open, and
  requiring that question of a lent handle after a wait.
- **A kind may NAME a PROTOCOL** beyond live/finished (ruled 2026-09-14):
  `db [cap: 4096, states: DbState]`, where `DbState` is a sealed sum type with
  a `transitions:` block — a database connection moving
  `Open -> InTransaction -> Closed`. The two are decoupled because they have
  different OWNERS: a `resources:` block is a deployment decision (which
  tables exist, how large, which policy) that a library cannot answer, while
  the protocol of an OS service is the library's, and an app that could
  restate it could restate it differently. The library writes only the
  states — an ordinary §4.4 sum type — never the handle, which the compiler
  still supplies. Initial is the first state and terminal is the one with no
  outgoing edge, both derived rather than declared. The machine is checked for
  what a *resource* needs: `states:` naming a sum type that carries edges,
  edges naming real states, exactly one closing state, every state reachable
  from the initial one, and the closing state reachable from every state — a
  live cycle with no exit is a handle that cannot be closed. The registry is
  untouched: the emitted handle and the table are unchanged.
  **Validated, not yet tracked:** narrowing a handle *through* the machine
  needs a way for a library operation to say which edge it walks, which is a
  further ruling. Notably it will not need the deferral below: under a copy
  both bindings narrow independently, so a stale `finish` is a *missed* error
  rather than a false rejection, and the generation check catches it.
- **A kind may be declared by more than one site, one knob each** (ruled
  2026-09-14). The library that wraps the service declares its protocol and
  what the table holds; the app declares how many and under which policy, a
  deployment question no library can answer. The rule is per KNOB, and a later
  site OVERRIDES an earlier one: a library ships a working default and the app
  deploying it knows its own box. That is not file order — modules are
  dep-first, so "later" means the importer overrides the imported, and adding
  an unrelated import cannot move the answer. `states` and the held type
  are the exceptions and refuse a second setting: a protocol is what the wrapped service DOES, not a
  default an app could know better. Coherence (`on_full` needs a `cap`,
  `sweep_batch` needs `policy: lazy`) is therefore checked on what the
  overrides LEFT: a library's `[on_full: error]` is incoherent alone and
  becomes correct the moment an app adds a cap, and a library's `sweep_batch`
  stops meaning anything if an app overrides the `policy: lazy` that sized
  it. The table is emitted at the first site in dependency order,
  which is a dependency of every later one — it has to be, since a library's
  own acquire site calls into that table.
- **Built, as a warning (TK-RS12, 2026-10-27):** the conservative half of the
  static acquire-must-finish check. A local holding a handle whose only use
  is testing `.ok` is reported where it is bound: never finished, returned,
  passed on or stored. Any other use counts as handling it, so the check
  never fires on a handle that goes somewhere. A warning, because OPEN
  RESOURCES at exit is a report too and a program may hold a handle to the
  end on purpose. Path-sensitive checking (finished on one branch, not the
  other) is not done; `defer: finish` is the idiom that makes it moot.
- **Deliberately deferred:** single-owner (non-copyable) handles. They would
  make per-variable state tracking *complete* — turning use-after-finish into
  a compile-time error rather than a caught runtime one — but this section
  does not ask for completeness, and that is an affine-types feature for the
  language as a whole rather than a resource one. A future ruling.

`docs/resources.md` is the implementation record, including the four questions
this section left open and what the compiler settled them as.

---

### 7.5 What the compiler may do with a value

**The as-if rule.** A program behaves as if every binding, assignment,
argument, return and `send` made a fresh copy. The compiler may pass by
reference, move instead of copy, keep a value in registers or delete it, but
only where no program could tell the difference. Every backend is held to
this one rule. A difference a program *can* observe is a compiler bug.

**Three rules a program can observe.**
- **Order.** Operands are evaluated left to right, as written. This matters as
  soon as one has an effect (`[io]`, a `send`, a member that changes its
  `self`). The compiler reorders only operands that cannot affect each other.
- **Aliasing within one call.** If a call writes a place in place (a member
  that changes `self`, `x[i] = v`, an in-place append) and also reads that same
  place by value, the by-value read sees the value from before the write.
- **Messages.** A `send` gives the receiver its own copy of the payload. After
  the send the sender's value and the actor's value are unrelated (§9.1).

**The cost model.** Programs cannot see memory, but they feel its cost:

| Situation | Cost |
|---|---|
| passing a value to a parameter | free at any size on Nim and Odin; a struct copy on D today (open, below) |
| the last use of a local, in a binding, a return, a container or a `send` | a move: no copy |
| any other stored use | a copy, and a deep one: a nested `Seq` or `str` is copied too |
| a string literal | static: never copied out of, never freed |
| a handle | a few words; copying one never copies its cell |
| freeing | at the end of the owning scope on every exit path; an overwritten value is freed after its replacement is built |

"Last use" is in written order, per path: a value moved on one branch and kept
on another is right on both.

**What differs between backends.** Results never differ. Time and memory can,
because each target has its own memory model, which is why benchmarks report
per backend:

| | Nim | Odin | D |
|---|---|---|---|
| a large record passed | by hidden reference | by value; Odin parameters are immutable, so the compiler may pass by pointer | by value, a real copy (a member's `self` is `ref`) |
| copy | Nim's `=copy` hooks | emitted copy procedures | emitted deep `.dup` |
| free | Nim's `=destroy`, at scope end | emitted, via `defer` at the declaration | D's collector: not prompt, so peak memory runs higher |

**Where the rules are written.** The compiler implements this section through
ten ownership rules (borrow or sink, move at a final use, consuming
parameters, drop once, reset after a move, per-type glue, order, aliasing,
sends, and a checker), ruled 2026-10-05 in
`thoughts/shared/plans/2026-10-05-ownership-rules-proposal.md`. They are the
compiler's contract, not the language's. They are checked, not trusted: an
ownership checker verifies that every owned value is moved or dropped exactly
once on every path, and `TUCK_TRACK` checks the same at run time.

**State, 2026-10-10.** The deep copy of a nested owning value and the
drop-on-every-exit rule are the behaviour after the switch to those rules
(the proposal's §8 step 4.1). Until then the pins A39 and A41-A45
(`tests/suites/known_bugs.nim`) are open: owned values the Odin tree does not
free. Open questions — record layout, passing on D, prompt frees on D — are
tracked in #104.

## Part 8: Hardware

### 8.1 Register Declarations

Type-safe MMIO. The compiler knows which bits are readable, writable, or
read-with-side-effect:

```tuck
register RCC_CR at 0x40021000:
  HSION:   bit 0     [read, write]
  HSIRDY:  bit 1     [read]           # read-only — writing is a compile error
  HSITRIM: bits 3..7 [read, write]
```

`volatile` is implicit on all register fields. Writing to a read-only field is a
compile error. Reading a write-only field is a compile error.

Register declarations can be generated from vendor-supplied CMSIS-SVD files. One
SVD importer gives type-safe register access for the entire ARM Cortex-M ecosystem.

### 8.2 Compile-Time Size Assertions

```tuck
static_assert sizeof(MqttHeader)      == 2
static_assert alignof(DmaBuffer)      == 4
static_assert offsetof(EtherFrame, ethertype) == 12
```

`offsetof` is included because field-offset bugs in protocol implementations are
common and invisible without it.

### 8.3 `when` Conditionals

Compile-time platform selection. No preprocessor, no `#ifdef` soup: a
non-matching block's declarations do not merely fail to run, they are
dropped from the module before typecheck ever sees them — never checked,
never emitted, as if that block had not been written.

```tuck
when TARGET == "stm32f4":
  fn initClock() -> void: ...
when TARGET == "rp2040":
  fn initClock() -> void: ...
```

`TARGET` is set by `--target:NAME` on the `tuck` CLI (any command); resolved
at module load, before any other pass runs, so it applies uniformly whether
the module came from a fresh parse or the AST cache — the cache itself
stores `when` blocks unresolved, precisely so it stays correct across runs
that pass different `--target:` values rather than serving one run's
resolved tree to a differently-targeted one. With no `--target:` given, every
`when` block is dropped (fails closed, rather than guessing a default
platform). v1 supports exactly the shape shown — `TARGET` compared against
one string literal — not a general compile-time boolean expression; there is
no `elif`/`else` form.

### 8.4 Bare Metal (experimental)

A program can be built freestanding for a Cortex-M microcontroller
(`tuck build FILE --board:NAME`, a board under `boards/`) and run under QEMU
(`tuck sim FILE`; `docs/bare-metal/`). What holds today, each
pinned by a suite:

- **The profile:** stackless tasks (§9's frames; no mmap, no threads, no
  reactor), the Nim backend, picolibc for the C runtime. `--frames:static`
  (§9) is the intended default once spawned tasks get static homes.
- **`register`** declarations (§8.1) compile to volatile accesses and may be
  generated from CMSIS-SVD (`tools/svd2tuck/`), across module boundaries.
- **`critical:`** masks interrupts and restores the state it found on every
  exit (nesting, `return`, `break`), on all three backends. On a board it
  masks only as much as it must: the compiler finds the state the block
  touches (through its calls), the bound handlers that share it, and raises
  BASEPRI to the most urgent of their priorities, so a more urgent handler
  that shares nothing still runs. When that cannot be known (a call into an
  extern, an unbound or priority-0 sharer, a block outside the entry module)
  it masks everything (PRIMASK), as it always does on Cortex-M0.
- **`[irq]`** marks an interrupt handler. Code reachable from one may not
  allocate, send or wait (TK-EF05/07/11), may not leave an error to the
  `errors` policy or call a stub (TK-PO04, §4.9), and state it shares with
  normal code is reported by `tuck audit --isr` and refused by
  `--isr-check:error` (TK-EF10); two handlers at different bound
  priorities sharing state need the less urgent one's access in `critical:`
  (TK-EF13). `bind` makes a handler a vector entry (Part 10).
- **Failures are loud:** a failed runtime check prints `PANIC:` and traps; a
  fault is decoded to the Tuck line (`tuck decode-crash`, TK-CR01); a run's
  exit status is `main`'s return value.

Not yet: real interrupts, a timed wait that parks a task (§9: waiting on
hardware without a reactor is not designed), write-1-to-clear register
fields, Odin and D on metal. The order is `docs/bare-metal/ROADMAP.md`.

---

## Part 9: Concurrency

**Runtime note, re-ruled 2026-11-10 (#216).** Stackless is the default
implementation of this part, and stackful is kept behind a flag. The history
of the decision:
* **First draft:** stackless coroutines — a compiler transform turning each
  `[io]` yield point into a state-machine variant.
* **2026-08-05:** that draft was dropped in favour of stackful coroutines
  over one vendored C library (minicoro), shared by every backend. The worry
  was that two independent hand-written transforms would drift apart on
  switch semantics.
* **2026-11-10:** the transform exists now, and it is done **once**, on the
  checked AST, with every backend only printing its result
  (`docs/stackless-concurrency.md`). So the reason for the earlier ruling is
  gone.

What the default does:
* **Frames:** a fn that can pause becomes a frame (its locals) and stages
  (the code between pauses). A pause returns to a driver loop.
* **Waits:** a statement that waits inside the runtime borrows a pooled
  minicoro stack while it waits.
* **Speed:** spawn plus await of a task went from ~4.8 µs to ~22 ns.
* **Unchanged:** the semantics below.

`--concurrency:stackful` keeps the coroutine-per-task runtime, which is the
one to debug with.

**The reactor is a hosted-OS capability (§7.1)**: the epoll/kqueue reactor
that drives I/O readiness, and the `mmap`'d stacks that stackful tasks and
helper stacks use, all assume a hosted OS. A bare-metal Cortex-M0 has
neither.

**The frames are not a hosted-OS capability.** `--frames:static` (#219)
builds a program in which every frame is embedded: in its caller, its
awaiter, `main`'s stack or an actor's slot. The build fails, naming each
reason, if a frame would come from the heap or a statement would borrow a
helper stack. That is the bare-metal path: tasks that compute and yield,
frame calls, and actors that wait only on mailboxes.

Waiting on hardware without a reactor is not designed yet. Today any I/O
wait needs one.

### 9.1 Actors

Long-lived isolated state machines, one instance per declared type (a
singleton — there is no separate construction step, no reference to hold).

The name borrows the actor vocabulary (mailbox, message, handler), but an
actor is closer to a **service**: a data-processing singleton that receives
copied messages, runs on the coroutine scheduler and reactor, and owns its
state outright. Something that needs many independent instances is a task
(§9.2), not an actor.

**A `fn` in an actor is a member; an `on` is a message.** A member reads and
writes the actor's fields, may return a value, and is called only by the
actor's own handlers, `on select` arms and member fns — the code that runs on
its thread, one message at a time. Called from elsewhere it would race the
actor's own handlers, so that is refused (TK-AC04), as is a `send` naming a
member (TK-AC05) and an `on` handler called like a fn (TK-AC03): a handler is
a message, and is sent.

```tuck
actor Acc [queue: 8]:
  total: int = 0

  fn addIt({n: int}) -> int:     # a member: the actor's own code calls it
    total += n
    return total

  on add({n: int}):              # a message: `Acc send add {n: 5}`
    {n: n} addIt discard
```

Because nothing constructs it, **every field has an initialiser** — the value
the singleton starts with — **or is `T?`**, which starts absent (TK-TY35,
ruled 2026-09-28, #85). A field with neither started at whatever the host
zero-fills, and a handler that read it before anything wrote it read that
zero as data. A plain `T` assigned into a `T?` field is stored as present.

**Each actor runs on its own OS thread**, with its own scheduler and its own
I/O reactor, and a static ring-buffer mailbox. An actor is a SERVICE: it is
started before `main` runs and it outlives every call into it. `main` does not
have to yield, poll or drive anything for an actor to make progress — the
thread is already running, blocked on its mailbox, and a `send` wakes it.

This is why an actor and a task differ in more than lifetime. A task is a JOB:
a coroutine on `main`'s thread, where `[io]` is a cooperative yield and the
scheduler hands control to the next task. An actor is a SERVICE: a thread,
where `[io]` suspends that actor alone and nothing else notices.

```tuck
actor UartDriver [queue: 8]:
  txBuf: Array[256, u8] = [0; 256]    # the fill form: 256 zero bytes

  on send({data: Seq[u8]}) -> void:
    txBuf.copyFrom {data}
    uart.flush {txBuf} [io]     # [io] → implicit yield, others can run

  on select:
    | timer.1s   -> {}:  {} heartbeat
```

An actor's `on select` arm is **one line or one call** (the call may sit on the
next line) and it is **void**: it names no return type, ends nothing and does not
`return` (TK-AC11, TK-AC12). Work that needs several statements is a member `fn`
of the actor that the arm calls. An actor is a **singleton server that lives as
long as the program**: it has no shutdown, stop or resume (TK-AC10). The mailbox
policy is `on_full`, liveness is `Actor.alive`, and an actor that must stop acting
holds a flag its arms check.

Any client can ask an actor whether it is alive with `Actor.alive {withinMs: n}`
or how long it took to answer with `Actor.pingUs {withinMs: n}` (microseconds,
absent on no answer). The probe bypasses the mailbox and runs no handler; the
actor declares nothing. Implemented; see LANGUAGE-OVERVIEW §10.

Only value types (copied) cross actor boundaries. No reference sharing across
boundaries. Queue (mailbox) size is a compile-time constant — storage is sized
from it at compile time, so a full mailbox is a fixed, known capacity, not an
unbounded allocation. `queue: N` means N messages may be waiting to be picked
up; the runtime double-buffers, so an actor may hold up to another N it has
already taken (the handover is an index flip, never a copy).

**What a send does when it finds the mailbox full is the program's choice**
(ruled 2026-09-28, #7), declared per actor as `[on_full: ...]`:

| `on_full` | the send that finds the mailbox full |
|---|---|
| `wait` (the default) | waits for room: the sender yields until the actor has drained |
| `drop` | loses the message |
| `assert` | stops the program, naming the actor (exit 1) |

```tuck
actor Journal [queue: 1024, on_full: drop]:   # losing a log line is fine
  lines: int = 0
  on log({text: str}):
    lines += 1
```

A send that fits costs the same under all three: the policy is consulted
only once a send has found the mailbox full. An actor cannot wait on its own
mailbox — it is the one that would make room — so under `wait` a send to
itself that finds the mailbox full stops the program instead. A cycle of
actors whose full mailboxes each wait on the next can hang; that is what
`wait` means, and why `drop` and `assert` exist. Any other word is TK-AC06.
An actor takes these two attributes, `queue` and `on_full`, and no others
(TK-AC07).

**Message priority** (built 2026-10-27). A handler marked `[urgent]` —
`on cancel() [urgent]:` — receives messages that jump the queue: the actor
takes every waiting urgent message before its next ordinary one, including
between two ordinary messages of a batch it has already taken. Two levels,
normal and urgent; numbered levels invite priority inversion. The marker is
the HANDLER's, because a priority on the actor would read as "this actor
before other actors", which the OS schedules. An actor with an urgent handler
carries a second mailbox of the same `queue` and `on_full`. The promise below
narrows to one sender's messages being handled in order within a level, which
is the point. `[urgent]` anywhere but an actor's `on` handler is TK-AC13.

**No order is promised between two senders** (ruled 2026-09-28, #84). When
two senders each send to one actor, which message it handles first is
whatever the runtime finds fastest, and it can differ by `--actors:` mode and
from run to run. A program that needs one message handled before another
sends both from the same place, or waits for the first (`waitUntil`) before
sending the second. Nothing is added to order them: an initialisation
barrier was the alternative, and it would cost every message.

#### Observing an actor: a snapshot, or the exact moment

An actor's public fields are readable from outside (`Progress.done`). That is a
deliberate departure from Erlang, Akka and Pony, where a process's state cannot
be named from outside at all and every observation is a request/reply round
trip. Tuck allows the read because it is what a display or a progress bar
actually wants, and a round trip for `done` would be heavier than the thing
being measured.

The price is that Tuck owns a question those languages never have to answer,
so it answers it in two tiers:

**A field read is a SNAPSHOT.** It is cheap, it is safe, and it is true as of
some recent moment. It is NOT ordered against your own sends:

```tuck
Tally send add {by: 1}
return Tally.n            # may be 0: the actor has its own thread and
                          # may not have handled the message yet
```

No exit-time wait can fix that read — it already happened. This is the same
property `tell` has in Akka and `!` has in Erlang; those languages simply make
the mistake unwritable, and Tuck makes it writable and says what it means.

**A predicate observes the TRANSITION.** When you need the moment a condition
becomes true rather than a sample of a value, hand the actor a predicate. It
evaluates it on its OWN thread, where the state is settled and unshared, and
wakes you when it holds:

```tuck
fn complete() -> bool:
  return Progress.done >= Progress.total

scheduler::waitUntil {pred: :complete}
```

Registration is a message, and it is registered BEFORE the sends it watches, so
the predicate is armed before the events it is waiting for and cannot miss a
transition that happened while an earlier message was being handled.

Three properties follow, and they are the ones a caller needs:

- **No race.** The predicate reads the actor's state on the actor's thread. No
  external read, so nothing to synchronise.
- **Ordered against your own sends.** The registration rides the same mailbox,
  and a mailbox is FIFO per sender — a promise (ruled 2026-09-28), unlike the
  order between two senders, which is none.
- **Free when unused.** An actor nobody registered a predicate with does no
  extra work per message. Thousands of sends stay thousands of sends.

The predicate must be effect-free, and that is checked rather than trusted: it
runs inside the actor after each message, so a predicate that did I/O or sent
messages would turn every message into unbounded work. (Ada's protected-object
entry barriers are the same construct and impose the same rule, but can only
make violating it a bounded error; Tuck has the effect system to reject it.)

It must also read exactly ONE actor's fields — the actor it is registered with.
A predicate over two actors is the racy case wearing a safe-looking spelling:
no single actor can evaluate it soundly.

**An actor may be generic.** A singleton and a type parameter are not in
tension: the parameter is forwarded to the actor's own fields, so an actor
whose machinery says nothing about what it carries can be reused for a second
element type instead of being written twice.

```tuck
import seq

actor Inbox[T] [queue: 16]:
  items: Seq[T] = []
  seen: int = 0

  on put({item: T}):
    items = {items: items, value: item} push
    seen += 1

fn main() -> int:
  Inbox[int] send put {item: 7}
  return Inbox[int].seen
```

**Implemented, 2026-09-17.** An actor field holds a bracketed type fine
(`items: Seq[T]` and `Array[4, int]` both parse and check); the earlier claim
that it could not was a misreading — the example that produced it named its
field `pending`, which is a keyword, so the rejection was about the NAME.

What was genuinely missing was the binding rule, and it is this: **an actor is
one singleton PER INSTANTIATION.** `Box[int]` and `Box[str]` are two actors,
each with its own mailbox, drain coroutine, singleton and registration. The
type parameter is substituted and the declaration cloned before typechecking
(`compiler/generic_actors.nim`), so every stage below — the checker, mangling,
all three backends — sees ordinary actors and none of them knows generic actors
exist.

The instantiation is written at the use site:

```tuck
Box[int] send put {v: 7}
let n = Box[int].last
```

A generic actor that nobody instantiates is refused (TK-TY28): there is nothing
to expand it against, so its fields name a type that does not exist. The one
exception is a template this module EXPORTS — see §2.3c — which survives for an
importer to instantiate at its own call site.

The type parameter list comes **before** the attribute list, and both are
optional: `actor Inbox[T] [queue: 16]`, `actor Inbox[T]`, `actor Inbox
[queue: 16]` and `actor Inbox` are all well-formed. Ordering is fixed rather
than free because `[T]` and `[queue: 16]` are both bracket groups and nothing
else distinguishes them — the same reason a `fn`'s generics precede its
attributes.

### 9.2 Tasks

Independent, object-like units of async work — as many as the program starts,
unlike an actor's one. Async operations with a defined completion. `[io]`-annotated function calls are
where a task may pause — no `await` keyword, no explicit `yield`. The effect system
IS the annotation:

```tuck
task fetchFeed({url: str}) -> !{feed: Feed}:
  let resp = http.get {url}    # [io] → the task pauses here while it waits
  resp.body parse              # pure → runs immediately, never pauses
```

**A call pauses its task only when it cannot finish now** (ruled 2026-12-25).
The call is tried first. What "cannot finish" means, per call:

| Call | Pauses when |
|---|---|
| `accept`, `recv`, `send`, `connect`, `fdRead`, `fdWrite` | the kernel has nothing to give or no room (`EAGAIN`, `EINPROGRESS`, `poll`) |
| `sleepMs` | the time asked for is more than 0 |
| a send into an `on_full: wait` actor | the mailbox is full |
| binding a task's result, `waitUntil` | it is not there yet |
| a file read or write | always: another thread does it |
| `printLine`, a clock read | never |

**No task starves the others.** After 16 statements in a row that might have
waited and did not, the task goes to the back of the queue once. A call into the
program's own foreign code (`impl:`, `emit:`, a C header) may block unseen, so the
task goes to the back of the queue before each one. The runtime also looks at the
timers and sockets every 64 steps even while something is always ready. On a
board, where a call has no stack of its own to pause on, a task goes to the back
of the queue after every such statement.

Pure code is not interrupted: a long loop with no `[io]` call keeps its thread.

Calling a task **spawns** it onto its own coroutine (runtime note above) — the
call returns immediately, and the caller does not suspend at the call site
itself; binding the task's result (`let r = {...} fetchFeed`) is what awaits
completion, and only there does the caller yield if the task has not finished.
A task's effects do not propagate to its caller (contrast §3.7's ordinary
call rule) — spawning decouples them, exactly because they now run on a
different coroutine on the caller's behalf rather than inline in its own body.

### 9.3 `on select` — Waiting on Multiple Events

Identical syntax in both actors and tasks. A one-shot branch in tasks, a looping
branch in actors:

```tuck
task handleConn({conn: Connection}) -> !void:
  on select:
    | conn.recv   -> {msg}:  msg.process
    | timeout.5s  -> {}:     conn.keepalive
```

**An arm is ONE line or ONE call, and void** (R10, ruled 2026-10-12). The call
may sit on the next line. The arms are the table a reader scans to see what the
actor or task waits on, so the work belongs in a helper fn the arm calls, not
in a block under the arm. An arm has no return type and no `return`
(TK-AC11, TK-AC12), and there is no `shutdown` arm (TK-AC10).

A task that wants a value out of a race sets a local in the arm and returns it
**after** the select:

```tuck
task race({fd: int}) -> {code: int} [io]:
  var code = 0
  on select:
    | read fd        -> {}:  code = 1
    | timeout {5.ms} -> {}:  code = 2
  return {code: code}
```

**A select with ONE arm is a plain await, not a race.** Both single-arm forms
are legal and lower to straight-line code: a lone `read` awaits that
descriptor, a lone `timeout` is a sleep.

**A fired `timeout` bounds latency.** The losing source is simply abandoned;
nothing waits for it (A16, fixed 2026-10-12).

### 9.4 The Scheduler

There is not ONE scheduler. There is one per thread, and a thread per actor
plus `main`'s.

**Within a thread, scheduling is cooperative.** Coroutines on that thread are
items in its ready queue, each gets one `resume` per tick — a switch onto that
coroutine's own stack (see the runtime note opening this Part) — and runs to
an `[io]` call that has to wait, or to the end of its turn (§9.2), then parks or
re-enqueues. Each thread has its own
epoll/kqueue reactor driving readiness for its own parked waits. No preemption
INSIDE a thread, so a handler or a task body runs to that point without
interruption, and the state it owns needs no lock against itself.

**Between threads, the OS schedules.** An actor's thread runs whether or not
`main` yields — that is the whole point of a service — so actors genuinely run
in parallel with `main` and with each other, and there are kernel context
switches between them.

Where they meet:

- `main`'s thread runs `main` and every task. A task is a coroutine, so `[io]`
  in a task yields to the next task.
- Each actor's thread runs that actor alone. `[io]` in a handler suspends that
  actor and nothing else — no other actor is delayed, and `main` never notices.
- The only shared mutable thing is the **mailbox**, which carries a lock for
  exactly that reason (it has since before actors were threads: "sends come
  from other threads").
- An actor with an empty mailbox BLOCKS on a condition variable rather than
  spinning. It costs nothing while idle, and a `send` signals it.
- At exit, `main` waits for every actor to reach quiescence — no pending sends,
  nobody mid-handler — before the process ends. Without that, `send` would be a
  race against `quit` and a fire-and-forget message could be lost, which is the
  same observable bug as never delivering it.

**This is a hosted-OS capability (§7.1),** as the runtime note above
already said of `mmap` and the reactor. Threads do not exist on a bare-metal
Cortex-M0 either, so requiring them concedes nothing that was not already
conceded — but it does mean the concurrency model as specified here is not the
bare-metal story, and a stackless bare-metal path remains separate future work.

---

## Part 10: The Event Registry

One per module, at most (ruled 2026-11-22: a driver declares the events it
raises), with names unique across the program. The entire event surface is
read in one place, `tuck audit FILE --events`: every registry, each event,
every raiser and handler. No dynamic subscriptions, no cascading, no invisible
control flow:

```tuck
registry AppEvents:
  | SensorFailure({port: u8, reason: str})
  | LowMemory({remaining: u32})
  | WatchdogWarning
  | UartOverflow({dropped: u16})
```

**Three operations:**

```tuck
# Handle — declare the one handler for an event, in a manager or actor
on AppEvents.SensorFailure({port: u8, reason: str}):
  {port: port, reason: reason} warnSensorFailed
  {index: port} restartMonitor

# Raise — signal an event from anywhere
AppEvents.raise SensorFailure {port: 1, reason: "timeout"}

# Query — poll current state
if AppEvents.latest is LowMemory:
  {} flushCaches
```

**Compiler guarantees:**
- Every event variant must have at least one handler — an unhandled event type is
  a compile error
- Multiple handlers for the same event are permitted and called in declaration
  order, which is deterministic and visible in the source
- A handler may not raise the same event it handles — trivial infinite loop,
  detected as a cycle at compile time
- `raise` only accepts variants declared in the registry — typos are compile errors
- The entire event surface is visible by reading two things: the `registry`
  declarations and the `on AppEvents.X` handlers, listed together by
  `tuck audit --events`
- An actor's `on AppEvents.X` receives the event as a message, in the actor's
  own context; raising never runs actor code on the raiser's stack
- `AppEvents.latest is X` is false until the first raise

**Delivery from an interrupt** (owner ruling 2026-11-22,
`docs/bare-metal/DESIGN-interrupt-events.md` §5). An event a driver raises from
interrupt code states how it travels to its handlers, which run after the
interrupt returns:

```tuck
registry UartEvents:
  | Rx({data: u8})  [stream, overflow: drop_newest]   # every one, queued
  | Overrun()       [signal]                          # repeats merge into a count
  | Level({v: u16}) [latest]                          # one slot, overwritten
```

A `[signal]` carries no payload (TK-RG08); only a `[stream]` names an overflow
policy, `drop_newest` or `drop_oldest`, because an interrupt never waits
(TK-RG09); code reachable from an `[irq]` handler may raise only an event with
a delivery kind (TK-RG10). The queue size is the application's, in `bind`:

```text
bind EXTI0 -> onRtcAlarm [priority: 3]
bind USART1 -> uart.onUart [priority: 2, queue: 64]
```

`bind LINE -> module.fn [priority: N, queue: N]` makes the driver's `[irq]` fn
that line's vector entry, sets its priority and enables it before `main`
(TK-BD01..06: an `[irq]` fn, each line and each fn bound once, settings in
range, a line the board has). The driver names no line, priority or size. On
metal a kinded raise posts (a ring of `queue`, a counter, a slot) and the
handlers run after the interrupt returns, from the scheduler; a hosted build
has no interrupts and delivers at once. `scheduler::runTasksUntil` is the
metal event loop: it runs what is ready and sleeps (WFI) until an interrupt.

**DMA buffers.** A DMA stream must be given an ADDRESS, and Tuck has no
address-of. A `buffer` is the one object whose address is a value:

```text
buffer DshotBurst: Array[34, u32]            # the linker places it
buffer AdcRing: Array[64, u16] at 0x2001F000  # or the application does
DMA1_S6M0AR.M0A = DshotBurst.address          # a u32, never a pointer
```

It is indexed like an array (`b[i]`, `b.len`). Its element is `u8`, `u16` or
`u32`, what a transfer moves (TK-BF01); an `at` address is aligned to the
element (TK-BF02), no two `at` buffers share a byte (TK-BF03), and it holds
at least one element (TK-BF04). On a board build an `at` buffer IS the memory
at that address; the build hands the span to the linker, which ends the heap
below it and fails the link if it overlaps `.data`/`.bss` or the stack
reserve. `.address` issues a data memory barrier first, so the stores that
filled the buffer are complete before a stream is started. A hosted build
makes every buffer an ordinary global. While a transfer reads or writes a
buffer, the buffer is LENT, and that is checked (TK-SY16, in every program):

```text
let lease = DshotBurst.lend                   # DshotBurst is the DMA engine's now
DMA1_S6M0AR.M0A = lease.address               # the u32 the stream takes
DMA1_S6CR.EN = true
for DMA1_S6CR.EN:                             # the stream clears EN when done
  discard
lease.release                                 # the CPU's again (a barrier)
```

A `Lease` is affine: used once (released, or handed on as an argument or a
message, whose receiver then owns it) and used on every path. Touching the
buffer while it is lent, lending it twice, an unnamed `B.lend`, using a
lease after its release, and a lease still live at any exit are errors. The
analysis follows branches, loops, `break`/`continue`, `return` and `defer:`.

**System declarations** (`docs/design/SYSTEM-DECLARATIONS.md`). A program
can declare how it works, beside the code: each part's contract (`device`:
the operations it `serves`, its `setup` operations, the events it `raises`,
upper `bounds:` and a `protocol:` over its operations), and the parts wired
together (`system NAME [strict]:` with instances that claim registers `hw:`,
`pins:` and an interrupt `line:`, edges `a -> b: op, Reg.Event`, `never a ->
b` and `never a ~> b`, and `chain a -> b -> c within N us`). Code names the
part it implements with `fulfils X` (a module), `fulfils: x` (an actor
attribute) or `[fulfils: x]` (a fn), the most specific winning. `tuck check`
holds the two to each other like effects, declaration against tags: the code
doing more is reported at the code (TK-SY01..07, 09, 11, 12, 14, 15, 17), the
declaration claiming more at its line (TK-SY08, 10, 13). A device's protocol
is checked as typestate at every caller (TK-SY15), a GPIO pin belongs to one
instance (TK-SY17). Warnings, unless the system is `[strict]`. `tuck system
FILE` prints the comparison and each chain's sum of upper bounds;
`--mermaid` draws it.

The layer also checks:
- **Edges carry lists.** Every edge names what it carries; a bare edge is TK-SY20, and the
  compiler infers the line to write (`--suggest`). `--manifest`, `--write:` and `--check:`
  keep the wiring as built as a reviewed file.
- **Protocol moves are explicit.** `enter x: S` writes each move: a call makes it possible,
  and the code enters it. `x is S` tests a run-time shadow of the state; a state the part's
  own events reach can be there at any time and needs that test (TK-SY15). `end:` names
  states where a part may be left.
- **Sessions.** `handle T [exclusive]` with `protocol per T:` checks each value of T on its
  own. T is a sum type with `transitions:` whose variants are the protocol's states (owner,
  2026-11-30): a value's state is its variant, moved by reassignment and narrowed by `match`
  (§4.4b), and the check reads the variants the type checker tracked at each operation and
  exit. `enter` names parts only (TK-SY26); `is` on a value asks for its variant (§4.4).
- **Buffer ownership.** `owns:`, an edge `a -> b: lends B` and a device's
  `borrows B until Event` declare who holds a buffer. `lend B to X` and `take B from X` pass
  it, followed program-wide (TK-SY16, TK-SY22); within one part, `B.lend` gives an affine
  `Lease`.
- **Shares.** `share x: T = v between a, b [writer: a]` is touched only inside `lock x:`, a
  critical section at the sharers' priority ceiling that never blocks (TK-SY23).
- **Supervisors.** An actor whose instance `owns:` parts restarts them: a device declares
  `fails on Event` and `reset op`, and `restart x` resets an actor part (TK-SY25).
- **Strictness.** Hardware rules, bare edges, shares and supervision are errors whatever
  `[strict]` says.

At runtime the registry is a small static array of slots, one per variant, holding
the last payload. `raise` writes the slot and calls all registered handlers in
declaration order, synchronously. No queues, no dynamic allocation, no cascading
to other event types. Each handler returns, the raiser continues.

---

## Part 11: Compiler Architecture

*This Part describes the compiler that was actually built, not the one an
earlier draft of this spec planned. The two differ on purpose, not by
drift: npeg, a flat index-based IR, and a Merkle-hashed cache were the
original design; a hand-rolled recursive-descent parser, a tree-shaped AST,
and a simpler build-stamp-and-source-hash cache are what was built instead,
and that outcome is preferred, not a compromise to fix later. This Part was
rewritten 2026-08 to match reality; treat anything below as a description of
the real compiler.*

### 11.1 Pipeline

```
Source File
  → Lexer (hand-rolled) — text to tokens
  → Parser (hand-rolled, recursive descent) — tokens to a tree-shaped AST
  → Rewrite — unconditional, type-free tree normalization (what a
    construct MEANS: e.g. `5.ms` sugar, `elif` as sugar for nested `else`/`if`)
  → Module loading — import closure, msgpack AST cache + signature index,
    `when TARGET` resolution (§8.3)
  → Typecheck — bidirectional (synthesize/check), two passes per module:
    signature collection, then per-declaration body checking; fails fast
  → Semantics — the effect audit (§3.7): every performed effect must be
    declared, checked bottom-up per declaration
  → Mangling — whole-program, once: user names get a backend-collision-proof
    prefix, before any backend-specific work begins
  → Lowering — per backend (each gets its own copy of the checked tree):
    rewrites constructs that are pleasant to WRITE into ones that are easy
    to EMIT (e.g. a registry raise becomes an ordinary call)
  → Emitter — codegen/nim (Nim) / codegen/odin (Odin) / codegen/d (D): walks the tree,
    concatenates target-language source text directly, no separate IR
  → Nim or Odin compiler → Binary
```

### 11.2 The AST

A tree of `ref object` nodes (`compiler/ast.nim`'s `Decl` and `Expr`), not a
flat, index-based structure — pointer-linked, the ordinary shape a
recursive-descent parser naturally builds. Both are Nim `case object`
variants keyed by a kind enum (`DeclKind`, `ExprKind`), so the same
exhaustiveness guarantee an index-based IR would have given still holds:
adding a new kind forces every unhandled `case` in the compiler to become a
compile error, at every later stage — typecheck, semantics, lowering, both
emitters.

```nim
type DeclKind* = enum
  dkType, dkObject, dkRegistry, dkPool, dkFn, dkMixin, dkExtern, dkPending,
  dkActor, dkTask, dkExpr, dkConst, dkRegister, dkStaticAssert, dkErrors,
  dkImport, dkSelect, dkFnSig, dkSatisfies, dkInterface, dkWhen
  # (representative, not exhaustive — the real enum grows as the language does)

type ExprKind* = enum
  exkVar, exkLit, exkStruct, exkCall, exkField, exkChain, exkAssign,
  exkIf, exkMatch, exkFor, exkBinary, exkUnary, exkReturn, exkRaise,
  exkSend, exkSelect
  # (representative, not exhaustive)
```

### 11.3 Signature Collection

One linear scan over each module's top-level declarations (`collectSigs`),
before any function body is checked. Builds the tables later checking reads:

- function/task signatures, keyed by name (and by `module::name` for
  qualified calls)
- type field sets, for subset matching (§2.5)
- sealed-type transition adjacency, for static transition checking (§4.4b)

Return types are explicit on all signatures. This is what seeds the scan
with enough information to resolve mutual recursion without forward
declarations — two mutually recursive functions are both in the signature
table before either body is checked.

### 11.4 Body Checking

For each declaration, in source order:

- Resolve every call: subset/whole-bind matching (§2.5) against the
  signature table built above
- Check `match` exhaustiveness over closed domains (sum types, `bool`,
  error enums)
- Check `..` only on `var` bindings (§2.3)
- Check effect markers: every performed effect must be in the declaring
  function's own declared budget (§3.7 — explicit, not inferred)

For each sealed type: verify every match arm and every tracked reassignment
only produces transition-graph-reachable variants (§4.4b).

For each decision table: build the packed-key table, check coverage and
overlaps (§6.1).

**Error handling: fails fast.** The first error in a declaration stops the
check and is reported with its file:line:col; the compiler does not attempt
to collect every error across the whole file in one run.

### 11.5 The Cache

Two caches, doing different jobs, both under `<dir>/.tuck-cache/`:

1. **The AST cache** (`<name>.bin`) — an entire parsed-and-rewritten `Module`,
   msgpack-serialized. Keyed on (compiler build stamp, source hash): a
   recompiled compiler or an edited source invalidates the entry, which then
   falls back to a fresh parse. Skips lexing and parsing for an unchanged
   import.
2. **The signature index** (`index.bin`) — just the exported signatures a
   module needed the LAST time the whole program checked clean, plus the
   source hash of each dependency at that time. An import is trusted from
   here — no AST load, no re-typechecking its body — only if its own source
   is unchanged AND every dependency it names is *itself* still valid,
   checked recursively; a changed dependency anywhere in the chain falls
   back to loading that import in full. `tuck check` reads this and, when it
   hits, never walks the interior of an imported module at all; `tuck
   build`/`compile` always need real bodies (to emit code for them), so this
   index is `check`'s accelerator specifically, not a build cache.

Both caches are best-effort: a stamp mismatch, a hash mismatch, or a
truncated/unreadable file all fall back to a fresh parse or a full reload
rather than trusting stale data.

### 11.6 The Emitter

Three emitters — `compiler/codegen/nim/`, `codegen/odin/` and `codegen/d/`, sharing
helpers via `codegen_common.nim` — each a `case` statement over the real AST's
kind enums (§11.2) that concatenates target-language source strings directly.
Neither builds a Nim or Odin AST of its own; by the time a tree reaches here,
every hard question (types, effects, names, sealed transitions, decision
coverage) has already been answered by earlier stages, so what is left is
transcription.

A few constructs worth naming because they lower to more than a literal
transcription:
- a decision table → a target-language `case`/`switch` over a packed integer
- an actor → a mailbox struct (two statically sized buffers, swapped) plus handler procs
  dispatched by message tag; both backends run actors and tasks on their own
  coroutine, over the same vendored C library (minicoro) — see Part 9's
  runtime note for why, and why that currently makes concurrency a hosted-OS
  capability (§7.1)
- a register declaration → `volatile` field access with inline endian swap
  where `[big_endian]` is declared

### 11.7 Bidirectional Typing

Two functions, mutually recursive:

- `check(expr, expectedType)` — push a known type down into an expression
- `synthesize(expr)` — pull an unknown type up from an expression

Return types on signatures make this tractable. Genuine cycles (where no annotation
exists to seed inference) are compile errors with a clear message asking for an
explicit return type annotation. In practice this is rare — Tuck's explicit
signature style means the annotation is almost always already there.

### 11.8 Performance Targets

- < 100ms single file
- < 500ms full project rebuild (cache cold)
- < 10ms incremental (cache warm, one function changed)
- LSP integration from day one — the checker produces source-span-tagged errors,
  which is all an LSP needs

---

## Part 12: Grammar Sketch

A descriptive sketch of the syntax the parser accepts, in PEG-like notation
(`<-`, `*`, `?`, `+`, alternation) for readability — it does not name or
imply a particular parsing technology. The real parser (Part 11) is a
hand-rolled recursive descent, not a grammar compiled by a parser-generator
library; this section describes the LANGUAGE it accepts, not how that parser
is implemented.

Key rules:

```nim
# Indentation — INDENT/DEDENT tokens emitted by the hand-rolled tokenizer
# Tabs banned at the tokenizer level — hard error

# Identifiers
loIdent <- >(Alpha | '_') * *(Alnum | '_')   # foo_bar
upIdent <- >Upper * *(Alnum | '_')            # FooBar

# Type expressions
baseType  <- ("!?" * typeExpr) | ("!" * typeExpr) | ("?" * typeExpr)
           | upIdent | structType
typeExpr  <- baseType * *("+" * baseType)    # T + U + V
typeAttrs <- "[" * attrList * "]"            # [packed, align: 4]

# Struct literals
structLit <- "{" * *((loIdent * ":" * expr | loIdent) * ?",") * "}"

# Expressions — infix only inside function bodies
primary   <- literal | structLit | "(" * expr * ")" | loIdent | upIdent
postfixOp <- (".." * loIdent * ?structLit)   # mutation
           | ("."  * loIdent)                    # field access
           | ("[" * expr * "]")              # index
           | ("?" | "!" | "?!")                 # postfix type wrappers (type position)
           | ("::" * loIdent)                   # function ref
postfix   <- primary * *postfixOp
app       <- postfix +                        # implicit whitespace invocation
expr      <- app * *(infixOp * app)           # infix in bodies

# Function signatures — return type always required
fnSig   <- "fn" * >loIdent * "(" * *param * ")" * "->" * >typeExpr
         * ?("[" * >effectList * "]")

# Sum types with optional transitions
typeDecl <- "type" * >upIdent * ?typeAttrs * ":" * nl
          * +sumVariant * ?transitions

# Sealed transitions
transitions  <- "transitions" * ":" * nl * +transitionRow
transitionRow <- >upIdent * "->" * >upIdent * nl

# Decision tables
decisionDecl <- "decision" * >loIdent * "(" * structType * ")" * "->" * typeExpr
              * ":" * nl * +decisionRow
decisionRow  <- "|" * +(expr) * "->" * expr * nl

# Actors and tasks — same on/select syntax
actor  <- "actor" * >upIdent * ?typeAttrs * ":" * nl * +(varDecl | onHandler)
task   <- "task"  * >loIdent * "(" * *param * ")" * "->" * typeExpr * ":" * block
onHandler <- "on" * (loIdent * ?structType * ?("->" * typeExpr) * ":" * block
           | "select" * ":" * nl * +selectArm)
selectArm <- "|" * expr * "->" * structLit * ":" * stmt * nl

# Event registry
registry <- "registry" * >upIdent * ":" * nl * +sumVariant

# Interfaces (§5.2) — the body IS the requirement list; sigs carry no body.
# `satisfies` is an object-body line, like the `+` composition lines.
ifaceDecl <- "interface" * >upIdent * ":" * nl * indent * +fnSig * dedent
satisfies <- "satisfies" * >upIdent * nl

# ...and a top-level form, for attaching an object you did not declare to a
# contract you did not declare. Keyword first, like every other declaration.
satisfiesDecl <- "satisfies" * >upIdent * ":" * >upIdent * *("," * >upIdent) * nl

# Compile-time platform selection (§8.3) — v1 supports exactly this one
# condition shape, not a general compile-time boolean expression.
whenDecl <- "when" * "TARGET" * "==" * stringLit * ":" * nl * indent
          * +topDecl * dedent

# A file (§2.3d): its imports, then everything else.
file       <- *importDecl * *topDecl
# As many modules as the line names, separated by spaces alone.
importDecl <- "import" * +(>loIdent * ?renames) * nl
renames    <- "{" * loIdent * "->" * loIdent
            * *("," * loIdent * "->" * loIdent) * "}"

# Top level — DECLARATIONS ONLY (§2.3b). No let/var/bare-expression
# statement ever appears here; the runnable program is `fn main`.
topDecl <- fnDecl | typeDecl | objDecl | mixinDecl | ifaceDecl
         | actorDecl | taskDecl | registryDecl | decisionDecl
         | satisfiesDecl | whenDecl
```

---

## Appendix A: Open Questions

Items deferred, not forgotten:

1. **Generics / parametric types** — v1 implemented (2026-07-11): simple
   substitution, Nim/C# style — no variance, no HKTs, no constraints.
   `fn identity[T]({x: T}) -> T`, `type Box[T] = {value: T}`; type params are
   Uppercase idents, inferred at call sites from the payload (no explicit
   call-site type args), lowered verbatim to Nim generics (Nim monomorphizes).
   Remaining: direct construction of generic records (`{value: 5} Box` —
   checker error v1), constraints, explicit instantiation syntax.
2. **Module system** — how files import each other, visibility rules.
3. **SVD importer** — tooling to generate register declarations from vendor XML.
4. **Deferred logging** (`defmt`-style) — format-string-ID protocol. Specified as
   a standard library mixin, not a language feature.
5. **Protocol state machines on message sequences** — valid ordering of messages,
   not just valid message shapes. Post-v1.
6. **LSP protocol** — error format, incremental re-check triggers.
7. **Resource registry details (§7.4)** — handle sharing across actors
   (likely ownership transfer, not refcount — deferred to actor design);
   sweep scheduling beyond acquire-time watermark + explicit `kind::sweep`.
8. **Explicit numeric-conversion sigils** — done (#16, #322): `~T` marks a
   conversion that may lose precision, range, or meaning (narrowing,
   signed↔unsigned at any width, float↔int); `^T` marks one that cannot. One
   without its sigil is a compile error. `int` and `i64` are one type where the
   word has 64 bits and two where it has 32. Declared types never auto-widen
   (`u8 + u8` stays `u8`); see LANGUAGE-OVERVIEW.md, "Converting between
   numeric types".

---

## Appendix B: What Tuck Does Not Have

These are deliberate omissions, not oversights:

- Null / nil
- Exceptions
- Inheritance
- Vtables (dispatch is a compile-time switch over a closed tagged variant —
  §5.3 — not an indirect call through a table)
- *Open* runtime type information — an interface value's tag distinguishes
  only the closed set of types satisfying that one interface, resolved at
  compile time; nothing can ask an arbitrary "what is this really?"
- Type assertions / general type switches (they would need the above)
- Interface default methods (an interface is requirements only)
- `self` keyword
- Forward declarations
- Preprocessor / macros
- Implicit conversions
- Global mutable state (except the one declared `registry`)
- References and addresses (§7.1)
- Recursion under a stack budget (§6.2)
- Preemptive scheduling

---

*End of specification.*
