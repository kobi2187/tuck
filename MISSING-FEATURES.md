# Missing Features & Gaps — snapshot 2026-09-12

Every claim below was re-verified against the compiler on the date in the
heading. The previous snapshot (2026-08-05) had drifted less than most: its
"2 open bugs" claim was still accurate on this pass. What changed this time is
coverage, not correctness — the Odin backend was actually built and
`odin build`/`odin run`-verified for the first time in a while (a nightly
binary, since GitHub access in that audit's sandbox was scoped away from
odin-lang/Odin), which is how the C1 "task with arguments" ceiling below
moved from "measured" to "attempted to reproduce, blocked by a separate
issue." If you are reading this more than a few weeks out, re-run the checks
rather than trusting the text — the suite is the source of truth, this file
is a summary.

**How to get the real list:** `./run-all-tests.sh` prints every `OPEN` line.
That is authoritative; this file explains them.

**For everything else** — design gaps, unimplemented features, checker and
backend bugs, diagnostics that misdiagnose — see `TODO.md`, which indexes
all of it in one place by category. This file stays focused on the pinned
open bugs and the measured async/concurrency gaps.

---

## A. Open bugs (6)

A bug here has a regression test written as the CORRECT behaviour, marked
`bug_open`. Fixing one means flipping the marker to `bug_fixed`, which locks
it in.

**A231 — a member's store into its object leaks (2026-12-23).** On Odin,
`self.c = {..} R` in an object's member stores over the old record without
freeing it. The answer is right; the memory is lost at each call. The same
store into a `var`'s field frees it. A list grown by a member leaks the same
way: `self.xs = {items: self.xs, value: v} push` loses the old block each time
it has to grow. The rules own a body's locals and consuming parameters, not an
object's fields, which may hold a literal: this needs a rule of its own, not a
patch. Pinned in `known_bugs`.

**A207–A208 — an imported module's extern types (2026-12-13).** Found by
`tuck h2tuck` (docs/android/DESIGN.md step 4), whose output is a module of
`extern [c]` declarations other modules import. Pinned in `known_bugs` as the
correct behaviour.
- **A207 — an imported extern enum's tags have no name.** `Op.OP_MUL` in the
  importer is TK-TY03 ("'Op' is not declared"); the same enum declared in the
  importing file works (examples/36). Records and opaque handles from the same
  block work unqualified.
- **A208 — `mod::T` misses a type from an imported extern block.** `let p:
  cpts::Point = ...` is TK-TY03 ("no imported module declares a public type"),
  while bare `Point` resolves to it.

**A195–A202 — values with a protocol (2026-11-30).** Found probing whether
the system layer's per-value flow is sounder than the resource checks. Each is
pinned in `known_bugs` as the correct behaviour ("A195: …" to "A202: …").
- **A195–A197 — `defer:` was checked where it is written.** **Fixed:** the
  four system-layer walks run on one flow walk (`compiler/flow_walk.nim`),
  which runs a `defer:` when its block ends. The part-protocol,
  session and buffer-ownership walks treat a `defer:` block as code at its
  position, not at every exit: a lamp switched off in `defer:` reads as off
  before it was lit (TK-SY15), a session closed there as closed at once, a
  buffer lent back there as lent while the handler still fills it (TK-SY16).
  Only the lease walk runs `defer:` at exits.
- **A198 — a session in a collection was not followed.** **Fixed:** a session
  is a sum value; an item taken out of a collection starts at every variant
  and is `match`ed first. One taken out of a
  `Seq` is used in any state; the pinned case publishes on a session that was
  never opened.
- **A199/A200 — TK-RS12 was not path-sensitive.** **Fixed:** resource handles
  are followed on the one flow walk, every path:
  a handle finished on one branch only, or left open by an early return, passes.
- **A201 — a handle finished twice passed the check** (**fixed:** TK-RS13); the run stops with
  `TUCK RESOURCE [slot]: finish of slot 0, which nobody holds`.
- **A202 — a handle used after `finish` passed** (**fixed:** TK-RS14), and nothing at run time
  notices.
- **A203 — a sum type's transitions skipped a loop's back edge.** **Fixed:** the
  body is checked to a fixpoint. A body that
  ends `Locked` and starts `d = Door.Open` passes (§6's flow analysis), in
  `for` and `loop:` alike.
- **A204 — a reassignment in `defer:` was checked where it is written** (**fixed:**
  replayed where it runs), as
  A195–A197 are: the wrong edge is reported, on the wrong line.
- **A205 — `lend`, `take` and `lock` leaked into a program with no system.** **Fixed:** TK-SY26, always an error.
  `lend B to x` compiles to a run-time handover and `lock x:` to a critical
  section, naming nothing; `enter` and `is` are refused there, these are not.
- **A206 — inside a system, `d is Open` on a sum value was a warning and
  miscompiled** (**fixed:** TK-SY26, an error) to a test of a part's state slot. It must be refused (use
  `match`), as it is in a program with no system.

- **A119 — a bare record literal in a returned list passes the checker.**
  `return [{a: 1}] ` from `-> Seq[P]` checks clean and the Nim build fails (an
  anonymous tuple where `seq[P]` is expected). Same class as A49, same ruling:
  refuse with TK-TY45. Found by the irrigation program. Pin: `known_bugs` "A119".
- **A120 — a typed local loses its variant.** **Fixed** (a forbidden move of one passed, too). `var m: M = M.Idle` then a sealed
  transition inside the `Idle:` arm is refused as a direct construction; without
  the `: M` it checks. Found by the recorder program. Pin: `known_bugs` "A120".
- **A123 — `with` on an actor field inside a member fn did not build.**
  **Fixed 2026-11-23**: `copyMeaning` now carries "this name is an actor field"
  to a copied node, so the fields `with` keeps print as `self.v.b`. Pin:
  `known_bugs` "A123" (`bugFixed`).
- **A122 — an empty list in a `with` update ignores the field's type.**
  `f with {values: [], n: 0}` with `values: Seq[int]` is TK-TY20 ("no element
  type"); the same list in a constructor checks. Found by the drone program.
  Pin: `known_bugs` "A122".
- **A116 — an `int` argument into an `i64` parameter passes the checker.**
  `{n: i} wide` with `i` an `int` loop variable and `wide({n: i64})` checks clean;
  Nim converts it silently and Odin refuses the emitted call ("Cannot assign
  value of type 'int' to 'i64'"). Conversions are named in Tuck (`i ^i64`), so the
  checker should refuse and say so. Found building `core.bigint`. Pin:
  `known_bugs` "A116: …".

**A48–A51 (issues #129–#132) — found building the property tester and dogfooding the stdlib
(2026-10-19).** Pins: `known_bugs`, "A48: …" to "A51: …".
- **A48 — a sum-typed binding is refused at a call.** `let a: A = X` then
  `{a: a} f` with `f({a: A})` is "'a' expects sum type but got A". The stated
  type resolves to the sum's body, name lost, and the param check compares kinds.
- **A49 — a bare record literal returned as a named invariant type.**
  `fn make(..) -> Pos: return {n: n}` checks OK; the Nim build fails because the
  validator is handed an unnamed tuple. Same class as TK-TY45 (#127), at the
  return position. Ruled: the constructor is written out, so the checker refuses
  the bare literal (TK-TY45). Fixed.
- **A50 — `std/random` has no Odin or D runtime.** `newDice`, `newDiceFromOs`,
  `rollRange` exist in `tuck_rt.nim` only; "check OK" does not mean every
  backend builds. A scan of every `std` extern against the three runtimes finds
  nothing else missing except `std/net` on D (since added: ROADMAP S3.3).
- **A51 — the minimum of a signed type cannot be written.** `-128` for `i8` is
  "128 does not fit i8": the minus applies after the range check. `core.convert`
  notes the same for `i64` ("no literal spelling").
  **Fixed (2026-11-21, this branch):** `known_bugs` carries `bugFixed` for
  `let x: i8 = -128`; the assertion passes and the marker flipped during the
  embedded work. Kept here as history — the open-bug count above tracks
  `bugOpen` lines only, so this entry does not change it.

- **A52 (issue #134) — a `_` arm over a payload sum fails the Odin build.** The
  emitted `switch v in j` ends in a bare `case:` and Odin reports "Unhandled
  switch cases"; it needs `#partial switch`. Found writing `std.encoding`
  (stdlib-project), which is skipped until this is fixed.

- **A53 (issue #135) — a list of integer literals does not adopt the expected
  element type.** `let ys: Seq[u8] = [1, 2]` is "got Seq[int]", though
  `let x: u8 = 1` is fine. A table of byte or word constants cannot be written
  as a list. Found writing `std.crypto` (stdlib-project), skipped until fixed.

- **A54 (issue #136) — a literal pushed onto a `Seq[u8]` binds `T` twice.**
  `{items: b, value: 27} push` is "bound to both u8 and int": the literal does
  not adopt the already-bound `T`. Same family as A53. Found writing `std.cli`
  (stdlib-project), skipped until fixed.

- **A55 (issue #137) — an [io] interface method is not counted as I/O.** A fn
  without `[io]` that calls one passes the effect check, and a fn with `[io]` that
  does nothing else gets TK-EF02. Found writing `std.log`.
- **A56 (issue #138) — `return f.key` from a payload-sum match arm fails the Odin
  build** ("Cannot assign to 'v.key'"): the moved-from field is cleared through an
  immutable type-switch capture. Found writing `std.log`.

- **A57 (issue #139) — `x = f(x)` on a Seq in a loop wipes the new value.** The
  emitter stores the result and then resets the variable as moved-from (Nim
  `tuckStore(caps, f(tuckMove(caps)))` then `tuckReset(caps)`; Odin trips an
  index assertion). Found writing `std.regex`'s VM (stdlib-project).

- **A58 (issue #140) — arithmetic on float literals does not adopt `f32`.**
  `d < 0.5 + 0.25` is "comparison between f32 and f64"; a lone literal and a
  negative literal are fine. Found writing `platform.dsp`.

- **A59 (issue #141) — a literal in a `send` payload does not adopt the handler's
  field type.** `W send set {ms: 100}` with `on set({ms: u32})` is "expects u32 but
  got int"; the same literal in a call is fine. Found writing `platform.watchdog`.

- **A60 (issue #142) — a local reused by name in a later scope inherits the
  earlier one's ownership state.** A `str?` named `h` in one block and a
  record named `h` in a later one: the second is pushed and also dropped, so the
  Seq holds freed strings (Odin segfault; Nim is fine). Found writing
  `std.net-http`.

- **A61 (issue #143) — the same `let` name in two match arms fails to build on
  Nim and Odin.** The second is emitted as an assignment to a variable declared
  in the other arm's scope. Same family as A60. Found writing `sys.process`.

- **A62 (issue #145) — a local record literal assigned over another module's
  anonymous record fails the Odin build.** `var d = {seed: 7} newDice` then
  `d = {state: 1, inc: 3}`: each module hoists its own struct for an anonymous
  record, so Odin sees `TRec_random_state_inc` and `TRec_state_inc`. check and
  Nim are fine. Found rewriting `std/random` in Tuck.
  Fixed: a program of several modules declares every record shape once, in a
  generated module (`tuck_shapes`) the others reach like any module.

- **A63 (issue #146) — a local made from a module const Seq was a move of the
  const.** `var state = table` emitted `tuckMove(table)`, which Nim refuses.
  `copiesRead` took a non-local root for a temporary. Fixed: a module const's
  read copies. Found finishing `std.crypto`.

- **A64 (issue #147) — an index literal adopted the expected type of the place
  around it.** `{a: m[0], b: 1.0} near` with `a: f32` read the `0` as an `f32`
  ("index must be int"). Fixed: an index is synthesized under an expected
  `int`. Found finishing `platform.dsp`.

- **A65 (issue #148) — an `if` with a void call in one branch and an assignment
  in the other was refused ("void vs unit").** Fixed: both are "no value".
  Found finishing `std.regex`.

- **A66 (issue #149) — a Tuck module named `fmt` or `os` collided with Odin's
  core package.** "Redeclaration of 'fmt'" on the Odin build. Fixed: the core
  packages are imported as `odin_fmt` / `odin_os` when the program has such a
  module. Found finishing `std.cli`.

- **A67 (issue #155) — `toStr` of a float printed differently per backend.**
  `{value: 1.0} toStr` was `1.0` on Nim, `1` on Odin and D, and D cut every
  float to 6 digits. Ruled 2026-10-22: one text, `1.0`, made explicitly. Fixed:
  each runtime takes the shortest round-trip digits from C's snprintf/strtod
  and lays them out as Python's `repr` does. Found writing the JSON parser for
  `std.encoding`.

- **A68 (issue #156) — a local named like a fn captured the call to it.**
  `xs.len + len` with `let len = 2` built `len(xs) + len` calling the local.
  Fixed: the mangler reads a checker-stamped call's callee in the fn namespace, and the Odin emitter does not take a non-callable parameter for the callee.
  Found writing `std.compress`.

- **A69 (issue #157) — `==` on two Seqs did not build on Odin.** The emitter
  printed a raw `==`, which Odin refuses for a dynamic array. Fixed: a Seq of
  plain elements compares through `rt.tuckSeqEq` (length, then elements). A
  Seq of Seqs is still a raw `==`. Found writing `std.compress`.

- **A70 (issue #159) — the result of `nowMs` could not be read.** Its field
  `ms` collided with `std/time`'s fn `ms` (fields and fns share a call
  namespace), so `n.ms` was refused in every importer. Fixed: the field is
  `epochMs`, in `std/time`, the three runtimes and the TK-TY43 text. Found
  writing `sys.clock`.

- **A71 (issue #160) — `Self` inside a record in a group requirement was not
  substituted.** `fn pull({self: Self, ...}) -> {next: Self, data: ...}` could
  never be satisfied: conformance compared `{next: Mem, ..}` with
  `{next: Self, ..}`. Fixed: `substituteSelf` delegates to the one `substType`
  walker. Found writing `sys.io`.

- **A72 (issue #161) — a group-bounded generic could not pass its own type
  parameter to another fn bounded by the same group.** The inner bound was
  checked against the concrete provider by name: "parameter 'self' is Mem,
  group requires S". Fixed: a type parameter of the enclosing fn whose own
  bound names the group meets it. Found writing `sys.io`.

- **A73 (issue #162) — a group requirement's declared effect was ignored in a
  generic body.** The call was charged the effect of whichever provider was in
  scope, so `emit[K: Sink]` over an `[io]` contract passed as pure. Fixed: a
  call to a requirement of a bound group, in a fn declared in the same module
  as the group, costs what the group declares. The driver gathers every group's requirement effects over the whole program, so a group imported from another module is charged the same way. Found designing `sys.io`.

- **A74 (issue #163) — a group provider in the importing module was rejected.**
  The group's owning module has its own provider of the same name, and
  `requirementKey` took that one without asking whether it accepts the
  argument's type; Odin and D then bound the generic to the owner's provider.
  Fixed: the checker falls back to the importer's bare provider when the
  owner's does not take the type, and the generic is always handed its
  providers (forwarded through nested generics). Found writing file providers
  for `sys.io`.

- **A75 (issue #164) — a generic fn calling another on a first call's result
  failed when both used one type-parameter letter.** `echoesOwnParam` took the
  enclosing fn's own `K` for the callee's `K` echoed back: "cannot infer
  generic parameter 'K'". Fixed: a letter the enclosing generic fn also uses is
  that fn's own parameter. Found writing `sys.io`.

- **A76 (issue #165) — Odin ran a task called with arguments on the main
  context.** Only a nullary task, or a bound `let r = {args} task`, was spawned
  as a coroutine, so `examples/42-net-echo` panicked "cannot await outside a
  coroutine" on its first socket call. Fixed: a task with arguments called as a
  statement is spawned through the same per-signature env and wrapper
  (`context.user_ptr`) as the bound form. Found writing `sys.net`.

- **A77 (issue #166) — D: `discard` of an owned call result emitted a bare
  `tuckOwnTmpN;`.** dmd rejects an expression statement with no effect. Fixed:
  a discarded bare name is emitted as `cast(void) name`. Found giving the D
  runtime networking.

- **A78 (issue #168) — a guard narrowed a name, not a field path.**
  `if not w.f.ok: return` still left `w.f.value` "unhandled". Fixed: a guard
  narrows a field path of names in every form (`if`, early return, `for`).
  Re-binding or assigning the root, or a prefix, and a `..field` update forget
  what was proved under it; only a record root narrows, since an object's
  member may rewrite its fields. Found writing `platform.hal`.

- **A79 (issue #167) — `r = f(r.b)` wiped the new `r.b`.** The ownership pass
  reset the moved field after the statement, which had already stored a whole
  new `r`; Odin, without the reset, freed the moved part twice. Fixed: the
  value is bound first and the part emptied before the store
  (`tmp := f(r.b); reset(r.b); r = tmp`). Found writing `platform.hal`.

- **A80 (issue #169) — Odin: a by-value `self` could not give up its fields.**
  `writtenParams` exempted every parameter named `self` from the shadowing
  copy, assuming a member's pointer self; a group provider's `self` is a
  record by value. Fixed: only a pointer `self` is exempt. Found writing
  `platform.hal`.

- **A81 (issue #170) — an inner `let` shadowing an outer local stored into
  the outer one.** The checker supports shadowing; the ownership pass's
  `uniquify` returned early for any visible name, so the inner declaration was
  emitted as an assignment (a build error when the types differ, a silent
  overwrite when they agree). Fixed: a declaration of a name visible only from
  an enclosing scope gets a name of its own. Found writing
  `platform.net-lowpower`.

- **A82 (issue #171) — an `impl:` shim worked only in the entry module.**
  Imported, Nim called it through `tuck_rt` (every header-less extern counted
  as the runtime's), Odin rebased its path against the output directory instead
  of the module's `mod_<name>/` package, and D collected `-I` from the entry
  module only. Fixed in all three; `stdlib_project` builds a program importing
  `sys.mmap` on each backend. Found writing `sys.mmap`.

- **A83 (issue #172) — `argCount`'s result was unreadable beside `std/seq`.**
  Its field `count` collided with seq's fn `count` (A70's class). Fixed: the
  field is `total`, in `std/sys` and the three runtimes. Found writing the
  `hangman` app.

- **A84 (issue #173) — Odin/D lost the module of an imported sum named
  `...Kind`.** The emitters recovered the sum from its tag enum's name by
  stripping `Kind`, which misread `Kind`/`ArgKind` themselves. Fixed: the
  module is read off the declaration owning the tag (`enumTagDecl`). Found
  writing the `hangman` app.

- **A85 (issue #174) — `argAt` was 1-based on Nim, 0-based on Odin and D,
  and Nim raised past the last argument.**
  Odin and D skipped the program name. Fixed: 1..argCount are the arguments
  and 0 the program on every backend, stated in `std/sys.tuck`. Found writing
  the `hangman` app.

- **A86 (issue #175) — Odin `readLine` returned a whole stdin chunk as one
  line.** Piped lines after the first were dropped, and an end-of-input EOF
  error lost a last line without a newline. Fixed: a process-wide pending
  buffer hands out one line per call. Guarded by the `apps` suite, which pipes
  stdin into all three backends. Found writing the `hangman` app.

- **A87 (issue #176) — the else of `if not r.ok:` did not narrow `r`.**
  Fixed: the else-branch (and an `elif` chain in it) is narrowed; the
  then-branch is not. Found writing the `guess` app.

- **A88 (issue #177) — two imports declaring one type name, the first
  silently won.** `injectImportedTypes` kept one `Entry` when two imported
  modules each declared one, and a named type carried only its name, so the
  second module's values were checked against the first's fields. Ruled
  2026-10-22: each is its own type, and the importer qualifies. Fixed
  (`compiler/type_identity.nim`): a type name two modules declare is named with
  its module (`cli::Entry`) wherever it is meant, and a bare name two imports
  provide is `TK-TY47`. Unblocked the `wordfreq` app.

- **A89 (issue #178) — a bare variant of a payload sum was emitted as a Kind
  tag.** `var o = Nothing`, where `Open` also has `InList({tag: str})`, printed
  the Kind enum's tag on all three backends. Fixed: the checker stamps it as the
  qualified construction `Open.Nothing`, which every backend already built.
  Found writing the `md2html` app.

- **A90 (issue #179) — a second `let` of a name in the same scope stored into
  the first.** The checker accepts the rebinding with a new type; the
  ownership pass's `uniquify` renamed only a shadow of an enclosing scope's
  name (A81), so the backends stored a `?int` into the `int`. Fixed: any
  declaration of a name in scope gets a name of its own from the next
  statement on, and its own value still reads the old one (`let x = x + 1`).
  Found writing the `jsonq` app.

- **A91 (issue #180) — an imported payload sum could not be matched or built
  on Odin and D.** Odin wrote `case Shape_Dot`, `x.(Shape_Box)`, `Shape_Box{}`
  and the union-typed local without the declaring package; D built
  constructions unqualified and wrote `Shape.Dot` as an enum member. Fixed on
  both. Found writing the `jsonq` app over `std.encoding`'s `Json`.

- **A92 (issue #181) — a bare call reached a same-named fn the caller does
  not import.** Odin and D qualified a call with the first module in the
  program declaring the name, and the mangler's program-wide table renamed a
  bare reference to an extern after a Tuck fn of that name anywhere. Fixed:
  the modules the caller imports come first (`ast_query.callableOrigin`), and
  each module is mangled against a table without the names it sees only as
  externs. Found writing the `spellcheck` app.

- **A93 (issue #182) — a raise payload had no expected types.**
  `AppEv.raise Faulted {fault: Hungup}`, where two sums declare `Hungup`, was
  "ambiguous" although the event declares `fault: Fault`; the same value in a
  construction, a call or an assignment was not. Fixed: the event's fields
  are the payload's hints. Found reviving the `web-downloader` app.

- **A94 (issue #183) — an `[io]` wait outside a task aborted at run time.**
  `accept` called from `main` (declaring `[io: net]`, which the checker
  accepts) died with "cannot await outside a coroutine" on every backend.
  Ruled 2026-10-22: async code runs in any fn that declares the effect.
  Fixed: from `main` the thread runs the scheduler until the fd is ready, as
  `awaitResult` did; `sleepMs` and `nextSignal` there too. Found writing the
  `serve` app.

- **A95 (issue #185) — a fill literal could not fill an Array sized by a
  const.** `let a: Array[Big, int] = [7; 32]` with `const Big = 32` was
  "expects Array[Big, int] but got Array[32, int]": a size compares by its
  text, and the fill kept its own. Fixed: it takes the destination's spelling
  when the values agree. Found testing #62.

- **A96 (issue #186) — a `pending` fn taking two fields did not build.** Every
  backend's stub took one generic `payload: T`, while the call site spreads a
  payload into one argument per field: "extra argument given" on all three.
  Fixed: one generic parameter per declared one. Found by `--mock` (#70).

- **A97 (issue #187) — `{...} task discard` did not build on Nim.** A spawn is
  a void statement and Nim rejects `discard` of one. Fixed: no `discard` over
  a spawn. Found by the web-downloader under `--mock`.

- **A98 (issue #188) — an object satisfying an imported interface lost its
  interface and its members everywhere but its own module.** Its data is
  hoisted into `iface_variants` (A27), and importers were shown that data-only
  copy: `{s: f} rate` "does not declare satisfies", `f.sampleRate` "no field".
  Fixed: an importer of the home module sees the object from there; Odin and D
  name its struct by the generated module and its members by the home one.

- **A99 (issue #189) — a `match` on a str with string arms never compiled.**
  The pattern printer dropped the quotes: `"GET":` became `of GET:` on Nim,
  `case .GET:` on Odin, `case GET:` on D. Fixed. Found by the kv-store app.

- **A100 (issue #190) — a qualified call skipped ownership.** `lib::add {b}`
  did not move `b` into a parameter `add` consumes, and both sides freed it
  (a crash on Nim): the ownership rules looked callees up by bare name only.
  Fixed: fns are also filed under `module::name`. Found by the kv-store app.

- **A101 (issue #191) — a qualified call escaped the effect check.** A fn
  declaring nothing could do IO through `lib::shout`; the bare `shout` was
  TK-EF01. Same root as A100. Fixed structurally: one call key for every
  pass (`ast_ops.callKey`), the checker records the callee for every
  spelling, one reader (`ast_query.calleeDecl`), and a stage check
  (`assertCallEdges`) that fails the build when a call is left unresolved.

- **A102 (issue #211) — an imported container-threading fn never took its
  moved twin (Odin, D).** `table = {t: table, ..} set` with `set` from
  `alloc/map` called the copying wrapper, so every call copied the table:
  k-nucleotide took 38s on Odin where Nim took 0.2s. `twin_calls` found the
  callee with `m.findFn(name)`, current module only; it asks `calleeDecl` now.
  A call spelled `lib::add` takes the twin too. Found by the Benchmarks Game's
  k-nucleotide.

- **A103 — a `match` inside a `match` arm read the wrong subject (Odin).** Both
  switches bound `v`, so `p.a` in the inner arm read the inner subject's payload.
  Each nesting depth has its own binding now (`v`, `v1`, ...), and a payload
  field is read through the binding of the variable it belongs to. Found
  building `std.reflect`.

- **A104 — returning a local from a `match` arm emitted `switch &v in param`
  (Odin).** The move of the local was counted as a reset of the captured
  payload; Odin refuses to address a parameter. Only a reset of a field needs
  the by-address capture. Found building `std.reflect`.

- **A106 — a tail `match` of returning `match`es could not be printed (all
  three backends).** `match a:` whose arms are `match b:` blocks answering
  `return true` / `return false` was wrapped in `return (…)` as though it were a
  value: Nim "case expression has to be used", Odin and D a `switch` inside a
  ternary. `matchArmsReturn` knew a bare `return` and a block ending in one, not
  a nested match that returns in every arm; it does now (`ast_query.armReturns`).
  Found building `std.chrono`'s `zone`.

- **A109 — a payload variant returned from an optional fn was the wrong type
  (Odin).** `return {n: k} Sh.A` from `-> Sh?` built `rt.tok(Sh_A{..})`, a
  result of the variant's struct, not of the union. It converts to the union
  now (`okValue`). Found building TOML.

- **A111 — the Odin `match` binding shadowed a parameter named `v` (silent).**
  The payload of `match root:` was bound as `v`, so inside the arm a parameter
  `v` meant the payload: `putKey(v.keys, v.vals, head, v)` passed the matched
  value where the argument was meant, and the result held `{}`. The binding is
  `tuckˑm<depth>` now, in the namespace user names cannot reach.

- **A112 — FIXED. A name's effects were looked up program-wide, by bare name.**
  A module that imported only `m1` (a pure `grab`) was judged against another
  module's [io] `grab`, because the effect pass and the recorded call edge both
  went through one flat table. The checker now records the edge from the module
  that owns the name in THIS scope (`bareOwnerOf`), externs are filed under
  `mod::name` as well, and the effect pass reads the edge for an extern or a
  name two modules declare. **Rule (owner, 2026-11-08): collisions are always
  explicit errors, never a quiet pick** — two imports offering the same bare name
  is TK-TY-ambiguity at the use; the user qualifies at the call site (`m1::grab`)
  or the definition site says what it means (a group satisfier names its type).
  `std.cli` reads the console with a plain `readLine` again.
- **A105 — FIXED. Two imported satisfiers named alike confused a group.** The
  owner's `put` was taken for every type; a type's satisfier is now the import
  whose `put` accepts that type.
- **A107 — FIXED (TK-TY49).** `not <optional>` is refused: test presence with `.ok`.
- **A108 — FIXED (TK-TY48).** `+ - * %` on a Seq or Array is refused.
- **A110 — FIXED.** A payload field moved out of `match s.value` goes through the
  match binding, which Odin can assign.

Not bugs, recorded so they are not rediscovered: `import core.str.text` is a
parse error (imports are one flat name; the stdlib designs use dotted names, so
`--stdlib` matches by file name); an `.odin` file per program must have its own
directory (Odin builds the directory as one package); a call cannot nest in a
payload (TK-PA13) and an empty `[]` needs a typed binding (TK-TY20), both by
design.

**A27–A37 — constructs that do not cross a module boundary (R11 scan,
2026-09-28).** A25, A26, A27, A28, A29, A30, A31, A32, A33, A34, A35, A36, A37 and A47 are fixed; their pins are
`bugFixed` in `cross_module`. Ruled: importing anything should work as well as the same
module. Each construct was built declared in `lib` and used from the
importer on Nim, Odin and D, against a one-module control that passes; these
failed. Tests: `cross_module`, each named "R11: …".

**A14 — FIXED 2026-10-12.** A group with two implementations, one per
imported module, is usable: the bounded verb's body calls the requirement by its
bare name and each call reaches the provider of the *receiver's* type. Three
changes: group dispatch runs before the ambiguous-import rule (`synthCall`);
`requirementKey` picks, among the imports that all export the name, the one
whose fn accepts the concrete type as its receiver; and Odin and D no longer
qualify a requirement the fn already takes as a provider parameter (A34), so
the body calls the argument rather than whichever import `realModules` listed
last. Issue #38. Test: `known_bugs`, "a group bound picks the provider of the
RECEIVER's type" — `bugFixed`, run on all three backends.

**A16 — FIXED 2026-10-12: a fired `timeout` did not end the program.** The
diagnosis above was wrong. The right arm won and the value came back at once (a
3 s source answered 90 after ~9 ms); what lingered was the PROCESS, in the
exit-time `tuckRun()`, waiting for the demo source's helper coroutine —
`openSource` was a pipe fed by a coroutine sleeping `ms`, and an abandoned loser
left that coroutine running. `awaitResult` only ever drove the scheduler until
its own slot was done. `openSource` is now a one-shot timerfd on all three
runtimes (`tuck_async.nim`, `tuckrt/tuck_coro.odin`, `tuckrt_d/tuck_coro.d`),
which is readable at `ms` and leaves nothing to drain. A *real* source is an fd,
so this is also what a program sees in practice; a task someone spawns and never
awaits still keeps `tuckRun` open, by design. Test: `task_select`, "a fired
timeout returns without waiting for the loser" — `bugFixed`, on all three.

A1 (an attribute name — `priority`, `error`, `stack` — reserved everywhere,
though TK-PA08's own text promised "only inside brackets") was RULED on
2026-09-27 rather than fixed: the compiler was right. A name that is read
bare can land in brackets, where an attribute word reads as an attribute
(`xs[stack]` dropped its index when the words were let through). Attribute
words are reserved words, fields included since 2026-09-28 (a field was the
one exception for a day). TK-PA08's text now says so. Test: `known_bugs`,
"an attribute word is refused as a fn name", "...and as a parameter name"
and "...as a field name too".

A2 (a fn with no declared return type accepted `return x`, and `tuck c`
wrote `proc tuck_f*(x: int): void = return x`, which nim refuses) was fixed
2026-09-27 without the ruling it was waiting on: returning a value from such a
body is wrong whether omitting `->` comes to mean `void` or becomes an error,
so it is TK-TY32 now. What omitting `->` means was RULED the same day
(issue #5): exactly `-> void`; a call to such a fn now answers `void` rather
than `unit`. Test: `known_bugs`, "a value returned from a fn with no return type is
rejected" (now `bugFixed`).

A3 (a `[read]` register field could be written — with `=`, while the `..`
form was already refused) was fixed 2026-09-27. The assignment target went
through the ordinary field-access path, which checks a READ, so the rule was
backwards for `=` in both directions: `CTRL.RDY = true` on a `[read]` field
checked clean, and `CTRL.GO = true` on a `[write]` field was refused as reading
it (TK-RE02). An assignment target is now held to the write rule (TK-RE01).
Test: `known_bugs`, "writing a [read] register field is rejected" (now
`bugFixed`) and "a [write] register field is assignable with `=`, on all
three". Issue #6.

A19 (on Odin, a loop that copies accumulated every copy — 482 MB for 20 000
copies of a 1024-element `Seq`, issue #77) was fixed 2026-09-25, in two
halves. The frees came first (`analysis_ownership`, 2026-09-22), which left
one redundant copy per iteration: `tuckSeqCopy(bump(xs))` copied a buffer
`bump`'s WRAPPER had already copied, and leaked the first. Provenance now
knows a call reaches either the wrapper (which copies the moved parameter)
or the twin (which hands back an argument the caller gave away), and asks
about the argument inside its enclosing body; the copy pass records which
bindings it left uncopied as exclusive, and the ownership pass reads that
record instead of re-deriving it. 482 MB -> 1.8 MB, `TUCK_TRACK` and
valgrind clean. Test: `known_bugs`, "a copy-per-iteration loop does not
accumulate copies" (now `bugFixed`), and `value_semantics`, "a result the
wrapper copied does not alias the argument", on every backend.

A20 (on Odin every heap `str` leaked — the whole category, because
`copyableContainer` excluded `str` on an aliasing argument that was taken as
settling ownership) was fixed 2026-09-22: `RtOwnedStr` names the runtime
procs that allocate one, and a `str` local assigned exactly once that does
not escape gets a `defer delete`. 1M `toStr` calls went from 33.4 MB to
2.1 MB on Odin, below D's 3.9 MB. Issue #86.

A17 (a handler-less actor emitting a registration call to a proc that was
never generated — the three entry-point builders asked "is this a dkActor"
while genActor asked "does it have anything to receive"; D already had the
right query and said in its own comment that both sites must ask it, so
`actorHasMessages` moved to `codegen_common` and all three now do, issue #61),
A15 (a one-armed `on select` losing its arm's return value — the emitter
required BOTH a read and a timeout arm and fell to a `discard` marker
otherwise, so both single-arm forms threw the arm's body away; each runtime
already had `tuckAwaitRead` and `tuckSleep`, issue #56),
A4 (a group bound picking the LAST-declared provider — the conformance site
now selects by receiver type, the same way the two member-call paths have
since 2026-09-05, issue #38),
A11 (release freeing the wrong slot and leaking), A5 (a register assignment
lowering to the getter), A7 (an invariant not
firing after a field assignment), A9 (a handler payload field named `kind`),
A10 (D building the envelope positionally) and A13 (an `errors` handler body
never mangled, so it could not call a fn — `dkErrors` yielded nothing from
`ast_ops.childDecls`, issue #48) were all fixed on 2026-09-13 and are locked
in as `bug_fixed`.

The two entries that stood here before are fixed and locked in as regression
guards (`bug_fixed`): the Odin `Seq[Interface]` literal and the qualified
mutator in a `..` chain.

**Tracked but without a test yet — attempted to reproduce this session,
blocked by a separate issue:** on Odin a task WITH ARGUMENTS is claimed to
still emit a direct call, so its body would run on the main context and the
first `tuckAwaitRead` would panic. Compiling `examples/29-task-timeout.tuck`
(a task with a `{fd: int}` param, real `on select` read+timeout) against Odin
to isolate this hits a DIFFERENT, earlier compile error first — `on select`
with a real (non-synthetic) yield point is not lowered for Odin at all
("Expected 1 return values, got 0" / `Undeclared name: openSource`) — so the
narrower "args + real yield" claim above stays unverified in isolation; a
task with args but only SYNTHETIC `[io]` calls (`examples/28-async-task.tuck`,
which never truly parks) compiles and runs correctly and does not exercise
the claim either way.

## B. Broken examples (1)

**16-actor-tasks-unified-syntax** — two causes:
1. `.fn {args}` on an undeclared method (`copyFrom`) is now a checker error,
   which is correct behaviour; the EXAMPLE needs a `pending:` stub.
2. Dotted select sources parse as opaque strings: `| resp.ok -> {body}:` and
   `| timeout.5s -> {}:`. Needs typed SelectSource variants and `5s` duration
   lexing.

Everything else in `examples/` compiles. `37-ffi-handle` compiles only with the
examples dir as `--root` (its `lib: "cffi/point.c"` is relative to that), which
is why it is gated in `tests/suites/odin_backend.nim` rather than `tests/suites/examples.nim`.

## C. Async / concurrency gaps

Measured, not guessed — see `thoughts/async-endgame-measurements.md`.

- **DNS.** `net::connect` accepts dotted quads only; a hostname is rejected as
  `Unreachable`. `getaddrinfo` blocks, so it belongs on the offload worker.
- **A pool, if ever.** One worker serializes blocking calls. A pool of K caps
  at exactly K and then goes linear again — it buys a constant, not asynchrony.
  Only worth it behind a benchmark showing a real program does concurrent file
  I/O.
- **`readLine` is on the worker but need not be.** stdin has real readiness, so
  it could reach the reactor like a socket. The worker was the fix that removed
  the hang, not the right long-term shape.
- **Liveness has no queue-depth reading and no `waitUntil` timeout.**
  `Actor.alive` / `Actor.pingUs` (LANGUAGE-OVERVIEW §10) answer "is the loop
  turning, and how late" from a slot word that passes the mailbox. Issue #74
  also asks for "how far behind" (a mailbox count) and an optional timeout on
  `Actor.waitUntil`; neither is built. The `[urgent]` mailbox (ROADMAP
  2026-09-28) is a separate, larger change and not needed by the ping.
- **Typed select sources.** `on select` lowers `read <fd>` / `timeout <ms>`
  only. Blocks example 16 (see B).
- **The D runtime networking — DONE.** `listen`, `accept`, `connect`, `recv`,
  `send` and `close` are in `compiler/tuckrt_d/tuck_rt.d`, over the same
  reactor as the other two; `examples/42-net-echo` is compile- and run-gated on
  D (exit 42) and `sys.net`'s `socket` runs on all three. A third hand-mirrored
  runtime is still the drift the item below is about.
- **One C implementation of the runtime.** The Nim and Odin runtimes are
  mirrored by hand and have drifted three times already (see
  `thoughts/bugs-found-while-building-net.md`). Collapsing the offload seam
  into one C file bound over the existing FFI removes the class.

## D. Design items with a ruling, not yet built

- **The event registry emits invalid Nim.** A registry whose event carries a
  payload emits a type whose fields are indented inconsistently —
  `kind*:` at four spaces, `code*:` at two — which nim rejects as "invalid
  indentation". Reproduces via `examples/20-embedded-mp3-player`.
- **`tuck build` on a file with no `fn main` never compiles what it emits.**
  That is the documented library-build behaviour (§2.3b), but it is also why
  both defects above went unseen: every example demonstrating `register`,
  `arena` or the event registry is main-less, so the gate checks EMISSION and
  stops. The emitted code is never handed to nim/odin/dmd. The one example
  using these features that does have a `main`,
  `examples/20-embedded-mp3-player`, fails to build on ALL THREE backends
  today while sitting on the gate list.
  This is the sharp form of §F's "gate lists are the real coverage": a
  feature can be listed, emitted, and entirely unexercised.

- **Three token kinds are dead.** `tkArena`, `tkPool` and `tkRegister` are
  declared in `TokenKind` and referenced nowhere else — the lexer emits none
  of them, so `arena`/`pool`/`register` (and `extern`, `errors`, `resource`)
  arrive as `tkIdent` and are recognised by spelling. `pool` and `register`
  parse correctly that way, so being contextual is not itself the defect;
  the dead kinds are just misleading. Either make them real keywords or
  delete them. (`tkSymbol` is dead too, and says so: "legacy fallback".)

- **Effect propagation (#14) — RULED 2026-09-13: declared in the code, the
  compiler helps.** Effects stay written in each fn's bracket so a signature
  tells you at a glance what the body may do; the compiler computes what is
  required and says what to write. BUILT 2026-10-14: TK-EF01 points at the call
  that needs the effect and spells the fix (`'inner' is [io]. Fix: declare [io]
  on 'outer'`), and TK-EF02 warns about a declared `[io]` nothing in the body
  needs (silent for `...` stubs and for bodies that suspend without a call).
  This also closed a hole: the effects of fns declared in an imported `extern:`
  block were never recorded, so a pure fn calling `printLine` checked clean.
  Still missing: unused-effect warnings for markers other than `[io]`.
- **`[may_block]` has no checker meaning.** It parses and propagates. Its real
  job is the `[irq_safe]` treatment — an `[irq_safe]` fn calling a
  `[may_block]` one should be a compile error, exactly as spec §3.7 already
  specifies for `[irq_safe]` calling `[io]`.
- **Postfix binds tighter than operators** (`x + y sys::exit`) with no
  precedence hint in the error.

## E. Fixed since the last snapshot — do not re-report

- **A27 — an object in the importer satisfies an imported interface.** An
  interface is a union of its satisfiers held by value, emitted where it is
  declared, and the satisfier's module imports that one. The data moves
  instead: `iface_hoist` puts the satisfier's fields, and the types they
  mention that would close the cycle, into a generated module
  `iface_variants` (a real, readable module in the emitted program, headed by
  a note of where each type was written), marks the originals `hoistedTo`
  (their struct is not emitted twice, their members stay), and gives the
  interface's module a shape-only copy to list in its union. The interface's
  module cannot call the satisfier's members, so it keeps one function
  reference per contract member and satisfier (`tuckImpl_<I>_<member>_<S>`)
  that the satisfier's module assigns in `tuckRegister`. Values stay by value.
  Refused with a message: a moved object that composes another (`+ ...`) or a
  moved type with members. Tests: `cross_module`, "A27: …".
- **A34 — a group bound whose provider is in another module (Odin, D).** Odin
  and D resolve a requirement where the generic is WRITTEN, so a bounded fn in
  one module could not call the provider (`size`) another module declares for
  its type. The provider is now an argument: a bounded fn whose own module
  does not declare a requirement it calls takes it as a constant proc
  parameter in Odin (`big :: proc(x: $T, $size: proc(self: T) -> int)`) and an
  `alias` template parameter in D (`big(T, alias size)(T x)`), under the
  requirement's own name so the body is unchanged, and each call site passes
  the fn of that name whose `self` is the argument's type
  (`codegen_common.providerNeeds` / `providerFor`). Nim already resolved at
  instantiation. Only a plain bound by a group without type parameters of its
  own, on a type parameter some parameter names outright; anything else
  resolves by name as before. A14 (two implementations of one requirement
  visible to the bounded fn) is separate.
- **A29 — `+ Mixin` from another module.** Parsing composes only the mixins
  one file holds, so the importer's object kept the `+ Mixin` entry and a call
  met the mixin's fn with `Self` unbound. `modules.composeImportedMixins`
  composes after the program loads, from the mixins the importer imports
  (honouring `public:`), numbering the grown objects afresh. Test:
  `cross_module`, "R11: a mixin composed from another module".
- **A37 — an imported registry's `raise` (Odin, D).** The raise proc is
  generated beside the registry and was called unqualified from the importer.
  `ast_query.declaresCallable` now counts a registry's raise procs
  (`raiseProcName`, one spelling for the lowering and the three emitters), so
  the call is qualified like any foreign fn.
- **A47 — a registry handler in a module other than the registry's.** The raise
  proc lives with the registry and cannot import a module that imports it, so
  the handler was silently dropped on every backend. Now a registry keeps, for
  each event that other modules handle, a LIST OF FUNCTION REFERENCES
  (`tuckHandlers_<Registry>_<Event>`), and its raise proc walks the list after
  calling its own module's handlers. A module with such handlers defines
  `tuckRegisterHandlers`, which adds them to those lists, and the entry point
  calls it once before `main`. Plain emitted code, no naming convention and no
  linker: `Resolution.handlerSites` only tells the registry that an event has
  outside handlers. This is the mechanism A27 needs too.
- **A18, A32 — an actor declared in an imported module.** The importer saw
  neither its fields nor its handlers ("no field 'total' on type Acc"), and on
  Odin and D nothing started it. The importer now holds the actor's SHAPE
  (`modules.importedCopy`: fields, attributes, each handler as a signature),
  like an imported object, so field reads, `send`, `waitUntil` and the
  liveness calls check against it. Odin and D qualify the singleton, the slot
  and the send helpers with the actor's package (`ast_query.actorOrigin`), and
  each module that runs an actor exports `tuckActorsBoot` — its starting
  field values and its drains — which the entry point calls; a module reached
  only through another still starts. Nim names such a module in the entry.
  Tests: `cross_module`, "an imported actor runs on every backend", "R11: an
  imported actor's fields…", "an imported actor's starting field value…",
  "an actor only a middle module imports…". Left: a Seq field of an imported
  actor is not handed back at exit under `TUCK_TRACK`.

- **A39, A41–A45 — (Odin) owned values the tree never dropped.** A39: a
  recursive sum's boxes were never freed (200 000 small trees peaked at
  111 MB on Odin, 10 MB on Nim and D). A41–A45, found by rule V reading the
  old passes' tree: a field overwritten in place leaked what it replaced
  (A41), a local handed over at its last use leaked on an earlier return
  (A42), a record rebound through a threading fn was never freed (A43), a
  returned local's overwrites leaked (A44), and an owning temporary was
  never freed (A45). All closed by switching Odin (and D's copies) to the
  tree the ownership rules write (`compiler/ownership_write.nim`): rule D
  drops every owned place and temporary, and rule G's drops and copies are
  deep. The old passes (`analysis_ownership`, `ownership_escape`,
  `ownership_str`, `buffer_check`, `lowering_seqcopy`,
  `analysis_provenance`, `lowering_strtemps`) are deleted. Rule V reports
  nothing over the corpus, and every run-gated program, the stdlib checks,
  both bench apps and the Savina ports run clean under `TUCK_TRACK`. A39
  peaks at 1.7 MB. Fixed 2026-10-11. `known_bugs`, "A39: …" to "A45: …".

- **A46 — a list literal could not be iterated on Odin.** `for r in [1, 2,
  3]:` built on Nim and D. On Odin, `for r in [dynamic]int{1, 2, 3} {` was
  a syntax error: in a `for` header Odin, like Go, reads a compound
  literal's `{` as the loop body's start. An iterable holding a literal is
  parenthesized now (`codegen_odin.genFor`). Found writing A45's pin. Fixed
  2026-10-05. `known_bugs`, "A46: …".

- **`TUCK_TRACK` did not track a program that never calls the runtime.**
  The Odin entry point installed the tracker only where the runtime was
  imported, on the reasoning that without it there is nothing to track. But
  a program allocates without it (`[dynamic]` literals, `append`), and A41's
  program leaked while its tracked build exited clean. A program that
  allocates now imports the runtime and is tracked. Fixed 2026-10-05.
  `known_bugs`, "TUCK_TRACK reaches a program that allocates…".

- **Odin leaked one runtime allocation per task call and per `waitUntil`,
  and `TUCK_TRACK` flagged every actor program.** Once tracking covered every
  program that imports the runtime (`dd3211e`), a sweep of every runnable
  example and bench app found leaks in most of them, and its report now names
  each site. Two were real and grew with use: a task's result slot
  (`newAsyncResult`), which `awaitResult` now frees, and a `waitUntil`
  waiter, which the actor now frees once it has woken it. The rest lived as
  long as the program by design: the scheduler's queue, the event loop's
  table, an actor's slot and thread (the runtime's, from
  `tuckRuntimeAllocator`, untracked), and an actor's heap fields (handed back
  at exit under tracking, like the slabs). The sweep now reports only example
  44, which is A39. Fixed 2026-10-05. `odin_backend` now builds every
  run-gated example a second time with tracking and requires the same answer,
  so a new leak or bad free fails the suite instead of waiting for a sweep.

- **A threading fn's result was copied again at its binding, and the
  original dropped (Odin).** A fn that threads its first parameter, called
  with an argument still read later, reaches its WRAPPER, which copies that
  argument; the result is that private copy. Two things made provenance call
  it aliased: the self-append `out = {items: out, value: v} push` joined the
  call's own result into `out`, losing `out`'s link to the parameter; and
  joining "fresh" with "parameter `ns`" forgot `ns`. So the caller's binding
  copied the copy and dropped it — one buffer per call (483 MB against 10
  MB, `known_bugs`). A self-append now leaves the name's provenance alone
  (`ast_query.selfAppendValue`, moved down from codegen so both can ask),
  fresh joined with a parameter slot keeps the slot, and once the moved
  argument stamps are final, a call whose argument is not moved is known to
  reach the wrapper. Found 2026-10-05 by `TUCK_TRACK`, the first time it
  tracked such a program (`dd3211e`). A sweep of every runnable example and
  bench app under tracking reads the same before and after.

- **No parameter read through a field was `sink` on Nim**, so every
  record-threading container copied itself on each call: benches/containers
  `rec_thread`, `two_fields`, `generic_box` and `str_builder` were quadratic.
  The SSA mirror stamps a final read on the path (`b.items`). The pass it
  replaced also stamped the root `b`, and `sink` (`codegen_common.keptAt`)
  read only that. It reads the path's stamp now. A path that reads a
  scalar (`b.items.len`) keeps nothing, so a reader still borrows. Fixed
  2026-10-04. `ssa`, "the threader keeps its sink, read through a field";
  `containers_bench` holds the whole bench to its ledger.

- **Odin freed the `Seq` a generic record was returned with.** `return
  {items: xs} Box` in a `-> Box[T]` fn emitted `defer delete(xs)`, a segfault
  (benches/containers `generic_box`). `seqFieldNames` answered nothing for a
  generic application, so the escape analysis saw no buffer leave. Fixed
  2026-10-04 (`1e79b46`). `known_bugs`, "a generic record returned with a
  moved Seq keeps it".

- **A slab of a generic record could not `new`, and a generic record's
  `T?` field took no plain value.** `slab Ints = Link[int, IntsRef]` read
  the element as having no fields, so `Ints.new {value: 1, next: none}` was
  refused, and `set`'s record literal could not find its type arguments;
  they come from the slab's declared element now. Beside it, on every
  backend and with no slab: a generic construction never noted a plain `T`
  given to a `T?` field (`{v: 1, n: two} Box`), so it was emitted bare and
  built nowhere; the wrap is judged once every type argument is known. And
  `none` as the only thing naming R bound R to itself, typing the
  construction `Link[int, R]`; it is "cannot infer generic parameter 'R'"
  now. Found 2026-10-04 probing generic code over slabs; fixed the same day.
  `slabs`, "a slab of a generic record…"; `known_bugs`, two guards.

- **A plain `T` given to a binding stated as `T?` built on no backend.**
  `let x: int? = five` and `var h: NodesRef? = a` were emitted bare, and
  each host refused a plain value where its result carrier was expected.
  R8's `lowering_optional` wrapped a store into a `?T` field, but took the
  place's type from the target, which a new binding's name does not carry;
  it reads the stated type first now. Found 2026-10-04 probing generic code
  over slabs; fixed the same day. `known_bugs`, "a plain T into a stated
  `T?` binding is wrapped".

- **#98 — `for x.ok:` did not narrow x in the loop body**, so a chain of `?`
  links could only be walked by recursion. It narrows now
  (`typecheck.synthWhile`). Closing it first closed a soundness hole beside
  it: a narrowed name given a `?T` again was still read as present (`if
  x.ok: x = none; x.value` checked clean); such an assignment ends the
  narrowing now (`synthReassign`). Fixed 2026-10-04. `known_bugs`.

- **#97 — a record literal where a named record is wanted built on no
  backend** — the form TK-PA13's message calls fine. `{b: {tag: 9}} take`
  crashed the compiler: the exploded `take({tag: 9})` looked unexploded and
  was exploded again (`exkCall.argsExploded` now says it was). With more
  fields, and inside a construction (`{point: {x: 1, y: 2}} Thing`), every
  backend emitted an anonymous record its host would not pass as the named
  type; lowering constructs the named type now (`constructRecordArgs`,
  `constructRecordFields`, to any depth). Fixed 2026-10-04. `known_bugs`.

- **A40 — (Odin) a Seq pushed as an element of another was freed while
  held.** `out = {items: out, value: piece} push` in a loop, then
  `defer delete(piece)` at the end of the iteration: `out` held freed
  buffers, and Odin returned garbage where Nim and D returned 7. The binding
  was exempted from the escape question as "taking nothing of its
  arguments", judged on the result's own buffer, which is fresh, while its
  elements (below the pass's slot granularity) held `piece`.
  `analysis_ownership.takesNothingOf` answers no for a Seq whose elements
  can hold a tracked slot (a Seq, or a record carrying one). The inner Seqs leak on Odin now instead (A39's class, waiting
  on deep drops). Found by the ownership rules' shadow elaborator. Fixed
  2026-10-05. `known_bugs`, "A40: …".

- **A38 — (Odin) a local's Seq field handed to a moved twin was freed
  twice.** `let r = {ns: l.nodes, d: ..} grow` inside `grow_moved` hands
  `l.nodes` to the twin, which keeps the buffer and returns it in `r.nodes`;
  the caller still freed `l.nodes`. The escape question treated a moved bare
  name as gone but not a moved field; `ownership_escape.escapes` does both
  now, slot by slot. Fixed 2026-10-04. `known_bugs`, "a Seq field handed to
  a moved twin…".

- **#96 — (Odin) a Seq that moved was still freed.** Two shapes, one cause
  each. A local moved into a record at its last read (`let nb = {items: x2}
  Bag`) was freed as x2 and as nb.items — the ownership pass read the copy
  decision's "left uncopied, the local is dead" as "nothing taken"
  (`analysis_ownership.takesNothingOf`). And a fn ending in the Seq it
  returns deleted it after the return value was taken, because the tail
  became a `return` only at emit time, after ownership had decided; lowering
  makes it now (`lowering.lowerTailReturns`). Fixed 2026-10-04.
  `known_bugs`, "a Seq moved into a record…" and "…tail value…".

- **`arena` parsed and did nothing.** It parsed into a `type` of the arena's
  name with an empty record and discarded its body; since 2026-09-27 a TK-ME02
  warning said so. Built 2026-10-04 over slabs (slab proposal §9, phase 4):
  `arena X [size: N]` is a declaration and a lifetime (the block form is
  TK-PA18, TK-ME02 is retired), `X.new {value: v}` hands out a `XRef[T]`, and
  `X.reset` ends everything at once. `examples/13-arena-mem.tuck` is a program
  now, run-gated at 55 on all three; `tests/suites/slabs.nim`.

- **A36 — an imported pool, on Odin and D.** A pool is not injected into an
  importer, and Odin and D named it bare — `&tuckˑpoolˑCells`, which only
  `lib` declares — so the importer did not even import `lib`. Each pool
  operation now qualifies a pool another module declares
  (`ast_query.declOrigin`), and D maps an imported pool's handle type to
  `rt.PoolHandle` as it does its own (`resolution.isImportedPoolHandle`).
  Fixed 2026-09-28. `cross_module`, "R11: …".

- **A30 — `match r.err` on an imported fallible fn.** A binding remembered
  its producer's `[error: E]` enums only when the producer was declared in
  the same module, so an imported fn's arms were never qualified and printed
  as defaults ("multiple default clauses" on Nim, `else` on Odin and D). The
  error enums now ride in the signature (`FnSig.errTypes`, and
  `SigInfo.errTypes` for one served from the index), and `rememberErrTypes`
  falls back to it. Fixed 2026-09-28. `cross_module`, "R11: …".

- **A33, A35 — an imported const and an imported saturating type.** A
  const is not injected (an importer's own const may shadow it), so Nim now
  exports it (`const Cap* = …`) and Odin and D qualify each reference to it,
  as a value and as an Array size (`ast_query.constOrigin`). An imported
  saturating type's constructor is qualified on Odin and D. Fixed
  2026-09-28. `cross_module`, "R11: …".

- **A26, A28, A31 — imported interfaces and invariant types.** A call
  through an imported interface value resolved to one satisfier's member,
  a type test on one was refused, and an imported invariant type crashed
  the compiler ("id … is held by two nodes"). Interfaces are now injected
  like types and objects; every injected copy is a deep copy under fresh
  ids (`ast_ops.freshIds` — a copy that SHARED its original's nodes became
  two objects under one id once each backend took its own copy); a copied
  object skips conformance, which its own module checked; and Odin and D
  qualify an imported interface's variant, tag enum and `__validated_*`
  proc (`importPrefix`, `validatorName`). Fixed 2026-09-28. `cross_module`.

- **A25 — an imported `object` could not be constructed**, so none of its
  members could be called: `injectImportedTypes` copied only `type`s into an
  importer. An object's copy is now its shape (fields, `satisfies`, members
  as body-less signatures); Odin and D qualify its type and member procs,
  and a changing member keeps its by-reference `self` on the importer's
  side. Fixed 2026-09-28. `cross_module`, "R11: …".

- **A24 — an actor member `fn` was emitted by no backend.** `fn` and `on`
  both parsed to a dkFn, and every backend made each one a MESSAGE (a
  `handleMsg` arm, a `sendAddIt_…` helper), while a direct call printed a
  bare `addIt(n)` that named nothing. `on` now marks a handler; a `fn` is
  a member emitted as a proc taking the actor's state as `self`, and a call
  passes `self` on. Also refused, where all of it used to check clean and
  build on no backend: an `on` handler called like a fn (TK-AC03), a
  member called from outside its actor (TK-AC04), a `send` naming a member
  (TK-AC05). Found and fixed 2026-09-28. `known_bugs`.

- **`benches/transpile/dispatch.tuck` crashed every `tuck c`** in
  assertSsaWellFormed ("the mirror misses 1 final use"). A variant
  construction bound inside an `if` (`let c = Shape.Circle {r: i}`) was
  enough. The liveness oracle the graph is checked against skipped a
  `.name {args}`'s argument, missed the read of `i`, and proved the earlier
  `if i == 0` read final; the graph was right. Unseen since 2026-09-22
  because the ssa suite's corpus left out `benches/transpile`. `ssa`,
  "a variant construction's argument is a read, on every backend".

- **A `T?` actor field read as present before anything wrote it, and a
  plain `T` could not be stored into one.** The result carrier's zero status
  is Ok, so `last: int?` started present holding 0, on all three backends;
  `last = v` stored a bare `int` where the carrier was expected and failed
  to build on all three. Found 2026-09-28 making R8's `T?` escape usable;
  `lowering_optional` emits an absent start and a wrapped store.
  `known_bugs`, "a `T?` actor field starts absent…".

- **A23 — one object as a changing member's `self` and as its argument
  keeps value semantics.** `k.absorb {other: k}` (or `k ..absorb {other:
  k}`): `self` is passed by reference, and Nim and Odin passed the large
  by-value `other` as a hidden pointer to the same `k`, so it read the
  change (101 instead of 1). Such an argument is now copied into a `let`
  before the statement (`lowering_alias`, 2026-09-28); a statement that
  also changes that variable earlier is refused rather than guessed at.
  `known_bugs`, `value_semantics`.

- **Three member-call gaps, found 2026-09-28 working through "a member that
  changes its object on a parameter".** (1) A member with no `->` called as
  `d.turn {step: 2}`, or through an interface value as `t.bump`, was
  "not declared" or resolved to the wrong object's member: the call's type
  was nil where R5 says `void`. (2) `var t: Tally = Counter{...}` was
  refused ("expects Tally but got Counter"). (3) A changing member called
  through a `var` interface value changed a copy and the change was lost;
  the dispatch now stores it back. `tests/suites/value_semantics.nim`,
  `tests/suites/typecheck.nim`.

- **An object member called on a fn parameter builds on Nim and Odin.**
  Every backend passes a member's `self` mutably (Nim `var T`, Odin `^T`,
  D `ref T`); a Nim parameter is immutable and an Odin one unaddressable, so
  `fn rate({a: Flac}) = a.sampleRate` built only on D (fixed 2026-09-27).
  Since 2026-09-28 a member that only reads takes `self` by value, and one
  that changes its object may not be called on a parameter. `known_bugs` "a
  member called on a fn parameter builds, on all three".

- **A22 — on Odin, an interface call whose payload holds a variable
  builds.** Odin's dispatch is an immediately-called proc literal, which
  cannot capture; every argument past the receiver is now a parameter of
  that literal, evaluated at the call (2026-09-27). `known_bugs` "an
  interface call whose payload holds a variable builds on Odin";
  `interfaces` "an MP3 crossfades into a FLAC through the interface".

- **A21 — a `-> Self` contract member called through an interface builds.**
  Ruled R13 = B, 2026-09-27: in an interface, `Self` is the interface; in
  the receiver `self` it is the object running. Conformance reads a
  non-receiver `Self` as the interface (`next: AudioSource`), and accepts a
  `-> Self` implemented as the object's own type, which each dispatch arm
  wraps back into the interface (Odin and D can now wrap a call, not only a
  variable). A call through an interface value now checks its payload
  against the contract; a wrong type or a missing field had checked clean.
  `known_bugs` "a `-> Self` contract member called through an interface
  builds, on all three"; `interfaces`.

- **A8 / #42 and A12 / #45 — a pool cell can be read, written and filled, and
  never read as zeroed memory.** Ruled 2026-09-26: `Cells.read {h}` /
  `Cells.write {h, value}` through the handle, and `Cells.addr {h}` for an
  extern only (TK-TY08 anywhere else). A cell starts ABSENT, so `read` is a
  `?T`; a written value is a construction, validated where it is built; and
  `addr` is refused for an invariant-carrying element (TK-TY31). Pool ops are
  their own node (`exkPoolOp`), and a pool is no longer capped at 64 cells.
  `tests/suites/pools.nim`, on all three backends; the two pins flipped.

- **A6 / #40 — on Odin, an interface method may return more than `int`.**
  The dispatch closure was typed `-> int` whatever the method returned. Calls
  through an interface are now LOWERED (`lowering_iface`, ROADMAP M4.4) to an
  `exkIfaceCall` carrying the call's own type, which the Odin closure prints
  (2026-09-25). `known_bugs` "an interface method may return an enum";
  `interface_dispatch` for `str` and `void` members on all three.

- **Field access on a primitive is rejected.** Resolved receivers now have a closed field surface; an undeclared field reports `TK-TY02` instead of manufacturing a missing type.

Fixed 2026-08-05, later in the same day (7 open bugs -> 3):

- **An assignment target must name something.** `nosuchfield += n` typechecked
  in a fn and in an actor handler alike — the target synthesized as Unknown,
  and Unknown is compatible with everything. Checked in the target position
  only, so Unknown stays load-bearing for gradual typing everywhere else. This
  one fix closed three open bugs, including a void handler assigning `result`
  (which is simply not bound when the handler declares no return type).
- **Sum types are nominal.** Two differently-named sums were compatible.
  `compatible` resolved a name mismatch through to the body, which destroyed
  the names, and the fallthrough `a.kind == e.kind` then saw tkSum == tkSum.
  Now rejected before resolving.
- **An attribute name may be a type argument.** `Box[error]`, `Box[sealed]`,
  `Box[stack]` all parse. Fixed at the SOURCE rather than in the parser: bare
  markers (sealed, io, unsafe, packed, saturating, …) are now reserved words
  with their own token kind, so they can never be an ordinary identifier, and
  the 19-name list in `parser_type.nim` is gone. Attribute PARAMETER names
  (count, size, queue, header, lib, c, …) stay ordinary identifiers — they
  always appear as `name: value`, which is identifiable by shape, and they are
  good field names (`{c: Counter}`, `count: int`).
- **User-declared type names must be Capitalized** — type, object, interface,
  actor, distinct, fnsig, registry, pool, arena. The corpus already followed
  this everywhere; one mixin in example 04 was the sole violation.
- **`std/io` is now `std/console`**, because `io` is the `[io]` effect marker
  and a reserved word cannot also be a module name.

Verified fixed earlier on 2026-08-05:

- `/i=` on ints emits `div`, not float `/`.
- `toStr` + string concat picks concat.
- `if` has an expression form (`let x = if c: 1 else: 2`).
- `match | A -> 0` parses; the old bare `[Parse Error]` is gone.
- `fnsig` named function signatures — shipped, example 31, run-gated.
- `20-embedded-mp3-player` compiles (was listed BROKEN for two reasons).
- Actors run; `on select` actors work on both backends.
- Interfaces are a copying tagged variant; escape analysis was deleted with it.
- `[saturating]` implies `distinct` on BOTH backends.
- A `-> void` task can be fire-and-forget.
- `scheduler::stop` exists, so a parked coroutine cannot hang a program.
- std/net: real TCP through the reactor, flat to 32 connections on one thread.
- std fs/io no longer block the scheduler — they run on the offload worker.

## F. Watch-outs the test suite does not cover

- **An intermittent `Bad file descriptor` reading a child's output.** Seen
  twice in full runs (once aborting cli_smoke with a stack trace, once as
  recursive_types 72/73) and never reproducible on demand — three consecutive
  full runs clean, and the fd limit is 1M so exhaustion is not it. The runner
  is single-threaded, so it is not a concurrent-spawn race either. UNDIAGNOSED.
  Both read sites (harness.sh and the runner's reap) now catch it and fail
  that ITEM with the command and the errno, rather than letting one transient
  abort the whole run with no command named — which is why the first two
  occurrences left nothing to work from. The next one will identify itself.
- **Odin compiles a DIRECTORY as one package.** `tuck b FILE --odin` in a
  directory that already holds other emitted `.odin` files fails with
  "Redeclaration of 'main'" (or of any shared symbol) naming a file you did
  not build — `examples/` holds 44 of them. Not a compiler defect: the Odin
  suite stages each example into its own package dir for exactly this reason,
  and a scratch directory with two emitted files behaves the same way.
  Mistaken for a compiler bug twice in one session, hence this entry.

- **`Mailbox.lock`** was free under `--threads:off`; programs now build with
  `--threads:on`, so it is real uncontended cost on every message. Sends still
  only happen on the scheduler thread, so it currently protects nothing.
- **`--threads:on` widens `system`'s namespace.** `system.running(Thread)` beat
  `tuck_coro.running()` in overload resolution once already. `inCoroutine()`
  exists so callers avoid the ambiguous form.
- **Gate lists are the real coverage.** `tests/suites/examples.nim` gates 41 examples and
  `tests/suites/odin_backend.nim` gates compile+run separately. Anything off a list is
  unchecked — that is how an Odin actor emitting undefined send procs, and a
  `24-stdlib` whose fs round-trip never ran, both survived.
