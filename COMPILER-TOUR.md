# How This Compiler Works

A tour of the Tuck compiler, written for someone who wants to understand how
compilers work in general and is happy to use this one as the worked example.
No prior compiler experience assumed. If you know what a function and a loop
are, you know enough to start.

The short version: a compiler is a **pipeline**. Text goes in one end, and at
every stage it becomes a little more structured and a little more checked,
until it's structured enough to print out as another language. Tuck compiles to
Nim and to Odin, so the last stage happens twice.

```
  your .tuck file
        |
    [ lexer ]        text          ->  tokens
        |
    [ parser ]       tokens        ->  a tree
        |
    [ modules ]      one tree      ->  all the trees it imports
        |
    [ typecheck ]    tree          ->  tree + "this is well-typed"
        |
    [ semantics ]    tree          ->  tree + "the effects add up"
        |
    [ mangle ]       tree          ->  tree with collision-proof names
        |
    [ lowering ]     tree          ->  simpler tree
        |
    [ codegen ]      tree          ->  Nim source / Odin source
        |
  a program you can run
```

Every stage gets its own section below. For each one: what job it does, why a
compiler needs it at all, and which file to open.

---

## Stage 1 — The lexer: text into tokens

**File:** `lexer.nim`

Source code arrives as one long string. `fn main() -> void:` is just 19
characters; nothing about it says "here is a keyword" or "here is a name."

The lexer's job is to chop that string into **tokens** — the words of the
language:

```
fn main() -> void:
```
becomes
```
tkFn  tkIdent("main")  tkLParen  tkRParen  tkArrow  tkIdent("void")  tkColon
```

Why bother with a separate stage? Because every later stage would otherwise
have to re-answer boring questions constantly — "is this whitespace?", "does
this number have a decimal point?", "is this a comment?" Answer them once, and
everything downstream deals in tokens.

Tuck is indentation-sensitive, like Python. So the lexer also emits
`tkIndent` and `tkDedent` tokens when the indentation level changes. That's a
neat trick: it means the parser can treat a block the same way it treats
anything wrapped in brackets, because the "brackets" are now real tokens.

---

## Stage 2 — The parser: tokens into a tree

**Files:** `compiler/parser.nim` (declarations), `compiler/parser_expr.nim`
(expressions), `compiler/parser_type.nim` (types),
`compiler/parser_base.nim` (shared plumbing)

Tokens are a flat list. But programs are **nested** — a function contains
statements, a statement contains expressions, an expression contains more
expressions. The parser builds the tree that mirrors that nesting. It's called
an **AST**: Abstract Syntax Tree.

"Abstract" because it throws away things that don't affect meaning. Parentheses
you wrote for readability, whitespace, comments — none survive. What's left is
pure structure: `2 + 3 * 4` becomes a tree that *knows* the multiply binds
tighter, with no parentheses needed to say so.

The parser is split across several files because the grammar has natural
layers, and they form a one-way dependency chain:

```
parser_base     the shared bits: peek, advance, expect, error reporting
    ^
parser_expr     expressions and patterns (the recursive heart)
    ^
parser_type     type expressions -- int, {a: int}, !str, Seq[int]
    ^
parser          declarations: fn, type, actor, task, the top level
```

Each layer may only use the ones below it. That's not bureaucracy — it's what
keeps the recursion from becoming a knot. When you add syntax, the layer tells
you where it goes.

**Where the AST is defined:** `compiler/ast.nim`. Worth a read, because every
later stage is just "walk this tree and do something."

One design rule worth knowing, because it shows up everywhere: **each language
construct gets its own node kind.** When Tuck added `on select`, it got real
`exkSelect` and `dkSelect` nodes rather than being smuggled in as a `match`
with a fake subject. The clever reuse is always tempting and always costs more
later, because every downstream stage has to learn the trick.

---

## Stage 3 — Modules: finding the rest of the program

**File:** `compiler/modules.nim`

`import time` means the compiler now needs `std/time.tuck` too — and whatever
*that* imports. This stage walks the import graph and loads the whole closure.

There's a performance idea here worth stealing. Checking a program doesn't need
the full *bodies* of everything it imports — it only needs their
**signatures**, the names and types of what they export. So `modules.nim`
keeps a signature index on disk, and `tuck check` loads signatures instead of
parsing entire files. `tuck build` asks for the real bodies, because now it
actually has to emit code for them.

---

### Probes, in a debug build

`--track`, `--pause-on` and `--assert` (`docs/debugging.md`) are written into the tree
here, by `probes.nim`: an `exkProbe` after each statement that writes the variable. Before
checking, so the checker types a condition and the ownership rules see the read. The Nim
backend prints a call into `tuck_probe.nim`. For `--debug-lines` and `--debug`,
`c_lines.nim` then gives every C statement of a Tuck fn its Tuck line.

## Stage 4 — Typechecking: does this program make sense?

**File:** `compiler/typecheck.nim` (with `typecheck_state.nim`,
`typecheck_util.nim`, `typecheck_flow.nim`)

Here's where a compiler earns its keep. The parser will happily build a tree
for `"hello" + 5`. It's perfectly good *syntax*. It's nonsense *semantically*,
and the typechecker is what says so — before you run the program, rather than
after it crashes.

Tuck uses **bidirectional** typechecking, which is a fancy name for two
cooperating questions:

- **synthesize** — "I have no expectations. What type IS this?"
  (`5` synthesizes `int`.)
- **check** — "I expect a `str` here. Does this fit?"

Most real typecheckers work this way, because pure inference gets expensive and
pure annotation gets tedious. Alternating between the two gets most of the
convenience for much less machinery.

### The interesting part: what does `a.b` mean?

`synthFieldAccess` is the best thing in this compiler to read if you want to
feel how a language actually gets defined. The syntax `a.b` means several
different things in Tuck, and the checker decides which by trying them in a
fixed order:

1. `.ok` / `.err` / `.value` on a fallible value — result introspection
2. `slot.invoke {args}` — calling through a baked function slot
3. `5.ms`, `n.toStr` — postfix application, early path: a literal or plain
   variable receiver inside a function body
4. `Color.Red` — constructing a variant of a sum type
5. `point.x` — an ordinary field read
6. `Pool.acquire`, `Pool.release {v}` — a pool member call
7. `x.describe` — postfix application again, as the fallthrough; plus
   `.fn {args}`, the method form where the receiver is the first parameter and
   the braces fill the rest

**That order is the language rule.** It isn't an implementation detail; it's the
spec. Change the order and you change what programs mean. In the code, each case
is a small proc returning `nil` for "not mine," so the parent function reads as
exactly the list above.

Steps 3 and 7 are worth dwelling on, because they are the *same* operation
reached from two places. Both build the identical node — a call with the
receiver as its argument. They are split only because the ordering forces it:
#3 has to run **before** variant construction and field reads, so `5.ms` is not
mistaken for a field; #7 has to run **after** them, so a genuine field beats a
same-named function. `asPlainField` sits between the two and raises an error if
a field and a function share a name, which is what makes splitting them safe.

Note also that #6 is *not* `module::function` — that is `::`, a different node
kind (`exkQualified`) handled over in `synthCall`, and it never reaches this
proc. What lands here is the dot form for pool members, registered internally
under a dot-joined key (`"Pool.acquire"`). The two namespaces coexist inside
`fnSigs`, so keep the spellings straight: `.` for pool members, `::` for module
calls.

That's a general lesson about compilers: a surprising amount of "language
design" turns out to be *the order in which you try interpretations*.

### Expanding interface-bounded generics

`fn join[T: AudioSource]` cannot be handed to the backends as a generic:
an object's members are emitted under per-object names, so `a.splice` on a
bare `T` has nothing to call. The checker checks the generic body once,
against the contract, and records what `T` is at each call.
`compiler/iface_generics.nim` then clones the fn per object type
(`join_Flac`), points each call at its clone, and `typecheckExpanding`
checks the whole program again. It repeats until a round changes nothing,
because a bounded fn calling another is only concrete in the outer fn's
clone. Then it drops the originals. A program with no such fn is checked
once. It is the one place the checker runs twice; generic actors, the other
cloning pass, run before the checker because their instantiations are
written out in the source.

It also starts again when two record types turn out to be one: types that match
entirely are the same type, so the first time a `Q` goes where a `P` is wanted
`compiler/type_merge.nim` renames one to the other through the whole program.

### Effects

`typecheck.nim` also tracks **effects** — markers like `[io]` on a function
saying "this touches the outside world." A pure function calling an `[io]`
function is an error. It's a type system for side effects, and it means you
can look at a signature and know whether it can print, allocate, or block.

---

## Stage 5 — Semantics: the effect audit

**File:** `compiler/semantics.nim`

A second pass confirming effects add up across the whole program. It runs
**after** typechecking, and the order genuinely matters: typechecking resets
the shared semantic side-table, so if the effect pass ran first, its notes
would be wiped before codegen ever saw them.

What a pass knows about a node beside its syntax is ONE record, `NodeFacts`
(`resolution.nim`), by node id: its type, the call it stands for, the declaration
it names, and rarer facts. A copied node takes the whole record, less what
depends on where it stood (`copyMeaning`). When each fact was a table of its own,
a copy lost the ones the copying code forgot. A new fact is a field there with a
setter and a reader, never a new table.

This is a recurring theme in compilers — passes share state, and the ordering
constraints between them are real but invisible. When you find one, write it
down. (In this codebase it's written on `checkOrDie` in `tuck.nim`.)

Beside it, under the same constraint, runs **slab ownership**
(`compiler/slab_owner.nim`): a slab belongs to main's thread or to the actor
that declares it, and this pass walks the whole program's call graph to refuse
an owner reaching another's slab (TK-AC08) or a reference crossing an actor
boundary (TK-AC09). It reads what the checker stamped — which field is a slab
operation, which access goes through a reference, which declaration a call
names — rather than re-deriving any of it. Just before both, the driver puts
the slabs the checker MADE for arenas (one per element type) into their
arena's module (`resolution.placeArenaSlabs`), so everything after typecheck
finds them as declared slabs.

Two more passes follow it on the same call graph. **`cell_changes`** records,
for every fn, which *field* of which slab running it may change, by itself, by
what it calls, or because it waits and another task runs. The ownership rules
ask it whether a value lent from a cell must be copied first. **`arm_subject`**
refuses a `match` arm that reads its variant's fields after something may have
replaced the subject (TK-SC05). An `if r.last.ok:` is the `ok` arm of a match on
`r.last`, so its `.value` reads follow the same rule; `wrapper_match` turns a
`match` on a `T?` or `T!` into those tests while it is checked, and `variant_is`
turns `if s is Circle:` into a two-arm `match`.

**An actor's fields** get the same care. `actor_writes` refuses code outside the
actor that writes one (TK-AC14). `actor_reads`, the first pass over a backend's
copy, turns a read of another actor's text, list or record into a small fn the
actor runs between two messages (`tuckAsk` in each runtime); a number is read
directly. So only the actor's own thread touches its state, `cell_changes` can
treat a field like a slab's cell, and the old value is freed as soon as it is
replaced.

---

## Stage 6 — Mangling: making names safe

**File:** `compiler/mangle.nim`

Tuck compiles *to Nim and Odin*. So what happens if you write a Tuck type
called `Feed`, and Nim also has something called `Feed`? The emitted code binds
the wrong one, and the failure is baffling.

The fix is blunt and effective: rename everything, spelling each name as
exactly what it is. `type Feed` becomes `tuckˑtypeˑFeed`, `fn feed`
`tuckˑfnˑfeed`, `actor Feed` `tuckˑactorˑFeed`, a local `n` `tuckˑvˑn`.
Nothing user-written can collide with a target-language symbol, ever. The
KIND is in the name because Nim ignores case and `_` after an identifier's
first character: under one `tuck_` prefix `type Order` and `fn order` were
one Nim name (#78), and with `_` between the parts so were `fn sigHandler`
and `fnsig Handler`. The separator `ˑ` (U+02D1) is a letter to all three
hosts and outside the ASCII a Tuck name is written in, so no two names of
different kinds can meet, no source name can look already renamed, and no
user name can meet a runtime one — by construction (`compiler/name_prefix.nim`).
A name the compiler DERIVES from two joins them by the same separator
(`joinedName`): an object member is `tuckˑobjectˑOrderˑbook`, which the
object `OrderBook` cannot meet, as it did when the join was `_`.

**But here's the subtlety, and it caused two real bugs in this codebase:**
mangling is about **emitted identifiers only**. It exists to keep generated
*code* from colliding. Anything that isn't an emitted identifier has no
business being mangled.

Error IDs are the example. An error ID like `t/ParseError.Empty` gets hashed
into a number at compile time and printed back to the user in reports. It never
becomes an identifier in the output, so it never had a collision problem. When
the mangled name leaked into it, two things broke at once: `match r.err` stopped
matching (one side mangled, one side not), and error reports started printing
`tuck_ParseError` at users.

The fix was to have nodes remember the name the user wrote (`sourceName` in
`ast.nim`), rather than trying to reconstruct it by stripping prefixes off the
mangled one. **A compiler should keep facts it knows, not re-derive them from
naming conventions later.**

---

## Stage 7 — Lowering: making the tree simpler

**File:** `compiler/lowering.nim`

Lowering rewrites convenient-but-complicated constructs into plain ones, so
codegen has fewer shapes to handle. Two concrete jobs in this compiler:

- **Registry raises become ordinary calls.** `Registry.raise SomeEvent` is a
  pleasant thing to write and an awkward tree to emit — a call whose callee is
  a call whose argument is a field access. Lowering flattens it into a call to
  a plain function named `raise_Registry_SomeEvent`. Codegen then treats it
  like any other call and never learns registries exist.
- **Payload explosion.** Tuck lets you pass a struct where a function declares
  separate parameters, matching them up by name. Lowering does that matching
  and rewrites the call into positional arguments, so codegen just emits
  arguments in order.

- **Slab references become checked cell accesses** (`lowering_slab.nim`).
  `r.data` through a `NodesRef` becomes a field of `tuckSlabCell(Nodes, r)` —
  the runtime's checked lookup — for a read and a write alike, so every
  backend emits it with its ordinary field code. A slab or arena operation
  is rebuilt here from this backend's own copy of its operands: the checker's
  op node lives in the shared side-table, and a backend pass that rewrote the
  copy (wrapping `prev: a` into a `?`) never reached it — codegen printed the
  unwrapped original until the op joined the tree.

Notice the shape of all three: something friendly at the source level becomes
something boring before it reaches the emitter. That's the whole idea.

Every backend lowers its **own deep copy** of the tree, because lowering
mutates it in place. Sharing one tree would mean the second backend lowering
already-lowered code.

The general principle: **shrink the language before you emit it.** Every
construct eliminated here is one that each backend doesn't need to know about —
and with three backends, that saving triples.

---

## Stage 8 — Codegen: printing it out

**Files:** `compiler/codegen/nim/` (Nim), `compiler/codegen/odin/` (Odin),
`compiler/codegen/d/` (D), `compiler/codegen_common.nim` (the shared bits)

The final stage walks the tree and prints source code in the target language.
It's the least mysterious stage — mostly string building — but there are two
things worth noticing.

**One: the shape of a code generator.** Every backend is built around a big
`case` over node kinds, one arm per kind. Those `case` statements are
deliberately left whole, even though they're long, because Nim errors on a
missing arm. Add a new node kind and the compiler immediately tells you every
backend that hasn't handled it. Splitting the dispatch into smaller pieces would
trade that compile-time guarantee for a silent gap. **Length is not the enemy;
nesting is.** The arms delegate to small named procs; the dispatch stays flat.

**Two: what to share between backends and what not to.** Some things were
copy-pasted identically into both — `errNameFor`, `actorSingletonName` — and
those moved into `codegen_common.nim`. But `genObjectDecl` stayed duplicated,
because Nim spells it `type X = object` and Odin spells it `X :: struct {}`. A
shared abstraction over a genuine difference is worse than two honest copies; it
turns into a template engine nobody can read. **Share the logic, not the
syntax.** Where only the logic is common, the shared half is a query that hands
back data and each backend prints it: `payloadInDeclOrder` (a sum constructor's
payload), `genericInstanceArgs` (a generic constructor's type arguments),
`shapeFieldTexts` in `record_shape.nim` (a combinator's fields).

**Three: one module per concern, the same set in every backend.** Each backend
is a directory of small modules with matching names, so a construct is in the
same place in all three. `nim_calls.nim`, `odin_calls.nim` and `d_calls.nim`
are directly comparable, and porting a fix is a matter of opening the twin.

| concern | Nim | what is in it |
|---|---|---|
| dispatch | `nim_expr`, `nim_decl` | the two `case`s, and nothing else |
| context | `nim_ctx`, `nim_type` | per-emit state, type text, the hooks below |
| statements | `nim_stmts` | a statement, a block, a fn body |
| leaves | `nim_literals` | literals, names, list/struct literals |
| calls | `nim_calls` | calls, constructors, combinators, spawns, field access |
| operators | `nim_ops` | binary/unary, checked and saturating arithmetic |
| memory | `nim_memory` | pools, slabs (and drops, on Odin and D) |
| control | `nim_control` | return, raise, if, loops, defer, critical, send, select |
| assignment | `nim_assign` | targets, declarations, stores |
| match | `nim_match` | arms and the whole statement |
| declarations | `nim_fns`, `nim_types`, `nim_actors`, `nim_registry`, `nim_hardware`, `nim_resources`, `nim_externs` | one family of `DeclKind` each |
| a whole module | `nim_emit`, `nim_stages` | file assembly; stackless frames |

Odin and D use the same names with `odin_` and `d_`. Expression emission
recurses across these modules (a call's arguments are expressions, an `if`'s
arms are statements), and Nim modules cannot import each other in a cycle. So
`genExpr` lives in the ctx module as a forwarder over a proc variable, and
`nim_expr.nim` installs its dispatch there when it is loaded. Concern modules
import the ctx; the dispatch imports the concerns. `genDecl` works the same
way, and D adds a `genDStmt` hook, because a D statement `match` and its arms'
bodies recurse into each other.

### The C backend (`--c`)

`compiler/codegen/c/` prints one C99 file for the whole program: the fastest
build there is (TinyCC, tens of milliseconds), and `clang -O3` for `--release`.
C has no generics, no overloads and no inferred types, so it differs in three
ways from its twins:

- **Every type is closed first.** `c_types.typeAt` answers an expression's type
  with the generic's bindings filled in, and `shapeFor` its layout; each distinct
  one gets one C struct, and one copy, drop and compare helper when used.
- **A generic fn is written once per set of types** it is called with, from a job
  list (`c_instances`).
- **Expressions may print statements first.** C leaves the order of arguments
  open, so what must run earlier is named above the line (`temp`).

- **One contract for the four runtimes (#106).** Each backend keeps a runtime in
  its own language; `tests/suites/runtime_contract.nim` keeps them in step. The
  programs in `tests/contract/` call every extern of `std/`, errors and edge
  cases included, and every backend prints the same text (so does a board, for
  what it has). An extern no program calls fails the suite.
- **One storage runtime.** Slabs, pools and resources share `tuck_store.c`, whose
  tables know a cell's size and not its type, as `tk_seq` does. Every reference
  is a `tk_ref {slot, gen}`. It is linked only into a program that uses it.
- **A shim is a C file.** `impl: c "./shim/x"` compiles `x.c` with the program;
  it includes `tuck_shim.h`, defines `tuck_<name>` for each fn, and names its
  libraries with `#pragma comment(lib, "z")`.

- **Tasks and actors share main's thread.** `stages.planStages` cuts a task or
  a waiting fn as it does for the other backends; `c_frames` declares the frame
  and `c_stages` prints one C fn per stage. A jump back or into another frame
  returns a `tk_hop` to the driver in `tuck_task.c`, since C promises no tail
  calls. An actor that waits only on mailboxes is a frame too; one that does
  more gets a stack (minicoro). A socket, a timer and a signal wait in one
  `epoll`, and a file read runs on a worker thread. C is always
  `--concurrency:stackless`, and `--actors:single` unless told otherwise.
- **`--actors:thread` gives each actor all of that to itself** (`TUCK_THREADS`,
  `tuck_threads.h`): the scheduler's variables are thread-local, and a thread that
  changes what another waits for (mail, room, an answer, a condition) rings its one
  bell. It is not C's default, as it is elsewhere, because TinyCC has no
  thread-local variables: such a program is built by clang or gcc. `--actors:batch`
  (`TUCK_BATCH`) adds a run of messages per thread and mailbox, handed over whole:
  when it is full or old, and in `hand_over_all` wherever a thread may sleep.

- **A library is C on both sides.** `--lib` appends `c_lib`'s wrappers over the
  same interface report as the other backends' (`lib_target.nim`). gcc or clang
  builds it, since TinyCC cannot hide a symbol. With tasks or actors it is
  compiled with `TUCK_LIB`: `tuck_task.c` then has one lock, taken by each
  exported function and given up around waits and host functions, and a thread of
  its own for what runs between calls. The lock and the thread are
  `tuck_gate.c`, which the other three link as well (`tuck_lib.nim`,
  `tuck_lib.odin`, the end of `tuck_coro.d`).

- **One record of where the program runs.** `run_target.target` says what the
  target has (a clock, files, a network, threads, floating point, ...), and
  `target_rules.checkTarget` refuses, in the checker, a call that needs what it
  has not (TK-TG01, TK-KN01..03). An emitter never refuses for the target.
- **A board links another runtime under the same calls.** `--board:` compiles
  `tuck_metal.c` in place of `tuck_task.c` and `tuck_sys.c`: frames from a fixed
  block, a ring per mailbox, and every queue an interrupt can touch changed with
  interrupts masked. All runtime files stop through `tk_say` and
  `tk_stop_saying`, which a board turns into one PANIC line. Each statement
  carries a `#line`, so a fault, gdb and addr2line name the Tuck line. `int`
  and `usize` are 32 bits there, `tk_int` in a shim.

`cUnsupported` refuses what it has no code for with the construct's name. Every `hostRuns` in the suite also runs
on C where the program is one it can print.

### The decision-table trick

`compiler/lowering_decisions.nim` has a nice optimization worth reading. It runs
before any emitter, once for all three backends, and a Tuck decision table
compiles one of two ways:

- If every input column has a small enumerable set of values, the whole table
  collapses into a single `case` over one packed integer key. Every combination
  is resolved at compile time and grouped by outcome. Zero comparisons at
  runtime.
- Otherwise, it falls back to an ordinary if/elif chain.

That's a real compiler optimization at a readable scale: **do the work at
compile time so the program doesn't do it at runtime.**

---

## The driver: gluing it together

**File:** `tuck.nim`

The command-line entry point. `checkProgram` shows the whole pipeline in a
dozen lines — load, inject imported types, typecheck, verify effects, refresh
the index, report what's pending.

Tuck has a nice feature for exploratory coding: `pending:` blocks. You declare a
function's signature without a body, and the compiler generates a stub and lists
it as unimplemented. The program still compiles and runs. You can sketch a whole
design in types, run it, then fill in bodies. The PENDING report is that list.

---

## How the modules depend on each other

Dependencies point one way only. Nothing below depends on anything above it:

```
                    ast          the tree everything else talks about
                     |
        +------------+------------+
        |            |            |
   ast_query    resolution     lowering       questions / side-tables / simplification
        |            |            |
        +------------+------------+
                     |
       +-------------+--------------+
       |             |              |
   typecheck     semantics      mangle          the checking and renaming passes
       |             |              |
       +-------------+--------------+
                     |
              codegen_common                    what the backends share
              /       |       \
   codegen/nim  codegen/odin  codegen/d         the three emitters
              \       |       /
                   tuck.nim                     the driver
```

If you're adding something, this tells you where it goes. A new question about
the tree belongs in `ast_query`. A new check belongs in `typecheck`. A new
emitted construct belongs in every backend — and if you find yourself writing
the same non-syntax logic twice, that's `codegen_common` calling.

The rule behind that, at its strictest: **a backend prints; it does not
decide.** A decision every backend needs is made once, from the tree, and
handed to the three as data — which argument feeds each parameter
(`call_args`), who copies and frees a value (the ownership rules), which call takes a
moved twin (`twin_calls`), which bare name is the owner's field
(`Resolution.ownerFields`, recorded by the checker's scopes). When a backend
has to fill a gap its own way, the gap is the bug: `call_args` asserts every
call complete after lowering (`backend_prepare` step 6), because the backends
used to spell a missing argument three different ways. And each backend used
to decide "is this name a field?" by looking it up in a set of field names,
which cannot see a param that shadows one.

Four passes of `backend_prepare` only make a program faster, and each states
its proof at the top of its file. `bounds_guard` tests a loop's indexes once,
before the loop, and the emitters print an unchecked copy of it under that
test; the test itself saturates, so it never stops the program. `arith_fits`
marks each `+ - *` on an `int` whose result must fit, from the ranges of its
operands (`Resolution.arithAs`), and the emitters print those without the
overflow check. `fill_last` keeps the element a loop pushed last in a local,
where the text shows that `xs[i - 1]` is that one. `by_ref` passes a record that a fn consumes and hands back by
reference (`Decl.refParams`, `Expr.refArgs`).

A fifth, `library_reach`, is about build time: before lowering, a `tuck b`
drops from its copy the library fns nothing in the program names. `tuck c`
writes the modules whole.

Ownership goes one step further: its decisions are not handed over as
tables at all, but written into the tree as nodes the emitters print (the
last step of `backend_prepare`). An append grown in place is `exkAppend`
(`ownership_nodes`), a copy where the target's assignment would alias is
`exkCopy`, and a free is `exkDrop` (in a `defer` after a declaration, or at
the top of a body that consumes a parameter) or an assignment's `dropsOld`.
`tuck dump --stage:lowering --odin` shows every ownership decision as tree,
and a test can assert on it. The decisions come from the ownership rules
(`thoughts/shared/plans/2026-10-05-ownership-rules-proposal.md`):
- rule U (`ownership_rules`) classifies every read of an owning value as a
  borrow or a sink;
- what a type is made of (`type_layout`): its fields, elements or variants, one
  level down, seen through aliases, generics and `+ Record`. Whether a value
  owns storage is read off it, and so are the C backend's structs;
- the elaborator (`ownership_elab`) answers rules P (which parameters a fn
  consumes), S (which sinks copy), D and M (where each owned place is dropped
  and reset) and G (what owning, dropping and copying a type means);
- `cond_statements` runs first: a condition that builds a text becomes the
  statements it stands for, so the text has a scope to be freed in;
- `eval_order` runs ahead of them: a read whose value a later call in the
  same expression may change is bound to a local first, so hoisting that call,
  or the call freeing what the read points at, cannot change the answer. A
  call's own argument, lent from a slab's cell that the call may change
  (`cell_changes`), is bound first too, and so is a value whose computing may
  change the place it is stored in;
- `ownership_write` writes them into the one tree every backend prints
  (`backend_prepare.prepareCommon`, which takes no backend): the bindings
  that name temporaries, the copies (`exkCopy`), the drops (`exkDrop`,
  `dropsOld`) and the resets (`exkReset`). **No backend has a collector or
  a reference counter**: Nim is built `--mm:none -d:useMalloc`, D runs with
  `GC.disable()`, Odin has none, so every backend frees exactly where rule D
  says and prints every node as a call (Odin `rt.tuckDrop`, D `rt.tuckDrop`,
  Nim `tuckDrop`). Each emitter chooses only how: Odin and D walk a value
  with a reflective runtime proc and give a payload sum an emitted
  `tuckFree` / `tuckDup`, Nim gives it a `tuckDrop` overload and prints a
  move as `tuckMove` (a bit move, the place emptied) because under
  `--mm:none` its own assignment would copy. Rule P's `ownedParams` is how a
  body adopts a parameter (`var x = tuckBits(x)` in Nim). Records and
  tasks are the same to the rules: a `with`/`alias`/`bake`/`merge` over
  places is lowered to the construction it means (`lowering_combinator`) so
  each field read is a node of its own, and a task is a fn that owns its
  parameters;
- rule V (`ownership_check`) walks the Odin tree and confirms that every
  owned value is moved or dropped exactly once on every path, and that
  nothing is read after it moved. It reads only the nodes;
- `range_ends`: a counted loop reads its range once. An end the body could change, or that calls something, is bound to a name ahead of the loop (the hosts disagree on when they read it).
- `turns` comes last. An `[io]` call pauses only when it has to wait (spec
  §9.2), so the runtime counts the calls that might have, and ends a task's
  turn after 16 of them. Under stackless the helper stack counts; ahead of a
  statement that runs on a stack of its own, this pass writes the counting
  call. `frames.mayWait` is the one answer to which calls those are.

`TUCK_DEBUG_OWN=uses|params|drops|copies|verify` prints each rule's answers
(`ownership_dump`).

---

## Where to start reading

Depending on what you're curious about:

- **"How does a compiler actually work?"** — `lexer.nim`, then
  `compiler/parser_expr.nim`. Small, self-contained, and you can see the tree
  being built.
- **"How does a language get *defined*?"** — `synthFieldAccess` in
  `compiler/typecheck.nim`. Seven meanings for `a.b`, in priority order.
- **"How is code generated?"** — `genFnDecl` in `compiler/codegen/nim/nim_fns.nim`,
  then the decision tables in `compiler/lowering_decisions.nim`.
- **"What does the whole thing do?"** — `checkProgram` in `tuck.nim`.

### A trick worth knowing: exhaustive dispatch as a free check

Codegen's big `case` over node kinds has no `else` branch — every kind is
handled. That isn't tidiness; it's a cheap correctness check. Add a node kind
to `ast.nim` and every backend that has not handled it stops compiling.

The general move: **when a `case` covers an enum, prefer no `else`.** You trade
a one-minute chore whenever the enum grows for a compile error instead of a
silent gap.

`compiler/ast_serializer.nim` used to be the example here, and it is now the
counter-example: it no longer hand-writes a `case` at all. jsony walks the
type instead, which cannot drift — the hand-written version had silently
stopped emitting 7 ExprKinds and 9 DeclKinds, which is worst precisely when
you reach for a dump.

## Running it

```bash
./tuck l  file.tuck    # lex     - dump the tokens
./tuck p  file.tuck    # parse   - dump the tree (--ast for JSON)
./tuck ch file.tuck    # check   - typecheck only, no output
./tuck c  file.tuck    # compile - emit source
./tuck b  file.tuck    # build   - emit and compile to a binary
```

Those first two are genuinely useful for learning: run `./tuck l` and `./tuck p`
on a small file and watch text become tokens become a tree.

The test suite is `./run-all-tests.sh` — every `tests/*.nim` plus a CLI smoke
test, behind one pass/fail gate.
