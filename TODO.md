# TODO — every known bug, gap and unfinished thing, in one place

Collated 2026-08-29, re-verified 2026-09-12. This file is an INDEX, not a
replacement: each entry says what is wrong, how confident we are, and where
the full write-up lives. Fix an entry, delete it from here and update its
source.

**Entries marked [verified 2026-09-12]** were re-run against the compiler on
that date during the documentation audit. Everything else is carried over
from 2026-08-29 with its original confidence key and has NOT been re-checked
— four entries turned out to be already fixed when they were, so treat an
unverified `[repro]` as a lead, not a fact.

**These are also GitHub issues** — #4-#36 on kobi2187/tuck, posted 2026-09-12,
one per entry. The issue is the place to discuss and the place to close;
this file stays the index with the cross-references and the sources. If you
close an issue, delete the entry here too, the way the header already says.

**The suite is the authority.** `./tests/run` prints every `OPEN` line, and
`tests/suites/end_to_end.nim` checks the count in `MISSING-FEATURES.md`
against the number of `bugOpen` assertions, so those two cannot drift apart
silently. Everything else here is prose and can.

Sources collated:
`MISSING-FEATURES.md` · `stdlib-project/FRICTIONS.md` ·
`thoughts/shared/audits/stage-boundary-crossings.md` ·
`thoughts/ledgers/CONTINUITY_CLAUDE-d-backend.md` ·
`scratchpad/actor-playground/FINDINGS.md` ·
`scratchpad/iface-playground/FINDINGS.md`

Confidence key: **[repro]** reproduced by running · **[read]** read from the
code, not run · **[design]** a decision that was never made.

---

## 0. Open bugs pinned by the suite (3)

These are the only entries with a failing assertion behind them:
`tests/suites/known_bugs.nim` states the CORRECT behaviour and marks it
`bugOpen`, and `end_to_end` checks the count against `MISSING-FEATURES.md`
§A. Flip the marker to `bugFixed` when one starts passing. All three were
found by the 2026-09-12 documentation audit, and all three share one shape:
the checker says OK and the emitted source does not compile.

- [ ] **A1 — an attribute name is reserved outside brackets too.**
  `priority` names a FIELD fine, but `fn priority(...)` is "Expected
  function or event name" and `{priority: int}` as a parameter is refused.
  The TK-PA08 diagnostic's own text promises all three work. Whether to
  narrow the reservation or the promise is a ruling.
- [ ] **A2 — a fn with no declared return type accepts `return x`.**
  `fn f({x: int}):` + `return x` passes `tuck ch`, emits
  `proc tuck_f*(x: int): void = return x`, and nim answers "no return type
  declared". Whether omitting `->` should be rejected or mean `void` is a
  ruling; returning a value from such a fn is wrong either way.
- [ ] **A3 — a `[read]` register field can be written.** Emits
  `tuck_RCC_HSIRDY_get() = true` ("cannot be assigned to") because a
  read-only field emits no setter. The reverse direction, reading a
  `[write]` field, IS enforced (`TK-RE02`), so spec 8.1's symmetric claim
  is half true.

> Older entries below cite `MISSING-FEATURES A1`/`A2`/`A4`. Those numbers
> referred to a previous §A list whose entries have since been fixed and
> removed; they do NOT mean A1-A3 above. Follow the named suite instead.

## 0.5 Fixed since the last collation — verified 2026-09-12

Re-running the 2026-08-29 entries found four that no longer reproduce:

- **Field access on a primitive is checked.** `s.wibble` on a `str` is now
  `TK-TY02: no field 'wibble' on type str`. Was: typechecks clean and
  becomes `<unknown>`. Very likely closed when `Unknown` was removed.
- **`len` resolves properly.** `xs.len` on a `Seq[int]` checks.
- **Generic `actor` parses.** `actor Box[T]:` is accepted by the parser.
  Whether it should EXIST is still the open ruling (§2).
- **`const` initializers may call a pure fn.** `const timeout = 5.ms`
  works; TOUR.md carried a warning saying it was rejected.

Two more changed symptom rather than being fixed — both now produce a hard
error instead of silently doing the wrong thing, which is an improvement but
not the stated correct behaviour:

- A member fn shadowing a top-level fn: `{n: 41} noise` is now "missing
  required field 'self'" rather than silently selecting the member.
- By-type payload matching for member calls: same message, rather than
  checking OK and dropping the payload.

## 1. Design gaps — a decision was never made

These are not bugs. Nobody has ruled, so no implementation can be correct.

- [ ] **[repro] Full-mailbox policy is unstated, and today it deadlocks.**
  `send` is fire-and-forget and `[queue: N]` is a compile-time bound, so a
  mailbox can fill. The spec never says whether it blocks, drops or raises.
  Observed: it DROPS silently, and a `waitUntil` on the dropped work then
  spins forever. All three backends agree because D was built to match
  rather than invent a fourth behaviour. → FRICTIONS #9 (with the
  2026-08-29 update), actor-playground FINDINGS.
- [ ] **[repro] `send` without `waitUntil` never delivers.** 10 sends into a
  queue of 4 with no wait leaves the actor untouched: `main` never yields,
  so the daemon never runs. An actor program with no `waitUntil` and no task
  does nothing at all. → same sources.
- [ ] **[design] How `Seq` crosses a call boundary.** Emitted as a plain
  value in/out — no `sink`, no `var` — so an append loop is O(n²) today.
  The call-site spelling (`xs ..push {v}`) is already right either way, so
  this is a lowering decision, not an API one. → FRICTIONS #8.
- [ ] **[design] Correlation tokens for actor replies.** Decided in
  principle: the token is a payload field the CALLER generates, and the
  actor keeps a table (probably a hashtable, tracking finished values and
  pending work). Nothing implemented; no codegen change expected since the
  token rides as an ordinary parameter.
- [ ] **[design] Recursive types have no expression.** Direct
  self-containment is infinite-sized; the corpus works around it by indexing
  into a flat `Seq`. Fine in an arena world, but currently forced rather
  than chosen. Lands on `std.encoding`, `std.reflect`, ASTs, JSON.
  → FRICTIONS #4, ROADMAP "slab allocator" experiment.
- [ ] **[design] Hashing primitives.** `satisfies int: Hashable` is refused
  (correctly — `satisfies` matches declared objects), which leaves
  `Table[str, V]` with no way to hash its key. Blocks `alloc.map` and
  `alloc.set` entirely. A `fnsig` hash slot needs no language change and is
  the current front-runner. → FRICTIONS #6.

## 2. Unimplemented / partial language features

- [ ] **[repro] Generic `actor` does not parse.** Blocks a service actor
  generic over its payload. Genuinely unclear whether it SHOULD exist — an
  actor is a compile-time singleton, so "one instance, generic over T" may
  be meaningless. Wants a ruling either way; today the error reads like a
  parser gap. → FRICTIONS #2.
- [ ] **[repro] Storing into a `fnsig` slot is not signature-checked.**
  A `{a: str} -> str` fn sits in a `{x: int} -> bool` slot with no
  complaint. Calling THROUGH a slot checks arity, so the gap is specifically
  the store — which is `bake`'s whole contract. → FRICTIONS #3.
- [ ] **[read] Effect propagation is require-declared, not inferred.** The
  ruling is implicit propagation; the checker still makes you declare it.
  → MISSING-FEATURES D, ROADMAP:26.
- [ ] **[read] Typed select sources.** `on select` lowers `read <fd>` and
  `timeout <ms>` only. Dotted forms (`resp.ok`, `timeout.5s`) parse as
  opaque strings. Blocks example 16. → MISSING-FEATURES B/C.
- [ ] **[read] Numeric conversion work (ROADMAP ruling, ordered).**
  (a) enforce no-implicit-conversion at binding sites — `compatible()` in
  `typecheck.nim:263`, with the `strictKind` define already there to measure
  the blast radius; (b) implement `~`/`^` so there is a way to say yes;
  (c) implement `[wrapping]`/`[trapping]` for real, THEN switch the default.
  Only `[saturating]` has codegen today. A default naming `[trapping]` is
  theatre until trapping traps.
- [ ] **[design] Variant sets in fn signatures.** Semantics ruled
  (`ProtocolStage<Login|Active>` narrows where a fn may be called); the
  SPELLING is unsettled, since `[T]` and `[...]` are taken.

## 3. Checker bugs

- [ ] **[repro] Field access on a primitive is unchecked.** `s.wibble` on a
  `str` typechecks clean and becomes `<unknown>`.
  `typecheck.nim missingFieldMessage` declines to report when the receiver
  has no declared fields — deliberate for sum types, but it means every
  primitive receiver accepts every name. **Pinned:** `known_bugs`, bugOpen.
  Related: `len` is declared NOWHERE (not std, not any runtime) and resolves
  by luck in whichever backend spells it the same way. Declaring it needs
  the `seq`/`str` ambiguity settled and `Seq[T]` binding against `Seq[int]`
  — both hit and reverted. → MISSING-FEATURES A4.
- [ ] **[repro] A member fn shadows a top-level fn of the same name.**
  `collectSigs` registers members under their bare name in the same flat
  `fnSigs`. Attempted and reverted: members must STAY there, because
  `d.noise` resolves through `asFnByName`. Needs call resolution to
  distinguish them. **Pinned:** `member_names`. → MISSING-FEATURES A1.
  UPDATE 2026-09-05: `fnSigs` now holds EVERY signature under a name
  (`Table[string, seq[FnSig]]`) and receiver-driven selection landed for
  the two member-call paths, which fixed the sibling bug (two objects each
  declaring `hash`). This one is the remaining half: `{n: 41} noise` has no
  receiver, so choosing between a member `noise` and a top-level one has to
  select by PAYLOAD SHAPE (which candidate's required params the supplied
  fields cover) in `asDeclaredCall`. The table can finally represent the
  choice — the earlier attempt was reverted partly because it could not.
- [ ] **[repro] By-type payload matching does not run for MEMBER calls.**
  `{n: 7, text: "x"} b.grow` against `grow({self, count: int, label: str})`
  checks OK and then drops the payload entirely. `payloadFields` reports
  `shapeKnown=false` for a member call, so the claim passes never run. The
  same payload against a top-level fn works. → audit F6.
- [ ] **[repro] `declForType` is never recorded for inferred types.**
  `resolveTypeNames` walks only types the user WROTE, so a type the checker
  synthesized for an expression has no declaration edge and every consumer
  re-derives it by name — a decl-list scan per node, which is why emit is
  quadratic. A partial fix landed (`resolveInferredTypes`); it does not
  reach these nodes, which arrive with `id=unset`. → audit F1.
- [ ] **[repro] `callParamsFor` unrecorded for three categories** — pending
  fns, distinct-type ctors, combinators. Every backend therefore keeps a
  decl-scan fallback (~150 lines across three). Members were fixed
  2026-08-27; these three remain. → audit F2.
- [ ] **[repro] Emit is quadratic in every backend.** D's share of a compile
  went 0.03s / 0.11s / 0.38s at 200 / 500 / 1000 types — doubling n
  roughly quadruples it. Nim has the same curve with a smaller constant.
  Cause is the decl-list scans above, not the emitters. → audit, SCORES.md.
- [ ] **[read] `decl_index.nim` may be the wrong fix.** It makes emit-time
  re-derivation cheap instead of removing it; measured gain was 0.84s →
  0.80s. If F1/F2 land and the scans disappear, DELETE it rather than keep a
  cache for work that no longer happens. → audit F4.
- [ ] **[read] One C implementation of the runtime.** Nim, Odin and D
  runtimes are mirrored BY HAND and have drifted repeatedly. Collapsing the
  offload seam into one C file bound over the existing FFI removes the
  class of bug. The coroutine engine already works this way (all three
  drive the same vendored minicoro), which is the precedent.
- [ ] **[read] Stage boundaries leak.** 90 emit-time queries across the
  three backends re-derive facts an earlier stage should have recorded.
  Rule: a question asked at emit means an earlier stage did not finish.
  → the whole audit document.
- [ ] **[read] `lowerExpr`'s children-recursion order is per-pass, not a
  rule.** `lowering.nim`: `flattenRegistryRaise` now runs BEFORE the
  `for c in e.children: lowerExpr(c, m)` loop (moved there to fix the
  `SystemEvents.raise` double-call bug this session); `flattenMemberCallPayload`/
  `explodePayload` still run AFTER it, because they need already-lowered
  children. The ordering is correct today only because I hand-traced one
  bug into it — nothing enforces a new pass picks the right side. A wrong
  side silently corrupts the AST (no compile error), which is exactly what
  happened before the fix. Needs either a comment convention every future
  pass must read, or (better) a per-pass ordering check built on
  `PipelineStage`. (A `requireOrder` for this was drafted and never called;
  it was removed as dead code on 2026-09-26.)
- [x] **[read] No real "indexing" stage — two `buildDeclIndex`s, same
  name, different shape.** RESOLVED 2026-09-26: there is one index,
  `decl_index.DeclIndex`, and all three backends read it through
  `ctx.index`; Nim's differently-shaped copy is gone. `compiler/decl_index.nim`'s `DeclIndex` is
  built lazily per backend, on demand, at codegen time; `codegen.nim` has
  a SECOND, differently-shaped proc also named `buildDeclIndex` for its
  own use. Nothing checks the two agree. Neither is a whole-program gate
  anything else waits on, despite reading like one.
- [ ] **[read] `checkOrDie`'s typecheck→verify-effects ordering is
  enforced only by a comment.** Typechecking resets the shared `semLayer`
  side-table; `verifyModuleEffects` must run after or async call-site
  marks are wiped before codegen reads them. No assertion catches a
  future reordering. Saved plan's Phase 2 (`PipelineStage` enum +
  `requireOrder`, `--verify-stages` opt-in) targets this directly —
  drafted, not applied.

## 4.5 Found by the stdlib-project dogfooding pass (2026-09-04)

Seven agents each built a small real app under `stdlib-project/apps/`
against the actual compiler (not the design docs) — full reports in each
app's own `FINDINGS.md`. Nine distinct, reproduced bugs surfaced. All of
them share one shape: `./tuck ch` reports `OK`, and the failure — a broken
Nim/Odin build, a runtime crash, or (bug 4 below) silently wrong output —
only shows up one or two stages later. That gap is the pattern worth fixing
as a *class*, not just nine individual entries; see `INTEGRATION.md`'s
"Sequencing" section for why the interface-dispatch one specifically blocks
that design's whole premise.

- [ ] **[read] No string escape sequences at all** — `\"` is a lexical
  error (`Unexpected character: \`), not silently mis-lexed.
  `spellchecker`. Worth stating explicitly in LANGUAGE-OVERVIEW.md §0,
  since every reader's first instinct is `\"`; workaround is single-quote
  string delimiters.
- [ ] **[design] A PARAM named after a backend keyword still breaks that
  backend.** The 2026-09-04 mangling change closed this for LOCALS (`var
  out = ""` builds everywhere now) but deliberately stopped at params, so
  `fn f({out: str})` is still a Nim syntax error in emitted code — same
  failure, one step over.
  Params were tried and reverted in that same change, and the reason is
  the design question, not an implementation snag: **a param name is not a
  free identifier, it is a contract with the field layer.** Three distinct
  pairings break if it moves alone —
  (a) it is the payload field a caller binds BY NAME (`{path: "x"}
  readFile` matches `path` to the param), and codegen's payload explosion
  re-matches `recordFieldNames` against param names at emit time;
  (b) a task's params ARE the fields of the envelope struct its spawn
  packs, and an actor handler's params are the message envelope's fields —
  renaming references left the envelope naming `fd` while the body read
  `tuck_fd` (reproduced: Odin `Undeclared name: tuck_fd` in 29/30, `tuck_base`
  in 28, `undeclared field 'n' for tuck_WorkerMsg` on Nim);
  (c) `self` is matched literally by every backend (`tuck_self.total cannot
  be assigned to`).
  So the fix is not "mangle params too" — it is deciding whether the FIELD
  layer moves with them (envelope fields, payload field names and `self`
  all mangled in lockstep) or whether params stay a stable public contract
  and collisions there are instead REJECTED at declaration with a
  diagnostic naming the backend keyword. The second is much cheaper and
  loses nothing a user wants; the first is what "everything gets the
  prefix" would actually require. Undecided on purpose — revisit when the
  field-name question comes up on its own terms, since `ForeignSpellings`
  and the reserved-word diagnostics already give the rejecting path a
  natural home.

## 5. Backend bugs

### Nim
- [ ] **[repro] Invariants cannot be kept in a release build.** See §2.
- [ ] **[repro] An actor handler containing a registry raise emits nothing
  usable** — no proc for the handler at all (example 20). Same source fails
  in D differently, so the cause is upstream of both.

### Odin
- [ ] **[repro] A list literal cannot reach a `Seq` parameter.**
  `[dynamic]T` has no literal form. Needs statement hoisting in the emitter.
  **Pinned:** `interface_seq`. → MISSING-FEATURES A2.
### D
- [ ] **[read] Registers are not `volatile`.** D has no volatile qualifier;
  `core.volatile`'s load/store are the supported spelling. Correct for the
  examples, wrong for a real embedded target.
### Cross-backend
- [ ] **[repro, verified 2026-09-12] `recursive_types` fails only under the
  full parallel run.** `t.hostBuilds "...and every backend's host compiler
  accepts it"` (the non-first-payload-variant case,
  `tests/suites/recursive_types.nim:42`) failed once in a full `./tests/run`
  and passed both in isolation and on the next full run. Seen twice before
  as an intermittent `Bad file descriptor` reading a child's pipe; the
  harness now catches that and names the command, and this occurrence did
  NOT report EBADF — so there may be a second cause, most likely two suites
  writing the same build directory under `--jobs`. Not reproducible on
  demand. It was struck off the list on 2026-09-12 as "probably fixed
  earlier"; this run says otherwise.
- [ ] **[repro] The Nim backend is stricter than D on numeric mixing.**
  `acc + payload.value` with `acc: int` and the field `u16` compiles in D
  and fails in Nim. Same source, two answers about which programs exist.
  The numeric-conversion ruling closes this; until then it is a portability
  hole. → ledger.

## 6. Diagnostics — right refusal, wrong message

A cluster with one shape: the compiler is correct to refuse, but the message
describes the parser's or backend's problem rather than the author's.
FRICTIONS calls #7 the house standard — it names the type, the rule, the
position, and a way forward.

- [ ] **16-actor-tasks-unified-syntax** — fails the CHECKER, not codegen:
  `.fn {args}` on an undeclared method (the example needs a `pending:`
  stub), plus dotted select sources. → MISSING-FEATURES B.
- [ ] **20-embedded-mp3-player** — see the Nim and D entries above.

## 8. Object member receivers alias — undecided, needs a ruling

Found 2026-08-29 while probing the stateful-value question. NOT fixed: the
resolution is a language decision, not a codegen one, and it was left open.

**The facts, all reproduced by building and running:**

- Chains are CORRECT and uniform. `c ..bump` emits `c = bump(c)` in every
  backend — return-value assignment, no aliasing. `checkMutatorCall`
  (`typecheck.nim:1188`) enforces the contract: a `..` mutator must return the
  receiver's type. Records prove the whole path: `let b = a ..withPort {p:8080}`
  leaves `a` at 1 and gives `b` 8080.
- The DIRECT call has no such contract. `{self: c} bump` emits `bump(c)` with
  `self: var Counter` (`codegen.nim:1315`, unconditional — no body analysis
  exists anywhere in the compiler). The member mutates the CALLER's object.
  `let r = c.bump` gives `r.n=1` AND `c.n=1`; value semantics says `c.n=0`.
- A READ-ONLY member cannot be called on a parameter. `p.sum` where `sum`
  mutates nothing fails in Nim with `expression 'p' is immutable, not 'var'`.
  Legal Tuck, rejected in the backend's words. Works on a local, because Nim's
  `var T` binds any addressable location — which is why every existing test
  misses it (they all use locals).
- **The three backends disagree.** Nim: `var self`, aliases. D: `ref self`,
  aliases, and `tests/suites/d_backend.nim:185` RUNS a program asserting the
  receiver mutates across two direct calls (expects 9). Odin: declares `^T`
  but its call sites never pass an address — its own comment says
  `# ponytail: call sites don't take the address yet`.
- `value_semantics.nim:383` is the only Nim-side coverage and is `okCheck` —
  typechecks a member that mutates `self`, never calls it. That is how this
  survived.

**The ruling needed:** are function arguments copied, `self` included?
- If YES (`self` is an argument like any other): `var self` dies in all three
  backends, the read-only-on-param defect and Odin's unwired call sites both
  fall out for free, `d_backend.nim:185` is asserting the wrong thing and gets
  rewritten to the chain form, and a member that writes `self` but does not
  return the object type becomes a silent no-op — example 04's
  `fn play({episode: Episode}) -> void` is exactly that shape, and probably
  wants rejecting the way `checkMutatorCall` already rejects it for chains.
- If NO (object members are the language's one aliasing construct): it needs
  saying in the spec, `let c` is genuinely unsafe through a member call, and
  the read-only-on-param defect needs the body analysis that does not exist
  in order to emit a plain `self` for non-mutating members.

Related and separate: `{self: Self}` declares but cannot be CALLED —
`argument to 'louder' expects Self but got Player`. `Self` is substituted in
five places (`typecheck.nim:529/532`, both backends, conformance) but not on
the call path. `value_semantics.nim:391` uses this exact shape and only
`okCheck`s it.

## 9. Backlog — raised in conversation, not yet started

- [ ] **The markdown is off from reality, and reads badly for a newcomer**
  (user, 2026-09-12). Not a tidy-up: the docs assert things that are not
  true, which is worse than silence because a reader has no way to tell.
  Concrete instances found in ONE session:
  - spec §7.3 described `arena` scope analysis in the present tense while
    `arena` parses to an empty type and drops its body (fixed by adding a
    status note, not by implementing).
  - spec §8.1 read as though `register` worked everywhere; every field read
    and write failed to compile on Nim.
  - `COMPILER-TOUR.md` still describes the hand-written AST serializer that
    `ast_serializer.nim` replaced with jsony (CLAUDE.md already flags this).
  - `MISSING-FEATURES.md`'s open-bug count is checked by the suite, but its
    prose sections drift freely — the `register`/`arena`/`pool` trio were
    described as siblings when the three were in three different states.
  - README's document trust ranking exists precisely because this keeps
    happening, which is a workaround rather than a fix.
  **MEASURED (2026-09-12): 53 of 343 ```tuck blocks in the repo's markdown do
  not parse**, and that is after excluding the two shapes a doc legitimately
  shows (TK-PA03 a top-level statement, TK-PA09 a signature with no body).
  Eight are in the spec itself. Worked examples of what "wrong syntax" means
  here:
  - `tuck-spec.md` shows `poll()` / `done()` — Tuck has NO paren-call syntax,
    and the parser has a dedicated diagnostic saying so.
  - `TOUR.md` shows `io::printLine` — `io` is a reserved attribute name now,
    so the module-qualified form no longer parses.
  `tools/doc_snippets` measures this and `--list` names every offender; the
  `doc_snippets` suite ratchets the count so it cannot grow while the real
  work waits.

  The shape of the work: decide per document whether it is NORMATIVE (the
  spec: must match the compiler, and a gap gets a "Status: not implemented"
  note like §6.3 and now §7.3) or a NARRATIVE (tours, articles: may lag, and
  should say as of when). Then reconcile each against the compiler, since the
  compiler is the authority the README already names. `tuck validate`'s
  coverage report is the other mechanical input.

- [ ] **Actor threading model.** Today all actors AND tasks share one
  cooperative scheduler on one OS thread (spec §9.4) — no preemption, an
  actor with a slow handler blocks everything else. User's proposal
  (2026-09-01): thread-per-actor (or a small pool), since actors are
  singleton services, few per program (user's estimate: <10), and already
  safe by value semantics (a message is copied into the mailbox before
  crossing — spec-guaranteed, verified by existing tests: "a record sent
  to an actor is copied into the mailbox"). Two concrete gaps identified
  as needing solving, not yet designed:
  1. **`waitUntil`'s public-field polling has zero synchronization.**
     Reads a field directly, safe only because nothing is ever actually
     concurrent today. Needs either atomics/a lock/seqlock-style
     versioning on every actor field read, or a spec-level move to
     message-based state exposure instead of direct-field polling.
  2. **The mailbox is deliberately lock-free BECAUSE nothing is
     concurrent** — `Mailbox.enqueue`/`dequeue` in all three runtimes are
     explicitly documented as lock-free "since the scheduler is
     cooperative on ONE thread — sends and drains never interleave."
     Thread-per-actor makes every `send` a genuine MPSC produce against
     the actor's own consumer thread.
  User's proposed direction for both: a lock-free MPSC ring for the
  mailbox, plus a mutex around public actor fields. Assessed as sound and
  buildable (concrete primitives exist in all three backends: `std/
  atomics` in Nim, `core:sync`/atomic ops in Odin, `core.atomic` in D) —
  no exotic new mechanism needed. NOT designed or started: needs a real
  design pass (thread-per-actor vs. a pool, exact synchronization
  primitive per backend, and reconciling with the project's own
  portable-runtime-characteristics rule — Nim's ARC across threads,
  Odin's GC-free threads and D's GC-aware threads are three different
  starting points for "make this safe," a bigger lift than the current
  single-thread model was specifically chosen to dodge).
- [ ] **Coroutine starvation: no preemption for a CPU-bound loop.**
  Related to the actor-threading item above but a separate concern — even
  with the current single-thread cooperative scheduler kept as-is, a `for`/
  `while` loop (or a long call chain) that never crosses an `[io]` boundary
  never yields, and starves every other actor/task sharing that one thread.
  Spec §9.4's "no preemption" is a deliberate simplification with this
  exact known risk, not yet hit by any example/test.
  User's proposal (2026-09-01): a per-coroutine budget counter,
  decremented at safepoints, forcing a yield at zero — a counter instead
  of a monotonic-clock read, since the syscall cost of the latter would
  dwarf the check itself. Design settled in discussion, NOT implemented:
  - **Where to decrement**: UNCONDITIONALLY, at every loop back-edge
    (`for`/`while`) and every user-function call, in every function,
    everywhere — no reachability analysis. User's own call after hearing
    the alternative: "prefer the simplistic unconditional insertion at
    every fn and loop back-edge." Cost is one decrement + one branch per
    iteration/call, negligible next to real loop-body work in any
    realistic program.
  - **Reachability analysis is NOT needed for correctness**, only as an
    optional later optimization to SKIP inserting the check in code
    provably never scheduled cooperatively. If ever pursued: the correct
    root set is {every `dkActor` handler body, every `dkTask` body, `fn
    main`} — NOT "reachable from an `[io]`-marked function" as originally
    framed. `[io]` marks an async YIELD BOUNDARY (already lowered
    automatically today); it says nothing about which call graph actually
    executes on a coroutine. A plain, never-`[io]` helper called deep
    inside a task's call graph needs the safepoint exactly as much as an
    `[io]` one does.
  - **Mechanism should just work with minicoro**: it is a stackful
    coroutine library, so a mid-loop yield-and-resume needs no state-
    machine transform — the loop's locals live on the coroutine's own
    stack across the yield. NOT verified this session; confirm before
    building (check `compiler/tuck_coro.nim` / the vendored minicoro
    source for the actual yield/resume call shape).
  Touches lowering + all three backends' loop/call emission if built —
  scoped as a real feature, not a quick patch. No known failing case
  yet; logged for when one appears, or when actor threading (above) makes
  this more urgent by putting more independent work on fewer schedulers.
- [ ] **Registry: multiple handlers per event (C#-delegate-style).**
  Confirmed live (2026-09-01, chasing the registry-raise bug above): a
  second `on Registry.Event(...):` for the SAME event is rejected today
  purely because a handler is an ordinary top-level `fn` named
  `"Registry.Event"`, colliding with Tuck's general "every top-level name
  is declared once" rule — not a deliberate one-handler-per-event design
  (no diagnostic code exists for "duplicate handler," only `dcRgDuplicate`
  for "more than one registry in a program", a different rule). The
  registry itself is already a WHOLE-PROGRAM concept, not per-module:
  `checkRegistry` takes every loaded module in the import closure
  (`collectRegistries`/`collectHandlers` both scan all of `mods`), so a
  registry in one module and a handler in another already works today —
  confirmed by reading `checkRegistry`'s signature and callers, not
  assumed.
  `genRegistry`'s codegen (`compiler/codegen/nim/nim_registry.nim`) ALREADY fans out to
  every matching handler: `for decl in ctx.module.decls: if decl.kind ==
  dkFn and decl.name == handlerName: handlerCalls.add(...)` — a LOOP,
  not an assignment — so if two decls named `"Registry.Event"` could
  coexist, both would already be invoked, in whatever order
  `ctx.module.decls` iterates them. NOT designed: the naming scheme that
  would let multiple handlers coexist (an ordered list of handler decls
  under one event, not one uniquely-named decl per event), ORDERING
  semantics user flagged as unclear (declaration order within a file is
  one candidate; cross-module ordering is genuinely ambiguous and would
  need a real ruling, not an assumption), and a way to REPORT every
  handler's declared location (user's ask) — possibly an extension of
  `tuck dump` (the existing `--stage` dump machinery) rather than a new
  command, not investigated. Odin/D's own registry codegen
  (`codegen_odin.nim`'s registry section) was not checked for the same
  fan-out behavior Nim's `genRegistry` has — verify it mirrors this
  before assuming the fix is codegen-symmetric across backends.
