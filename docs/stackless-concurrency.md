# Stackless concurrency (#216)

Status: phases 0–7 are built, apart from liveness for frame fields.
**Stackless is the default** (`--concurrency:stackful` keeps the coroutine
runtime, the one to debug with).
* **Tasks** run stackless on all three backends, waits included.
* **Actors:** under `--actors:single`, an actor whose handlers wait only on
  mailboxes runs as a frame.
* **Whole-suite check:** `TUCK_CONCURRENCY=stackless ./tests/run` re-runs
  every suite under stackless. Only assertions on stackful-specific emitted
  text differ.
* **Phase 0, the spike:** `research/stackless/`.
* **Phase 1, the colouring:** `tuck frames f.tuck` prints it
  (`compiler/frames.nim`, pinned by `tests/suites/frames.nim`).
* **Phases 2–3:** `--concurrency:stackless` runs tasks as frames and stages
  on all three backends, with pauses inside loops and `match`.
  `tests/suites/stackless.nim` checks that each program exits the same and
  prints the same lines, in the same order, as the Nim stackful reference.
  "What phase 2 built" and "Phase 3 on Odin and D" below list how.

## The owner's rulings (2026-11-09)

1. **The semantics stay exactly as they are; only the implementation
   changes.** Tasks, actors, `on select`, sends, awaiting by binding, and
   `main` lending its thread (A94) all behave as today. A compiler flag picks
   the implementation: `--concurrency:stackful` (minicoro, today) or
   `--concurrency:stackless`.
2. **The `[io]` effect makes the async points**, bare `[io]` or any kind
   (`[io: net]` and the rest), just as today. There is no new marker or
   effect, and no `await`.
3. **Tasks and actors are converted together.** The new pass reuses the
   existing analysis: the semantic layer's `asyncCalls`, call edges, SSA
   liveness and the ownership rules.
4. **Frames go on the heap by default.** When a frame's count and size are
   known at compile time, it goes in a slab or on the stack instead, for
   devices with little memory or no heap.
5. **Stage representation and function values follow stagelane**
   (`Ghazalialshafi/stagelane`): stage fns plus a `Hop` trampoline. A
   suspending fn cannot be stored in a `fnsig` slot.

This supersedes the 2026-08-05 runtime ruling (ROADMAP.md, "User rulings"),
which chose stackful only because two hand-written transforms, one per
backend, would drift apart. That risk is avoided here by doing the splitting
**once, on the checked Tuck AST**. Each backend only prints the result.

## Why: the spike

`research/stackless/README.md` has the full table and the caveats. Code
lowered by hand into the form below, against `tuck b --release` today:

| | stackful | stackless |
|---|---|---|
| spawn + await, 2 `[io]` calls | ~4.8 µs | ~10–20 ns |
| task switch | 230 ns | 3 ns |
| spawn | 3.7 µs | 30 ns |
| memory per live task | 256 KB reserved stack | the frame (48 bytes for the example) |

It also needs no `mmap` and no stack switching, so spec Part 9's
"stackless bare-metal path" stops being separate future work. It removes
the Odin gap where a task with arguments cannot be spawned as a coroutine:
a frame is an explicit struct, and nothing has to capture.

## The shape of the output

A **suspending fn** becomes:

* **a frame**: a record whose first field is the header
  `{stage, caller, next}`. It holds the parameters, a `dest` pointer for the
  result (or, for a task root, the result slot) and the locals that cross a
  pause. Locals that do not cross a pause stay ordinary locals of one stage.
* **stages**: plain fns `(env) -> Hop`, one per stretch of code between
  pause points. `Hop = {fn, env}` is returned in two registers;
  `drive` is `while hop.fn != nil: hop = hop.fn(hop.env)`.

What each construct turns into:

* **Pause:** store the frame where it waits (the ready list, a slot, the
  reactor's fd table, the timer wheel or a mailbox), set `stage` to the
  continuation, and return `noStep`. The C stack unwinds to `drive`.
* **Call of a suspending fn:** allocate the callee frame, set its
  `caller`/`dest`/arguments, set our own `stage` to the continuation, then
  **enter the callee's first stage directly** (`return calleeS0(c)`).
* **Return:** write through `dest`, free the frame, and return the caller's
  continuation hop.
* **Loop back edge:** a direct call into the loop head stage. A loop's step
  stage is placed after its body so the jumps into it are direct calls.

`bench_stackless.nim` is a worked example of every one of these.

## The pass

### Where it runs

There is one new lowering pass, `lowering_stackless.nim`. It runs on each
backend's deep copy after typecheck, semantics and the ownership rules, and
only under `--concurrency:stackless`. It emits **new AST node kinds** for
frame declarations, stage fns, hop returns and pause operations, following
the rule that each construct gets its own node kind. Each backend's codegen
prints these, which is a few dozen lines per backend. Splitting, liveness and
the frame layout are decided once, in the shared pass, so the backends cannot
disagree on them. Under the stackful flag the pass does not run, and today's
output is byte-identical.

### 1. Colouring: which fns become frames

* **Pause sites already known:**
  * every call site in `semLayer.asyncCalls`, which is every call to an
    `[io]` callee, bare or kind;
  * `exkSelect`;
  * `exkSend` into an actor whose `on_full` is `wait`;
  * a binding that awaits a task;
  * `waitUntil`;
  * the runtime's parking externs (fd I/O, sleep, the offloaded blocking
    calls).

  The set `semantics.mayDoIoUnseen` already recognises is the starting point.
* **Roots:** task bodies, actor `on` handlers and `on select` arms.
* **Frame fns:** every `[io]` fn reachable from a root through
  `ast_query.calleeDecl` edges. This is a fixpoint over the call graph; no
  callee name is re-derived. Because a fn that reaches an `[io]` call must
  declare `[io]`, "suspends implies `[io]`" holds without a new check.
* **One pause rule, everywhere** (since 2026-12-25, spec §9.2): an `[io]` call
  runs at once and pauses only if it parks. Task bodies, frame fns and actor
  handlers are the same. Until then a task body yielded before every `[io]`
  call, on some backends and not on others.
* **A frame fn called from a non-frame fn** (from `main`, or from a native
  fn) gets a native stub. The stub allocates the root frame (from the heap
  for now; on the stack once #219 lands) and runs the scheduler until the frame finishes: today's
  A94 rule, unchanged.
* **Later refinement, after measuring:** stagelane's purity. An `[io]` fn
  whose `[io]` calls reach no parking extern (a fn that only prints) stays
  native. This needs the runtime's externs tagged as park or no-park.
  Such a fn would then have to count its own calls for the turn rule below.

### 2. Splitting the body into stages

The splitting works on the structured AST, statement by statement, in the
style of stagelane's `lower*`:

* **Expressions:** a pause inside an expression is hoisted into a `let` first,
  keeping evaluation order. TK-PA13, which forbids calls inside payloads,
  already does most of this.
* **`if` and `match`:** a branch that pauses ends in a jump to the join
  stage. A branch that does not pause stays inline.
* **`for` with a pause in its body:** head, body and step stages. `break` and
  `continue` become jumps; the back edge is a direct call.
* **`return`:** write `dest`, run the pending `defer`s, free the frame, hop
  to the caller.
* **`defer` across a pause:** a per-frame pending-action selector, as
  stagelane does for `finally`. Tuck has no `try`, and errors are `!T`
  values, so stagelane's exception routing (its hardest part) has nothing to
  do here.
* **Small fns:** the complexity ceiling keeps fns small, so stage counts
  stay small.

### 3. Frame layout

* **Which locals become fields:** those live across a stage boundary,
  computed with the existing SSA liveness (`analysis_liveness`,
  `ssa_build`). This is stagelane's `demoteFields`, with no new analysis.
* **Ownership:** the frame owns its fields. The ownership rules' moves,
  copies and drops (`tuckMove`/`tuckDrop`, rule D) apply to field accesses
  as they do to locals today. Freeing a frame drops only what the rules
  left owned. Tuck has no references and passes parameters by value, so
  nothing in a frame can borrow from a frame that might move.

### 4. Memory

**Heap first** (ruled 2026-11-09): every frame comes from the heap and is
reused through a per-type freelist (~30 ns per spawn, measured). Other
strategies wait until the heap version reaches parity, and are tracked in
**#219**:
* **Stack:** the root frame of a native stub.
* **Static slab:** an actor's handler chain, which is non-recursive and so
  has a size known at compile time.
* **Bounded task slabs:** tasks with a declared bound.
* **An embedded flag:** refuses any frame type that would fall back to the
  heap.

### 5. Function values

A frame fn cannot be stored in a `fnsig` slot (stagelane has the same
limit). This gets a new diagnostic, numbered at the end of its category in
`compiler/diagnostics.nim`, with `tuck explain` text that suggests wrapping
the call in a task or an actor message.

## Runtime

Each backend's `tuck_rt` gains a stackless runtime of roughly 300–500 lines:

* `FrameHdr`/`Hop`/`drive`, the ready FIFO and per-type freelists (the
  spike's `sl_rt.nim`);
* a timer structure (a hashed wheel like stagelane's, or a heap);
* the existing epoll/kqueue reactor and offload completion pipe, re-pointed
  to park frames instead of coroutines.

**Actors:** one root frame per actor drives its mailbox loop. A handler that
never pauses is a plain native call from that loop, which covers most
handlers. The three `--actors:` modes map directly:
* `single`: every actor's root on main's scheduler.
* `thread`: one scheduler per actor thread.
* `batch`: unchanged staging.

Frames carry no stack, so a later M:N pool mode becomes possible. It is not
in scope here.

## What phase 2 built, and how it differs from the plan above

The pieces:
* `compiler/concurrency.nim`: the flag.
* `compiler/stages.nim`: the backend-neutral splitter.
* `compiler/codegen/nim/nim_stages.nim`: the Nim printer.
* `compiler/tuck_sl.nim`: the runtime.

How it was built, where the plan above left room:

* **Printing, not new node kinds.** The splitter runs on each backend's
  lowered, mangled copy, just before printing. It produces a `StagePlan`:
  stages that hold the original statements, plus a terminator for each.
  The backend prints the statements with its ordinary emitter. Each stage
  opens with a template per frame field (`template x: untyped = tuckF.x`),
  so no expression is rewritten. Odin (`using f`) and D (`with (*f)`) have
  the same device for phase 3. The splitting is still decided once, in
  `stages.nim`, so the backends cannot disagree on where a task pauses.
* **Frame fields:** every local declared in a list that is split, with no
  liveness demotion yet. Liveness can come later as a size optimisation.
* **Where a turn ends:** before the **statement** that holds the `[io]`
  call. The statement has not started yet, so nothing observable moves
  across the pause.
* **`defer`:** a stage's `return` is not a scope exit. Each `defer` in a
  split list is armed by a flag in the frame and runs at its scope's real
  exit: the jump out of a branch, or the frame's end (`tuckSlExit`, armed
  defers last first). The ownership rules' `defer: tuckDrop(tmp)` needs
  exactly this.
* **Native callers:** a frame fn keeps its ordinary proc for native callers
  (`main`, native fns) and gains a frame form for frames.
* **Spawn and await:** an unbound task call spawns and is not a pause. A
  bound one, inside a frame, ends the stage and parks on the task's slot.
  From `main`, `tuckSlAwaitMain` lends the thread.
* **One scheduler:** the coroutine scheduler's `runNext`/`hasPending` step
  stackless frames as well. So every loop where `main` waits (awaiting, an
  actor's `waitUntil`, lending to an fd) runs them.

**Phase 3, on Nim:** loops and `match` are cut too (`tests/stackless/loops`).
* **A loop whose body pauses** keeps its iteration state in the frame:
  * a counter and an end for a range;
  * an index for a named Seq, with the element a template **view**
    `xs[idx]` (no copy, as Nim's `for` gives);
  * nothing extra for `for cond:` / `loop:`, which re-test at a head stage
    that runs a condition which may wait on a helper, every iteration.
* **A `match` whose arms pause** is printed as the backend's own `case`,
  each arm's body replaced by a jump to that arm's stage chain.
* **`break` and `continue`** become jumps, both as statements and inside an
  inline `if`. A loop nested natively inside a stage keeps its own.
* **Scopes:** every split branch, arm, loop body and block is a scope with
  an id. A jump that leaves scopes calls their exit procs (`TuckXˑfˑN`),
  which run and disarm the armed `defer`s, innermost first.

**Phase 3 on Odin and D** (`codegen/odin/odin_stages.nim`,
`codegen/d/d_stages.nim`, `tuckrt/tuck_sl.odin`, `tuckrt_d/tuck_sl.d`). They
print the same `StagePlan` the Nim printer does:
* **Fields by name:** Odin opens each stage with `using tuckF`. Stackless
  files declare `#+feature using-stmt`; stackful files are unchanged. D
  wraps each stage in `with (*tuckF) { }`.
* **Returns:** a `return` goes through a per-frame `TuckRetˑf` instead of
  Nim's generic `tuckSlRet`.
* **Seq loop element:** a split loop over a Seq copies the element into a
  frame field each iteration. That is a bit copy, so as far as ownership is
  concerned it is a view: the rules never drop a loop element.
* **D jumps:** a jump that leaves scopes becomes a small function
  (`TuckJˑfˑN`). D has no statement-expression that could run the scope
  exits and return in one place.
* **D frames are GC-allocated,** because a frame holds slices the GC owns.
* **Scheduler hooks:** each backend's scheduler steps frames from the same
  places as Nim's: Odin's `runNext`/`hasPending`, and D's
  `readyCount`/`stepOne`.

**A difference this exposed.** Odin and D *stackful* did not yield before an
`[io]` call in a task body, and Nim's did. Since the one pause rule, all of them
interleave alike under both flags, and the suite asserts it.

**Phase 4, statements that wait.** The runtime's waiting calls park in the
middle of their own code:
* an fd read or write, and a `connect` in progress;
* a sleep;
* an offloaded file read;
* `on select`;
* a send into a full mailbox;
* `waitUntil`, `alive` and `pingUs` on an actor.

A frame has no stack to park on, so a statement holding one of these runs
on a **helper stack**:
* **The cut:** the splitter ends the stage with `tkOnStack`. Each backend
  prints the statement as a helper proc that takes the frame as its
  environment.
* **The worker:** the runtime (`tuckSlOnStack` in `tuck_async.nim`,
  `tuck_coro.odin` and `tuck_coro.d`) hands the statement to a pooled
  worker coroutine and resumes it at once, or, when the task has had its
  turn, queues it behind the others.
* **If it doesn't wait:** the statement finishes there and the stage
  carries straight on, as stackful does.
* **If it waits:** the worker parks through the ordinary reactor. The frame
  parks too, and the worker requeues it when the statement is done.
* **Conditions:** an `if` or loop condition that waits is computed on the
  helper into a frame `bool` (`tuckCondN`) first.
* **`main`:** `tuckSlAwaitMain` lends the thread to frames, coroutines and
  the reactor, as `awaitResult` does.

Why this design rather than a stackless hook per primitive (stagelane's
way):
* **Semantics:** the code that runs is the **same extern code stackful
  runs**, so they stay the same by construction.
* **Less work:** nothing is rewritten per extern on three backends.
* **Stacks are rare:** a stack is in use only while a call actually waits,
  and workers are reused.

Measured:
* **The turn rule** (`compiler/turns.nim`, `TuckTurn` in each runtime). Two
  tasks read the clock without pause for 300 ms while a third sleeps 5 ms,
  twenty times (release builds). The worst sleep and the reads per busy task:

  | | sleep before | sleep now | reads before | reads now |
  |---|---|---|---|---|
  | Nim | 300 ms | 5.07 ms | 555k | 1.21M |
  | D | 300 ms | 5.10 ms | 415k | 1.08M |
  | C | 301 ms | 5.03 ms | 559k | 1.21M |
  | Odin | 300 ms | 5.08 ms | 243k | 500k |

* **Why 16:** with 100 busy tasks (on C) the worst 5 ms sleep is 5.2 ms at a
  turn of 1 to 16, 5.4 at 32, 5.6 and up at 64, 6.2 at 128 and 12 to 14 at 1024.
  The reads go from about 10k per task at 1 to 31k at 16 and level off near 42k.
* Example 42 (real sockets) and examples 29 and 30 (`on select` racing a
  read and a timeout) run the same as the Nim reference on all three
  backends.

Native hooks for the hottest waits (fd readiness, sleep) remain an option,
for speed only and only where a measurement shows they would help.

**Phase 5, actors.**

*Which modes change:*
* **`thread` and `batch`:** these run a handler on the actor's own OS
  thread, not on a coroutine. A wait there lends that thread, as `main`
  does. So under stackless they need no new mechanism, only one fix: the
  frame ready list, worker pool and driver count are now **thread-local**
  on every backend, because a handler that spawns a task must not race
  `main` on them.
* **`single`** is where actors were coroutines, and where phase 5 changes
  something. Nim had it first; Odin and D have it now too (with `batch`),
  frame actors included.

*Frame actors under `--actors:single`:*
* **Which actors qualify:** the colouring (`frames.nim`, `pureActors`)
  finds the actors whose handlers and select arms wait **only on
  mailboxes**: sends, `waitUntil`/`alive`/`pingUs`, directly or through
  member fns. `tuck frames` lists them.
* **How one runs:** such an actor starts with `tuckStartActorFrame`. Its
  slot *is* its frame (the header is the slot's first field), and its one
  stage is the coroutine's old loop body: drain until empty, answer a ping,
  mark itself unqueued. A send queues the frame again.
* **A send into a full mailbox:** it pumps the scheduler from inside the
  stage, as `main`'s does, until the receiver has made room. The actor
  stays queued meanwhile, so nothing runs it twice.
* **A send into its own full mailbox** is still caught: the runtime knows
  which frame actor is mid-pass.
* **Actors that keep their coroutine:** any actor with an `[io]` call, a
  select or a task await in a handler, where the handler needs a stack to
  park on.

Measured with `--release`, `--actors:single`, wall time for the whole run:

| program | stackful | stackless |
|---|---|---|
| `benches/savina/pingpong` | 9 ms | 5 ms |
| `benches/savina/threadring` | 7–8 ms | 4 ms |

The suite checks each actor program the same in both modes and checks that
a frame actor really started: examples 26 and 27, both Savina ports,
`sends`, and `mixed_actors` (a frame actor beside a printing coroutine
actor).

**What re-running the whole suite under stackless found**, all fixed:
* `planFrames` crashed on pool and slab operations.
* The colouring could not see calls through an interface or group member,
  or inside a generic fn. Such a call may wait, and a generic fn that may
  wait runs on a helper stack: generic frames would need generic frame
  types.
* Odin printed a direct call for an unbound task call with arguments.
* D mis-resolved `(field).idup` inside `with`.
* Odin counted pooled helper stacks as leaks.

**Phase 6, frames without the heap (#219).**

*Where a frame lives:*
* **A callee's frame lives inside its caller's.** A frame runs one callee
  or awaited task at a time, so each frame type carries `tuckSub`: a union
  (Nim `{.union.}`, Odin `#raw_union`, D `union`) of every frame type it
  calls or awaits. The constructor takes the storage as `tuckAt`, and a
  frame built there is marked `embedded` in its header, so finishing it
  frees nothing.
* **A task awaited from `main`** has its root frame on `main`'s stack,
  because `main` waits right there.
* **The heap is left only for frames that cannot be embedded:**
  * a call between two frames on one **call cycle**, found from the strongly
    connected components of the call graph (`frames.nim`). Embedding there
    would make the frame types contain each other.
  * a task **spawned without being awaited**, of which any number may be
    outstanding.

*`--frames:static`:*
* **What it refuses:** any frame that would still come from the heap, and
  any statement that would borrow a helper stack. Each reason is named with
  its place.
* **The same list in the report:** `tuck frames` prints it, or says that
  every frame is embedded.
* **Examples:** example 28 builds and runs under the flag on all three
  backends. Example 42 lists its socket calls, its sends and its two
  spawns.

Measured: `b_await` goes from 22–24 ms to 19–23 ms with `main`'s roots on
its stack. The point is memory, not speed: the freelist was already fast.

Not built yet, and **refused rather than run wrong:**
* **At compile time:** each of these is refused with its line:
  * a pause inside `defer`;
  * a `return`, `err`, `break` or `continue` inside a statement that
    waits;
  * a frame call nested inside a larger expression, a condition, a match
    subject or a loop range;
  * a destructuring `for`, or a `for` over a computed sequence, whose body
    pauses.
* **At run time:** a wait that still reaches the lend path from inside a
  stage would stop with exit 70 and a message. That is a safety net; no
  colouring rule leaves such a call outside a helper.

## Phases and exit criteria

| phase | work | done when |
|---|---|---|
| 0 | spike | **done**: `research/stackless/` |
| 1 | colouring pass and a dump (`tuck frames`: frame fns and pause sites; frame fields move to phase 2, where liveness is computed for the split) | **done**: `tests/suites/frames.nim` pins examples 14/28/29/30/42/26/27 and one program per rule in `tests/frames/` |
| 2 | flag, splitting of straight-line code and `if`, the call protocol, `defer`; tasks; Nim backend | **done**: `tests/suites/stackless.nim` runs example 28 and `tests/stackless/{order,values}` under both flags, same exit code and same stdout. A pause inside `match` moved to phase 3; example 14 cannot run in either mode (`http` is pending) |
| 3 | loops, `break`/`continue`, `match`, liveness for frame fields; Odin and D emitters, checking the `Hop` two-register return on their ABIs | **done**, except liveness: `tests/suites/stackless.nim` runs `order`, `values`, `loops` and example 28 stackless on Nim, Odin and D, each matching the Nim stackful reference. Liveness (fewer frame fields) is a size optimisation, deferred |
| 4 | runtime parity: reactor, timers, `on select`, offload, waiting sends, `waitUntil` | **done**: statements that wait run on pooled helper stacks. `parks`, `sends` and examples 28/29/30 match the Nim reference on all three backends, and 42 (sockets) was checked by hand |
| 5 | actors in all three `--actors:` modes, urgent mailboxes, `alive`/`pingUs` | **done**: `thread`/`batch` unchanged (handlers run on actor threads) with thread-local frame state. Under `single`, an actor that waits only on mailboxes runs as a frame. The actor suites pass under `TUCK_CONCURRENCY=stackless` |
| 6 | (#219) static slabs for actor chains, stack root frames, embedded flag; measurements | **done**: callee frames embed in their caller (a union per frame type), awaited tasks in their awaiter, main's roots on its stack, and frame actors in their slot (phase 5). The heap is left only for call cycles and unawaited spawns. `--frames:static` refuses what remains, naming each |
| 7 | differential run: every concurrency suite under both flags in CI | **done**: **stackless is the default** (ruled 2026-11-10). CI runs every suite twice, the second time under `TUCK_CONCURRENCY=stackful`. `examples/` tracks the default's output and `examples/stackful/` the stackful twin of each file that differs. A golden has a `.stackful` twin where the modes differ, and a text assertion reads `harness.stacklessRun()` |
| 8 | Odin and D reach Nim's actor modes (asked with phase 7) | **done**: `--actors:single` and `--actors:batch` on Odin (`-define:`) and D (`-version=`, plus `tuck_batch.d` for the knobs), frame actors included. `stackless.nim` runs the actor programs under both modes on all three backends in both concurrency modes against the Nim reference, and `mailbox_full.nim` runs its mode assertions (waiting sends, self-send, `[urgent]`) on each. Odin and D copy a staged run into the mailbox at handover where Nim moves batch pointers; a run reserves its room when it opens, so a handover always fits |

**Tests:** CI runs every suite in both modes, and `stackless.nim` compares
the modes directly, per backend and per `--actors:` mode. `examples/` holds
the default's (stackless) output, `examples/stackful/` the twins that differ.

**Known, and not the transform's:** `tests/stackless/mixed_actors.tuck`
waits on a predicate that reads a SECOND actor's state. A predicate is
re-tested when the actor it is registered with handles a message, so if the
second actor's last change lands after that, the wait never ends. Thread mode
passes by timing; batch mode hangs on every backend, Nim included, so the
batch run leaves it out. The language fix is a predicate re-tested on every
actor it reads.

## Risks

* **Debugging:** a stage fn's stack trace ends at `drive`, with no caller
  chain. A frame's `caller` links can be walked to print one on a panic,
  as stagelane's internals suggest.
* **Code size and compile time:** each stage is a fn. This is bounded by
  the complexity ceiling and measured per phase.
* **Ownership at frame boundaries:** a value moved into a frame field and
  dropped at frame free is new ground for the rules. Phase 2 pins it with
  run-gated leak checks.
* **Order:** spawn keeps enqueueing rather than running the task inline, so
  the interleavings stay today's. stagelane's `goInline` is faster, but it
  changes ordering, so it is out.
