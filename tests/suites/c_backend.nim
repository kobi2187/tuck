## The C backend (`--c`, compiler/codegen/c/).
##
## Most of what it is held to is not here: every `hostRuns`, `hostBuilds` and
## `odinTracked` in the tree has a C leg (harness.cLeg), which drops out only
## where the backend says it has no code for a construct yet. This suite holds
## what is C's own: the refusals, C's traps (evaluation order, `break` inside a
## `switch`, trigraphs, octal), the C compilers it is meant for, the examples.
import std/[os, strutils]
import ../harness

proc cScript(t: var T, name, script: string, want = 0, says = "") =
  ## Run `script` in the snippet's folder: its exit code, and what it prints.
  let r = t.needCmd(@["sh", "-c", "cd " & t.curDir & " && " & script], verb = vBuild)
  if t.phase == pCollect: return
  if t.skippedCmd(r): t.skip name; return
  let (rc, output) = t.resultOf(r)
  if rc != want: t.no name, "exit " & $rc & ", want " & $want & ": " & output.strip
  elif says notin output: t.no name, "does not say `" & says & "`: " & output.strip
  else: t.ok name

proc tuckC(t: T, flags = "", dir = "o"): string =
  absolutePath("./tuck") & " b t.tuck --c -o:" & dir & " --root:" & t.root & " " & flags &
    " > log 2>&1 || { cat log; exit 99; }; "

proc refusals(t: var T) =
  t.src """
task work({n: int}) -> int [io]:
  n echo
  return n

fn main() -> int [io]:
  let r = {n: 3} work
  return r
"""
  t.cScript "a coroutine per task is refused", absolutePath("./tuck") &
            " c t.tuck --c --concurrency:stackful -o:o --root:" & t.root, 1,
            "C backend does not yet support tasks under --concurrency:stackful"
  # A release build has an allocator of its own; the app keeps its own `malloc`.
  t.src """
public:
  twice

fn twice({n: int}) -> int:
  return n * 2
"""
  for flag in ["", " --odin", " --dlang", " --c"]:
    t.cScript "--lib --release" & flag & " does not replace the app's malloc",
      # Side by side, so each has a folder of its own.
      "mkdir -p lib" & flag.strip & " && cd lib" & flag.strip & " && " &
      absolutePath("./tuck") & " b ../t.tuck --lib --release" & flag & " -o:o --root:" & t.root &
      " > log 2>&1 || { cat log; exit 99; }; nm -D --defined-only o/libt*.so | grep -wE 'malloc|free|calloc|realloc'; [ $? = 1 ]"
  # An actor in a long handler: main goes on, and a ping says it is busy. Under
  # `single` the handler would run inside the ping. Nothing is left unfreed.
  t.src """
import str
import time

actor Slow [queue: 4]:
  done: int = 0
  name: str = ""

  on grind({ms: u32}) [io]:
    {ms: ms} time::sleepMs
    name = "ground " + ms.toStr
    done += 1

fn over() -> bool:
  return Slow.done == 1

fn main() -> int [io]:
  Slow send grind {ms: 300}
  if Slow.alive {withinMs: 50}:
    return 1
  if Slow.done != 0:
    return 2
  Slow.waitUntil {pred: :over}
  if not Slow.alive {withinMs: 1000}:
    return 3
  let n = Slow.name
  if n != "ground 300":
    return 4
  return 42
"""
  t.cScript "--actors:thread: an actor works while main goes on", "export TUCK_C_EXTRA=-DTUCK_TRACK; " &
            t.tuckC("--actors:thread") & " o/t_c", 42, ""
  # A352, with a thread per actor.
  t.src """
import sys
import time

actor Idle [queue: 4]:
  n: int = 0

  on add({k: int}):
    n += k

fn main() -> int [io]:
  Idle send add {k: 1}
  {ms: 20} time::sleepMs
  {number: 15} sys::watchSignal
  let r = {line: "kill -TERM $PPID"} sys::runCommand
  let s = {timeoutMs: 1000} sys::nextSignal
  if not s.ok:
    return 2
  if s.value.number == 15:
    return 5
  return 1
"""
  t.cScript "--actors:thread: a signal a program awaits does not end it",
            t.tuckC("--actors:thread --max-fn-lines:0") & " o/t_c", 5, ""
  t.src "fn main() -> int:\n  return 0\n"
  t.cScript "two targets at once are refused", absolutePath("./tuck") &
            " c t.tuck --c --dlang -o:o", 1, "mutually exclusive"
  # What an Android library does without a device: a line is one logcat record,
  # a stop says why there, and a child process starts by `fork` (Android 8 has
  # no posix_spawn). Built for this machine, with a log that prints.
  t.src """
import console
import str
import sys

fn main() -> int [io]:
  {text: "one "} console::print
  let c = {argv: "sh\0-c\0cat; exit 7"} sys::spawnProcess
  let w = {fd: c.input, data: "hello"} sys::fdWrite
  {fd: c.input} sys::fdClose
  let o = {fd: c.output, max: 100} sys::fdRead
  let r = {pid: c.pid} sys::waitProcess
  {text: o.data + r.code.toStr + w.sent.toStr} console::printLine
  let gone = {argv: "/no/such/program"} sys::spawnProcess
  let xs = [1, 2]
  return xs[gone.pid]
"""
  t.addFile "android/log.h", """
#include <stdio.h>
enum { ANDROID_LOG_INFO = 4, ANDROID_LOG_ERROR = 6 };
static int __android_log_write(int p, const char *t, const char *s) { return printf("<%d %s %s>", p, t, s); }
"""
  t.cScript "on Android a line is one log record and a child starts by fork",
            "export TUCK_CC=gcc TUCK_C_EXTRA='-D__ANDROID__ -I.'; " & t.tuckC & "./o/t_c",
            1, "<4 tuck one hello75><6 tuck at: index -1 out of bounds"
  let onBoard = absolutePath("./tuck") & " c t.tuck --c --board:lm3s6965evb -o:o --root:" & t.root
  t.src """
import time

fn main() -> int [io]:
  {ms: 5} time::sleepMs
  return 0
"""
  t.cScript "what needs an operating system is refused on a board", onBoard, 1,
            "[TK-TG01]: 'sleepMs' needs a clock, which a program on a board does not have"
  t.src """
resources:
  file [cap: 2, on_finish: flush]

fn main() -> int:
  return 0
"""
  t.cScript "...and so is a resource the system would flush", onBoard, 1,
            "[TK-TG01]: `on_finish` of 'file' calls the operating system, and there is none on a board"
  t.src """
fn main() -> int:
  let big = {n: 2147483647} bump
  return big

fn bump({n: int}) -> int:
  return n + 1
"""
  t.cScript "an int is the board's word, and each statement names its Tuck line",
            onBoard & " && grep -q 'static int32_t tuckˑfnˑbump(int32_t n)' o/t.c" &
            " && grep -q '^#line 6 .*t.tuck' o/t.c && echo LINES", 0, "LINES"
proc languageTraps(t: var T) =
  t.src """
fn say({n: int}) -> int [io]:
  n echo
  return n

fn sum3({a: int, b: int, c: int}) -> int:
  return a + b * 10 + c * 100

fn main() -> int [io]:
  let s = {a: 1 say, b: 2 say, c: 3 say} sum3
  let xs = [4 say, 5 say]
  if (6 say) + (7 say) != 13: return 1
  return s - 300 + xs.len
"""
  t.hostRuns "arguments, items and operands run left to right", 23, "1\\n2\\n3\\n4\\n5\\n6\\n7"

  t.src """
import str

fn main() -> int [io]:
  let s = "a??=b\07" + "7\\\"\t|"
  s echo
  if 010 != 10: return 1
  return s.len
"""
  t.hostRuns "text and numbers mean what Tuck says, not what C would", 12, "a\\?\\?=b"

  t.src """
fn half({n: int}) -> int:
  return n /i 2

fn main() -> int:
  var n = 40
  var turns = 0
  for n > 0 and ({n: n} half) > 2:
    n = {n: n} half
    turns = turns + 1
  let big = if n > 100: 1 elif n > 4: 2 else: 3
  return turns * 10 + big
"""
  t.hostRuns "a loop's test and an if's value", 32

proc compilers(t: var T) =
  t.src """
import seq
import fs
import sys

type Shape:
  | Dot
  | Disc({r: f64})
  | Named({text: str})

fn area({s: Shape}) -> f64:
  match s:
    Dot: return 0.0
    Disc: return s.r * s.r * 3.0
    Named: return 1.0

fn main() -> int [io]:
  var all: Seq[Shape] = []
  let disc = {r: 2.0} Shape.Disc
  let named = {text: "x" + "y"} Shape.Named
  all = {items: all, value: disc} push
  all = {items: all, value: named} push
  all = {items: all, value: Shape.Dot} push
  var total = 0.0
  for s in all:
    total = total + ({s: s} area)
  let w = {path: "cc_out.txt", content: "hello"} writeFile
  if not w.ok: return 1
  let r = {path: "cc_out.txt"} readFile
  if r.ok:
    if r.value.content != "hello": return 2
  let gone = {path: "cc_out.txt"} removeFile
  if not gone.ok: return 3
  let missing = {path: "cc_out.txt"} readFile
  if missing.ok: return 4
  if ({line: "exit 3"} runCommand) != 3: return 5
  return total ~int
"""
  for cc in ["tcc", "gcc", "clang"]:
    let label = cc & " builds it and it answers the same"
    if findExe(cc) == "":
      if t.phase != pCollect: t.skip label & " (no " & cc & ")"
      continue
    t.cScript label, "export TUCK_CC=" & cc & "; " & t.tuckC("", cc) & cc & "/t_c", 13
    if cc == "tcc": continue
    t.cScript "..." & cc & " --release too", "export TUCK_CC=" & cc & "; " &
              t.tuckC("--release --max-fn-lines:0 --max-complexity:0", cc & "r") & cc & "r/t_c", 13
  t.cScript "nothing it made is left at exit", "export TUCK_C_EXTRA=-DTUCK_TRACK; " &
            t.tuckC("", "tr") & "tr/t_c", 13

proc examples(t: var T) =
  ## The examples whose constructs it has code for, with the exit codes
  ## d_backend runs them for.
  t.src "fn main() -> int:\n  return 0\n"
  const runs = """24-stdlib:0 31-fnsig-callback:42 33-ffi-zlib:0 34-ffi-cstring:0 35-ffi-struct:0
36-ffi-enum-callback:0 37-ffi-handle:0 38-division:0 39-if-match-expr:0
40-saturating:0 41-tostr-concat:0 44-recursive-tree:0 43-literal-payload:40
13-arena-mem:55 25-pools:4 47-resource-registry:17 48-slab-references:0
45-intersection:3 46-h264-driver:41"""
  for w in runs.splitWhitespace:
    let (base, code) = (w.split(':')[0], w.split(':')[1].parseInt)
    t.cScript "example " & base & " runs", absolutePath("./tuck") & " b " &
      absolutePath("examples" / base & ".tuck") & " --c -o:" & base & " > " & base &
      ".log 2>&1 || { cat " & base & ".log; exit 99; }; " & base & "/*_c", code

proc shims(t: var T) =
  ## `impl: c "./shim/x"`: a C file of the program's own (tuck_shim.h).
  t.src """
extern [impl: c "./my-shims/words"]:
  fn shout({text: str}) -> str
  fn evens({upTo: int}) -> Seq[int]

fn main() -> int:
  let s = {text: "a" + "b"} shout
  let xs = {upTo: 6} evens
  if s != "ab!": return 1
  return xs[2] * 10 + xs.len
"""
  t.addFile "my-shims/words.c", """
#include "tuck_shim.h"
#include <math.h>
#pragma comment(lib, "m")
tk_str tuck_shout(tk_str text) { return tk_str_cat(text, TK_LIT("!")); }
tk_seq tuck_evens(int64_t upTo) {
  int64_t r[8], n = 0;
  for (int64_t i = 0; i < upTo; i += 2) r[n++] = i;
  return tk_seq_of(r, n, sizeof *r);
}
"""
  t.cScript "a C shim's text and sequence cross, and are freed",
    "TUCK_C_EXTRA=-DTUCK_TRACK " & absolutePath("./tuck") & " b t.tuck --c -o:o --root:" &
    t.root & " > log 2>&1 || { cat log; exit 99; }; o/t_c", 43
  t.src """
extern [impl: nim "std/strutils"]:
  fn startsWith({s: str, prefix: str}) -> bool

fn main() -> int:
  if {s: "ab", prefix: "a"} startsWith: return 0
  return 1
"""
  t.cScript "a shim with no C module is refused by name", absolutePath("./tuck") &
    " c t.tuck --c -o:o --root:" & t.root, 1, "C backend does not yet support the extern 'startsWith'"

proc run*(t: var T) =
  t.refusals()
  t.languageTraps()
  t.compilers()
  t.shims()
  t.examples()
  # A430 (#400): C leaves the order of a call's arguments open. clang and tcc
  # run them from the left, as Tuck does; gcc from the right, which read `k.n`
  # before `k.bump` had run in `k.bump * k.n`.
  t.src """
import console
import str

type Pair = {a: int, b: int}

object C:
  n: int
  xs: Seq[int]
  fn next() -> int:
    self.n = self.n + 1
    self.xs[0] = self.n
    return self.n
  fn twice() -> int:
    return self.next * 10 + self.n

fn join({a: int, b: int, c: int}) -> int:
  return a * 100 + b * 10 + c

fn cond({c: C}) -> int:
  var k = c
  var turns = 0
  for k.next + k.n < 24:
    turns += 1
  if turns == 99:
    return 1
  elif k.next - k.n != 0:
    return 2
  if turns == 4 and k.next == k.n:
    return 0
  return 3

fn main() -> int [io]:
  var c = {n: 0, xs: [0, 5]} C
  if c.next * 10 + c.n != 11:
    return 1
  if c.next * 10 + c.xs[0] != 22:
    return 2
  if c.twice != 33:
    return 3
  let q = [c.next, c.n]
  if q[0] != q[1]:
    return 5
  let w = c.next.toStr + "-" + c.n.toStr
  if w != "5-5":
    return 7
  if c.next != c.n:
    return 8
  let few = [1, 2, 3]
  if few[c.next - c.n] != 1:
    return 9
  let left = {c: c} cond
  if left != 0:
    return 20 + left
  return 42
"""
  for cc in ["gcc", "clang", "tcc"]:
    if findExe(cc) == "":
      if t.phase != pCollect: t.skip "A430: evaluation order under " & cc & ": it is not installed"
      continue
    t.cScript "A430: a read after a call is the value it left, by " & cc,
      "TUCK_CC=" & cc & " " & absolutePath("./tuck") & " b t.tuck --c -o:order-" & cc &
      " --root:" & t.root & " > log-" & cc & " 2>&1 || { cat log-" & cc & "; exit 99; }; ./order-" & cc & "/t_c", 42

  t.finish()
