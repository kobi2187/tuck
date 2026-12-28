# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Tuck is a systems language that transpiles to **Nim**, **Odin** and **D**, and,
in part so far, to **C99** (`--c`). The compiler itself is written in Nim. One
checked AST behind every backend.

## Read first

`ONBOARDING.md` — the single entry point for a fresh thread: what the project is,
the Tuck syntax you need, how to build/test, how to change the compiler safely,
and the owner's working agreements. Start there, then the items below.

`AGENTS.md` — how to fix bugs and audit findings: root cause by class with
invariant assertions, never deciding the language implicitly (decisions are
the owner's), the standing rulings, task lists per class, and how each fix is
proved and pinned. Read it before any correctness work.

`ROADMAP.md` § "THE WORK QUEUE" (at the top of the file) — what to do next and
in what order, re-validated against the compiler rather than inherited from the
sections below it. It carries the user's standing ordering rule (memory first,
then finish partial features, missing features deferred), the exit criteria per
item, and a list of traps that have each cost a session at least once. If you
are picking up work with no more specific instruction, start there.

`LANGUAGE-OVERVIEW.md` §0 "What will surprise you" — several Tuck constructs
behave differently from what a C/Go/Rust/Nim/Python reader expects. Skipping it
produces the common failure: reading a working feature as a bug.

Documents are ranked by trust in `README.md`. The order that matters:
**the compiler beats `LANGUAGE-OVERVIEW.md` beats `tuck-spec.md` beats
everything else.** `tuck-spec.md` describes intent and can be ahead of the code.
If a document and the compiler disagree, the document is the bug.

`COMPILER-TOUR.md` is the architecture reference — the 8-stage pipeline, the
module dependency graph, and *why* each stage exists. Do not duplicate it here;
read it.

## Build and test

```sh
nim c --hints:off -o:tuck tuck.nim   # build the compiler
nim c -d:release --cc:clang --hints:off -o:tuck tuck.nim   # ...optimised: ~2 min to build, ~7x faster to run
./quick-test.sh                      # INNER LOOP: check-only, ~2s
./tests/run                          # every suite, every assertion (~30s)
./tests/run loop_var_type typecheck  # named suites (repeatable)
./tests/run --quick                  # + `tuck c`: emits/omits/goldens (~5s)
./tests/run --bless                  # rewrite goldens
./tests/run --times:FILE             # every assertion's time; the 10 slowest always print
./tests/run --times:FILE             # every assertion's time; the 10 slowest always print
./tests/run --jobs:N                 # pool bound (default: one per core). hostRuns runs its
                                     # backends side by side: no fixed ports
TUCK_REQUIRE_ODIN=1 ./tests/run      # fail rather than SKIP if Odin is absent
./tests/run c_sanitizers             # C output under gcc's ASan and UBSan
TUCK_CONCURRENCY=stackless ./tests/run  # every suite under stackless (#216);
                                     # only stackful-text assertions differ
```

`run-all-tests.sh` is a thin wrapper over `tests/run`; both are the pre-commit
gate. CI (`.github/workflows/tests.yml`) runs the same full suite on every pull
request and every push to `main`: Odin required, D built and run, toolchains
pinned (Nim `198eb026` from GitHub, Odin `b2354a04` against LLVM 18, dmd 2.112.0), and so are
the three Nimble packages the compiler imports (jsony 1.1.6, msgpack4nim 0.4.4,
npeg 1.3.0). When a toolchain or package moves, move its pin with it. `tests/run` is a **script** that conditionally rebuilds `tests/.runner-bin`
from `tests/runner.nim`, `tests/harness.nim` and `tests/suites/*.nim`, then
rebuilds `tuck` at stage 1 — so the suite always runs the current tree. Never
invoke `tests/.runner-bin` directly: a stale binary once made an unverified fix
report green.

Modes filter by **verb**, not by file — every suite runs in every mode, and
assertions needing a deeper verb report SKIP. `--check` runs `tuck ch` only;
`--quick` adds `tuck c`; the default adds `nim`/`odin` build-and-run. Builds
dominate the clock (`tuck build` ~1.05s vs `tuck ch` ~5ms), which is the whole
reason the modes exist.

## Running the compiler

```sh
./tuck l  file.tuck        # lex     — dump tokens
./tuck p  file.tuck        # parse   — dump the tree (--ast for JSON)
./tuck ch file.tuck        # check   — types + effects, no output
./tuck c  file.tuck        # compile — emit one target: Nim, --odin, --dlang or --c
./tuck b  file.tuck        # build   — emit and link a binary
./tuck ch file.tuck --format:json   # any report as JSON (docs/json-reports.md)
./tuck explain TK-TY15     # what a diagnostic means, and how to fix it (`explain all`: every one)
./tuck protocol file.tuck  # what the state machines allow (--write:F / --check:F for CI)
./tuck frames file.tuck    # stackless colouring (#216): frame fns, pause sites
./tuck iface file.tuck     # a library's C interface (--json: the bindings' input), docs/android/
./tuck gen f.tuck --with:c-header   # that interface through templates/NAME (Mustache)
./tuck h2tuck x.h --lib:L -o:x.tuck  # a C header as Tuck externs (clang), docs/android/
./tuck b f.tuck --lib      # a shared library, lib<module>.so, whose C fns are public:
./tuck b f.tuck --lib --target:android-arm64   # ...for Android, by the NDK (docs/android/)
./tuck b f.tuck --lib --odin                   # ...on Odin (or --c, or --dlang; on Android D needs LDC)
./tuck droid doctor --for:android   # what an Android build lacks, and the fix
./tuck droid new myapp              # an Android project: Gradle envelope + starter .tuck
./tuck droid myapp.tuck --run       # ...its libs, Kotlin, APK; install, start, logcat
TUCK_CC=ftlc ./tuck b f.tuck   # development builds by FTLC, where it can (compiler/ftlc.nim)
./tuck b f.tuck --stdlib:stdlib-project   # build against stdlib-project's modules instead of std/
./tuck b f.tuck --debug     # for gdb, lldb or the editor (docs/debugging.md)
./tuck b f.tuck --track:find.low  # ...and print each change of a variable, with its line
./tuck ch f.tuck --no-project   # ignore the project's tuck.toml (docs/project-file.md)
./tuck b f.tuck --board:lm3s6965evb        # bare metal: a Cortex-M ELF for boards/NAME/
./tuck b f.tuck --board:lm3s6965evb --odin # ...on Odin's freestanding target (or --dlang: LDC, or --c)
./tuck sim tests/metal/task_await.tuck     # bare metal: build freestanding, boot under QEMU
./tuck sim tests/metal/task_await.tuck --host   # ...or against host shims, on Nim, Odin and D
./tuck b f.tuck --target:linux-kmod        # a Linux kernel module (.ko), docs/kernel/ (or with --c)
./tuck b f.tuck --target:windows-kmd       # a Windows kernel driver (.sys)
tools/kernel/linux-run.sh out/f.ko         # load a .ko under QEMU, print its log
```

Bare metal (Cortex-M, QEMU) has its own docs and queue in `docs/bare-metal/`
(`README.md` first, then `ROADMAP.md`). It needs `qemu-system-arm`,
`arm-none-eabi-gcc` and a one-time `boards/picolibc/build.sh` (plus `odin` and
LDC's `ldc2` for the Odin and D metal builds); its suites
(`metal_runtime`, `sim_tick`, ...) SKIP when those are absent. A metal run's
exit status is main's return value; 124 means it was still running, never a
pass.

When a construct behaves oddly, `./tuck p --ast` **first**. Gradual typing means
sketch code and a destroyed parse tree both read as `Unknown` — the dump tells
them apart.

## Reading the compiler

**Do not read whole Nim files.** `nimoutline <file.nim>` (in `/usr/bin`) emits a
table of contents — every type and routine with its full signature and line
number — at roughly 1/11th the size. `compiler/typecheck.nim` is 3611 lines and
313 lines of outline. Read the outline, then `Read` the specific line ranges it
points at.

The outline also exposes things grep hides: the export surface (only ~12 of
~180 procs in `typecheck.nim` are `*`), and the naming taxonomy the file is
built on — `synth*` returns a type, `as*` returns nil for "not mine" (the
ordered-interpretation pattern), `check*` asserts, `fail*` raises, `collect*`
builds tables.

`tools/cyc` (was `tools/cc`) measures cyclomatic complexity on the real Nim AST:
`./tools/cyc lexer.nim tuck.nim compiler/*.nim` prints worst-first, and takes
`--gate/--budget/--debt/--heavy` to run as the ratchet.

## Invariants a change must not break

**Emitted output under `examples/` is tracked on purpose.** The `.nim` and
`.odin` beside each `.tuck` are the compiler's real product. After any codegen
change run `tools/emit_examples.sh`, then read `git diff examples/` — that diff
*is* the review. An unexpected diff there is the signal. A codegen commit
without re-emitted output is incomplete. (`.bf` Beef output stays ignored.)

**Ratchets only move one way.** `tests/suites/complexity.nim` holds CEILING
(no proc may exceed), DEBT (sum of `cc - 5` over every proc above 5) and HEAVY
(procs at `cc >= 15`), measured on the real Nim AST by `tools/cyc.nim`. They are
set to whatever the tree currently is and are **lowered by hand, never raised**.
The gate prints "tighten --debt/--heavy to N" when it has slack.
`MISSING-FEATURES.md`'s open-bug count is likewise checked against the suite by
`tests/suites/end_to_end.nim`.

**Fixing a bug is a two-line change.** `tests/suites/known_bugs.nim` states the
*correct* behaviour as a real assertion plus a marker: `bugOpen` expects it to
fail and reports it; `bugFixed` makes it a permanent regression guard. When a
`bugOpen` assertion starts passing the suite fails and tells you to flip the
marker. Nothing is ever deleted. `tests/suites/roadmap.nim` does the same for
ROADMAP.md's status claims (`featureDone` / `featureMissing`): finishing a
roadmap item flips its marker, and the suite names the ROADMAP line to correct.

**Diagnostic numbers are permanent.** `compiler/diagnostics.nim` is the registry
(`TK-` + two-letter category + number). A deleted diagnostic *retires* its
number; it is never reused. Add new ones at the end of their category block, so
`tuck explain TK-TY41` never lands a user on an unrelated rule.

**`case` over an enum should take no `else`.** A big flat dispatch is left whole
so a new AST node kind produces a compile error in every backend that has not
handled it; `else: discard` trades that guarantee for a silent gap. Length is not
the enemy; nesting is — arms delegate to small named procs, the dispatch stays
flat. The three backends' decl dispatches (`genDecl`, `genOdinDecl`,
`genDDecl`), the checker's `checkDecl` and the mangler's `mangleMember` all
name every kind. `checkDecl` and `mangleMember` used to end in
`else: discard`, and `on select` arms were never checked or mangled because
of it. `ast_serializer.nim` no longer hand-writes a `case` at all — it
delegates to `jsony`.

**Walk code with `ast_ops`, never by hand.** `allDecls` / `bodies` /
`bodySlots` reach every expression any declaration owns (fn and task bodies,
`on select` arms, consts, actor field initialisers, members at any depth);
`nodes` / `children` / `childSlots` walk under one expression. The hand-rolled
`allFns` + tasks + `dkExpr` walk, once copied into ten passes, never reached a
select arm or an initialiser.

**Code that adds, removes or renames a module's declarations calls
`ast.declsChanged()`.** `findDecl`/`findFn` answer from an index built per
module; without the call they answer for the old list. A build with
`-d:checkIndex` compares every answer with a scan. `tests/suites/scaling.nim`
caps the CPU time of generated programs: a pass that scans the whole body,
module or program per item fails it.

**A call's callee is `ast_query.calleeDecl`, never re-derived from its name.**
The checker resolves every spelling once (local, imported, `mod::fn`, extern)
and records the edge; `assertCallEdges` fails the build when a call to a fn
with a body has none. Passes that each read `callee.name` off an `exkVar`
never saw `mod::fn`: the ownership rules freed a consumed argument twice
(A100) and the effect check let IO through (A101). A key for a name-keyed
table is `ast_ops.callKey` (`name` or `mod::name`), not `callee.name`.

**Each construct gets its own AST node kind.** `on select` got real `exkSelect` /
`dkSelect` nodes rather than being smuggled in as a `match` with a fake subject.
The clever reuse always costs more later, because every downstream stage has to
learn the trick.

**Each backend lowers its own deep copy** of the checked AST, made by
`tree_clone.clone` (std `deepCopy` is quadratic; it is for small trees, and `config.nims`
enables `--deepcopy:on` for this). Lowering mutates in place; sharing one tree
means the second backend lowers already-lowered code.

**Pass ordering is load-bearing and invisible.** Typechecking resets the shared
semantic side-table, so `semantics.nim` must run *after* it or its notes are
wiped before codegen. Constraints like this are written on `checkOrDie` in
`tuck.nim` — when you find a new one, write it down there.

**A backend module is reached through its ctx hook, never by a cycle.**
`genExpr` / `genDecl` (and Odin's, D's twins, plus D's `genDStmt`) live in
the backend's `*_ctx.nim` as forwarders over a proc variable that the dispatch
module installs at load. A concern module imports the ctx, never the dispatch.
A new construct goes in the concern module its twins are in, in all three
backends. Do not add `include`.

## Two kinds of example

`examples/` holds two artifacts, told apart by whether the file has `fn main`:

- **No `fn main` — a syntax specimen.** Claims only "this is how the construct
  is written". Compiling is the whole assertion; many describe features whose
  *meaning* the compiler cannot execute yet.
- **`fn main` — a program.** Claims "this runs"; with `-> int`, "and computes
  this". Run-gated with an expected exit code (`tests/suites/odin_backend.nim`,
  `cli_smoke`).

A compile-only example is not weakly tested — it is a specimen correctly tested.

## Writing tests

Suites are `tests/suites/*.nim`, registered in `suites/all.nim`; assertions come
from `tests/harness.nim`. Snippets go in via `t.src` (or `srcNamed` / `addFile`
for multi-module cases), then: `okCheck` / `badCheck` (typecheck), `emits` /
`omits` / `emitsOdin` / `omitsOdin` (generated text), `runs` / `outputs` (exit
code and stdout), `frozen` (golden). `t.quietly:` runs an assertion for its
outcome only, to be read by `bugFixed` / `bugOpen`.

A failed emit is reported *as* a failed emit, never as "pattern absent" — that
distinction exists because a bug entry whose own `.tuck` stopped compiling read
as open long after the compiler was fixed.

## Layout

```
lexer.nim          text -> tokens
tuck.nim           the CLI driver; checkProgram is the whole pipeline
compiler/          parser -> rewrite -> typecheck -> semantics -> lowering -> codegen
  optimize.nim     OPTIONAL passes, off unless -O names them
  codegen/nim/     the Nim backend, one module per concern (nim_expr, nim_calls,
  codegen/odin/      nim_fns, ...); odin_* and d_* use the same names, so a
  codegen/d/         construct's three emitters are twins (COMPILER-TOUR Stage 8)
  codegen/c/       the C99 backend: one file per program, one C type and one
                     instance per closed type (c_types, c_instances). Tasks
                     are frames (c_frames, c_stages), actors run on main's
                     thread; cUnsupported names what it has no code for
  codegen_common   what the backends share: queries, never syntax
  tuckrt/          the Odin runtime
  tuckrt_d/        the D runtime (the Nim one is compiler/tuck_*.nim)
  tuckrt_c/        the C runtime (tuck_metal.c: a board's; tuck_sys.c: files and processes, tuck_store.c:
                     slabs, pools, resources, tuck_gate.c: a library's lock and
                     thread, on every backend, tuck_task.c: tasks and
                     actors, tuck_net.c: sockets, each linked if used; tuck_shim.h: for shims)
std/               the standard library, in Tuck
tests/suites/      one .nim per suite; harness.nim holds the assertions
tools/             dev-setup.sh (every tool the suites use), cyc.nim (complexity), emit_examples.sh, svd2tuck/ (SVD -> registers)
platforms/android/envelope/  what `tuck droid new` renders (Gradle, Activity)
tools/lsp/         tuck-lsp, the language server: imports the front end, changes none of it
editors/vscode/    the VS Code extension (TypeScript): draws what tuck and tuck-lsp say
tools/metal/       qemu-run.sh / host-run.sh / gdb-run.sh: what `tuck sim` drives
boards/            Cortex-M startup, linker scripts, picolibc build (bare metal)
tests/contract/    one program per part of std/, and the text every backend prints
tests/metal/       the bare-metal programs, with their host shims
docs/bare-metal/   the bare-metal vision, roadmap, design notes and review
benches/           measurements, with SCORES.md as the ledger
```
