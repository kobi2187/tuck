# tuck.nim — Tuck compiler CLI.
# Fail fast: every stage stops at the first error with file:line:col context.
#
#   tuck lex     file.tuck        (l)   tokens to stdout
#   tuck parse   file.tuck        (p)   syntax check; --ast dumps JSON
#   tuck check   file.tuck        (ch)  effects + types + PENDING report
#   tuck compile file.tuck        (c)   check + emit — one target: Nim by
#                                        default, or --odin, or --dlang
#
# THE DRIVER — this is where the pipeline is actually sequenced. If you want to
# see the whole compiler in one screen, read `checkProgram` below:
#
#   load          modules.nim      pull in the import closure
#   inject types  modules.nim      imported types become visible unqualified
#   typecheck     typecheck.nim    do the types work out?
#   verify        semantics.nim    do the effects add up?
#   index         modules.nim      cache signatures for next time
#   report                         list what is still `pending:`
#
# and then, for `compile`/`build` only:
#
#   mangle        mangle.nim       tuck_ prefix so emitted names cannot collide
#   lower         lowering.nim     rewrite fancy constructs into dull ones
#   emit          codegen*.nim     print source for ONE backend: Nim by
#                                  default, or Odin/D if asked
#
# TWO ORDERING FACTS THAT ARE EASY TO GET WRONG:
#
#   Typecheck BEFORE effects. Typechecking resets the shared semantic layer, so
#   running the effect pass first would wipe its async call-site marks before
#   codegen could read them. Commented on `checkOrDie`.
#
#   Each backend lowers its OWN deepCopy. Lowering and mangling mutate the tree
#   in place, so two backends sharing one tree means the second lowers
#   already-lowered code.
#
# WHY THE `pending:` REPORT EXISTS. Tuck lets you declare a function's
# signature with no body. The compiler emits a stub and lists it as
# unimplemented, so the program still compiles AND runs. You can sketch an
# entire design in types, run it end to end, then fill in bodies one at a time.
# The PENDING block printed after a check is that list.
import algorithm, sequtils
import os, strutils, times, tables, std/json, osproc, std/sets
import jsony
import lexer
import compiler/deep_stack   # first of the work: raises the stack limit
import compiler/crash_decode
import compiler/probes    # --track, --pause-on, --assert: watch a value
import compiler/c_lines   # --debug-lines: the Tuck line of every C statement
import compiler/project_file   # tuck.toml: a project's own default flags
import compiler/board_build   # --board: board objects, picolibc, linking (all backends)
import compiler/ast
import compiler/parser
import compiler/describe
import compiler/validate   # the spec-side grammar, for `tuck validate`
import compiler/resolution   # the semantic layer, handed to each emit stage
import compiler/semantics
import compiler/actor_writes  # an actor's field written from outside it
import compiler/arm_subject   # a match arm's subject, replaced while the arm reads it
import compiler/cell_changes  # what may change in a slab while a value is lent from it
import compiler/slab_owner  # who may touch a slab (TK-AC08/09), after typecheck
import compiler/actor_watch  # the other actors a waitUntil predicate reads (#221)
import compiler/ssa_liveness
import compiler/bare_calls
import compiler/ssa_query, compiler/ssa_cache, compiler/ssa_ir
import compiler/complexity
import compiler/typecheck
import compiler/mangle
import compiler/codegen_common  # nimEntryStem: the ENTRY module's file stem
from compiler/ast_query import programHasTasks
import compiler/shape_pool
                                 # needs the same shadowing check an import
                                 # already gets — see the outName fix below
import compiler/codegen/nim/nim_os    # osDefine: leaves the unused OS half of the runtime out
import compiler/codegen/nim/nim_emit  # emitNim: genDecl/genExpr sit below this in
                              # the import order, so tuck.nim reaches the
                              # Nim backend's entry point from here, not
                              # compiler/codegen directly.
import compiler/codegen/odin/odin_emit  # emitOdin/emitOdinModule: same reasoning
                                    # as nim_emit above, for the Odin
                                    # backend.
import compiler/codegen/c/[c_emit, c_build]
import compiler/ftlc            # TUCK_CC=ftlc: a development build's C by FTLC
import compiler/codegen/d/d_emit  # emitD/emitDModule: same reasoning as
                                # nim_emit above, for the D backend.
import compiler/ast_serializer
import compiler/modules
import compiler/type_merge      # two types that match entirely are one
import compiler/type_identity   # a type name two modules declare (A88)
import compiler/effect_manifest
import compiler/protocol_manifest
import compiler/mock_surface
import compiler/resource_leaks
import compiler/import_renames  # `tuck effects --manifest` (#63)
import compiler/iface_hoist   # hoistSatisfierData: A27
import compiler/optimize
import compiler/frames   # `tuck frames`: the stackless colouring (#216)
import compiler/isr_access  # `tuck audit --isr`: shared-state inventory
import compiler/iface_report   # `tuck iface`: a library's C interface as data
import compiler/lib_target     # `tuck build --lib`: that interface as a shared library
import compiler/lib_odin, compiler/lib_d  # ...on the Odin and D backends
import compiler/gen_bindings, compiler/mustache  # `tuck gen`: that interface through Mustache templates
import compiler/h2tuck         # `tuck h2tuck`: a C header as Tuck externs, through clang
import compiler/kernel_target  # `--target:linux-kmod | windows-kmd`
import compiler/android_target # `--target:android-arm64 | android-x86_64`
import compiler/droid_doctor   # `tuck droid doctor`
import compiler/droid_app      # `tuck droid new | app.tuck`: the Gradle envelope
import compiler/run_target, compiler/target_rules  # where the program runs, and what it lacks
import compiler/system_check   # the system layer: device / system / fulfils
import compiler/system_protocol, compiler/system_lease, compiler/taken, compiler/state_owner, compiler/system_pins, compiler/system_manifest, compiler/system_session, compiler/system_owner, compiler/system_share, compiler/system_super  # ...and its protocol order (TK-SY15)
import compiler/event_audit # `tuck audit --events`: the event surface
import compiler/timing_report  # `tuck timing`: stack + critical-section reports
import compiler/report_format  # JSON + SARIF emitters for reports
import compiler/check_report, compiler/report_json  # ...and what a check found, and the other reports, as JSON
import compiler/concurrency   # --concurrency:stackful|stackless
import compiler/actor_mode
import compiler/pipeline
import compiler/proptest
import compiler/verbose
import compiler/backend_prepare
import compiler/resolve_refs
import compiler/resource_cells
import compiler/c_sources
import compiler/name_fold   # M17: names Nim folds to one

const CommandHelp = {
  "lex": """tuck lex file.tuck
tuck l file.tuck

Tokenize the file and print each token, one per line, as
line:column  KIND  value

No extra flags. Fails on the first character it cannot tokenize.""",
  "parse": """tuck parse file.tuck [--ast]
tuck p file.tuck [--ast]

Parse the file and print "OK" plus a declaration count, or the first
syntax error with file:line:col.

  --ast    print the parsed tree as JSON instead of the OK line""",
  "check": """tuck check file.tuck
tuck ch file.tuck

Parse, then run the effect checker and type checker, then print a
PENDING report (stub functions still unimplemented) and a size
report. Prints "OK" if everything checks out; otherwise the first
type or effect error with file:line:col.""",
  "compile": """tuck compile file.tuck [--odin | --dlang | --c] [-o:DIR] [options]
tuck c file.tuck [--odin | --dlang | --c] [-o:DIR] [options]

Check, then transpile to source for ONE backend: Nim by default, or
--odin, or --dlang, or --c (mutually exclusive — pick one per
run). Writes beside the source file, or into -o:DIR if given.

  --odin       target Odin instead of Nim
  --dlang      target D instead of Nim
  --c          target C99 instead of Nim: one file for the whole program.
               Actors and tasks all run on main's thread
  -o:DIR       output directory
  --root:DIR   import search base (for std/ and sibling modules)
  --target:NAME  select which `when TARGET == "NAME":` blocks compile in
  --stdlib:NAME  choose the standard library: a directory or `stdlib-project`
  --no-verify-stages  skip the pipeline-invariant assertions (on by default)
  -v, --verbose  echo before/after every pipeline stage, with its own timing
  -vv            also echo each stage's per-module sub-steps, individually timed
  -O:PASS[,...]  choose optimization passes; `-O:none` disables them all
  --max-complexity:N, --max-fn-lines:N  per-function size budget
  --report-narrowing  list every `x ~T` cast: where, the types, and whether
                 the value was confirmed to fit or the risk is the author's
  --actors:MODE  how actors get their CPU: pool (default), thread, single,
                 batch (stackful: thread by default; --c, --lib: single)
  --workers:N    (--actors:pool) worker threads; one per core by default
  --batch-count:N, --batch-timeout:MS  when a staged batch flushes
                 (--actors:batch only)
  --concurrency:MODE  how tasks pause: stackless (default), stackful (#216)

See `tuck help build` for the flags shared with build, or run
`tuck` with no arguments for the full option reference.""",
  "build": """tuck build file.tuck [--odin | --dlang | --c] [-o:DIR] [options]
tuck b file.tuck [--odin | --dlang | --c] [-o:DIR] [options]

Everything `tuck compile` does, then invokes the backend's own
compiler (nim c / odin build / dmd / tcc) to link a runnable binary.
fn main runs when the binary starts.

Takes every `tuck compile` flag, plus:
  --nim:FLAGS  extra flags passed through to `nim c`, e.g.
               --nim:"--os:standalone --cpu:arm"
  --native     tune the binary for this machine's CPU (-march=native /
               -microarch:native / -mcpu=native); it may not run on another
  --release    promote the size-budget report to a build failure
  --debug      for a debugger (gdb, lldb, the VS Code extension): symbols,
               the Tuck line of every statement, nothing optimised, tasks
               with call stacks of their own (--concurrency:stackful). Nim
               and C backends
  --track:FN.NAME     record each change of a variable, with the line that
               made it, on stderr or in the file TUCK_TRACK_LOG names. FN is
               a fn, a task or an actor; NAME a local, a parameter, a field
               of one (`p.x`) or an actor's field. Repeatable
  --pause-on:FN.NAME  the same, and stop at each change: in the debugger if
               one is attached, else print the last changes and exit 1
  --assert:FN:CONDITION  stop where a Tuck expression stops being true, e.g.
               --assert:"main:low <= high". Asked after each write to a name
               in it; those names are tracked. See docs/debugging.md
  --no-invariants  drop the runtime `invariant:` checks (they survive
               --release otherwise), on every backend
  --lib        a shared library instead: DIR/lib<module>.so, whose C
               functions are the module's `public:` fns (`tuck iface`
               lists them). No fn main needed; the host calls
               tuck_<module>_init first. Nim backend only for now
               (docs/android/DESIGN.md)
  --target:android-arm64, --target:android-x86_64
               build for Android with the NDK's clang (API 26): with
               --lib, the app's lib<module>.so; without, an executable for
               `adb shell`. Output goes to logcat. `tuck droid doctor
               --for:android` says what is missing

Run `tuck help compile` for the rest of the shared flags.""",
  "dump": """tuck dump file.tuck [--stage:X] [--format:X] [options]
tuck d file.tuck [--stage:X] [--format:X] [options]

Run the real compiler pipeline up to one named stage and print the
tree it produced there — useful for seeing what a stage actually
did without running the whole build.

  --stage:X   which stage to stop at: lex, parse, load, inject-types,
              resolve-refs, typecheck, verify-effects, mangle, lowering,
              emitting (default: emitting)
  --format:X  json (default, pretty-printed) or text (repr(), for
              trees that do not serialize to JSON)

`lowering` and `emitting` pick a backend the same way `compile`
does: Nim by default, or --odin, --dlang or --c.""",
  "describe": """tuck describe file.tuck

Print the file's types and fns as INI-style text: record fields, sum
variants, whether a type has invariants, each fn's params, return type and
effects. For tools outside the compiler; Tuck code cannot reflect.

  --tuck   print a Tuck module instead: row types (DescType, DescField,
           DescVariant, DescFn, DescParam) and typed const tables
           (descTypes, ...), for a tool written in Tuck to import.""",
  "effects": """tuck effects file.tuck [--manifest | --write:PATH | --check:PATH]
tuck ef file.tuck

Check the file, then report, per top-level fn in it: the markers it
declares, the capabilities its body needs, the restrictions the compiler
derives it could carry (pure, no_alloc, irq_safe, bounded-depth), and the
markers you could add. Derived, never inferred silently: add the marker to
the signature to make it a promise. Unknown callees give no fact.

  --manifest      print the effect manifest instead: every callable in the
                  program, its imports included, with its DECLARED effects and
                  resource kinds, one sorted line each (issue #63)
  --write:PATH    write that manifest to PATH, to commit beside the code
  --check:PATH    compare against a committed manifest: print each line that
                  changed (`- old`, `+ new`) and exit 1 if any did, so a fn
                  that gained an effect is a failed CI step, not a surprise""",
  "protocol": """tuck protocol file.tuck [--write:PATH | --check:PATH]

Check the file, then list what its state machines allow, over the whole
program, one sorted line each:

  state     a state of a type with `transitions:`, and the data it carries
  edge      a move, and the fns it names
  holds     a field a state is kept in
  fn        a fn that takes or gives a state, as its signature says
  row       an input of a decision table and its answer
  default   ...one that only the catch-all row answers
  unsafe    a state built with `[unsafe]`

The compiler refuses what the declarations forbid; this shows a reviewer when
the declarations themselves change.

  --write:PATH    write the list to PATH, to commit beside the code
  --check:PATH    compare against a committed list: print each line that
                  changed (`- old`, `+ new`) and exit 1 if any did, so a
                  handler that now takes any state is a failed CI step""",
  "iface": """tuck iface file.tuck [--json]

Print the library interface of the file (docs/android/DESIGN.md): the C
functions a `--lib` build exports, which are the module's `public:` names
(every top-level name when there is no `public:` block), with their C
symbols, parameter and result types, effects, and whether each one blocks,
is pure, or can fail. Also the externs the program needs from outside, with
who provides them (`c`: a header or library; `host`: the app), and the
public names left out, with the reason.

A function listed in `public:` that cannot be a C function is an error
(TK-LB01); one left out only because it is public by default is a warning
(TK-LB02).

  --json   the report as JSON (schema 0), the input of `tuck gen`""",
  "gen": """tuck gen file.tuck --with:NAME|DIR[,...] [-o:DIR] [--flag:NAME]

Render the file's library interface (`tuck iface --json`) through a
template folder: bindings for the `--lib` build's C functions
(docs/android/DESIGN.md §5). Each NAME.mustache in the folder becomes the
file NAME in DIR (default: beside the source); `_NAME.mustache` is a
partial; `types.json` maps each boundary kind to what the templates print.

  --with:NAME  a built-in folder, templates/NAME: c-header (the C header
               of lib<module>.so), kotlin-jni (Kotlin bindings and their
               JNI glue, which includes the c-header's header); or the path
               of a folder of your own. Several, comma-separated
  -o:DIR       where the files go
  --flag:NAME  set NAME true for the templates (kotlin-jni: `host` leaves
               out the Android-only annotations, for a desktop JVM)""",
  "droid": """tuck droid new DIR [--package:ID] [--module:NAME] [--odin|--dlang|--c]
tuck droid app.tuck [--prepare] [--run] [--abi:arm64|x86_64] [--odin|--dlang|--c]
tuck droid doctor [--for:lib|android|apk|run] [--json]

An Android app whose logic is a Tuck module (docs/android/DESIGN.md §9).

`new` makes the project in DIR: Gradle files, an Activity, the manifest and
a starter NAME.tuck, all yours to edit.
  --package:ID  the application id (default com.example.NAME)
  --module:NAME the Tuck module (default DIR's name)
  --odin, --dlang, --c  build the libraries on that backend (default Nim); kept in
                gradle.properties (tuck.backend) for the IDE's builds

`tuck droid app.tuck`, at the project's root, builds the debug APK: the
library per ABI and its JNI glue into app/src/main/jniLibs/, the Kotlin
bindings into app/src/main/java/tuck/, then Gradle assembleDebug.
  --prepare     stop before Gradle (what the project's preBuild task runs)
  --run         then install it with adb, start it, and follow its logcat
  --abi:A       only this ABI (repeatable; default arm64 and x86_64)
  --odin, --dlang, --c  the libraries' backend (D needs LDC and its Android runtime)

`doctor`: what an Android build needs, grouped by what it is needed for, each check
OK, WARN (optional, or not the pinned version) or MISSING with the command
or setting that fixes it (docs/android/DESIGN.md §9). Nothing is installed.

  --for:SCOPE  lib (a host --lib build and its bindings), android
               (--target:android-*: the NDK), apk (an app: SDK, build-tools,
               Gradle, a JDK; the default), run (adb and a device). Shows
               the checks of that scope and those below it
  --json       the same checks as JSON

Exit status: 0 when nothing the scope needs is MISSING, 1 otherwise.""",
  "h2tuck": """tuck h2tuck file.h [-o:FILE] [--json] [--lib:L] [--header:H] [--pure] [-I:DIR] [--clang:ARG]

Read a C header through clang (`-ast-dump=json`) and print its functions as
a Tuck module: one `extern [c, header: ...]` block with the structs, enums,
callbacks and opaque handles they use (docs/android/DESIGN.md §6). What the
FFI cannot carry yet (variadics, out-pointers, unions, a returned char*) is
listed at the end, with the reason. Needs clang.

  -o:FILE     write the module to FILE instead of printing it
  --json      print the interface report instead (what `tuck gen` reads)
  --lib:L     the extern block's `lib:` (a library name, or a .c file)
  --header:H  how the block names the header (default: its file name)
  --pure      declare the functions without `[io]`. By default a C
              function is assumed to do I/O, since its prototype cannot say
  -I:DIR      an include directory for clang (repeatable)
  --clang:ARG one more argument for clang, e.g. --clang:--target=aarch64-linux-android26""",
  "mock": """tuck mock file.tuck [--from:FN]

Print the mock surface (issue #70): every extern reachable on the call
graph from the entry file's fns (or from FN alone), with its signature and
declared effects. Effects originate only at declared signatures, so this is
exactly what a test has to fake, no more and no less. An extern the stdlib
declares is listed and marked; one the program declares itself is what
`--mock` stubs.

  --from:FN   walk from one fn of the entry file instead of all of them

`tuck build file.tuck --mock` builds with each of the program's own
reachable externs replaced by a pending stub: it logs the call and returns
the zero value, so an app whose C side does not exist yet still runs.""",
  "test": """tuck test file-or-folder [--properties] [--cases:N] [--seed:N]
                    [--except:a,b] [--out:FILE] [-o:DIR]

Property tests generated from the program itself (issue #68). Every
top-level fn that declares no capability effect, takes generatable
parameters (integers, bool, floats, str, enums, records, payload sums,
Seq and ? of those) and returns a type with an `invariant:` block is
called with generated arguments (default 200 cases, seeded and
repeatable); the invariant is the property. Every failing call is
printed and written to FILE (default property-failures.txt) as a Tuck
call with its literals. A folder is scanned file by file. The generated
tests are built beside the file, or in DIR.""",
  "audit": """tuck audit file.tuck --isr | --events

Inventory what an interrupt handler can touch (embedded debugging vision,
§7a). Every fn declared [irq] is a root; fns it reaches become ISR-reachable.
The report lists those fns and every piece of shared state a register, pool,
slab, arena, actor or registry declares that ISR and non-ISR code both touch,
with the file/line of each access.

  --isr           the ISR shared-access report
  --events        the event surface: every registry (one per module at
                  most), each event, every site that raises it and every
                  handler, actors included
  --format:json   emit machine-readable findings (jq-friendly)
  --format:sarif  emit SARIF 2.1.0 (GitHub/GitLab code-scanning UIs)

This is an INVENTORY, not a gate: nothing is rejected yet. The point is to
make the shared-data table that embedded teams keep on paper visible in the
compiler, so a developer can see who writes what before adding a rule.""",
  "timing": """tuck timing file.tuck

Static timing report: worst-case CRITICAL-SECTION nesting per fn (embedded
ISR budget), worst-case STACK per fn from the call graph (small-SRAM budget),
and a coarse CYCLE score (time budget; report only, not a measured WCET).
Approximate stack numbers (4-byte header, params + locals). Unprovable loop
bounds and IO calls are listed as notes, never guessed. JSON and SARIF for CI.""",
  "sim": """tuck sim file.tuck [--host] [--backend:NAME] [--time:fast]
                            [--tick:SHIFT] [--fault:isr-drop] [--format:json|sarif]

Two loops, one command:

  default        build ARM/Thumb + run under QEMU, capturing semihosting
                 output. A clean run prints the program's output and exits 0;
                 a fault is decoded into a what/why/fix note naming the .tuck
                 line, and exits 1.
  --host         build against tests/metal/host_sim and run locally,
                 no cross-toolchain. Nim, Odin and D all run by default, so
                 their stdout sits side by side for byte-level comparison; a
                 backend whose compiler is absent is reported SKIP.

  --backend:NAME host only: nim | odin | d | all (default all)
  --time:fast    QEMU only: virtual time at the fastest tick (shift 10)
  --tick:SHIFT   QEMU only: 0..10; each step doubles virtual ns per instruction
                 (0 = 1 ns, finest; 10 = 1024 ns, fastest). Implies virtual time.
  --fault:isr-drop  QEMU only: inject a dropped ISR handoff

Both loops use `--debug-lines` so DWARF names Tuck lines. Use
`tuck build ... --freestanding` for the ELF itself.""",
  "frames": """tuck frames file.tuck

The stackless transform's colouring (#216, docs/stackless-concurrency.md),
over the whole import closure. Each fn that would become a FRAME is
printed with its pause sites: a task, a handler or select arm that can
pause, or a fn one of them reaches that can pause. After them come the
handlers that never pause (the actor loop calls them, so they need no
frame) and the [io] fns a root reaches that never pause (they stay native).
Nothing is rewritten; this is what the transform will start from.""",
  "decode-crash": """tuck decode-crash ELF [PC] [options]

Decode a Cortex-M fault record into a developer-facing report: status bits,
precise/imprecise, nearest symbol, Tuck source line via DWARF, and a
what/why/fix note. The old two-positional form still works.

  ELF              linked ELF; use `-` with --log to take the ELF= line
  PC               faulting program counter, hex (e.g. 0x15a)
  --log:FILE       read FAULT PC=... LR=... CFSR=... from a captured sim log
  --lr:HEX --cfsr:HEX --hfsr:HEX --bfar:HEX --xpsr:HEX
                   override individual fields (or supply them without a log)
  --format:text|json|sarif   text is default; SARIF uses TK-CR01
  --nm:EXE --addr2line:EXE   tool override (tests use host binutils)""",
  "explain": """tuck explain CODE
tuck explain all [--format:json]

Print what a diagnostic code means and how to fix it, e.g.:

  tuck explain TK-TY05

Codes look like TK-XXNN and appear in every type/effect/parse error
tuck prints. This is the one command that takes a CODE, not a file.
`all` prints every code; with --format:json, as data."""
}.toTable

const CommandAliases = {"l": "lex", "p": "parse", "ch": "check",
                         "c": "compile", "b": "build", "d": "dump", "ef": "effects",
                         "v": "validate", "dc": "decode-crash"}.toTable

proc printCommandHelp(cmd: string, code = 0) =
  ## `tuck help <cmd>`: prints one command's help (aliases accepted) and exits
  ## with `code`, or names the known commands and exits 2 for an unknown one.
  let key = CommandAliases.getOrDefault(cmd, cmd)
  if CommandHelp.hasKey(key):
    echo CommandHelp[key]
    quit(code)
  stderr.writeLine "tuck: no such command: '" & cmd & "'"
  stderr.writeLine "  known commands: lex, parse, check, compile, build, dump, explain"
  stderr.writeLine "  run `tuck help` for the full list, or `tuck help <command>` for one of these"
  quit(2)

proc usage(code = 2) =
  ## Prints the full CLI usage to stderr and exits with `code` (2 by default:
  ## a usage error).
  stderr.writeLine """tuck — the Tuck compiler

usage: tuck <command> <file.tuck> [options]
       tuck help [command]   detailed usage for one command

commands:
  lex, l        tokenize and print the token stream
  parse, p      parse; prints OK or the first syntax error
  check, ch     parse + effect check + type check + pending report
  compile, c    check + transpile — one target: Nim, --odin, --dlang or --c
  build, b      compile + nim c to a binary (fn main runs at start)
  sim           build for a simulated board + run under QEMU (embedded loop)
  timing        static report: critical-section nesting + worst-case stack
  protocol      what the state machines allow, as a reviewable list
  iface         a library's C interface: its exports, imports and skips
  gen           render that interface through templates (C header, ...)
  h2tuck        a C header as Tuck extern declarations (needs clang)
  droid         an Android app: new DIR, app.tuck [--run], doctor
  dump, d       run the pipeline up to --stage=X and print the tree
  explain CODE  what a diagnostic code means, e.g. `tuck explain TK-TY05`
  help, -h, --help [command]  this message, or one command's own usage

options:
  --ast         (parse) dump the AST as JSON to stdout
  --nim         (compile/build) target Nim: the default, unless the project's
                tuck.toml names another
  --odin        (compile/build) target Odin instead of Nim
  --dlang       (compile/build) target D instead of Nim
  --c           (compile/build) target C99 instead of Nim: the fastest
                build (TinyCC, else clang or gcc; --release: clang -O3).
                Actors run on main's thread
                (--nim, --odin, --dlang and --c are mutually exclusive; Nim is
                the default target when none is given)
  -o:DIR        (compile/build) output directory (default: next to source)
  --format:json (check, test, effects, protocol, mock, system, frames, audit,
                timing) the report as one JSON document on stdout, with the
                file and line of every entry. See docs/json-reports.md
  --no-project  ignore tuck.toml. The nearest one at or above the file's
                folder gives this project's defaults for these flags, one
                `key = value` per line: stdlib, root, target, backend
                (nim, odin, d, c), actors, batch-count, batch-timeout,
                concurrency, frames, max-complexity, max-fn-lines,
                isr-check. The command line wins. See docs/project-file.md
  --root:DIR    import search base for std/ and sibling modules (any command);
                lets imports resolve regardless of cwd or binary location
  --stdlib:NAME choose the standard library (any command): a directory, or
                a name found beside the compiler such as `stdlib-project`.
                Its modules (matched by file name) shadow std/, and
                `when STDLIB == "NAME":` blocks compile in. Default: std/.
  --target:NAME selects which `when TARGET == "NAME":` blocks compile in
                (spec §8.3; any command). Unset = every such block is dropped.
  --no-verify-stages (check/compile/build) skip the assertions that a tree
                carries what the next pipeline stage needs. ON by default:
                they cost a few ms against a backend build's second, and an
                invariant checked only on request is one nothing checks
                (see compiler/pipeline.nim).
  -v, --verbose (check/compile/build) echo before/after every named
                pipeline stage (compiler/pipeline.nim), timing each one.
                -vv also echoes each stage's per-module sub-steps,
                each individually timed (where the stage has a real
                per-module hook — some stages run whole-program in one
                call and only note a module count instead).
  --stage:X     (dump) which stage to stop at: lex, parse, load,
                inject-types, resolve-refs, typecheck, verify-effects,
                mangle, lowering, emitting (default: emitting).
                lowering/emitting use the same --odin/--dlang backend
                choice as compile/build.
  --format:X    (dump) json (default, pretty-printed) or text (the same
                data, unformatted — repr() does not compile for this tree)
  -O:PASS[,...] (compile/build) optimization passes. ON by default — every
                pass is semantics-preserving. `-O:none` turns them all off,
                which is the first thing to try if emitted code looks wrong.
                Naming passes replaces the default set; `-O:report` lists what
                was rewritten. See compiler/optimize.nim for what each does
                and what it refuses to touch.
  --debug       (build) symbols and Tuck lines for a debugger
  --track:FN.NAME, --pause-on:FN.NAME, --assert:FN:CONDITION
                (build) record a variable's changes; stop at each; stop where
                a condition fails. See `tuck help build`
  --nim:FLAGS   (build) extra nim flags, e.g. --nim:"--os:standalone --cpu:arm"
  --no-invariants (build) drop the runtime `invariant:` checks on every
                backend. They survive --release; this is the only way off.
  --max-complexity:N  size budget: max independent paths through a fn
                (any command; default 6, `:0` disables). A match/select costs
                nothing for the construct — only what its arms do is counted.
  --max-fn-lines:N    size budget: max source lines a fn may span
                (any command; default 8, `:0` disables). Match/select arm
                bodies and `decision` tables do not count.
  --actors:MODE (compile/build) how an actor gets its CPU. Actor SEMANTICS
                are the same in every mode; only the cost of a `send`
                changes, and which trade is right depends on the workload.
                  thread  one OS thread per actor (the default under
                          stackful). Real parallelism; a send crosses a
                          thread boundary.
                  single  every actor a coroutine on main's thread. No
                          atomics, no cross-core handoff, one core.
                  batch   thread-per-actor with sends staged and handed
                          over in groups. Faster under load; a message
                          arrives when its batch flushes, not when sent.
                  pool    N worker threads (--workers:N, one per core)
                          run the actors in turns; one whose handlers can
                          pause is pinned to a worker. The default: every
                          backend, under stackless, for programs (#222).
                With --c `single` is the default: a thread per actor needs
                clang or gcc, which build more slowly than tcc. With --lib
                it is the only one: the actors run on the library's own
                thread, and one thread runs Tuck code at a time.
                See compiler/actor_mode.nim for the full trade.
  TUCK_CC=NAME  the C compiler, on the Nim and C backends. `ftlc` (FTLC,
                https://rysana.com/ftlc) is for development builds only; what
                it cannot build (a linked library, a statement that waits
                on a stack of its own) the usual compiler does, with a note.
  --concurrency:MODE (compile/build) how a task pauses (#216). The same
                pauses, the same order, the same results in both modes.
                  stackless  (default) a pausing fn becomes a FRAME plus
                             STAGES (the code between pauses); no stack per
                             task. A statement that waits (I/O, a timer,
                             `on select`, a send) borrows a pooled helper
                             stack while it waits. Under --actors:single,
                             an actor whose handlers wait only on mailboxes
                             runs as a frame.
                  stackful   a minicoro coroutine per task, own stack. For
                             debugging: a debugger shows a task's real call
                             stack, where a stage's ends at the driver.
                TUCK_CONCURRENCY sets the default for every build.
  --frames:POLICY (compile/build, stackless) where frames live (#219).
                  heap    (default) a frame embeds in its caller, its
                          awaiter or main's stack where it can; a spawned
                          task, a call cycle, and a wait's helper stack
                          use the heap.
                  static  ALL of them embedded, or the build fails naming
                          each that is not. For targets with no heap.
                See docs/stackless-concurrency.md.
  --board:NAME  (build) bare metal: a Cortex-M ELF for boards/NAME/ (Nim
                backend). Compiles the board's startup and console, links
                picolibc (boards/picolibc/build.sh, once) and the board's
                linker script, and implies the metal profile: stackless,
                --actors:single, --debug-lines. `tuck sim` runs it under
                QEMU. Boards: lm3s6965evb, stm32vldiscovery.
  --freestanding  the metal profile without a board, for a build that
                passes its own cross flags with --nim:.
  --batch-count:N     (--actors:batch) flush after N staged sends
  --batch-timeout:MS  (--actors:batch) ...or MS after the first, whichever
                comes first. Both 0 is refused: nothing would ever flush.

  Functions over either budget are REPORTED worst-first, and only fail the
  build under --release."""
  quit(code)

proc isFreestandingBuild(opts: seq[string]): bool =
  ## A bare-metal build: `-d:freestanding` passed through to Nim (what
  ## qemu-run.sh does), or a bare `--freestanding`. It used to be
  ## "any argument containing the word", so `-o:build/freestanding-test` on a
  ## hosted build silently dropped the async runtime and the exit status.
  for o in opts:
    if o == "--freestanding" or o.startsWith("--board:") or
       o in ["--target:linux-kmod", "--target:windows-kmd"]: return true
    if o.startsWith("--nim:") and o.contains("-d:freestanding"): return true
  false

var machineOutput = false   ## stdout is one JSON (or SARIF) document: other text goes to stderr
var jsonOutput = false      ## ...and it is JSON: a check that fails prints what it found
var found: CheckReport      ## what this run's check has found so far

proc complain(severity, text: string) =
  ## One diagnostic, `path:line:col: message`: printed, and kept for the JSON.
  stderr.writeLine text
  found.add diagnosticOf(severity, text)

proc foundJson(): string =
  found.maxComplexity = sizeBudget.maxComplexity
  found.maxFnLines = sizeBudget.maxLines
  found.toJson

proc quitFailed() {.noreturn.} =
  ## Stop on an error already printed.
  if jsonOutput: stdout.write foundJson()
  quit(1)

proc die(msg: string) =
  ## Prints `msg` to stderr and exits 1. The driver's one way to stop on a
  ## user-facing error.
  complain("error", msg)
  quitFailed()

proc say(line: string) =
  ## A line of a report that comes with the output asked for, never inside it.
  if machineOutput: stderr.writeLine line else: echo line

proc ensureMinicoro(): string =
  ## compiler/tuckrt/minicoro.a, the coroutine engine the Odin and D runtimes
  ## link, built from the vendored header when it is missing.
  ##
  ## It is a build product, so git does not track it — and nothing built it:
  ## a fresh clone had none, and every Odin and D program with a task or an
  ## actor failed to link (`undefined reference to mco_create`). CI found it,
  ## on its first full run. Built with the defines the Nim backend's own copy
  ## uses (compiler/tuck_coro.nim: the VMEM stack allocator), beside its
  ## final path under a name of its own and then moved into place, so two
  ## compiles racing to build it never link half an archive.
  ##
  ## It also carries the pages of a guarded buffer (tuckrt_c/tuck_region.c,
  ## compiler/extern_bufs.nim), so the runtime keeps one C archive. An archive
  ## older than that file is built again.
  result = getAppDir() / "compiler" / "tuckrt" / "minicoro.a"
  let region = getAppDir() / "compiler" / "tuckrt_c" / "tuck_region.c"
  if fileExists(result) and fileNewer(result, region): return
  let vendor = getAppDir() / "compiler" / "vendor" / "minicoro"
  let work = result.parentDir / ("minicoro-build-" & $getCurrentProcessId())
  createDir(work)
  writeFile(work / "minicoro.c", "#define MCO_USE_VMEM_ALLOCATOR\n" &
            "#define MINICORO_IMPL\n#include \"minicoro.h\"\n")
  let obj = work / "minicoro.o"
  let regionObj = work / "tuck_region.o"
  if execShellCmd("cc -O2 -fPIC -c -I" & quoteShell(vendor) & " " &
                  quoteShell(work / "minicoro.c") & " -o " & quoteShell(obj)) != 0 or
     execShellCmd("cc -O2 -fPIC -std=c11 -c " & quoteShell(region) & " -o " &
                  quoteShell(regionObj)) != 0 or
     execShellCmd("ar rcs " & quoteShell(work / "minicoro.a") & " " &
                  quoteShell(obj) & " " & quoteShell(regionObj)) != 0:
    die("tuck: could not build the coroutine runtime from " & vendor)
  moveFile(work / "minicoro.a", result)
  removeDir(work)

proc buildGate(android: AndroidAbi, dest: string) =
  ## The library lock (compiler/tuckrt_c/tuck_gate.c) as the object an Odin or D
  ## library with tasks or actors links. Nim and C compile it themselves.
  let cc = if android != aaNone: quoteShell(ndkClang(androidNdk(), android)) else: "cc"
  let src = getAppDir() / "compiler" / "tuckrt_c" / "tuck_gate.c"
  if execShellCmd(cc & " -O2 -fPIC -c " & quoteShell(src) & " -o " & quoteShell(dest)) != 0:
    die("tuck: could not build the library runtime from " & src)

proc dieSyntax(err: ref SyntaxError) {.noreturn.} =
  ## Print a front-end rejection the way the lexer and parser used to print it
  ## themselves, before they were changed to raise. The FORMAT is unchanged —
  ## what moved is who decides to exit. The error names its own stage, so a
  ## lexical error stays labelled one even when `tuck parse` is what surfaced
  ## it.
  let tag = if err.code.len > 0: err.stage & " " & err.code else: err.stage
  stderr.writeLine "\n[" & tag & "] at line " & $err.line & ", column " &
                   $err.col & ":"
  stderr.writeLine "  " & err.msg
  if err.context.len > 0:
    stderr.writeLine ""
    stderr.writeLine "    " & err.context
    stderr.writeLine "    " & repeat(' ', max(err.col - 1, 0)) & "^"
  # The code's own explanation, looked up by the string the error carries.
  if err.code.len > 0:
    stderr.writeLine ""
    stderr.writeLine "  " & explainCode(err.code)
  stderr.writeLine ""
  var d = Diagnostic(severity: "error", code: err.code, message: err.msg,
                     line: err.line, col: err.col)
  let named = diagnosticOf("error", err.msg)   # `path.tuck: what is wrong`
  d.path = named.path
  d.message = named.message
  found.add d
  quitFailed()

proc droidNewVerb() =
  if paramCount() < 3: die("tuck droid new: name the project's folder, tuck droid new DIR")
  let dir = paramStr(3)
  var module = moduleFromDir(dir)
  var pkg = ""
  var backend = ""
  for i in 4 .. paramCount():
    let a = paramStr(i)
    if a.startsWith("--module:"): module = a["--module:".len .. ^1]
    elif a.startsWith("--package:"): pkg = a["--package:".len .. ^1]
    elif a in ["--odin", "--dlang", "--c"]: backend = a
    else: die("tuck droid new: unexpected argument: " & a)
  if not validModule(module):
    die("tuck droid new: `" & module & "` is not a module name (a-z, 0-9, _): pass --module:NAME")
  if pkg == "": pkg = "com.example." & module
  if not validPackage(pkg): die("tuck droid new: `" & pkg & "` is not an application id")
  let data = envelopeData(dir.absolutePath.lastPathPart, module, pkg, getAppFilename(),
                          backend)
  try:
    for f in droidNew(getAppDir() / "platforms" / "android" / "envelope", dir, data):
      echo "wrote ", f
  except DroidError as e: die("tuck droid new: " & e.msg)
  echo "next: cd " & dir & " && tuck droid " & module & ".tuck --run"
  quit(0)

proc droidBuildOf(source: string, opts: seq[string]): DroidBuild =
  result = DroidBuild(root: droidRoot(source), module: source.splitFile.name,
                      tuckExe: getAppFilename())
  result.source = result.root / source.extractFilename
  for a in opts:
    if a.startsWith("--abi:"):
      let abi = androidTargetOf(@["--target:android-" & a["--abi:".len .. ^1]])
      if abi == aaNone: die("tuck droid: unknown " & a & " (arm64, x86_64)")
      result.abis.add abi
    elif a.startsWith("--root:"): result.extra.add a
    elif a in ["--odin", "--dlang", "--c"]: result.backend = a
    elif a notin ["--prepare", "--run"]: die("tuck droid: unexpected argument: " & a)
  if result.abis.len == 0: result.abis = @[aaArm64, aaX86_64]

proc droidVerb() =
  ## `tuck droid new DIR` | `tuck droid app.tuck [--prepare] [--run]`.
  if paramCount() < 2: die("tuck droid: new DIR, app.tuck, or doctor (tuck help droid)")
  if paramStr(2) == "new": droidNewVerb()
  let source = paramStr(2)
  if not fileExists(source): die("tuck droid: no such file: " & source)
  var opts: seq[string]
  for i in 3 .. paramCount(): opts.add paramStr(i)
  try:
    let b = droidBuildOf(source, opts)
    if not validModule(b.module):
      die("tuck droid: `" & b.module & "` is not a module name (a-z, 0-9, _)")
    b.prepare()
    if "--prepare" notin opts:
      let apk = b.assemble()
      echo apk
      if "--run" in opts: b.runApk(apk)
  except DroidError as e: die("tuck droid: " & e.msg)
  quit(0)

proc h2tuckVerb(path: string, opts: seq[string]) =
  ## `tuck h2tuck file.h`: the header's report (--json) or its Tuck module.
  var o = H2Options(header: absolutePath(path))
  var outFile = ""
  for a in opts:
    if a.startsWith("-o:"): outFile = a[3 .. ^1]
    elif a.startsWith("--lib:"): o.lib = a["--lib:".len .. ^1]
    elif a.startsWith("--header:"): o.headerSpelling = a["--header:".len .. ^1]
    elif a.startsWith("-I:"): o.clangArgs.add "-I" & a[3 .. ^1]
    elif a.startsWith("--clang:"): o.clangArgs.add a["--clang:".len .. ^1]
    elif a == "--pure": o.pure = true
  var text = ""
  try:
    let report = h2report(clangAst(o), o)
    text = if "--json" in opts: pretty(report) & "\n"
           else: tuckText(report, o, getAppDir() / "templates" / "tuck-extern",
                          proc (tpl: string, data: JsonNode): string =
                            renderMustache(tpl, data, esc = noEscape))
  except H2Error as err:
    die("tuck h2tuck: " & err.msg)
  if outFile == "": stdout.write text
  else:
    writeFile(outFile, text)
    echo "wrote ", outFile

proc manifestVerb(what, manifest: string, opts: seq[string]): bool =
  ## `--manifest | --write:PATH | --check:PATH`: the `what` manifest printed,
  ## written, or compared (exit 1 on a change). False when none was asked for.
  var writeTo, checkAgainst = ""
  for o in opts:
    if o.startsWith("--write:"): writeTo = o["--write:".len .. ^1]
    elif o.startsWith("--check:"): checkAgainst = o["--check:".len .. ^1]
  if writeTo == "" and checkAgainst == "" and "--manifest" notin opts: return false
  if "--manifest" in opts: stdout.write manifest
  if writeTo != "":
    writeFile(writeTo, manifest)
    echo "wrote ", writeTo
  if checkAgainst != "":
    if not fileExists(checkAgainst):
      die("tuck: no " & what & " manifest at " & checkAgainst & " (write one with --write:PATH)")
    let changes = manifestChanges(readFile(checkAgainst), manifest)
    if changes.len > 0:
      echo what, " manifest changed (", changes.len, " line(s)) against ", checkAgainst, ":"
      for c in changes: echo "  ", c
      quit(1)
    echo what, " manifest unchanged"
  true

proc dieSemanticError(path: string, err: ref SemanticError) {.noreturn.} =
  ## typecheckProgram's own errors already carry file:line:col in `err.msg`
  ## (they name a `.tuck:` file); effect errors from verifyModuleEffects do
  ## not, so those get the CALLING file's path prefixed here instead.
  if ".tuck:" in err.msg: die(err.msg)
  else: die(path & ":" & $err.line & ":" & $err.col & ": " & err.msg)

proc pickFastCC(): string =
  ## Pick the quickest C backend available that can build the runtime.
  ## Returns the extra `nim c` flags: clang when installed, and always
  ## `--threads:on`.
  # THE SCHEDULER is single-threaded and cooperative, and stays that way: tasks
  # and actors are coroutines, one resume per tick, no preemption (spec §9.4).
  # But a BLOCKING extern (readLine, readFile) cannot be made to yield — a
  # regular file is always "ready" to epoll, so the reactor structurally cannot
  # await it. Those run on the runtime's blocking thread and signal completion
  # through a pipe the reactor already watches (tuck_async.tuckSubmitBlocking),
  # which needs --threads:on.
  #
  # That rules tcc out: it lacks the atomic builtins Nim's threaded runtime
  # needs, and fails with "undeclared identifier: 'atomicStoreN'". tcc built
  # this ~0.2s faster per program; a `readLine` that stops every timer and
  # actor in the process until the user hits enter is the thing being bought.
  if findExe("clang") != "" and getEnv("TUCK_CC") != "gcc": " --cc:clang --threads:on "
  else: " --threads:on "

proc devBuild(opts: seq[string]): bool =
  ## Is this a build for FTLC: asked for, a development build, for this machine?
  if not ftlcAsked() or isFreestandingBuild(opts): return false
  for o in opts:
    if o in ["--release", "--debug", "--debug-lines", "--lib"] or o.startsWith("--board:") or
       o.startsWith("--target:"): return false
  if ftlcExe() == "": die("tuck: TUCK_CC=" & getEnv("TUCK_CC") & ": there is no such program on PATH")
  true

proc dmdFastLinker(): string =
  ## LLD where it is installed: with the system's linker, a quarter of a default
  ## D build is linking. (Nim and Odin gain 2% from it, so they keep theirs.)
  if hostOS == "linux" and findExe("ld.lld") != "": " -Xcc=-fuse-ld=lld" else: ""

proc dCompiler(fastCode: bool): string =
  ## The D compiler. For fast code ldmd2 (LDC, LLVM's optimiser), and for a fast
  ## build dmd, which takes half the time; the other when it is not there.
  ## TUCK_DC names one. ldmd2 takes dmd's command line, so the flags are one set.
  let wanted = getEnv("TUCK_DC")
  if wanted != "": return findExe(wanted)
  let order = if fastCode: ["ldmd2", "dmd"] else: ["dmd", "ldmd2"]
  for name in order:
    if result == "": result = findExe(name)

proc reportBuild(binPath: string, buildMs: float): string =
  ## Every backend reports the same two numbers after a successful build, so
  ## `--nim` vs `--odin` is a fair comparison rather than a vibe.
  ## Formats as `(<ms> ms, <size>)`; the size is `?` when the binary cannot
  ## be stat'ed.
  var sizeStr = "?"
  try:
    let bytes = getFileSize(binPath)
    sizeStr = if bytes >= 1024 * 1024:
                formatFloat(bytes.float / (1024 * 1024), ffDecimal, 1) & " MB"
              else:
                formatFloat(bytes.float / 1024, ffDecimal, 1) & " KB"
  except OSError, IOError:
    discard
  "(" & formatFloat(buildMs, ffDecimal, 0) & " ms, " & sizeStr & ")"

proc lexOrDie(source: string): seq[Token] =
  ## `tuck lex` — the tokens, or the diagnostic and exit.
  try: lexSource(source)
  except SyntaxError as err: dieSyntax(err)

proc parseOrDie(source: string): Module =
  ## `tuck parse` — the AST, or the diagnostic and exit.
  try: parseSource(source)
  except SyntaxError as err: dieSyntax(err)

# check stage over the whole import closure; returns the loaded program
# (dep-first, entry module last) so compile can continue with it.
# needBodies=false (check): unchanged imports resolve from the signature
# index — no AST load at all. needBodies=true (compile): full ASTs.
proc loadOrDie(path: string, needBodies: bool):
    (seq[LoadedModule], Table[string, IndexEntry]) =
  ## Load the program and its import closure. Without bodies the signature
  ## index answers for the imports, which is what makes `check` cheap.
  var sigOnly = initTable[string, IndexEntry]()
  let t0 = vBegin(psLoad)
  defer: vEnd(psLoad, t0)
  try:
    if needBodies: result = (loadProgram(path), sigOnly)
    else: result = loadProgramIndexed(path)
    # `state_owner` follows a state into the fns of every module, so `check`
    # reads the bodies the index left out, or it would accept what `build`
    # refuses. So does `arm_subject`, into what an arm calls.
    if result[1].len > 0 and result[0].anyIt(it.m.hasStates or it.m.matchesPlace):
      result = (loadProgram(path), sigOnly)
  except ModuleError as err:
    die(path & ": " & err.msg)
  except SyntaxError as err:
    # A malformed source anywhere in the import closure. The stage that found
    # it does not know which FILE it was reading; modules.nim does, and says so
    # by prefixing the path onto the message before re-raising.
    dieSyntax(err)
  # No per-module timing here: loadProgram(Indexed) loads the whole import
  # closure in one call, with no per-module hook to time individually — the
  # sub-step is just naming what came back.
  for lm in result[0]: vSubNote("loaded " & lm.name)

type
  Exported = object
    ## What one module's own top-level fns declare, by bare name: the facts
    ## an importer's effect check needs about a callee it cannot read.
    effects: Table[string, seq[EffectMarker]]
    resources: Table[string, seq[string]]
    pending: HashSet[string]

  ImportedView = object
    ## The same facts as ONE importing module sees them: qualified for each
    ## module it imports, bare where the checker gave that import the name.
    effects: Table[string, seq[EffectMarker]]
    resources: Table[string, seq[string]]
    pending: HashSet[string]

proc exportedOf(m: Module): Exported =
  ## From source. An `extern:` block's fns are the effects that matter most
  ## (`printLine` is `[io]` there and nowhere else); a `pending:` stub's
  ## markers propagate as capabilities, but a RESTRICTED caller ignores them:
  ## an unwritten body is not a claim either way.
  for d in m.decls:
    if d == nil: continue
    if d.kind in {dkExtern, dkPending}:
      for mem in d.mixinMembers:
        if mem == nil or mem.kind != dkFn: continue
        result.effects[mem.name] = mem.fnEffects
        if mem.fnResourceKinds.len > 0: result.resources[mem.name] = mem.fnResourceKinds
        if d.kind == dkPending: result.pending.incl mem.name
    elif d.kind == dkFn:
      result.effects[d.name] = d.fnEffects
      if d.fnResourceKinds.len > 0: result.resources[d.name] = d.fnResourceKinds

proc exportedOf(entry: IndexEntry): Exported =
  ## From the cached signature index, for a module not loaded from source.
  for si in entry.sigs:
    if "::" in si.name: continue
    result.effects[si.name] = si.effects
    if si.resources.len > 0: result.resources[si.name] = si.resources

proc programExports(loaded: seq[LoadedModule],
                    sigOnly: Table[string, IndexEntry]): Table[string, Exported] =
  for modName, entry in sigOnly: result[modName] = exportedOf(entry)
  for lm in loaded: result[lm.name] = exportedOf(lm.m)

proc importedView(lm: LoadedModule, exports: Table[string, Exported]): ImportedView =
  ## What `lm`'s imports declare, keyed as `lm` may name them. SCOPED: only
  ## the modules `lm` imports, each fn under `mod::fn`, and under its bare
  ## name only where the checker gave that import the name
  ## (`typecheck.moduleScopes`). It was one table for the whole program,
  ## keyed by bare name, so whichever module declared a name last answered
  ## for every caller: a `[no_alloc]` fn checked against some other module's
  ## `work` (audit E2/M4).
  let scope = moduleScopes.getOrDefault(lm.name)
  for imp in scope.imports:
    if imp notin exports: continue
    let ex = exports[imp]
    for name, effects in ex.effects:
      let bare = scope.bareOwner.getOrDefault(name) == imp
      result.effects[imp & "::" & name] = effects
      if bare: result.effects[name] = effects
      if name in ex.resources:
        result.resources[imp & "::" & name] = ex.resources[name]
        if bare: result.resources[name] = ex.resources[name]
      if name in ex.pending:
        result.pending.incl imp & "::" & name
        if bare: result.pending.incl name
  # its own `pending:` stubs, which it names bare
  for name in exports.getOrDefault(lm.name).pending: result.pending.incl name

proc declaredResourceKinds(loaded: seq[LoadedModule]): seq[string] =
  ## Every resource kind the PROGRAM declares. Whole-program because §7.4's
  ## kinds are, and gathered here rather than inside the effect pass because
  ## that pass runs once per module and this answer is the same for all of
  ## them.
  for lm in loaded:
    for d in lm.m.decls:
      if d == nil or d.kind != dkResources: continue
      for k in d.resKinds:
        if k.name notin result: result.add(k.name)

proc typecheckOnly(path: string, loaded: var seq[LoadedModule],
                   sigOnly: Table[string, IndexEntry]): seq[string] =
  ## Just the typecheck half of the check pipeline. checkOrDie calls this
  ## once and continues with effects; `tuck dump --stage=typecheck` calls it
  ## and stops, which is the seam that split it out — before this, typecheck
  ## and verify-effects shared one proc with no return point between them.
  var mods: seq[tuple[name, path: string, m: Module]]
  for lm in loaded: mods.add((lm.name, lm.path, lm.m))
  var preSigs = initTable[string, seq[SigInfo]]()
  for name, e in sigOnly: preSigs[name] = e.sigs
  let t0 = vBegin(psTypecheck)
  defer: vEnd(psTypecheck, t0)
  try:
    # Whole-program in one call (a call can name a decl in another module) —
    # no per-module hook to time individually.
    result = typecheckExpanding(mods, preSigs)
    # Expansion of interface-bounded generics adds and drops declarations
    # (iface_generics); `Module` is a value, so hand the lists back.
    for i in 0 ..< loaded.len: loaded[i].m.decls = mods[i].m.decls
    vSubNote($mods.len & " module(s)")
  except SemanticError as err:
    dieSemanticError(path, err)

proc verifyEffectsAssertions(loaded: seq[LoadedModule]) =
  ## `--verify-stages` after the effect pass: every async-marked call site must
  ## agree with its resolved callee's `[io]` marker, and the entry point's full
  ## budget went to the entry module's `main` alone.
  var loadedMods: seq[Module]
  for lm in loaded: loadedMods.add(lm.m)
  assertAsyncEffectsConsistent(loadedMods)
  assertMainBudgetOnce(mainBudgetGrants, nameOf(loaded[^1].m.id))

proc checkOrDie(path: string, loaded: var seq[LoadedModule],
                sigOnly: Table[string, IndexEntry],
                verifyStages = false): seq[string] =
  ## Typecheck, then verify effects. Order matters: typecheckProgram resets
  ## the semantic layer, so the effect pass must run AFTER it or its async
  ## call-site marks are wiped before codegen reads them.
  ##
  ## Typecheck may run more than once, and may change `loaded`: a call to
  ## an interface-bounded generic fn is pointed at a clone per object type
  ## and the program checked again (iface_generics). So nothing may read
  ## the semantic layer, or cache a module's decl list, between
  ## typecheckOnly's entry and its return.
  ##
  ## Downstream of this, ONE BACKEND PER PROCESS. The passes `prepare` runs
  ## (copy marks, ownership, twin calls) keep their decisions in tables keyed
  ## by node id, and node ids survive the per-backend deepCopy — a second
  ## backend prepared in the same process would read the first one's
  ## decisions. `backend_prepare.prepare` asserts it runs once.
  result = typecheckOnly(path, loaded, sigOnly)
  # The slabs the checker made for arenas (one per element type) join their
  # arena's module now, before anything that walks declarations: liveness,
  # ownership, mangling and the emitters all find them as declared slabs.
  for lm in loaded.mitems:
    placeArenaSlabs(lm.m)
    callBareNames(semLayer, lm.m)
  # Last-use facts, whole-program and ONCE. After typecheck because that
  # resets the semantic layer (same constraint the effect pass below has);
  # before the per-backend deepCopies because the answer is about the
  # PROGRAM, not about which language it is being emitted into.
  for lm in loaded: markLivenessSsa(semLayer, lm.m)
  if verifyStages:
    var checkedMods: seq[Module]
    for lm in loaded: checkedMods.add(lm.m)
    assertTreeIds("typecheck", checkedMods)
    assertTypeEdges(semLayer, checkedMods)
    assertCallEdges(semLayer, checkedMods)
    assertNoMissingTypes(checkedMods)
    assertSsaWellFormed(semLayer, checkedMods)
  let exports = programExports(loaded, sigOnly)
  let programKinds = declaredResourceKinds(loaded)
  var groups = initTable[string, Table[string, Demands]]()
  for lm in loaded:
    for name, reqs in groupRequirements(lm.m.decls): groups[name] = reqs
  let t0 = vBegin(psVerifyEffects)
  defer: vEnd(psVerifyEffects, t0)
  mainBudgetGrants.setLen(0)
  try:
    for lm in loaded:
      let ts = epochTime()
      let view = importedView(lm, exports)
      try:
        verifyModuleEffects(lm.m, view.effects, view.resources, programKinds,
                            view.pending, groups,
                            entry = lm.path == loaded[^1].path)
      except SemanticError as err:
        # The error is in THIS module's source: say so. It carried only
        # line:col, and was printed against the entry file's path.
        if ".tuck:" notin err.msg: dieSemanticError(lm.path, err)
        raise
      vSub(lm.name, ts)
    # Who may touch a slab (TK-AC08/09): whole-program, after typecheck
    # because it reads the checker's stamps (slab ops, slab derefs, callee
    # decls), which typecheckProgram resets on entry.
    checkSlabOwnership(loaded)
    markMainSharing(loaded)     # after: the same scan's answers, read by the backends
    # Which cells each fn may change (#281), for the ownership rules.
    noteCellChanges(loaded)
    # No arm reads its variant's fields once its subject may be another's
    # (#284): asks the facts just noted, and who writes `self`.
    # Only an actor writes its own fields (#283): asks who writes `self` too.
    for lm in loaded:
      try:
        checkActorWrites(semLayer, lm.m)
        checkArmSubjects(semLayer, lm.m)
      except SemanticError as err: dieSemanticError(lm.path, err)
    # Which other actors each `waitUntil` predicate reads (#221): the same
    # stamps, the same whole program.
    markWatchedActors(loaded)
    # A handle only ever tested with `.ok` (TK-RS12): the entry module only,
    # as warnings are printed against its path. Reads the checker's types.
    warnUnfinishedHandles(loaded[^1].m, programKinds)
    if verifyStages: verifyEffectsAssertions(loaded)
  except SemanticError as err:
    dieSemanticError(path, err)

proc sizeReport(path: string, loaded: seq[LoadedModule]) =
  ## Print every function over the size budget, worst first — and on a release
  ## build, stop.
  ##
  ## Runs AFTER typecheck and effects: size is a style limit, not a correctness
  ## one, so a file that does not compile reports the real error rather than a
  ## size list for code that was never going to build.
  ##
  ## Only the module being checked, never its imports. A dependency's oversized
  ## fn is its author's build to fix — listing fns you cannot edit is not a
  ## work plan, it is noise you learn to scroll past.
  let offenders = measureModule(loaded[^1].m, sizeBudget)
  for o in offenders:
    found.size.add SizedFn(name: o.name, path: path, line: o.span.line, col: o.span.col,
                           complexity: o.complexity, lines: o.lines,
                           overComplexity: o.overComplexity, overLines: o.overLines)
  if offenders.len == 0: return
  let verb = if sizeIsError: "OVER BUDGET" else: "SIZE"
  say verb & " (" & $offenders.len & " " &
      (if offenders.len == 1: "function" else: "functions") & "):"
  for o in offenders:
    say "  " & path & ":" & $o.span.line & ":" & $o.span.col & ": " &
        describe(o, sizeBudget)
  # A normal build has now SAID it; a release build stops. Same measurement,
  # different moment — see complexity.sizeIsError.
  if sizeIsError:
    die("tuck: " & $offenders.len & " function(s) over the size budget " &
        "(--release requires them under it; raise with --max-complexity:N / " &
        "--max-fn-lines:N, or :0 to disable)")

proc sayWarnings(path: string) =
  ## Every waiting warning, each at its own file and line.
  for w in takeWarnings():
    let file = if w.path == "": path else: w.path
    complain("warning", file & ":" & $w.line & ":" & $w.col & ": " & w.msg)

proc addLoadedPending(result: var seq[string], loaded: seq[LoadedModule]) =
  ## Adds each `pending` entry of the modules loaded from source; entries from
  ## imports are prefixed with their module name, the entry file's are not.
  for lm in loaded:
    for (signature, line) in pendingStubs(lm.m):
      found.pending.add PendingFn(signature: signature, module: lm.name,
                                  path: lm.path, line: line)
    for entry in pendingReport(lm.m):
      if lm.path != loaded[^1].path: result.add(lm.name & "::" & entry)
      else: result.add(entry)

proc addSigOnlyPending(result: var seq[string],
                       sigOnly: Table[string, IndexEntry]) =
  ## Adds each pending signature of the modules known only from the cached
  ## index, as `module::sig`.
  for name, e in sigOnly:
    for si in e.sigs:
      if si.isPending: result.add(name & "::" & sigLine(si))

proc pendingEntries(loaded: seq[LoadedModule],
                    sigOnly: Table[string, IndexEntry]): seq[string] =
  ## Every unimplemented fn across the program, qualified when it lives in an
  ## imported module rather than the one being checked.
  addLoadedPending(result, loaded)
  addSigOnlyPending(result, sigOnly)

proc report(title, noun: string, entries: seq[string]) =
  ## One `TITLE (n noun):` block with its indented entries, or nothing at all.
  if entries.len == 0: return
  say title & " (" & $entries.len & " " & noun & "):"
  for entry in entries: say "  " & entry

proc dumpTree(mods: seq[Module], fmt: string, withSem = false) =
  ## `tuck dump`'s output for a stage past parsing: the tree, and — once
  ## something has actually resolved (typecheck onward) — the semLayer
  ## side-table alongside it, keyed by NodeId.
  ##
  ## `--format:text` was meant to be stdlib `repr()` (zero new code) — it
  ## does not compile here: Nim's effect checker rejects `repr` on this
  ## tree's recursive ref-object shape at the CALL SITE ("can raise an
  ## unlisted exception"), a real Nim limitation, not something a
  ## try/except can catch since the rejection is at compile time. `text`
  ## is the same jsony path as `json`, minus the `pretty()` formatting
  ## pass — still zero new dependency, since jsony is already the one
  ## this file uses.
  var arr = newJArray()
  for m in mods: arr.add(toJson(m))
  var obj = newJObject()
  obj["modules"] = arr
  if withSem: obj["semLayer"] = semLayerJson(mods)
  if fmt == "text": echo obj else: echo pretty(obj)

var reportNarrowing = false
  ## `--report-narrowing`: list every `~` cast after a successful check.

var isrCheckError = false
var kernelBuildTarget = ktNone   ## `--target:` judged after checking (target_rules)
  ## `--isr-check:error`: turn the ISR shared-state inventory into a gate.
  ## `tuck audit FILE --isr` remains the report at every setting. The gate is
  ## opt-in while the corpus is cleaned up; the default is deliberately quiet.

proc gateIsrPreempt(a: IsrAudit, path: string) =
  ## TK-EF13 (bare-metal roadmap 2.5): two handlers whose binds give them
  ## different priorities share state, and the less urgent one's access is
  ## outside `critical:`. Equal priorities, or a protected access, pass.
  for st in a.multiIsr:
    if st.verdict != mvRace: continue
    let x = st.preempted[0]
    var msg = st.state & " is shared by interrupt handlers at different " &
      "priorities ("
    for h in st.handlers: msg.add h.sig & " at " & $h.priority & ", "
    msg.removeSuffix(", ")
    msg.add "), and " & x.fnSig & " touches it outside `critical:` at " &
      path & ":" & $x.span.line & ":" & $x.span.col & ": a more urgent " &
      "handler can preempt it halfway. Fix: wrap it in `critical:`, or bind " &
      "the handlers at one priority."
    var err = newException(SemanticError, withCode(dcEfIsrPreempt, msg))
    err.line = x.span.line
    err.col = x.span.col
    raise err

proc gateIsrShared(prog: seq[LoadedModule]) =
  ## Reject state that an `[irq]`-reachable fn and normal code both touch.
  ## This is TK-EF10. It raises at the FIRST offending access, with both sites
  ## in the message: a developer should never have to hunt for the other half
  ## of a race after being told only where one side is.
  if not isrCheckError: return
  for lm in prog:
    let a = auditShared(semLayer, lm.m)
    gateIsrPreempt(a, lm.path)
    if a.unsafe.len == 0: continue
    for s in a.unsafe:
      let sites = a.access.filterIt(it.state == s)
      var isrIdx = -1
      for i, x in sites:
        if x.isr: isrIdx = i; break
      if isrIdx < 0: continue
      let isrSite = sites[isrIdx]
      var msg = s & " is shared between an interrupt and normal code: "
      for x in sites:
        let ctx = if x.isr: "ISR" else: "normal code"
        msg.add ctx & " " & x.fnSig & " at " & lm.path & ":" &
          $x.span.line & ":" & $x.span.col & "; "
      msg.removeSuffix("; ")
      msg.add(". Fix: make one context the sole writer (an ISR signals a task " &
        "that writes it), or keep both accesses inside one critical section. " &
        "Run `tuck audit " & lm.path & " --isr` for the full inventory.")
      var err = newException(SemanticError, withCode(dcEfIsrShared, msg))
      err.line = isrSite.span.line
      err.col = isrSite.span.col
      raise err

proc narrowingEntries(loaded: seq[LoadedModule]): seq[string] =
  ## One line per narrowing cast the author wrote: where, the two types, and
  ## whether the compiler confirmed the value fits or the author accepted the
  ## risk. Sorted by position so a codebase audit reads top to bottom.
  var sites = takeNarrowSites()
  sites.sort(proc (a, b: NarrowSite): int =
    result = cmp(a.module, b.module)
    if result == 0: result = cmp(a.line, b.line)
    if result == 0: result = cmp(a.col, b.col))
  for s in sites:
    var path = ""
    for lm in loaded:
      if lm.name == s.module: path = lm.path
    found.narrowing.add NarrowCast(path: path, line: s.line, col: s.col,
      frm: s.src, to: s.dst, value: s.value, proven: s.checked)
    result.add(s.module & ":" & $s.line & ":" &
               $s.col & ": " & s.src & " -> " & s.dst &
               (if s.checked: "  [checked: " & s.value & " fits]"
                else: "  [unproven]"))

proc systemModel(prog: seq[LoadedModule]): SysModel =
  ## The program against its `system` declaration (compiler/system_check).
  var mods: seq[ModuleRow]
  for lm in prog: mods.add (lm.name, lm.path, lm.m)
  result = buildModel(semLayer, mods)
  result.checkConnections(mods)
  checkProtocols(semLayer, result)
  checkPins(semLayer, result)
  checkPinModes(semLayer, result)
  checkSessions(semLayer, result)
  checkOwnership(semLayer, result)
  checkShares(semLayer, result, mods)
  checkSupervisors(semLayer, result)

var systemReport = false   ## `tuck system`: it prints the findings itself
var systemSlotFlags = ""   ## the system layer's run-time table sizes, for Nim (RAM on a board)

proc slotFlags(md: SysModel): string =
  ## Size the run-time tables to the program: nothing to pay on an 8 KB board
  ## for a feature it does not use.
  var parts = 0
  for inst in md.sys.instances:
    if md.devOf(inst.name).protocol.len > 0: inc parts
  " -d:tuckPartSlots=" & $max(parts, 1) & " -d:tuckShareSlots=" & $max(md.sys.shares.len, 1)

proc lowerSystemForms(path: string, prog: seq[LoadedModule]) =
  ## A system's shares and `restart x`, before the checker types them:
  ## every use of a share's name becomes the share (system_share), every
  ## restart the block of its actor's field resets (system_super).
  var err = rewriteShares(prog.mapIt(it.m))
  if err == "": err = lowerRestarts(prog.mapIt(it.m))
  if err != "": die(path & ":" & err)

proc systemForm(n: Expr): bool =
  ## A statement that names a part, buffer or share of a declared system.
  n.kind in {exkEnter, exkStateIs, exkHandover} or
    (n.kind == exkCritical and n.criticalLock != "")

proc refuseStraySystemForms(prog: seq[LoadedModule]) =
  ## `enter`, `is`, `lend`, `take` and `lock s:` name a part, buffer or share
  ## of a declared system; with none they name nothing (TK-SY26, an error).
  for lm in prog:
    for body in lm.m.bodies:
      for n in body.nodes:
        if n.systemForm:
          die(lm.path & ":" & $n.span.line & ":1: " & withSeverity(dcSySystemForm, "Error",
              (if n.kind == exkCritical: "lock " & n.criticalLock else: n.toString.splitLines[0]) &
              ", but the program declares no system" &
              (if n.kind == exkStateIs: IsUses else: "")))

proc checkSystemLayer(path: string, prog: seq[LoadedModule]) =
  ## When the program declares a `system`, each disagreement between it and
  ## the code is printed at its own file and line: a warning, or an error
  ## under `system NAME [strict]:` (ruled 2026-11-29, opt-in strictness).
  var mods: seq[ModuleRow]
  for lm in prog: mods.add (lm.name, lm.path, lm.m)
  if systemReport: return
  if not hasSystem(mods):
    refuseStraySystemForms(prog)
    return
  let md = systemModel(prog)
  numberParts(md, mods)                      # the shadow's slots, for the backends
  systemSlotFlags = slotFlags(md)
  for id, c in lockCeilings(md, mods):       # each lock's BASEPRI, as critical:'s
    semLayer.criticalCeilings[id] = c
  var errors, hardware = 0
  for f in md.found:
    if f.side == "budget": continue
    # Hardware is strict whatever the system says: a register, a pin or an
    # interrupt line that two parts both drive, or that the wiring does not
    # match, is a fault on the board, not a drift in a picture.
    let hw = f.code in AlwaysErrors
    let severity = if md.sys.strict or hw: "Error" else: "Warning"
    complain(severity.toLowerAscii,
             f.file & ":" & $f.line & ":1: " & withSeverity(f.code, severity, f.msg))
    if hw: inc hardware
    elif md.sys.strict: inc errors
  if hardware > 0:
    die("tuck: " & $hardware & " disagreement(s) with system " & md.sys.name &
        " that are always errors (the board, the declared connections and the system forms)")
  if errors > 0:
    die("tuck: " & $errors & " disagreement(s) with system " & md.sys.name & " [strict]")

proc checkLeaseRules(prog: seq[LoadedModule]) =
  ## Leases (TK-SY16) are the language's, not the system declaration's: a
  ## buffer lent to hardware is checked in every program, as errors.
  let leases = checkLeases(semLayer, prog.mapIt((it.path, it.m)))
  for f in leases: complain("error", renderLease(f))
  if leases.len > 0: die("tuck: " & $leases.len & " lease error(s)")

var probesAsked: seq[ProbeSpec]   ## `--track`, `--pause-on`, `--assert`

proc has(opts: seq[string], prefix: string): bool = opts.anyIt(it.startsWith(prefix))

proc refuseDebug(opts: seq[string], asked: string) =
  ## Dies where a debugger would have nothing right to show.
  if "--release" in opts: die("tuck: " & asked & ": not with --release, which moves and drops code")
  if "--odin" in opts or "--dlang" in opts:
    die("tuck: " & asked & ": for the Nim and C backends; the others name no Tuck lines")
  if probesAsked.len > 0 and "--c" in opts:
    die("tuck: --track, --pause-on and --assert: for the Nim backend only")
  if opts.has("--board:") or "--freestanding" in opts or kernelTargetOf(opts) != ktNone:
    die("tuck: " & asked & ": not on a board or in a kernel, which name Tuck lines already (tools/metal/gdb-run.sh)")

proc debugOpts(opts: seq[string]): seq[string] =
  ## `--debug`, and the probes that imply it: the flags it stands for.
  probesAsked = probeSpecs(opts)
  if probesAsked.len == 0 and "--debug" notin opts: return
  opts.refuseDebug(if "--debug" in opts: "--debug" else: "--track, --pause-on and --assert")
  result.add "--debug"
  result.add "--debug-lines"
  if not opts.has("-O:"): result.add "-O:none"
  # A task is then a real call stack with its own locals, not stages.
  if "--c" notin opts and not opts.has("--concurrency:"):
    result.add "--concurrency:stackful"

proc writeProbes(prog: var seq[LoadedModule]) =
  try: insertProbes(prog, probesAsked)
  except ProbeError as err: die(err.msg)

proc refreshIndex(path: string, prog: seq[LoadedModule], mocked: int) =
  ## The signature index for future checks, unless externs were stubbed or
  ## probes written: that is not the program the index describes.
  if mocked == 0 and typesMerged == 0 and probesAsked.len == 0:
    updateIndex(parentDir(absolutePath(path)), prog, moduleSigs)

proc checkProgram(path: string, needBodies = false,
                  verifyStages = false): seq[LoadedModule] =
  ## The whole front end for one entry file: load the import closure, inject
  ## imported types, resolve declaration refs, typecheck and effect-check, and
  ## (with `verifyStages`) assert the tree between stages. Dies on any error.
  var sigOnly: Table[string, IndexEntry]
  (result, sigOnly) = loadOrDie(path, needBodies)
  let mocked = stubMockedExterns(result)   # `--mock`'s second pass (#70)
  for lm in result.mitems: resolveWhenBlocks(lm.m, buildTarget)  # spec §8.3
  writeProbes(result)
  # `import m {old -> new}`: before anything resolves a name, so every later
  # stage sees only `m::old`.
  try:
    applyImportRenames(result)
  except RenameError as err:
    die(err.msg)
  block:
    let t0 = vBegin(psInjectTypes)
    # A type name two modules declare: each its own (`cli::Entry`), and a bare
    # name two imports provide is refused (A88). Before injection, which
    # copies types by name.
    try:
      qualifyCollidingTypes(result)
    except RenameError as err:
      die(err.msg)
    except SemanticError as err:
      dieSemanticError(path, err)
    hoistSatisfierData(result)   # a satisfier the interface's module cannot see (A27)
    injectImportedTypes(result)  # imported types are visible unqualified
    makeResourceCells(result)    # each resource kind's slab and closing fns
    composeImportedMixins(result)  # `+ Mixin` from another module (A29)
    # Whole-program, cross-module (a type's visibility depends on OTHER
    # modules' imports) — no per-module hook to time individually.
    vSubNote($result.len & " module(s)")
    vEnd(psInjectTypes, t0)
  block:
    let t0 = vBegin(psResolveDeclRefs)
    try:
      resolveDeclRefs(result)
      for lm in result:
        inModule(lm.path): checkNameFolding(lm.m)   # M17: one name to Nim
      checkModuleFolding(result)
      checkImportFolding(result)                 # #253: names two imports bring in
      checkGeneratedNames(result)                # M23: `<Pool>Handle` and kin
    except SemanticError as err:
      dieSemanticError(path, err)
    vSubNote($result.len & " module(s)")
    vEnd(psResolveDeclRefs, t0)
  lowerSystemForms(path, result)
  if verifyStages:
    var loadedMods: seq[Module]
    for lm in result: loadedMods.add lm.m
    assertTreeIds("load", loadedMods)
  let shortcuts = checkOrDie(path, result, sigOnly, verifyStages)
  # After the last check, which resets the side table: each `critical:`
  # block's priority ceiling, for the Nim emitter (bare-metal roadmap 2.4).
  semLayer.criticalCeilings = criticalCeilings(semLayer, result[result.high].m)
  checkSystemLayer(path, result)
  checkLeaseRules(result)
  try:
    checkTaken(semLayer, result.mapIt((it.path, it.m)))
    checkStateOwners(semLayer, result.mapIt((it.path, it.m)))
    gateIsrShared(result)
    checkTarget(semLayer, result.mapIt((it.path, it.m)))
  except SemanticError as err:
    dieSemanticError(path, err)
  # Non-fatal diagnostics, printed at the offending line exactly as an error
  # is — same file:line:col prefix — but the build carries on. Drained AFTER
  # checkOrDie so a program that fails to check reports its error and nothing
  # else; a warning beside a rejection is noise.
  sayWarnings(path)
  refreshIndex(path, result, mocked)
  found.shortcuts = shortcuts
  found.policy = semLayer.policyNotes
  report("PENDING", "unimplemented", pendingEntries(result, sigOnly))
  report("SHORTCUTS", "routed to the global error handler", shortcuts)
  # A partial library's own continue/exit block, inert because another
  # module is the program (ruling 2026-11-22): said, never hidden.
  report("POLICY", "inert library policy", semLayer.policyNotes)
  let casts = narrowingEntries(result)
  if reportNarrowing: report("NARROWING", "casts", casts)
  sizeReport(path, result)

const
  JsonVerbs = ["check", "ch", "test", "effects", "ef", "protocol", "mock", "system",
               "frames", "audit", "timing", "sim"]
  SarifVerbs = ["audit", "timing", "sim"]

proc setOutputFormat(cmd: string, opts: seq[string]) =
  ## `--format:json | sarif | text`: refused where the verb has no such form,
  ## so a script never takes the text for the format it asked for.
  if "--json" in opts: machineOutput = true   # `iface`, `gen`
  for o in opts:
    if not o.startsWith("--format:"): continue
    let ok = case o
      of "--format:json": cmd in JsonVerbs or cmd in ["dump", "d"]
      of "--format:sarif": cmd in SarifVerbs and "--events" notin opts
      else: o == "--format:text"
    if not ok: die("tuck " & cmd & ": no " & o)
    if cmd in ["dump", "d"]: return   # JSON already, with its own errors
    jsonOutput = o == "--format:json"
    machineOutput = o != "--format:text"

proc explainAll(asJson: bool) =
  ## `tuck explain all`: every code with its explanation.
  var codes = newJArray()
  for dc in DiagCode:
    if dc == dcNone: continue
    if asJson:
      codes.add %*{"code": $dc, "category": categoryName(dc),
                   "severity": severityOf(dc), "explanation": explanationOf(dc)}
    else: echo $dc, "  ", categoryName(dc), " ", severityOf(dc), "\n  ", explanationOf(dc)
  if asJson: echo pretty(codes)
  quit(0)

proc propertyFailureLine(display, detail: string): string =
  display & "    # " & detail

type PropertyOpts = object
  cases: int
  seed: int64
  skip: HashSet[string]
  outFile: string
  buildDir: string       ## where the harness is built; "" for beside the source
  append: bool

proc parsePropertyOpts(opts: seq[string]): PropertyOpts =
  result = PropertyOpts(cases: 200, seed: 1, skip: initHashSet[string](),
                        outFile: "property-failures.txt",
                        append: "--append" in opts)
  for o in opts:
    if o.startsWith("--cases:"): result.cases = parseInt(o["--cases:".len .. ^1])
    elif o.startsWith("--seed:"): result.seed = parseInt(o["--seed:".len .. ^1])
    elif o.startsWith("--out:"): result.outFile = o["--out:".len .. ^1]
    elif o.startsWith("-o:"): result.buildDir = absolutePath(o["-o:".len .. ^1])
    elif o.startsWith("--except:"):
      for n in o["--except:".len .. ^1].split(','):
        if n.len > 0: result.skip.incl n

proc failureDetail(output: string): string =
  ## The last non-empty line a failing case printed, mangling removed.
  result = "failed"
  for line in output.splitLines:
    if line.strip.len > 0: result = line.strip.replace("tuckˑtypeˑ", "")

proc runCasesOf(bin: string, cs: seq[Case]): seq[string] =
  ## Run the harness once per case (the case number is the argument COUNT) and
  ## return the distinct failing calls, each with its violation.
  for i, c in cs:
    let run = execCmdEx(bin & " " & "x ".repeat(i + 1))
    if run.exitCode == 0: continue
    let line = propertyFailureLine(c.display, failureDetail(run.output))
    if line notin result: result.add line

type TargetRun = object
  name, returns, path: string
  line, cases: int
  buildError: string       ## the harness did not build; "" otherwise
  failures: seq[string]    ## each failing call, `call    # what broke`

proc printRun(r: TargetRun, outFile: string) =
  if r.buildError != "":
    echo r.name, ": could not build the harness\n", r.buildError
  elif r.failures.len == 0:
    echo r.name, ": ", r.cases, " cases, ", r.returns, " invariant held"
  else:
    echo r.name, ": FAILED ", r.failures.len, " of ", r.cases, " cases"
    for f in r.failures[0 ..< min(3, r.failures.len)]: echo "  ", f
    if r.failures.len > 3:
      echo "  ... and ", r.failures.len - 3, " more (see ", outFile, ")"

proc failed(r: TargetRun): bool = r.buildError != "" or r.failures.len > 0

proc testOneTarget(m: Module, t: Target, base, dir: string,
                   o: PropertyOpts): TargetRun =
  ## Build and run one target's harness.
  result = TargetRun(name: t.name, returns: t.returns, line: t.line, cases: o.cases)
  if o.cases == 0: return   # `--cases:0` lists the targets: nothing to build
  let cs = casesFor(m, t, o.cases, o.seed)
  let harnessName = base & "_props_" & t.name
  let harness = dir / (harnessName & ".tuck")
  # The harness imports the file under test, so its source is always beside it.
  writeFile(harness, harnessFor(base, cs))
  let built = (if o.buildDir == "": dir else: o.buildDir) / harnessName
  defer:
    removeFile(harness)
    removeFile(built)
  let build = execCmdEx(quoteShell(getAppFilename()) & " b " & quoteShell(harness) &
                         " -o:" & quoteShell(built.parentDir) &
                         " --nim")   # `runCasesOf` runs the Nim build's binary
  if build.exitCode != 0: result.buildError = build.output
  else: result.failures = runCasesOf(quoteShell(built), cs)

proc testOneFile(path: string, opts: seq[string], verifyStages: bool) =
  ## `tuck test file.tuck --properties` for ONE file (issue #68): generated
  ## calls of the effect-free fns whose return type carries an invariant. The
  ## harness is built once per target and run once per case, so every failing
  ## input is found, not only the first. Failing calls are written, as Tuck
  ## calls with their literals as generated, to the `--out` file.
  let o = parsePropertyOpts(opts)
  let loaded = checkProgram(path, verifyStages = verifyStages)
  let m = loaded[^1].m
  let targets = targetsOf(m, o.skip)
  if targets.len == 0 and not jsonOutput:
    echo path, ": no property targets (no effect-free fn with generatable " &
         "parameters returns a type with an `invariant:`)"
    return
  let dir = parentDir(absolutePath(path))
  let base = splitFile(path).name
  var report: seq[string]
  var runs: seq[TargetRun]
  for t in targets:
    runs.add testOneTarget(m, t, base, dir, o)
    runs[^1].path = path
    report.add runs[^1].failures
    if not jsonOutput: printRun(runs[^1], o.outFile)
  if jsonOutput: echo pretty(%*{"seed": o.seed, "targets": runs})
  if report.len > 0:
    var f = open(o.outFile, if o.append: fmAppend else: fmWrite)
    f.writeLine "# " & path
    for l in report: f.writeLine l
    f.close()
  if runs.anyIt(it.failed): quit(1)

proc fileReport(file, output: string): JsonNode =
  ## One file's own JSON; what it printed instead, if it stopped without any.
  try: %*{"path": file, "report": parseJson(output)}
  except JsonParsingError: %*{"path": file, "error": output}

proc runPropertyTests(path: string, opts: seq[string], verifyStages: bool) =
  ## One file, or every `.tuck` file under a folder. A folder is scanned file
  ## by file in separate processes, so one that does not check is reported and
  ## the rest still run.
  if not dirExists(path):
    testOneFile(path, opts, verifyStages)
    return
  var files: seq[string]
  for f in walkDirRec(path):
    if f.endsWith(".tuck") and "_props_" notin f: files.add f
  files.sort()
  var outFile = "property-failures.txt"
  for o in opts:
    if o.startsWith("--out:"): outFile = o["--out:".len .. ^1]
  writeFile(outFile, "")
  var bad = 0
  var perFile = newJArray()
  for f in files:
    let r = execCmdEx(quoteShell(getAppFilename()) & " test " & quoteShell(f) &
                      " --properties --append --out:" & quoteShell(outFile) &
                      " " & opts.filterIt(not it.startsWith("--out:")).join(" ") &
                      (if jsonOutput: " 2>/dev/null" else: ""))   # its errors are in the JSON
    if jsonOutput: perFile.add fileReport(f, r.output)
    else: stdout.write r.output
    if r.exitCode != 0: inc bad
  if jsonOutput: echo pretty(%*{"files": perFile, "failed": bad})
  else: echo files.len, " files scanned, ", bad, " with failures"
  if bad > 0: quit(1)

when isMainModule:
  standInForCompiler()   # `nim c` runs tuck as its C compiler (c_lines)
  deepenStack()
  # `help`/`-h`/`--help` take an optional COMMAND, never a file — answered
  # before the paramCount check below, which would otherwise treat a bare
  # `tuck help` (no command) as a missing-argument error instead of a request.
  if paramCount() >= 1 and paramStr(1) in ["help", "-h", "--help"]:
    if paramCount() < 2: usage(0)
    else: printCommandHelp(paramStr(2))
  if paramCount() < 2:
    # A known command with no file (`tuck dump`, `tuck compile`, ...) gets its
    # own focused usage rather than the full banner — it already said what it
    # wants to do, it's just missing the argument to do it with.
    if paramCount() == 1 and
       CommandHelp.hasKey(CommandAliases.getOrDefault(paramStr(1), paramStr(1))):
      printCommandHelp(paramStr(1), code = 2)
    usage()
  let cmd = paramStr(1)
  # `explain` takes a CODE, not a file — answered before the file check below.
  if cmd == "explain" and paramStr(2) == "all":
    explainAll(asJson = paramCount() > 2 and paramStr(3) == "--format:json")
  if cmd == "explain":
    let dc = parseCode(paramStr(2))
    if dc == dcNone:
      die("tuck: no such diagnostic code: " & paramStr(2) &
          " (codes look like TK-TY05)")
    echo $dc, "  ", categoryName(dc), " ", severityOf(dc)
    echo "  ", explanationOf(dc)
    quit(0)
  # `decode-crash` takes an ELF and a record, not a .tuck file. All flag
  # parsing lives here; the decoding rules live in compiler/crash_decode so
  # a test can call the same code through this CLI with host binutils.
  if cmd == "decode-crash":
    if paramCount() < 3: usage()
    var elf = paramStr(2)
    var pcStr = ""
    var rec = FaultRecord()
    var logText = ""
    var fmt = "text"
    var nmExe = ""
    var addrExe = ""
    for i in 3 .. paramCount():
      let a = paramStr(i)
      if a.startsWith("--log:"): logText = readFile(a[6 .. ^1])
      elif a.startsWith("--format:"): fmt = a[9 .. ^1]
      elif a.startsWith("--nm:"): nmExe = a[5 .. ^1]
      elif a.startsWith("--addr2line:"): addrExe = a[12 .. ^1]
      elif a.startsWith("--pc:"): pcStr = a[5 .. ^1]
      elif a.startsWith("--lr:"): rec.lr = hexVal(a[5 .. ^1])
      elif a.startsWith("--cfsr:"): rec.cfsr = hexVal(a[7 .. ^1])
      elif a.startsWith("--hfsr:"): rec.hfsr = hexVal(a[7 .. ^1])
      elif a.startsWith("--bfar:"): rec.bfar = hexVal(a[7 .. ^1])
      elif a.startsWith("--xpsr:"): rec.xpsr = hexVal(a[7 .. ^1])
      elif not a.startsWith("--"):
        if pcStr == "": pcStr = a
        else: die("tuck decode-crash: unexpected extra argument: " & a)
    if logText != "":
      let fl = faultLine(logText)
      if fl != "": rec = parseFaultLine(fl)
      if elf == "-": elf = findElf(logText)
    if pcStr != "": rec.pc = hexVal(pcStr)
    if elf == "" or elf == "-":
      die("tuck decode-crash: no ELF (pass one, or use --log with an ELF= line)")
    let report = decodeFault(elf, rec, nmExe, addrExe)
    case fmt
    of "json": stdout.write renderJson(report)
    of "sarif": stdout.write toSarif(report.toFindings())
    of "text": stdout.write renderText(report)
    else: die("tuck decode-crash: unknown --format:" & fmt)
    quit(0)
  if cmd == "droid" and paramStr(2) == "doctor":
    var scope = scApk
    var json = false
    for i in 3 .. paramCount():
      let a = paramStr(i)
      if a.startsWith("--for:"):
        try: scope = parseScope(a["--for:".len .. ^1])
        except ValueError as e: die("tuck droid doctor: " & e.msg)
      elif a == "--json": json = true
      else: die("tuck droid doctor: unexpected argument: " & a)
    let checks = doctorChecks(scope)
    stdout.write(if json: doctorJson(checks, scope) & "\n" else: doctorText(checks, scope))
    quit(if healthy(checks): 0 else: 1)
  if cmd == "droid":
    droidVerb()
  let path = paramStr(2)
  if not fileExists(path) and not (cmd == "test" and dirExists(path)):
    die("tuck: no such file: " & path)
  let source = if dirExists(path): "" else: readFile(path)
  var opts: seq[string]
  for i in 3 .. paramCount(): opts.add(paramStr(i))
  setOutputFormat(cmd, opts)
  # `tuck.toml`: the project's flags join the command line's, which win. First,
  # so everything below reads one list. A folder's files each find their own
  # (`tuck test DIR` runs one process per file); a C header has no project.
  var projectPath = ""
  if cmd != "h2tuck" and fileExists(path):
    try:
      let project = projectFlags(path, opts)
      projectPath = project.file
      if project.note != "": stderr.writeLine "tuck: " & project.note
      opts.add project.flags
    except ProjectError as e: die(e.msg)
  # `--board:NAME` / `--freestanding`: the bare-metal profile in one flag
  # (docs/bare-metal/ROADMAP.md 0.1). Stackless (a stackful task needs an
  # mmap'd stack), actors on one thread (there are no threads), and Tuck line
  # numbers in DWARF so a fault decodes to the line that caused it.
  var board: BoardConf
  var cObjects: seq[string]   ## the program's own C (`extern [c, lib: "x.c"]`), compiled
  var cProgram: CFile        # --c: what the link line needs beside the file itself
  for o in opts:
    if o.startsWith("--board:"): board = loadBoard(o["--board:".len .. ^1])
  let inKernel = kernelTargetOf(opts) != ktNone
  if board.name != "" or "--freestanding" in opts or inKernel:
    if "--concurrency:stackful" in opts:
      quit("tuck: " & (if inKernel: "a kernel module" else: "bare metal") &
           " is stackless: --concurrency:stackful needs mmap'd stacks", 1)
    # Odin and D build for a board too (bare-metal roadmap Phase 8): their
    # emitters write the board entry and the driver copies the metal runtime.
    target = if board.name != "": aBoard elif inKernel: aKernel else: bareMetal
    # A board build names Tuck lines in its PANICs (`--debug-lines`, which
    # the board profile turns on): Odin and D tag each generated statement.
    debugLineTags = board.name != ""
    opts.add "--concurrency:stackless"
    if not opts.anyIt(it.startsWith("--actors:")): opts.add "--actors:single"
    if board.name != "" and "--debug-lines" notin opts: opts.add "--debug-lines"
  if cmd in ["build", "b", "compile", "c", "check", "ch"]:
    try: opts.add debugOpts(opts)
    except ProbeError as err: die("tuck: " & err.msg)
  let debugging = "--debug" in opts
  # `--root:DIR` sets the import search base explicitly, so imports resolve
  # regardless of cwd or where the binary sits (see modules.resolveImport).
  for o in opts:
    if o.startsWith("--root:"): projectRoot = o[7 .. ^1]
  # `--target:NAME` selects which `when TARGET == "...":` blocks (spec §8.3)
  # compile in; see modules.resolveWhenBlocks. Unset = "" = every such block
  # is dropped (fails closed, not toward guessing a platform). Unrelated to
  # backend selection below — this picks embedded/cross-compile targets, not
  # which compiler backend runs.
  for o in opts:
    if o.startsWith("--target:"): buildTarget = o[9 .. ^1]
  # `--stdlib:NAME` (issue #105): a directory, or the name of one beside the
  # compiler (`stdlib-project`). Its modules shadow `std/` by file name, and
  # `when STDLIB == "NAME":` blocks compile in. Absent = the blessed `std/`.
  for o in opts:
    if o.startsWith("--stdlib:"):
      try: selectStdlib(o[9 .. ^1])
      except ModuleError as e: die("tuck: " & e.msg)
  # A build targets exactly ONE backend: Nim by default, or --odin, or
  # --dlang — mutually exclusive, never additive. Nim used to emit
  # unconditionally regardless of these flags; getting a second backend's
  # output alongside it now costs a second invocation, not a second flag.
  var backend = bkNim
  var backendFlagCount = 0
  for o in opts:
    case o
    of "--nim": backend = bkNim; inc backendFlagCount
    of "--odin": backend = bkOdin; inc backendFlagCount
    of "--dlang": backend = bkDlang; inc backendFlagCount
    of "--c": backend = bkC; inc backendFlagCount
    else: discard
  if backendFlagCount > 1:
    die("tuck: --nim, --odin, --dlang and --c are mutually exclusive — one target per build")
  # Assertions that a tree carries what the next pipeline stage needs
  # (compiler/pipeline.nim). ON BY DEFAULT, for the reason the optimization
  # passes below are: an invariant checked only when asked is an invariant
  # nothing checks. They cost ~2-5 ms on the largest program in the tree,
  # against ~1 s for the backend build. `--verify-stages` is still accepted,
  # and is now a no-op.
  let verifyStages = "--no-verify-stages" notin opts
  # ON by default (ruled 2026-10-14): a host compiler that disagrees with the
  # effect pass exposes a bug in ours. `--no-host-checks` opts out.
  hostChecks = "--no-host-checks" notin opts
  # Optimization passes (compiler/optimize.nim) are ON by default — a pass
  # that only runs when asked for is a pass nothing exercises, and every one
  # here is required to be semantics-preserving.
  #
  # `-O:none` turns them all off, which is the first step when emitted code
  # looks wrong: if `-O:none` changes the answer, the bug is in a pass.
  # `-O:name[,name]` selects an explicit subset. `-O:report` lists every site
  # a pass rewrote. An unknown pass name is fatal rather than ignored: a typo
  # in a build script must not quietly mean something other than it says.
  var optPasses: set[OptPass]
  for p in OptPass:
    if p != opInline: optPasses.incl(p)   # inline is opt-in: -O:inline
  var optReport = false
  var optExplicit = false      # a -O: naming passes REPLACES the default set
  for o in opts:
    if not o.startsWith("-O:"): continue
    var spec = o[3 .. ^1]
    if spec == "report" or spec.startsWith("report,"):
      optReport = true
      spec = (if spec == "report": "" else: spec["report,".len .. ^1])
    elif spec.endsWith(",report"):
      optReport = true
      spec = spec[0 ..< spec.len - ",report".len]
    if spec == "none":
      optPasses = {}
      optExplicit = true
      continue
    if spec == "": continue                      # bare `-O:report`
    let (ps, bad) = parseOptPasses(spec)
    if bad != "":
      var known: seq[string]
      for p in OptPass: known.add($p)
      die("tuck: no such optimization pass: '" & bad & "'\n" &
          "  available: " & known.join(", ") & ", all, none")
    if not optExplicit:
      optPasses = {}                             # drop the defaults first
      optExplicit = true
    optPasses = optPasses + ps
  # `--concurrency:MODE` — how tasks pause (compiler/concurrency.nim).
  # TUCK_CONCURRENCY sets the default, so a whole test suite can be re-run
  # under the other mode without touching any build line (#216); tuck.toml
  # wins over it, and a flag on the command line over both.
  if getEnv("TUCK_CONCURRENCY") != "":
    let (m, ok) = parseConcurrencyMode(getEnv("TUCK_CONCURRENCY"))
    if not ok: die("tuck: TUCK_CONCURRENCY: no such concurrency mode: '" &
                   getEnv("TUCK_CONCURRENCY") & "'\n  available: stackful, stackless")
    concurrencyMode = m
  for o in opts:
    if not o.startsWith("--concurrency:"): continue
    let name = o["--concurrency:".len .. ^1]
    let (m, ok) = parseConcurrencyMode(name)
    if not ok:
      die("tuck: no such concurrency mode: '" & name & "'\n" &
          "  available: stackful, stackless")
    concurrencyMode = m
  # `--frames:static|heap` — where frames may live (#219).
  for o in opts:
    if not o.startsWith("--frames:"): continue
    case o["--frames:".len .. ^1]
    of "static": framesStatic = true
    of "heap": framesStatic = false
    else: die("tuck: no such frame policy: '" & o["--frames:".len .. ^1] &
              "'\n  available: heap (default), static")
  if framesStatic and concurrencyMode != cmStackless:
    die("tuck: --frames:static is about stackless frames; this build is --concurrency:stackful")
  # `--actors:MODE` — how an actor gets its CPU (compiler/actor_mode.nim).
  # Semantics are identical across modes; cost is not, and the trade depends
  # on the workload, so the programmer picks. Validated in the order a typo
  # deserves: the name first, then the knobs, then whether the runtime has
  # that mode yet — so what you typed is judged before what is built.
  for o in opts:
    if not o.startsWith("--actors:"): continue
    let name = o["--actors:".len .. ^1]
    let (m, ok) = parseActorMode(name)
    if not ok:
      die("tuck: no such actor mode: '" & name & "'\n" &
          "  available: " & actorModeNames())
    actorPolicy.mode = m
    if m != amSingle and target.lacks(fcThreads):
      die("tuck: --actors:" & $m & " runs actors on threads, and there are none " &
          target.name)
  # C's default is the mode its fastest compiler can build: TinyCC has no
  # thread-local variables, which a thread per actor needs. A library's is the
  # same on every backend: one thread runs Tuck code at a time (#316).
  if ("--c" in opts or "--lib" in opts) and not opts.anyIt(it.startsWith("--actors:")): actorPolicy.mode = amSingle
  let poolWhyNot =
    if target.lacks(fcThreads): "--actors:pool runs actors on threads, and there are none " & target.name
    else: poolRefusal(concurrencyMode == cmStackless, "--lib" in opts)
  # TUCK_ACTORS sets the default, so a whole suite can be re-run under another
  # mode, as TUCK_CONCURRENCY does: only where the build could take it, so a
  # suite's C, library and stackful builds keep theirs.
  let envMode = getEnv("TUCK_ACTORS")
  if envMode != "" and not opts.anyIt(it.startsWith("--actors:")):
    let (m, ok) = parseActorMode(envMode)
    if not ok: die("tuck: TUCK_ACTORS: no such actor mode: '" & envMode & "'\n" &
                   "  available: " & actorModeNames())
    if m != amPool or poolWhyNot == "": actorPolicy.mode = m
  # Pool is the default wherever the build can take it (#222): stackless, a
  # program, threads. `thread` is where it cannot: under stackful.
  if envMode == "" and not opts.anyIt(it.startsWith("--actors:")) and
     actorPolicy.mode == amThread and poolWhyNot == "": actorPolicy.mode = amPool
  if actorPolicy.mode == amPool and poolWhyNot != "": die("tuck: " & poolWhyNot)
  for o in opts:
    if not o.startsWith("--workers:"): continue
    let raw = o["--workers:".len .. ^1]
    var n: int
    try: n = parseInt(raw)
    except ValueError: die("tuck: --workers needs a number, got: " & raw)
    if n < 1: die("tuck: --workers needs at least one worker: " & raw)
    if actorPolicy.mode != amPool:
      die("tuck: --workers only means something under --actors:pool (this " &
          "build is --actors:" & $actorPolicy.mode & ")")
    actorPolicy.workers = n
  var batchKnobGiven = false
  for o in opts:
    for (flag, isCount) in [("--batch-count:", true), ("--batch-timeout:", false)]:
      if not o.startsWith(flag): continue
      batchKnobGiven = true
      let raw = o[flag.len .. ^1]
      var n: int
      try: n = parseInt(raw)
      except ValueError:
        die("tuck: " & flag & " needs a number, got: " & raw)
      if n < 0: die("tuck: " & flag & " cannot be negative: " & raw)
      if isCount: actorPolicy.batchCount = n else: actorPolicy.batchTimeoutMs = n
  # A flag that silently does nothing is worse than one that is refused.
  if batchKnobGiven and actorPolicy.mode != amBatch:
    die("tuck: --batch-count/--batch-timeout only mean something under " &
        "--actors:batch (this build is --actors:" & $actorPolicy.mode & ")")
  # Both thresholds off means no batch ever flushes — messages would be
  # staged and never delivered. That is a hang, so it is refused here.
  if actorPolicy.mode == amBatch and actorPolicy.batchCount == 0 and
     actorPolicy.batchTimeoutMs == 0:
    die("tuck: --actors:batch needs a threshold to flush on — set " &
        "--batch-count:N or --batch-timeout:MS above 0 (both 0 never flushes)")
  if actorPolicy.mode notin ImplementedModes:
    die("tuck: --actors:" & $actorPolicy.mode & " is not implemented yet — " &
        "the flag and its contract are in place (compiler/actor_mode.nim), " &
        "the runtime path is not. Implemented: " & $amThread)
  # `--max-complexity:N` / `--max-fn-lines:N` — the per-fn size budget
  # (compiler/complexity.nim). `:0` disables that half of the check. A
  # non-number is rejected rather than silently read as 0, which would turn a
  # typo into a disabled check.
  for o in opts:
    for (flag, field) in [("--max-complexity:", 0), ("--max-fn-lines:", 1)]:
      if o.startsWith(flag):
        let raw = o[flag.len .. ^1]
        var n: int
        try: n = parseInt(raw)
        except ValueError:
          die("tuck: " & flag & " needs a number, got: " & raw)
        if n < 0: die("tuck: " & flag & " cannot be negative: " & raw)
        if field == 0: sizeBudget.maxComplexity = n
        else: sizeBudget.maxLines = n
  # `--release` promotes the size report from a list to a failure. Read here
  # rather than in the build arm because the check runs before it.
  sizeIsError = "--release" in opts
  reportNarrowing = "--report-narrowing" in opts
  kernelBuildTarget = kernelTargetOf(opts)
  for o in opts:
    if not o.startsWith("--isr-check:"): continue
    case o["--isr-check:".len .. ^1]
    of "error": isrCheckError = true
    of "warn": isrCheckError = false
    else: die("tuck: --isr-check: no such mode: '" & o["--isr-check:".len .. ^1] &
              "'\n  available: warn, error")
  # `-v` = level 1, `-vv` = level 2 (adds per-module sub-steps), `--verbose`
  # = level 1. Whichever flag asks loudest wins if more than one is given.
  for o in opts:
    if o == "--verbose": verboseLevel = max(verboseLevel, 1)
    elif o.len >= 2 and o[0] == '-' and o[1 .. ^1].strip(chars = {'v'}) == "":
      verboseLevel = max(verboseLevel, o.len - 1)
  if verboseLevel > 0 and projectPath != "":
    stderr.writeLine "tuck: project settings from " & projectPath
  let t0 = epochTime()

  case cmd
  of "lex", "l":
    for t in lexOrDie(source):
      echo t.line, ":", t.column, "\t", t.kind, "\t", t.value
    echo "OK (", elapsedMs(t0), ")"
  of "parse", "p":
    let m = parseOrDie(source)
    if "--ast" in opts:
      echo pretty(toJson(m))
    echo "OK — ", m.decls.len, " top-level declarations (", elapsedMs(t0), ")"
  of "check", "ch":
    # As JSON the pending fns carry their files, so every module is read whole.
    discard checkProgram(path, needBodies = jsonOutput, verifyStages = verifyStages)
    if jsonOutput: stdout.write foundJson()
    else: echo "OK (", elapsedMs(t0), ")"
  of "describe":
    discard checkProgram(path, verifyStages = verifyStages)
    let dm = parseOrDie(source)
    stdout.write (if "--tuck" in opts: describeTuck(dm) else: describeModule(dm))
  of "test":
    runPropertyTests(path, opts, verifyStages)
  of "effects", "ef":
    effectReportOn = true
    # The manifest lists every module's callables, so each is loaded whole:
    # one restored from the signature index carries no declarations, and a
    # warm cache would drop it from the file.
    let wantsManifest = opts.anyIt(it == "--manifest" or
      it.startsWith("--write:") or it.startsWith("--check:"))
    let prog = checkProgram(path, needBodies = wantsManifest or jsonOutput,
                            verifyStages = verifyStages)
    if wantsManifest and manifestVerb("effect", manifestOf(prog), opts): discard
    elif jsonOutput: stdout.write effectsJson(effectRows(prog), effectReport, path)
    else: stdout.write formatFacts(effectReport)
  of "protocol":
    # Every module whole, for the reason `effects` gives.
    let prog = checkProgram(path, needBodies = true, verifyStages = verifyStages)
    let manifest = protocolManifestOf(prog)
    if manifestVerb("protocol", manifest, opts): discard
    elif jsonOutput: stdout.write protocolJson(protocolRows(prog))
    else: stdout.write manifest
  of "iface":
    let prog = checkProgram(path, needBodies = true, verifyStages = verifyStages)
    var report: JsonNode
    try:
      report = ifaceReport(prog, path)
    except SemanticError as err:
      dieSemanticError(path, err)
    sayWarnings(path)
    if "--json" in opts: echo pretty(report)
    else: stdout.write ifaceText(report)
  of "gen":
    let prog = checkProgram(path, needBodies = true, verifyStages = verifyStages)
    var report: JsonNode
    try:
      report = ifaceReport(prog, path)
    except SemanticError as err:
      dieSemanticError(path, err)
    sayWarnings(path)
    var with = ""
    var outDir = parentDir(path)
    var flags: seq[string]
    for o in opts:
      if o.startsWith("--with:"): with = o["--with:".len .. ^1]
      elif o.startsWith("-o:"): outDir = o[3 .. ^1]
      elif o.startsWith("--flag:"): flags.add o["--flag:".len .. ^1]
    if with == "": die("tuck gen: name a template folder, --with:NAME (e.g. c-header)")
    if outDir == "": outDir = "."
    try:
      for folder in with.split(','):
        for f in genBindings(report, templateDir(folder, getAppDir()), outDir, flags):
          echo "wrote ", f
    except GenError as err:
      die("tuck gen: " & err.msg)
    except MustacheError as err:
      die("tuck gen: a template in `" & with & "`: " & err.msg)
  of "h2tuck":
    h2tuckVerb(path, opts)
  of "mock":
    let prog = checkProgram(path, needBodies = true, verifyStages = verifyStages)
    var root = ""
    for o in opts:
      if o.startsWith("--from:"): root = o["--from:".len .. ^1]
    try:
      let surface = mockSurface(prog, path, root)
      stdout.write (if jsonOutput: mockJson(surface, root) else: formatSurface(surface, root))
    except ValueError as err:
      die("tuck: " & err.msg)
  of "ssa":
    # The SSA graph of every body in THIS file (not its imports), with each
    # read's FINAL verdict — what `tests/ssa/*.ssa` pins.
    for lm in checkProgram(path, verifyStages = verifyStages):
      if lm.path != absolutePath(path): continue
      for d in lm.m.decls:
        if d == nil or d.kind notin {dkFn, dkTask}: continue
        echo ssa_query.render(ssaOf(semLayer, d, ssChecked).fn)
  of "system":
    # The program's `system` declaration as a report (every disagreement, by
    # side, and each chain's budget) or a picture (`--mermaid`).
    systemReport = true
    let prog = checkProgram(path, needBodies = true, verifyStages = verifyStages)
    var mods: seq[ModuleRow]
    for lm in prog: mods.add (lm.name, lm.path, lm.m)
    if not hasSystem(mods): die("tuck system: " & path & " declares no `system`")
    let md = systemModel(prog)
    if manifestVerb("connection", connectionManifest(md, mods), opts): quit(0)
    if "--suggest" in opts:
      stdout.write suggestEdges(md)
      quit(0)
    if jsonOutput: stdout.write systemJson(md)
    elif "--mermaid" in opts: stdout.write mermaid(md)
    else: stdout.write render(md)
    let failing = md.found.anyIt(it.code in AlwaysErrors or
                                 (md.sys.strict and it.side != "budget"))
    quit(if failing: 1 else: 0)
  of "audit":
    if not opts.anyIt(it in ["--isr", "--events"]):
      die("tuck audit: name a report (--isr or --events). Try `tuck help audit`.")
    let prog = checkProgram(path, needBodies = true, verifyStages = verifyStages)
    if opts.anyIt(it == "--events"):
      var mods: seq[tuple[name, path: string, m: Module]]
      for lm in prog: mods.add (lm.name, lm.path, lm.m)
      let events = eventSurface(mods)
      stdout.write (if jsonOutput: eventsJson(events) else: renderEvents(events))
      quit(0)
    let entry = prog[prog.high].m
    let srcPath = prog[prog.high].path
    let a = auditShared(semLayer, entry)
    let wantJson = opts.anyIt(it == "--format:json")
    let wantSarif = opts.anyIt(it == "--format:sarif")
    if not wantJson and not wantSarif:
      stdout.write render(a, srcPath)
    else:
      var findings: seq[Finding]
      for s in a.unsafe:
        let sites = a.access.filterIt(it.state == s and not it.protected)
        if sites.len == 0: continue
        var msg = s & " is shared between an interrupt and normal code: "
        for x in sites:
          msg.add (if x.isr: "ISR " else: "normal code ") & x.fnSig & " at " &
            srcPath & ":" & $x.span.line & ":" & $x.span.col & "; "
        msg.removeSuffix("; ")
        findings.add Finding(code: "TK-EF10", msg: msg, path: srcPath,
                             line: sites[0].span.line, col: sites[0].span.col)
      stdout.write (if wantSarif: toSarif(findings) else: toJson(findings))
  of "sim":
    # `tuck sim`: one command from source to observed behaviour.
    #   default  -> qemu-run.sh: ARM/Thumb ELF + QEMU, fault decoded.
    #   --host   -> host-run.sh: host build against the shims, no toolchain.
    # Both delegate to a proven loop script. A host run validates logic and the
    # scheduler; only the QEMU run claims anything about metal.
    let stage = path
    let hostMode = opts.anyIt(it == "--host")
    let loopName = if hostMode: "host-run.sh" else: "qemu-run.sh"
    let script = getAppDir() / "tools" / "metal" / loopName
    if not fileExists(script):
      die("tuck sim: " & loopName & " not found (need the tools/metal/ dir)")
    var env = ""
    if not hostMode:
      # Virtual time and fault injection are QEMU/runtime features. On the
      # host they have no meaning, so --host ignores them rather than lying.
      # `--time:fast` is the shift=10 preset; `--tick:N` overrides it.
      var tickShift = 10
      var tickGiven = false
      for o in opts:
        if o.startsWith("--tick:"):
          let raw = o[7 .. ^1]
          tickGiven = true
          try:
            tickShift = parseInt(raw)
          except ValueError:
            die("tuck sim: --tick needs 0..10, got " & raw)
          if tickShift < 0 or tickShift > 10:
            die("tuck sim: --tick needs 0..10, got " & raw)
      if opts.anyIt(it == "--time:fast") or tickGiven:
        env = "TUCK_VIRTUAL_TIME=1 TUCK_ICOUNT_SHIFT=" & $tickShift & " "
      if opts.anyIt(it == "--fault:isr-drop"): env = env & "TUCK_FAULT_ISR_DROP=1 "
      # `--release`: the size-optimised board build (FOOTPRINT.md). The
      # function-size budget --release also enforces is a style gate, not a
      # board concern, so a sim run lifts it.
      if opts.anyIt(it == "--release"):
        env = env & "TUCK_BUILD_FLAGS='--release --max-fn-lines:0 --max-complexity:0' "
      # The backend the board build uses (bare-metal roadmap Phase 8): Nim
      # unless `--odin` or `--dlang` says otherwise.
      if "--odin" in opts: env = env & "TUCK_BACKEND=odin "
      elif "--dlang" in opts: env = env & "TUCK_BACKEND=d "
      elif "--c" in opts: env = env & "TUCK_BACKEND=c "
    # `--backend:` picks one host compiler; absent means run all available
    # ones. Not to be confused with the global `--target:`, which selects
    # `when TARGET == ...` platform blocks, not a backend compiler.
    var backend = "all"
    if hostMode:
      for o in opts:
        if o.startsWith("--backend:"): backend = o[10 .. ^1]
      if backend notin ["all", "nim", "odin", "d", "c"]:
        die("tuck sim: unknown --backend:" & backend & " (nim, odin, d, c, all)")
    let backendArg = if hostMode: " " & quoteShell(backend) else: ""
    let (simOut, rc) = execCmdEx(env & script & " " & quoteShell(stage) & backendArg)
    stdout.write simOut
    if hostMode:
      # The program's own return value is the result. Host shims never emit a
      # FAULT record, so there is nothing to decode here.
      quit(rc)
    # The loop exits with QEMU's status, which the board sets from main's
    # return through semihosting. 124 is `timeout`: the program neither
    # exited nor faulted in the window — a firmware main loop, or a hang.
    # It is never read as success.
    # A fault is the interesting outcome: decode it here rather than making
    # the developer copy a hex line into a second command. `qemu-run`
    # prints ELF=<path>, so the log is self-describing.
    # An Odin or D build's PANIC names the generated place it failed at:
    # say the Tuck line written there (Nim's is in DWARF, decoded below).
    for place in tuckPlaces(simOut):
      stdout.write "  Tuck line: " & place & "\n"
    let fl = faultLine(simOut)
    if fl != "" or simOut.contains("Lockup"):
      if fl != "":
        let elf = findElf(simOut)
        if elf != "":
          let rep = decodeFault(elf, parseFaultLine(fl))
          stdout.write "\n=== decoded crash ===\n"
          if opts.anyIt(it == "--format:json"): stdout.write renderJson(rep)
          elif opts.anyIt(it == "--format:sarif"): stdout.write toSarif(rep.toFindings())
          else: stdout.write renderText(rep)
        else:
          stdout.write "\n(tuck sim: fault recorded but no ELF= line in the log)\n"
      quit(1)
    if rc == 124:
      stdout.write "\n(tuck sim: still running when the window closed: no exit, no fault." &
        " A firmware main loop is expected to do this; a test program is not.)\n"
    quit(rc)
  of "timing":
    # Static timing report: critical-section nesting + worst-case stack.
    let prog = checkProgram(path, needBodies = true, verifyStages = verifyStages)
    let entry = prog[prog.high].m
    let srcPath = prog[prog.high].path
    let rep = timingOf(semLayer, entry)
    if opts.anyIt(it == "--format:json"):
      stdout.write renderJson(rep, srcPath)
    elif opts.anyIt(it == "--format:sarif"):
      stdout.write toSarif(rep.toFindings(srcPath))
    else:
      stdout.write renderText(rep, srcPath)
  of "frames":
    # Stackless transform, phase 1 (#216): which fns would become frames and
    # where each can pause, for the whole import closure.
    let prog = checkProgram(path, needBodies = true, verifyStages = verifyStages)
    let plan = planFrames(semLayer, prog)
    stdout.write (if jsonOutput: framesJson(plan) else: render(plan))
  of "validate", "v":
    # The SPEC grammar's opinion of this file, cross-checked against the
    # parser's. Both run; a disagreement is the output, because a
    # disagreement is the only thing here worth anyone's attention.
    #
    # Not on the build path and never will be: `tuck build` uses the real
    # parser. This is a second reader kept deliberately naive.
    let source = readFile(path)
    let toks = tokensOf(source)
    let (verdict, consumed, stats) = validateTokens(toks)
    var parserOk = true
    try:
      # `parseSource`, not `parseOrDie`: the latter PRINTS and quits, so the
      # "both reject" and "grammar is too permissive" verdicts could never be
      # reached — half a cross-check is not one.
      discard parseSource(source)
    except CatchableError, Defect:
      parserOk = false
    let specOk = verdict == vOk
    if specOk == parserOk:
      echo "AGREE — both ", (if specOk: "accept" else: "reject"),
           " | ", stats.known, " declaration(s) matched a stated rule, ",
           stats.unknown, " fell to the escape hatch (",
           elapsedMs(t0), ")"
      echo "  statements: ", stats.stmts, " stated, ", stats.stmtEscapes,
           " escaped"
      if stats.stmtForms.len > 0:
        echo "  statement forms not stated: ", stats.stmtForms.join(", ")
      if stats.forms.len > 0:
        echo "  not stated by the grammar: ", stats.forms.join(", ")
    elif parserOk and not specOk:
      let t = tokenAt(toks, consumed)
      echo "DISAGREE — the parser accepts this, the spec grammar does not"
      echo "  stopped at line ", t.line, ":", t.column, " (", $t.kind,
           (if t.value.len > 0: " '" & t.value & "'" else: ""), ")"
      echo "  one of: the parser accepts an undocumented form, or the " &
           "grammar is incomplete"
      quit(1)
    else:
      echo "DISAGREE — the spec grammar accepts this, the parser does not"
      echo "  the parser rejects a form the grammar describes"
      quit(1)
  of "dump", "d":
    # Run the pipeline up to --stage=X and print the tree — a thin driver
    # over the SAME procs `tuck c`/`tuck b` call, stopping early. `lex`/
    # `parse` stay single-file, matching `tuck l`/`tuck p`'s existing
    # meaning; `load` onward switches to the real multi-module pipeline,
    # since there is no single-file version of typecheck to fall back to.
    var stageStr = "emitting"
    for o in opts:
      if o.startsWith("--stage:"): stageStr = o[8 .. ^1]
    var fmt = "json"
    for o in opts:
      if o.startsWith("--format:"): fmt = o[9 .. ^1]
    case stageStr
    of "lex":
      let toks = lexOrDie(source)
      let j = parseJson(jsony.toJson(toks))
      if fmt == "text": echo j else: echo pretty(j)
    of "parse":
      let m = parseOrDie(source)
      let j = toJson(m)
      if fmt == "text": echo j else: echo pretty(j)
    of "load", "inject-types", "resolve-refs", "typecheck", "verify-effects",
       "mangle", "lowering", "emitting":
      var sigOnly: Table[string, IndexEntry]
      var loaded: seq[LoadedModule]
      (loaded, sigOnly) = loadOrDie(path, needBodies = true)
      for lm in loaded.mitems: resolveWhenBlocks(lm.m, buildTarget)
      var mods: seq[Module]
      for lm in loaded: mods.add(lm.m)
      if stageStr == "load":
        dumpTree(mods, fmt)
      else:
        qualifyCollidingTypes(loaded)
        hoistSatisfierData(loaded)
        injectImportedTypes(loaded)
        makeResourceCells(loaded)
        if stageStr == "inject-types":
          dumpTree(mods, fmt)
        else:
          resolveDeclRefs(loaded)
          if stageStr == "resolve-refs":
            dumpTree(mods, fmt)
          elif stageStr == "typecheck":
            discard typecheckOnly(path, loaded, sigOnly)
            dumpTree(mods, fmt, withSem = true)
          else:
            discard checkOrDie(path, loaded, sigOnly)
            if stageStr == "verify-effects":
              dumpTree(mods, fmt, withSem = true)
            else:
              discard optimizeProgram(mods, optPasses)
              mangleProgram(semLayer, mods)
              if stageStr == "mangle":
                dumpTree(mods, fmt, withSem = true)
              else:
                # lowering / emitting: exactly one backend, same choice as
                # compile/build (default Nim, or --odin/--dlang).
                let bt = prepare(loaded, backend, semLayer, ".")
                let bProg = bt.mods
                let bReal = bt.real
                if stageStr == "lowering":
                  dumpTree(bt.modules, fmt)
                else:
                  let dumpBase = extractFilename(path).changeFileExt("")
                  case backend
                  of bkNim:
                    for lm in bProg: echo emitNim(lm.m, semLayer, "tuck_rt", bReal, lm.name)
                  of bkOdin:
                    for lm in bProg[0 ..< bProg.high]:
                      echo trimFeatures(emitOdinModule(lm.name, lm.m, semLayer, bReal))
                    echo trimFeatures(emitOdin(bProg[^1].m, semLayer, bReal, dumpBase))
                  of bkDlang:
                    for lm in bProg[0 ..< bProg.high]:
                      echo emitDModule(lm.name, lm.m, semLayer, bReal)
                    echo emitD(bProg[^1].m, semLayer, bReal, dumpBase)
                  of bkC: echo emitC(bProg, semLayer, bReal, dumpBase).text
    else:
      die("tuck: no such stage: '" & stageStr & "' (lex, parse, load, " &
          "inject-types, resolve-refs, typecheck, verify-effects, mangle, " &
          "lowering, emitting)")
  of "compile", "c", "build", "b":
    var prog = checkProgram(path, needBodies = true, verifyStages = verifyStages)
    if "--mock" in opts:
      # Issue #70: the program's own reachable externs become pending stubs.
      # The walk needs a checked program (it reads the call stamps), and the
      # stubs need checking as what they now are, so: check, choose, recheck.
      mockedExterns = mockedOf(mockSurface(prog, path, ""))
      semLayer = newResolution()   # the second check builds its own, whole
      prog = checkProgram(path, needBodies = true, verifyStages = verifyStages)
      stderr.writeLine "tuck: --mock stubbed " & $mockedExterns.len & " extern(s)"
    # `--lib` (docs/android/DESIGN.md step 2): the interface is decided on
    # the checked program, before mangling and lowering touch it.
    let libBuild = "--lib" in opts and cmd in ["build", "b"]
    var libReport: JsonNode = nil
    if libBuild:
      try:
        libReport = ifaceReport(prog, path)
      except SemanticError as err:
        dieSemanticError(path, err)
      sayWarnings(path)
      for i in libReport["imports"]:
        if i["provider"].getStr == "host": libHostImports.add i["name"].getStr
    var outDir = parentDir(path)
    for o in opts:
      if o.startsWith("-o:"): outDir = o[3 .. ^1]
    if outDir == "": outDir = "."
    proc programObjects(mods: seq[LoadedModule]): seq[string] =
      ## The program's own C, for the machine it will run on.
      let compile = if metalBuild: "arm-none-eabi-gcc -c -mthumb -mno-unaligned-access -mcpu=" & board.cpu
                    else: "cc -c -fPIC"
      try: result = mods.buildCObjects(outDir, compile & " -I" & quoteShell(shimIncludeDir()))
      except IOError as e: die("tuck: " & e.msg)
    createDir(outDir)
    let base = extractFilename(path).changeFileExt("")
    # import path from the output dir back to the runtime module
    let rtDir = getAppDir() / "compiler"
    let rtImport = relativePath(rtDir / "tuck_rt", outDir).replace('\\', '/')
    var realModules = initOrderedTable[ModuleId, Module]()
    for lm in prog[0 ..< prog.high]:
      realModules[lm.id] = lm.m
    # A library with tasks or actors has a lock and a thread of its own (#316).
    let libGated = libBuild and (programHasTasks(prog[^1].m, realModules) or
                                 programRunsActors(prog[^1].m, realModules))
    # Mangling runs ONCE over the WHOLE IMPORT CLOSURE and the shared
    # Resolution, BEFORE the per-backend copies. Whole-program because a
    # qualified reference names a decl in another module — `http::get` is a
    # user fn and gets the prefix, `fs::readFile` is an extern and does not —
    # which one module alone cannot distinguish. Before the copies because
    # the Resolution is global; renaming it per-copy would leave the other
    # backends looking up names that no longer exist.
    var progMods: seq[Module]
    for lm in prog: progMods.add(lm.m)
    # OPTIONAL passes (compiler/optimize.nim), before mangling so they work on
    # the user's own names, and before the per-backend copies so one rewrite
    # serves both. With no `-O` this is a no-op returning an empty seq — the
    # emitted code is then byte-identical to a build of a tree without that
    # file at all, which is what makes each pass independently testable.
    let optHits = optimizeProgram(progMods, optPasses)
    if optReport:
      report("OPTIMIZED", "site(s) rewritten", optHits)
    # The stackless plan reads the checked tree by its unmangled names and
    # call edges, so it runs BEFORE mangling; codegen reads it by decl id,
    # which every backend's deep copy keeps.
    if concurrencyMode == cmStackless:
      let plan = planFrames(semLayer, prog)
      frameDecls = plan.frameIds
      helperDecls = plan.helperIds
      waitingKinds = plan.waitingKinds
      pureActorDecls = plan.pureActorIds
      frameScc = plan.sccOf
      if framesStatic and plan.heapReasons.len > 0:
        die("tuck: --frames:static: these frames would need the heap or a helper stack (#219):\n  " &
            plan.heapReasons.join("\n  "))
    block:
      let t0 = vBegin(psMangle)
      mangleProgram(semLayer, progMods)
      # Whole-program, once, over the shared Resolution — no per-module hook.
      vSubNote($progMods.len & " module(s)")
      vEnd(psMangle, t0)
    if verifyStages: assertMangleIdempotent(progMods)
    # Each backend lowers its OWN copy: lowering and the emitters both mutate
    # the tree (injectTailReturn), so a shared one would hand Beef whatever
    # Nim's pass left behind. Node ids survive the copy, so the Resolution
    # built during checking stays reachable from either clone.
    # A build hands the backend only the library fns the program reaches; `tuck c`
    # writes the modules whole, for reading.
    let usedOnly = cmd in ["build", "b"]
    case backend
    of bkNim:
      let nimTree = prepare(prog, bkNim, semLayer, outDir, usedOnly)
      if verifyStages: assertTreeIds("nim lowering", nimTree.modules)
      let nimProg = nimTree.mods
      let nimReal = nimTree.real
      block:
        let t0 = vBegin(psEmitting)
        # `--debug-lines`: every statement carries a Tuck source pragma, and
        # `nim c` gets `--lineDir:on` so the C compiler records it in DWARF.
        # That is what makes `tuck decode-crash` name a Tuck line, not the
        # generated Nim/C one. Off by default; output is unchanged without it.
        let wantLines = opts.anyIt(it == "--debug-lines")
        # imported modules first (each its own Nim file), entry module last
        for lm in nimProg:
          let ts = epochTime()
          let isEntry = lm.path == nimProg[^1].path
          # `nimModuleName` already exists to keep an IMPORTED module from
          # shadowing a Nim builtin type (`import seq` binding the module
          # symbol to `seq`, so the next `seq[T]` in that file can't
          # instantiate it) — the file's OWN name needs the identical check.
          # A Tuck module named `array` emitted `array.nim`, and Nim then
          # read `SomeGeneric[array[N, T]]()` — an ordinary generic
          # instantiation elsewhere in the SAME pattern that a bare `T`
          # never triggers — as an INDEX into something named `array`,
          # confusing the module's own filename for the builtin type
          # constructor. The stdlib names its own modules `core.array`,
          # `alloc.set`, `alloc.string` — several already collide with this
          # exact list, so this is a real trap waiting for the next one,
          # not a corner case.
          # Only the ENTRY module's file needs this: a dependency module's
          # file already keeps its plain name on disk (genModuleImports
          # aliases the SYMBOL at the import site instead — `import seq as
          # tuck_mod_seq` still opens a file literally called seq.nim).
          # Aliasing the file here too broke that: the import line still
          # says `seq`, but no file by that name exists anymore.
          let outName = if isEntry: nimEntryStem(base) else: lm.name
          let nimPath = outDir / (outName & ".nim")
          let srcPath = if wantLines: absolutePath(lm.path) else: ""
          writeFile(nimPath, emitNim(lm.m, semLayer, rtImport, nimReal, outName,
                                     wantLines, srcPath))
          echo "wrote ", nimPath
          vSub(lm.name, ts)
        vEnd(psEmitting, t0)
      if verifyStages:
        var nimMods: seq[Module]
        for lm in nimProg: nimMods.add(lm.m)
        assertChainsLowered(nimMods)
    of bkOdin:
      let odTree = prepare(prog, bkOdin, semLayer, outDir, usedOnly)
      let odProg = odTree.mods
      let odReal = odTree.real
      if verifyStages:
        assertChainsLowered(odTree.modules)
        assertTreeIds("odin lowering", odTree.modules)
      block:
        let t0 = vBegin(psEmitting)
        # A program of several modules declares its record shapes once.
        let shapes = if odProg.len > 1: newShapePool(base) else: nil
        for lm in odProg[0 ..< odProg.high]:
          let ts = epochTime()
          # Odin packages are DIRECTORIES: an imported module becomes
          # mod_<name>/<name>.odin so `import fs "./mod_fs"` resolves.
          let modDir = outDir / ("mod_" & moduleSlug(lm.id))
          createDir(modDir)
          let modOdPath = modDir / (moduleSlug(lm.id) & ".odin")
          writeFile(modOdPath, trimFeatures(emitOdinModule(lm.name, lm.m, semLayer, odReal, shapes)) &
                    tuckSourceTrailer(absolutePath(lm.path)))
          echo "wrote ", modOdPath
          vSub(lm.name, ts)
        let tsEntry = epochTime()
        let odPath = outDir / (base & ".odin")
        writeFile(odPath, trimFeatures(emitOdin(odProg[^1].m, semLayer, odReal, base, shapes, lib = libBuild)) &
                  tuckSourceTrailer(absolutePath(odProg[^1].path)))
        echo "wrote ", odPath
        if libBuild:
          # A second file of the package: the C interface (lib_odin.nim).
          let libPath = outDir / (base & "_lib.odin")
          writeFile(libPath, libOdinFile(libReport,
            proc (n: string): string = mangleName(n, nkFn), libGated))
          echo "wrote ", libPath
        let shapesOdin = emitOdinShapes(shapes)
        if shapesOdin != "":
          createDir(outDir / ("mod_" & shapes.module))
          writeFile(outDir / ("mod_" & shapes.module) / (shapes.module & ".odin"),
                    shapesOdin)
        vSub(odProg[^1].name, tsEntry)
        vEnd(psEmitting, t0)
      # The emitted package imports `./tuckrt`, so the runtime rides along.
      # On a board, the metal runtime instead (bare-metal roadmap Phase 8):
      # the same package name and API, no OS underneath.
      let rtSrc = getAppDir() / "compiler" / (if metalBuild: "tuckrt_metal" else: "tuckrt")
      if dirExists(rtSrc):
        let rtDst = outDir / "tuckrt"
        removeDir(rtDst)       # a hosted build's files must not mix with the metal ones
        createDir(rtDst)
        # the WHOLE runtime package, not just tuck_rt.odin: tuck_coro.odin
        # defines tuckAsyncInit/tuckRun/tuckSpawn, which the emitted entry
        # point calls for any program with tasks or actors, plus the minicoro
        # archive it links against.
        for f in walkFiles(rtSrc / "*.odin"):
          copyFile(f, rtDst / extractFilename(f))
        if metalBuild:          # what needs no OS is one file for both runtimes
          for shared in ["tuck_values.odin", "tuck_resources.odin"]:
            copyFile(getAppDir() / "compiler" / "tuckrt" / shared, rtDst / shared)
        elif androidTargetOf(opts) != aaNone:
          # The runtime's one C archive, for the Android ABI (android_target).
          if not androidMinicoro(androidTargetOf(opts),
                                 getAppDir() / "compiler" / "vendor" / "minicoro",
                                 rtDst / "minicoro.a"):
            die("tuck: building minicoro.a for " & $androidTargetOf(opts) & " failed")
        else: copyFile(ensureMinicoro(), rtDst / "minicoro.a")
        if libGated: buildGate(androidTargetOf(opts), rtDst / "tuck_gate.o")
      # Odin compiles no C: its `foreign import` links the objects made here.
      cObjects = programObjects(odProg)
    of bkDlang:
      # Third backend, same discipline: its own deepCopy (lowering mutates),
      # one .d file per module (D modules are files, unlike Odin's package
      # directories), runtime rides along as a sibling tuck_rt.d.
      let dTree = prepare(prog, bkDlang, semLayer, outDir, usedOnly)
      let dProg = dTree.mods
      let dReal = dTree.real
      if verifyStages:
        assertChainsLowered(dTree.modules)
        assertTreeIds("d lowering", dTree.modules)
      block:
        let t0 = vBegin(psEmitting)
        let shapes = if dProg.len > 1: newShapePool(base) else: nil
        for lm in dProg[0 ..< dProg.high]:
          let ts = epochTime()
          let modDPath = outDir / ("mod_" & moduleSlug(lm.id) & ".d")
          writeFile(modDPath, emitDModule(lm.name, lm.m, semLayer, dReal, shapes) &
                    tuckSourceTrailer(absolutePath(lm.path)))
          echo "wrote ", modDPath
          vSub(lm.name, ts)
        let tsEntry = epochTime()
        let dPath = outDir / (base & ".d")
        writeFile(dPath, emitD(dProg[^1].m, semLayer, dReal, base, shapes, lib = libBuild) &
                  (if libBuild: libDEntry(libReport,
                     proc (n: string): string = mangleName(n, nkFn), libGated) else: "") &
                  tuckSourceTrailer(absolutePath(dProg[^1].path)))
        echo "wrote ", dPath
        if libBuild: writeFile(outDir / "exports.map", libExportsMap(libReport["module"].getStr))
        let shapesD = emitDShapes(shapes)
        if shapesD != "": writeFile(outDir / ("mod_" & shapes.module & ".d"), shapesD)
        vSub(dProg[^1].name, tsEntry)
        vEnd(psEmitting, t0)
      cObjects = programObjects(dProg)   # dmd compiles no C either
      let rtSrcD = getAppDir() / "compiler" / (if metalBuild: "tuckrt_d_metal" else: "tuckrt_d")
      if dirExists(rtSrcD):
        if metalBuild:         # a hosted build's runtime modules must not be picked up
          for f in walkFiles(getAppDir() / "compiler" / "tuckrt_d" / "*.d"):
            removeFile(outDir / extractFilename(f))
        for f in walkFiles(rtSrcD / "*.d"):
          copyFile(f, outDir / extractFilename(f))
        if metalBuild:         # what needs no OS is one file for both runtimes
          for shared in ["tuck_text.d", "tuck_holders.d"]:
            copyFile(getAppDir() / "compiler" / "tuckrt_d" / shared, outDir / shared)
      # The coroutine engine is the SAME vendored C library all three
      # backends drive (compiler/vendor/minicoro), prebuilt as minicoro.a —
      # that is what keeps concurrency semantics and performance shape from
      # depending on which backend built the program.
      let dAndroid = androidTargetOf(opts)
      if dAndroid != aaNone:
        # For the ABI (android_target): the runtime's C archive, and
        # logcat's tag for tuck_rt.d.
        if not androidMinicoro(dAndroid, getAppDir() / "compiler" / "vendor" / "minicoro",
                               outDir / "minicoro.a"):
          die("tuck: building minicoro.a for " & $dAndroid & " failed")
        writeFile(outDir / "tuck_logtag.d", tuckLogTagModule(base.replace("-", "_")))
        writeFile(outDir / "ldc-android.conf", ldcAndroidConf(dAndroid))
      else: copyFile(ensureMinicoro(), outDir / "minicoro.a")
      if libGated: buildGate(dAndroid, outDir / "tuck_gate.o")
    of bkC:
      # The whole program is one C file: C has no modules, and a C compiler
      # drops nothing across files.
      if kernelBuildTarget != ktNone or debugging:
        debugLineTags = true
      let cTree = prepare(prog, bkC, semLayer, outDir, usedOnly)
      if verifyStages:
        assertChainsLowered(cTree.modules)
        assertTreeIds("c lowering", cTree.modules)
      let t0 = vBegin(psEmitting)
      let cPath = outDir / (base & ".c")
      cProgram = emitC(cTree.mods, semLayer, cTree.real, base, libReport,
                       proc (n: string): string = mangleName(n, nkFn))
      if libBuild: writeFile(outDir / "exports.map", libExportsMap(libReport["module"].getStr))
      writeFile(cPath, cProgram.text)
      echo "wrote ", cPath
      vEnd(psEmitting, t0)
      for f in ["tuck_rt.h", "tuck_rt.c", "tuck_sys.c", "tuck_store.h", "tuck_store.c",
                "tuck_shim.h", "tuck_handles.h", "tuck_net.c", "tuck_task.h", "tuck_task.c", "tuck_gate.c", "tuck_threads.h", "tuck_pool.h",
                "tuck_metal.c", "tuck_region.c"]:
        copyFile(getAppDir() / "compiler" / "tuckrt_c" / f, outDir / f)
      copyFile(getAppDir() / "compiler" / "vendor" / "minicoro" / "minicoro.h",
               outDir / "minicoro.h")
    let m = prog[^1].m
    if cmd in ["build", "b"]:
      # entry point: `fn main` runs when the binary starts. No main =
      # library build: the emitted code IS the artifact, no binary.
      var hasMain = false
      var mainReturns = false
      var actorNames: seq[string]
      var actorModules: seq[ModuleId]   # other modules declaring a running actor
      var hasTasks = false
      # `fn main` is the ENTRY module's, but actors and tasks are collected
      # across the WHOLE PROGRAM. Scanning only the entry meant an actor
      # declared in an imported module was never registered and the scheduler
      # was never initialised at all — the library emitted a perfectly good
      # `registerActor<Name>` that nobody called, so a program that compiled
      # clean SEGFAULTED the moment it sent a message (tuckNotifySend against
      # an uninitialised runtime). Same root as #73's actor half — `m.decls` is
      # the entry module and imports are invisible to it — but a worse symptom
      # than a checker rejection.
      var handlerMods: seq[ModuleId]   # other modules handling a registry that is not theirs
      var binds: seq[Decl]             # `bind LINE -> fn`, program-wide
      var bindPaths: seq[string]       # ...and the file each is written in
      var atBuffers: seq[Decl]         # `buffer ... at ADDR`, program-wide
      for lm in prog:
        if lm.m.id != m.id and registersAnything(lm.m): handlerMods.add(lm.id)
        for d in lm.m.decls:
          if d == nil: continue
          if runsActor(d):
            actorNames.add(mangleName(d.name, nkActor))
            if lm.m.id != m.id and lm.id notin actorModules:
              actorModules.add(lm.id)
          if d.kind == dkTask: hasTasks = true
          if d.kind == dkBind:
            binds.add d
            bindPaths.add lm.path
          if d.kind == dkBuffer and d.bufAt != "": atBuffers.add d
      var progMods: seq[Module]
      for lm in prog: progMods.add lm.m
      let metalSize = metalSizing(progMods, actorNames.len, binds.len)
      for d in m.decls:
        # `m` was mangled above, so `fn main` is now tuck_main here.
        if d != nil and d.kind == dkFn and d.name == mangleName("main", nkFn):
          hasMain = true
          mainReturns = d.fnReturnType != nil and
            not (d.fnReturnType.kind == tkNamed and d.fnReturnType.name in ["void", "unit"])
      let android = androidTargetOf(opts)
      if android != aaNone:
        if backend in {bkOdin, bkDlang} and not libBuild:
          die("tuck: --target:" & $android & " builds a library only (--lib) on " &
              "Odin and D: Android starts no Odin or D executable")
        if backend == bkDlang:
          let dMissing = androidDMissing(android)
          if dMissing != "": die("tuck: --target:" & $android & " --dlang needs " & dMissing)
        let missing = androidToolsMissing(android)
        if missing != "": die("tuck: --target:" & $android & " needs " & missing)
      if not hasMain and not libBuild:
        echo "library (no fn main): emitted code only, no binary"
        echo "OK (", elapsedMs(t0), ")"
        quit(0)
      # Nim module names can't start with a digit or contain dashes. Hoisted
      # here (backend-agnostic, needed by all three build arms below) rather
      # than computed once per backend.
      let wantRelease = "--release" in opts
      # `--no-invariants` (R9, ruled 2026-09-28): one flag, and each backend
      # sets the define its emitted checks already test — Nim `-d:`, Odin
      # `#config` via `-define:`, D `version`. Independent of `--release`:
      # invariants survive a release build and go only when asked.
      let noInvariants = "--no-invariants" in opts
      var binBase = base.replace("-", "_")
      if binBase.len > 0 and binBase[0] in {'0' .. '9'}: binBase = "m_" & binBase
      case backend
      of bkNim:
        # Same aliasing as the emission step above: the FILE on disk is
        # named through `nimModuleName`, so every later step that needs to
        # find it again has to ask the same question rather than re-deriving
        # the raw `base` and reading a file that was never written under
        # that name.
        let mainNim = outDir / (nimEntryStem(base) & ".nim")
        # ONE Tuck runtime (compiler/tuck_async, arsenal engine): actors AND
        # tasks are cooperative coroutines. Any program with actors or tasks
        # imports it, inits it, registers its actor singletons before main,
        # and — for tasks — drives to completion after main. Actors are
        # daemons; main owns the lifecycle and waits on public state via
        # scheduler::waitUntil.
        let usesRuntime = actorNames.len > 0 or hasTasks
        var boot = ""
        # Handlers for another module's registry are handed over before
        # anything can raise (each module's tuckRegister).
        var registerCalls = ""
        # The modules this entry names something of. One that only another
        # module imports is imported here too (A18, #354).
        var named = @[NoModule]
        for d in m.decls:
          if d != nil and d.kind == dkImport: named.add d.importTarget
        proc names(id: ModuleId) =
          if id in named: return
          named.add id
          writeFile(mainNim, "import " & nameOf(id) & " as " & moduleAlias(id) &
                             "\n" & readFile(mainNim))
        for hm in handlerMods:
          names(hm)
          registerCalls.add("  " & moduleAlias(hm) & "." & RegisterProc & "()\n")
        if registersAnything(m): registerCalls.add("  " & RegisterProc & "()\n")
        var asyncInit = ""
        var asyncDrive = ""
        let freestandingMode = isFreestandingBuild(opts)
        if usesRuntime and freestandingMode:
          # Actors on metal (bare-metal roadmap 2.0): the same registration
          # as hosted, minus tuck_async; each actor is a stackless frame.
          for am in actorModules: names(am)
          for a in actorNames: boot.add("  registerActor" & a & "()\n")
        if usesRuntime and not freestandingMode:
          let asyncImp = relativePath(getAppDir() / "compiler" / "tuck_async", outDir).replace('\\', '/')
          writeFile(mainNim, "import \"" & asyncImp & "\"\n" & readFile(mainNim))
          asyncInit = "  tuckAsyncInit()\n"
          if mainSpreads(semLayer, hasTasks): asyncInit.add "  tuckSpreadMain()\n"
          if semLayer.awaitsSignals(m, realModules): asyncInit = "  " & AwaitSignalsProc & "()\n" & asyncInit
          # `registerActor<Name>` lives in the actor's module, so the entry
          # names that module even when only another module imports it (A18).
          for am in actorModules: names(am)
          for a in actorNames: boot.add("  registerActor" & a & "()\n")
          if hasTasks: asyncDrive = "\n  tuckRun()"
          # Stackless frames nobody awaited still run to their end (#216).
          if hasTasks and concurrencyMode == cmStackless:
            asyncDrive = "\n  tuckSlRunAll()" & asyncDrive
        # a value-returning main IS the process exit code. When the runtime
        # drives tasks after main, keep main's return as the exit code via
        # mainRc. `fn main` is mangled like every other user fn, so the entry
        # calls the prefixed symbol.
        let tuckMain = mangleName("main", nkFn) & "()"
        # §7.4's close-all: report what leaked, then close every registry
        # table. It has to run BEFORE the process exits, which is why a
        # value-returning main binds its result first rather than exiting
        # inline — `quit(tuck_main())` leaves nowhere to put this.
        var resShutdown = ""
        for r in resourcesToClose(m, realModules):
          names(r.origin)
          resShutdown.add "\n  shutdownResources(" & resourceTableName(r.kind) & ")"
        # The slab proposal's exit report (Q3): cells never freed, per slab.
        for s in reportedSlabs(m, realModules):
          names(s.origin)
          resShutdown.add "\n  tuckSlabReport(" & s.name & ")"
        # Wait for every actor to empty its mailbox before the process exits.
        # An actor runs on its own DETACHED thread, so without this a `send`
        # is a coin flip against `quit`: the message is in the ring and the
        # thread may not have been scheduled once. A handler whose whole point
        # is a side effect then does nothing at all.
        let actorDrain =
          if actorNames.len > 0: "\n  tuckDrainActors()" else: ""
        # Anything that must run AFTER main forces main's result to be bound
        # rather than passed straight to quit — `quit(tuck_main())` leaves
        # nowhere for it to go.
        let postMain = hasTasks or resShutdown != "" or actorDrain != ""
        # THE EXIT STATUS IS THE LOW BYTE, as on Odin and D. Nim's `quit`
        # CLAMPS to int8 instead, so a main returning 132 exited 127 on Nim
        # and 132 on the other two. Handing it the low byte as an int8 makes
        # the status the same number everywhere.
        proc exitWith(rc: string): string =
          ## The Nim statement that exits with `rc`'s low byte, so the status matches
          ## Odin's and D's.
          "quit(cast[int8](" & rc & " and 0xFF))"
        let mainCall =
          if mainReturns and postMain: "let mainRc = " & tuckMain
          elif mainReturns: exitWith(tuckMain)
          else: tuckMain
        let asyncExit =
          if mainReturns and postMain: "\n  " & exitWith("mainRc") else: ""
        # With `--exceptions:goto` an error nobody handles does not end the
        # process by itself (it exits 0), so the program's body runs inside
        # one handler that reports it the way Nim does and exits 1.
        let mainBody = registerCalls & asyncInit & boot & "  " & mainCall &
                       asyncDrive & actorDrain & resShutdown & asyncExit
        var guarded = ""
        for ln in mainBody.splitLines:
          guarded.add(if ln.len > 0: "  " & ln & "\n" else: "\n")
        let freestanding = isFreestandingBuild(opts)
        let kernel = kernelTargetOf(opts)
        if libBuild:
          # A shared library: no main runs; the host calls tuck_<m>_init,
          # then the exports (compiler/lib_target.nim).
          writeFile(mainNim, readFile(mainNim) &
            libEntry(libReport, proc (n: string): string = mangleName(n, nkFn),
                     registerCalls & asyncInit & boot, libGated))
        elif kernel != ktNone:
          # A kernel module: main is the init, `unload` (when declared) the
          # exit; the platform glue calls both (compiler/kernel_target.nim).
          let missing = kernelToolsMissing(kernel)
          if missing != "": die("tuck: --target:" & $kernel & " needs " & missing)
          let unloadCall =
            if m.decls.anyIt(it != nil and it.kind == dkFn and writtenName(it) == "unload"):
              mangleName("unload", nkFn) & "()"
            else: ""
          writeFile(mainNim, readFile(mainNim) &
            kernelEntry(tuckMain, unloadCall, registerCalls & boot))
        elif freestanding:
          # No libc exit(): on bare metal main simply returns to the reset
          # handler's idle loop. Calling quit() drags in newlib's ARM-mode
          # exit/_malloc_r, which cannot run on a Thumb-only Cortex-M.
          # Drive any unawaited stackless frames before returning.
          #
          # The exit status still matters on metal: the board's
          # `tuck_board_exit` (boards/startup_*.c) ends a QEMU run through
          # semihosting with main's low byte, so `tuck sim` sees the same
          # number a hosted build would. Without it every run, a hang
          # included, ended in the idle loop and read as success.
          let drive = if (hasTasks and concurrencyMode == cmStackless) or
                         actorNames.len > 0:
                        "\n  tuckSlRunAll()" else: ""
          let rcBind = if mainReturns: "let tuckRc = " & tuckMain
                     else: tuckMain & "\n  let tuckRc = 0"
          writeFile(mainNim, readFile(mainNim) &
            "\nwhen isMainModule:\n" &
            "  proc tuckBoardExit(rc: cint) {.importc: \"tuck_board_exit\", noreturn.}\n" &
            "  proc tuckBindInit() {.importc: \"tuck_bind_init\".}\n" &
            registerCalls & boot &
            # `bind`: priorities set and lines enabled before main runs.
            "  tuckBindInit()\n" &
            "  " & rcBind & drive & "\n" &
            "  tuckBoardExit(cint(tuckRc and 0xFF))\n")
        else:
          writeFile(mainNim, readFile(mainNim) &
            "\nwhen isMainModule:\n  try:\n" & guarded &
            "  except Exception as tuckErr:\n" &
            "    stderr.writeLine(\"Error: unhandled exception: \" & tuckErr.msg & \" [\" & $tuckErr.name & \"]\")\n" &
            "    quit(1)\n")
        # nim flags passthrough for cross/bare-metal: --nim:"--os:standalone ..."
        var nimFlags = ""
        for o in opts:
          if o.startsWith("--nim:"): nimFlags = o[6 .. ^1]
        # `--debug-lines` emitted Tuck positions into the Nim source; Nim
        # only writes them into C (`#line`) when lineDir is on. Without this
        # the pragma is dead text and DWARF still names the generated file.
        if "--debug-lines" in opts: nimFlags.add " --lineDir:on"
        if debugging: nimFlags.add " --debugger:native -d:tuckDebug"
        # What the metal runtime reserves — frame heap, actor slots, event
        # ring — is sized from the program (board_build.metalSizing). Put
        # first, so a `--nim:-d:...` of the user's still overrides it.
        if freestanding: nimFlags = metalSize.nimSizingFlags & " " & nimFlags
        # `binNim` is the file nim c actually COMPILES — needs the same
        # collision check as mainNim (dashes already forced binBase through
        # a rewrite for exactly this "the name on disk isn't always the
        # name Nim can compile" reason). `binPath`/`nimCache` below stay on
        # the unaliased `binBase`: the FINAL BINARY keeps the name a user
        # asked for regardless of what the intermediate source is called.
        let binNim = outDir / (nimEntryStem(binBase) & ".nim")
        # A board build owns its compiler, target and threading flags; the
        # host's fast-C-compiler choice below (clang, --threads:on) must not
        # land after them. It used to: `--threads:on` overrode the
        # hand-passed `--threads:off`, and that is what made Nim emit TLS.
        if kernel != ktNone:
          nimFlags.add kernelNimFlags(kernel)
        elif board.name != "":
          nimFlags.add boardNimFlags(board, binNim.parentDir(), outDir, binds,
                                     bindPaths)
          nimFlags.add atBufferLinkFlags(atBuffers)
        let freestandingBuild = isFreestandingBuild(opts)
        if binNim != mainNim: copyFile(mainNim, binNim)
        let binPath = if libBuild: outDir / libFileName(libReport["module"].getStr)
                      else: outDir / binBase
        if libBuild:
          nimFlags.add " --app:lib --noMain:on --nimMainPrefix:" &
                       libNimMainPrefix(libReport["module"].getStr)
        # Async programs need Nim's stack-walker OFF (it corrupts the
        # switched coroutine stack — mandatory, see tuck_async). tuck_rt is
        # the single facade and imports tuck_async, so EVERY build needs
        # these flags even for a pure program (the async paths are linked,
        # just not used). No --path: the coroutine engine is vendored in
        # compiler/tuck_coro.nim.
        let asyncFlags = " --stackTrace:off --lineTrace:off "
        # Default to the FAST path, not the fast-binary path: -d:release and
        # -d:danger cost seconds of optimisation the edit/run loop never
        # wants. `--opt:none` plus a quick C compiler is the shortest route
        # to a runnable binary; `--release` opts into the slow, fast-code
        # build.
        let fastCC = pickFastCC()
        let speedFlags =
          # LTO: Nim emits one C file per module, so without it nothing in
          # tuck_rt — `tuckAt`, the bounds check, `sqrt` — can be inlined
          # into the program's loops. n-body ran 9x C without it, 1.5x with
          # it (benches/game, SCORES.md).
          # clang when installed (TUCK_CC=gcc keeps gcc): the same emitted C ran
          # scheduler 6x and richards 3x faster under clang than gcc -O3
          # -flto, which leaves by-value aggregates in memory (SCORES.md).
          # On a board, --release optimises for SIZE: flash is what a small
          # part runs out of (docs/bare-metal/FOOTPRINT.md). Runtime checks
          # stay on either way; only the C optimisation level changes.
          if freestandingBuild: (if wantRelease: " --opt:size -d:tuckFast " else: " --opt:none -d:tuckFast ")
          elif wantRelease: (if findExe("clang") != "" and getEnv("TUCK_CC") != "gcc": " --cc:clang " else: "") &
                          " -d:release --passC:-flto --passL:-flto --passC:-U_FORTIFY_SOURCE --passC:-D_FORTIFY_SOURCE=0 --overflowChecks:off " &
                          (if "--native" in opts: " --passC:-march=native " else: "")
          else: " --opt:none -d:tuckFast " & fastCC
        # Nim derives its cache dir from the MODULE NAME, so two tuck builds
        # of different programs that happen to share a basename (every
        # `t.tuck` in a test suite) collide in ~/.cache/nim/t_d — one
        # build's C output answering the other's link, nondeterministically,
        # only under concurrency. Pin the cache next to the output instead:
        # unique per build by construction, and it makes `tuck build`
        # self-contained.
        #
        # TUCK_NIMCACHE overrides that for callers who can guarantee no
        # concurrent build shares it. The runtime (tuck_rt, tuck_async,
        # tuck_coro, vendored minicoro) is identical for every program, so
        # compiling it once instead of per build takes a hello-world from
        # 0.85s to 0.27s. The test suite sets this PER SCRIPT: builds within
        # one script are sequential, so they share safely, while concurrent
        # scripts keep separate caches and the collision above stays
        # impossible.
        let sharedCache = getEnv("TUCK_NIMCACHE")
        # A kernel module links EVERY object in its cache, so it never shares
        # one, and starts from an empty one.
        # Nor does an Android build: its objects are another machine's.
        let nimCache = if sharedCache != "" and kernel == ktNone and android == aaNone: sharedCache
                       else: outDir / ".nimcache" / binBase
        if kernel != ktNone: removeDir(nimCache)
        # `--actors:MODE` reaches the runtime as a define: tuck_async and
        # tuck_rt are compiled INTO the program, so this is how the mode
        # becomes a compile-time fact there rather than a branch at run time.
        let invFlag = if noInvariants: " -d:tuckNoInvariants " else: ""
        # No memory manager at all: `--mm:none -d:useMalloc`. Every decision
        # about ownership is the rules' (backend_prepare) and is printed:
        # moves, copies, drops, resets and in-place growth are the runtime's
        # `tuckMove` / `tuckCopy` / `tuckDrop` / `tuckReset` / `tuckPush`
        # (tuck_rt, "memory"), so storage is freed where rule D says and
        # nowhere else. Exceptions are `goto`-based: setjmp's handler stack is
        # corrupted by a coroutine switch inside a `defer`, and a releasing
        # `defer` is then a label (the entry point reports what nobody
        # handles, see below).
        # A C source an `extern ... lib: "x.c"` names is compiled by Nim from a
        # path relative to the generated .nim, and its header is found next to
        # it: bring both beside the output, as the Odin path builds its object
        # there. (Without this the build worked only when -o was the source's
        # own directory.)
        var kernelCSources: seq[string]   # extern C a kernel's build compiles
        for c in prog.cSources:
          for rel in [c.file, c.header]:
            if rel == "" or isAbsolute(rel): continue
            let src = c.dir / rel
            let dst = binNim.parentDir() / rel
            if fileExists(src) and not (fileExists(dst) and sameFile(src, dst)):
              createDir(dst.parentDir())
              copyFile(src, dst)     # again each time: the source may have changed
          let cSrc = binNim.parentDir() / c.file
          if cSrc notin kernelCSources: kernelCSources.add cSrc
        # The modules this program is made of, as emitted; one with a body of its
        # own in Nim (`impl: nim`) may use the runtime in ways not seen here.
        var emittedNim = @[binNim]
        for lm in prog:
          if lm.m.id != m.id: emittedNim.add outDir / (nameOf(lm.id) & ".nim")
          for d in lm.m.decls:
            if d != nil and d.kind == dkExtern and
               d.mixinMembers.anyIt(it.kind == dkFn and it.externImpl.len > 0):
              emittedNim.add ""
        # Nim's own defects end the program too, so no caller need look for
        # one. Tuck's checks are the runtime's (tuckStop); what is left is
        # Nim written by hand (`impl: nim`). A library's exports do look: Nim
        # says a defect on stderr, which on Android goes nowhere.
        let panicFlag = if libBuild: "" else: "--panics:on "
        let nimOpts = "nim c --hints:off --warnings:off --mm:none -d:useMalloc --exceptions:goto " & panicFlag & nimFlags & asyncFlags & osDefine(emittedNim) &
                     prog.cLibraries.mapIt(" --passL:" & quoteShell("-l" & it)).join &
                     (if prog.cSources.len > 0: " --passC:" & quoteShell("-I" & shimIncludeDir()) else: "") &
                     # The gate makes the shared scheduler safe, which Nim cannot see.
                     (if libGated: " -d:tuckLib --threadAnalysis:off" else: "") &
                     systemSlotFlags &
                     nimDefinesFor(actorPolicy) & invFlag &
                     speedFlags &
                     (if android != aaNone: androidNimFlags(android, binBase) else: "") &
                     " --nimcache:" & quoteShell(nimCache) &
                     " -o:" & quoteShell(binPath)
        let nimCmd = (if "--debug-lines" in opts: withTuckLines(nimOpts) else: nimOpts) &
                     " " & quoteShell(binNim)
        let nimT0 = epochTime()
        let byFtlc = devBuild(opts) and ftlcBuilds(nimCmd.replace(fastCC, nimFlags(ftlcExe())),
                                                   if nimNeedsStacks(emittedNim): NeedsStacks else: "")
        let rc = if byFtlc: 0 else: execShellCmd(nimCmd)
        let buildMs = (epochTime() - nimT0) * 1000
        if rc != 0: die("tuck: nim compilation failed")
        if kernel != ktNone:
          let module = linkKernelModule(kernel, binBase, nimCache, outDir,
                                        getAppDir(), kernelCSources)
          if module == "": die("tuck: linking the " & $kernel & " module failed")
          echo "built ", module, "  (", $kernel, ", ", getFileSize(module) div 1024, " KB)"
        else:
          echo "built ", binPath, "  ", reportBuild(binPath, buildMs)
      of bkOdin:
        let odinExe = if findExe("odin") != "": findExe("odin")
                      elif fileExists("/home/kl/apps/Odin/odin"): "/home/kl/apps/Odin/odin"
                      else: ""
        if odinExe == "":
          echo "tuck: odin not found on PATH — skipping Odin build"
        elif board.name != "":
          let elf = outDir / binBase
          let odT0 = epochTime()
          if not buildOdinForBoard(board, outDir, elf, odinExe, binds, bindPaths,
                                   atBuffers, "--debug-lines" in opts, cObjects,
                                   release = wantRelease, sizing = metalSize.odinSizingFlags):
            die("tuck: odin compilation for --board:" & board.name & " failed")
          echo "built ", elf, "  ", reportBuild(elf, (epochTime() - odT0) * 1000)
        else:
          # Odin builds a DIRECTORY (the package), not a single file, and
          # wants the entry file named after nothing in particular — the
          # emitted <base>.odin plus tuckrt/ and mod_*/ are already there.
          let odinBin = if libBuild: outDir / libFileName(libReport["module"].getStr)
                        else: outDir / (binBase & "_odin")
          # -o:none is Odin's fastest path; -o:speed is the release build.
          let odinOpt = (if wantRelease: "-o:speed -define:TUCK_RELEASE=true" else: "-o:none") &
                        (if "--native" in opts: " -microarch:native" else: "")
          # TUCK_ODIN_EXTRA: flags appended verbatim. The test suite sets
          # `-thread-count:1` — Odin's threaded checker crashes itself now
          # and then (tests/harness.nim, OdinThreads).
          # Android: objects, linked below by the NDK (androidOdinLink).
          let odinObjDir = outDir / "odin-obj"
          if android != aaNone:
            removeDir(odinObjDir)
            createDir(odinObjDir)
          let odinCmd = (if android != aaNone: androidOdinCmdPrefix() else: "") &
                        quoteShell(odinExe) & " build " & quoteShell(outDir) &
                        " " & odinOpt &
                        (if android != aaNone:
                           " -out:" & quoteShell(odinObjDir / "lib.o") &
                           " -build-mode:object -reloc-mode:pic" &
                           androidOdinFlags(android, binBase)
                         elif libBuild: " -out:" & quoteShell(odinBin) & " -build-mode:shared"
                         else: " -out:" & quoteShell(odinBin)) &
                        (if noInvariants: " -define:tuckNoInvariants=true" else: "") &
                        # What the program's C files link (#pragma comment).
                        (if prog.cLibraries.len > 0:
                           " -extra-linker-flags:" &
                             quoteShell(prog.cLibraries.mapIt("-l" & it).join(" "))
                         else: "") &
                        odinDefinesFor(actorPolicy) &
                        (if libGated: " -define:TUCK_LIB=true" else: "") &
                        " " & getEnv("TUCK_ODIN_EXTRA")
          let odT0 = epochTime()
          let odRc = execShellCmd(odinCmd)
          let odMs = (epochTime() - odT0) * 1000
          if odRc != 0:
            # `die`, not `echo`. Printing and carrying on meant `tuck b --odin`
            # exited 0 with a failed host compile, so every suite assertion
            # that reads the exit code was blind to it — the Nim arm has always
            # used `die`. See the D arm below for what that cost.
            die("tuck: odin compilation failed")
          elif android != aaNone and execShellCmd(androidOdinLink(android, odinObjDir,
                                       outDir / "tuckrt" / "minicoro.a", odinBin)) != 0:
            die("tuck: linking the Odin objects for " & $android & " failed")
          else:
            echo "built ", odinBin, "  ", reportBuild(odinBin, odMs)
      of bkDlang:
        # A library stays with LDC, whose link line below keeps it self-contained.
        let dmdExe = if android != aaNone: findExe("ldmd2")   # LDC: the only Android D
                     else: dCompiler(fastCode = wantRelease or libBuild)
        if board.name != "":
          var implDirs: seq[string]
          for lm in prog:
            for d in lm.m.decls:
              if d == nil or d.kind != dkExtern: continue
              for mem in d.mixinMembers:
                if mem.kind != dkFn or not mem.isExtern: continue
                for (be, module) in mem.externImpl:
                  if be == "d" and (parentDir(lm.path) / module.parentDir()) notin implDirs:
                    implDirs.add parentDir(lm.path) / module.parentDir()
          let elf = outDir / binBase
          let dT0 = epochTime()
          writeDSizing(metalSize, outDir)
          if not buildDForBoard(board, outDir, outDir / (base & ".d"), elf, implDirs,
                                binds, bindPaths, atBuffers, "--debug-lines" in opts,
                                cObjects, release = wantRelease):
            die("tuck: D compilation for --board:" & board.name & " failed")
          echo "built ", elf, "  ", reportBuild(elf, (epochTime() - dT0) * 1000)
        elif dmdExe == "":
          echo "tuck: no D compiler (ldmd2 or dmd) on PATH — skipping D build"
        else:
          let dBin = if libBuild: outDir / libFileName(libReport["module"].getStr)
                     else: outDir / (binBase & "_d")
          # -i compiles imported modules (mod_*.d, tuck_rt.d) automatically;
          # -O -release is the fast-code build, default is the fast build.
          # -inline: dmd inlines nothing across modules without it, and every
          # `xs[i]` is a call into tuck_rt.d (benches/game, SCORES.md).
          # -flto: every emitted fn is public to D, so LDC cannot tell that one
          # is called from a single place and leaves it a call. It needs gold,
          # whose plugin LDC ships.
          let ldcLto = wantRelease and not libBuild and hostOS == "linux" and
                       not extractFilename(dmdExe).startsWith("dmd") and
                       findExe("ld.gold") != ""
          let dOpt = (if wantRelease: " -O -release -inline" else: "") &
                     (if ldcLto: " -flto=full" else: "") &
                     (if "--native" in opts and wantRelease: " -mcpu=native" else: "") &
                     (if wantRelease or libBuild or not extractFilename(dmdExe).startsWith("dmd"): ""
                      else: dmdFastLinker())
          # Objects built from vendored C sources ride on the command line:
          # dmd's pragma(lib) is for SYSTEM libraries and would turn a path
          # into a -l<path> the linker cannot resolve.
          # Only the objects THIS build made, never a sweep of the output tree:
          # that picked up Nim's .nimcache objects and stale build products.
          let cObjs = cObjects.mapIt(" " & quoteShell(it)).join
          # The coroutine engine's C archive, linked when it is present —
          # dmd -i pulls in tuck_coro.d, whose extern(C) declarations this
          # resolves.
          let mcoA = outDir / "minicoro.a"
          let mcoArg = (if fileExists(mcoA): " " & quoteShell(mcoA) else: "") &
                       (if libGated: " " & quoteShell(outDir / "tuck_gate.o") else: "")
          # `impl: d "..."` modules. Unlike Nim's `import ./shim/x` or
          # Odin's `import "./shim"` (both a path baked into the import
          # itself), a D `import` is a bare module name resolved only
          # through `-I` search paths — so the shim's directory rides the
          # dmd command line instead of anything rebased or copied. `m` here
          # is the pre-rebase tree (shared across all three backends' build
          # phase), so `module` is still author-relative to `path`, exactly
          # like `externLib` above.
          var implDirs: HashSet[string]
          # Every module's, each against its OWN file: a shim named by an
          # imported module sits beside that module, not beside the entry (A82).
          for lm in prog:
            for d in lm.m.decls:
              if d == nil or d.kind != dkExtern: continue
              for mem in d.mixinMembers:
                if mem.kind != dkFn or not mem.isExtern: continue
                for (backend, module) in mem.externImpl:
                  if backend != "d": continue
                  implDirs.incl(parentDir(lm.path) / module.parentDir())
          var implIArgs = ""
          for dir in implDirs: implIArgs.add(" -I" & quoteShell(dir))
          # TUCK_DMD_EXTRA: flags appended verbatim (`-version=tuckTrack`
          # makes the program report what it never freed, exit code 90).
          if actorPolicy.mode == amBatch:
            writeFile(outDir / "tuck_batch.d", dBatchModule(actorPolicy))
          if actorPolicy.mode == amPool:
            writeFile(outDir / "tuck_workers.d", dPoolModule(actorPolicy))
          let dInv = (if noInvariants: " -version=tuckNoInvariants" else: "") &
                     dDefinesFor(actorPolicy) &
                     (if libGated: " -version=TuckLib" else: "") &
                     " " & getEnv("TUCK_DMD_EXTRA")
          let dCmd = quoteShell(dmdExe) & " -i" & dOpt & dInv &
                     (if libBuild: " -shared -fPIC" else: "") &
                     # LDC links its runtime shared into a -shared build, tying the
                     # library to that LDC's install; static, it stands alone (as dmd's).
                     (if libBuild and extractFilename(dmdExe).startsWith("ldmd"):
                        " -link-defaultlib-shared=false" else: "") &
                     # Only the C interface is exported, so the linker drops
                     # the static runtime it does not reach (7 MB -> 1.3 MB).
                     (if libBuild: " -L--exclude-libs=ALL -L--version-script=" &
                        quoteShell(outDir / "exports.map") else: "") &
                     (if android != aaNone:
                        androidDFlags(android, outDir / "ldc-android.conf") else: "") &
                     " -I" & quoteShell(outDir) & implIArgs &
                     " -of=" & quoteShell(dBin) & " " &
                     quoteShell(outDir / (base & ".d")) & cObjs & mcoArg &
                     prog.cLibraries.mapIt(" -L-l" & it).join
          let dT0 = epochTime()
          let dRc = execShellCmd(dCmd)
          let dMs = (epochTime() - dT0) * 1000
          if dRc != 0:
            # `die`, not `echo`. This is why a broken D emission sat in the
            # corpus green: `tuck b --dlang` reported the dmd error on stdout
            # and then exited 0, so d_backend's example sweep could not see it.
            die("tuck: dmd compilation failed")
          else:
            echo "built ", dBin, "  ", reportBuild(dBin, dMs)
      of bkC:
        if board.name != "":
          let elf = outDir / binBase
          let bT0 = epochTime()
          if not buildCForBoard(board, outDir, outDir / (base & ".c"), elf, cProgram.ownFiles(outDir),
                                binds, bindPaths, atBuffers, metalSize, wantRelease, noInvariants):
            die("tuck: C compilation for --board:" & board.name & " failed")
          echo "built ", elf, "  ", reportBuild(elf, (epochTime() - bT0) * 1000)
          echo "OK (", elapsedMs(t0), ")"
          quit(0)
        if kernelBuildTarget != ktNone:
          let missing = kernelToolsMissing(kernelBuildTarget)
          if missing != "": die("tuck: --target:" & $kernelBuildTarget & " needs " & missing)
          let objs = kernelCObjects(kernelBuildTarget, outDir / (base & ".c"), outDir, noInvariants)
          if objs == "": die("tuck: C compilation for --target:" & $kernelBuildTarget & " failed")
          let module = linkKernelModule(kernelBuildTarget, binBase, objs, outDir, getAppDir(),
                                        cProgram.ownFiles(outDir))
          if module == "": die("tuck: linking the " & $kernelBuildTarget & " module failed")
          echo "built ", module, "  (", $kernelBuildTarget, ", ", getFileSize(module) div 1024, " KB)"
          echo "OK (", elapsedMs(t0), ")"
          quit(0)
        let cBin = if libBuild: outDir / libFileName(libReport["module"].getStr)
                   else: outDir / (binBase & "_c")
        let cT0 = epochTime()
        let androidT = androidTargetOf(opts)
        if androidT != aaNone:
          let missing = androidToolsMissing(androidT)
          if missing != "": die("tuck: --target:" & $androidT & " needs " & missing)
        let cmd = cBuildCommand(cProgram, outDir / (base & ".c"), cBin,
                                release = wantRelease, native = "--native" in opts,
                                noInvariants = noInvariants, debug = debugging,
                                exports = (if libBuild: outDir / "exports.map" else: ""),
                                compiler = (if androidT != aaNone: ndkClang(androidNdk(), androidT)
                                            else: "")) & androidCFlags(androidT, binBase)
        let byFtlc = devBuild(opts) and
          ftlcBuilds(cBuildCommand(cProgram, outDir / (base & ".c"), cBin, release = false, native = false,
                                   noInvariants = noInvariants, compiler = ftlcExe()),
                     if cProgram.usesStack: NeedsStacks else: "")
        if cmd == "" and not byFtlc: die("tuck: no C compiler (tcc, clang, gcc or cc) on PATH")
        if not byFtlc and execShellCmd(cmd) != 0: die("tuck: C compilation failed")
        echo "built ", cBin, "  ", reportBuild(cBin, (epochTime() - cT0) * 1000)
    echo "OK (", elapsedMs(t0), ")"
  else:
    usage()
