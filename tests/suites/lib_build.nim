## `tuck build --lib`: a Tuck module as a shared library with a C interface
## (docs/android/DESIGN.md step 2, compiler/lib_target.nim).
##
## The proof is a C program: it links `lib<module>.so`, starts the runtime
## with `tuck_<m>_init` (twice: it must be idempotent), calls every export
## kind the boundary carries — integers, floats, bool, `str` both ways,
## `Seq[u8]`, `!T` both outcomes — and exits with the number of the first
## check that failed. Its declarations are the header `tuck gen --with:c-header`
## writes (step 3), compiled with every warning an error, so a header that
## disagrees with the library's ABI fails here too.

import std/[os, strutils]
import ../harness

const CallerC = """
#include <string.h>
#include "t.h"
int main(void) {
  tuck_t_init();
  tuck_t_init();
  if (tuck_t_onTap(2, 3) != 5) return 1;
  TuckStr r = tuck_t_greet((TuckStr){"bob", 3});
  if (r.len != 9 || memcmp(r.data, "hello bob", 9) != 0 || r.data[9] != 0) return 2;
  tuck_t_free((void*)r.data);
  int64_t v = 0;
  if (tuck_t_parse((TuckStr){"7", 1}, &v) != 0 || v != 42) return 3;
  /* a 32-bit code (#252), and never one that reads as absent (-1) */
  if (tuck_t_parse((TuckStr){"", 0}, &v) <= 65535) return 4;
  uint8_t b[] = {1, 2, 250};
  if (tuck_t_total((TuckBytes){b, 3}) != 253) return 5;
  if (tuck_t_scale(1.5, 4) != 6.0) return 6;
  if (!tuck_t_isEven(4) || tuck_t_isEven(5)) return 7;
  tuck_t_touch();
  return 0;
}
"""

const HostC = """
#include <stdlib.h>
#include <string.h>
#include "t.h"
static TuckStr userName(int64_t id) {
  const char* n = id == 7 ? "ada" : "?";
  char* p = malloc(strlen(n));
  memcpy(p, n, strlen(n));
  return (TuckStr){p, (int64_t)strlen(n)};
}
static int64_t addHost(int64_t a, int64_t b) { return a * 10 + b; }
int main(void) {
  tuck_t_init();
  tuck_t_Host h = {.addHost = addHost, .userName = userName};
  tuck_t_install(&h);
  TuckStr r = tuck_t_greetUser(7);
  if (r.len != 6 || memcmp(r.data, "hi ada", 6) != 0) return 1;
  tuck_t_free((void*)r.data);
  if (tuck_t_sum3(1, 2, 3) != 15) return 2;
  return 0;
}
"""

const PanicC = """
#include <stdint.h>
#include <string.h>
#include "t.h"
int main(int argc, char** argv) {
  tuck_t_init();
  if (argc > 1 && strcmp(argv[1], "host") == 0) {
    TuckStr r = tuck_t_greetUser(7);   /* no install: the slot is empty */
    return (int)r.len;
  }
  if (argc > 1 && strcmp(argv[1], "less") == 0)
    return (int)tuck_t_less(INT64_MIN);
  return (int)tuck_t_pick(5);          /* three elements */
}
"""

# Tasks and an actor behind the interface. A host fn that only a handler calls
# is in the report (A349), and actors run between calls (A350): `logged` is only
# asked, so nothing but the library itself can have moved it.
const AsyncLib = """
import time

public:
  addUp
  nap
  later
  note
  logged
  settled
  bounce
  leaf

extern:
  fn onSum({n: int}) -> void [io]
  fn onEvent({n: int}) -> int [io]

actor Log [queue: 4, on_full: wait]:
  count: int = 0
  sum: int = 0

  on add({n: int}) [io]:
    sum += n
    count += 1
    if count % 1000 == 0:
      {n: sum} onSum

task twice({n: int}) -> {v: int} [io]:
  return {v: n * 2}

task napper({ms: int}) -> {v: int} [io]:
  {ms: ms ~u32} time::sleepMs
  return {v: ms}

task poster({n: int}) -> {v: int} [io]:
  {ms: 5} time::sleepMs
  Log send add {n: n}
  return {v: 0}

fn addUp({n: int}) -> int [io]:
  var s = 0
  for i in 1 .. n:
    let r = {n: i} twice
    s += r.v
  return s

fn nap({ms: int}) -> int [io]:
  let r = {ms: ms} napper
  return r.v

fn later({n: int}) [io]:
  {n: n} poster

fn note({n: int}) [io]:
  Log send add {n: n}

fn logged() -> int:
  return Log.count

fn all() -> bool:
  return Log.count >= 2001

fn settled() -> int [io]:
  Log.waitUntil {pred: :all}
  return Log.sum

fn bounce({n: int}) -> int [io]:
  let back = {n: n} onEvent
  return back + 1

fn leaf({n: int}) -> int [io]:
  let r = {ms: 1} napper
  return n * 10 + r.v
"""
const AsyncC = """
#define _DEFAULT_SOURCE
#include "t.h"
#include <pthread.h>
#include <unistd.h>
static int64_t sums, last;
static void on_sum(int64_t n) { sums++; last = n; }
static void *other(void *a) { int64_t *v = a; *v = tuck_t_leaf(*v); return 0; }
/* The app calls back in while Tuck is calling it: on this thread, and on
   another that it waits for. */
static int64_t on_event(int64_t n) {
  int64_t v = n + 1;
  pthread_t t;
  if (pthread_create(&t, 0, other, &v) != 0) return -1;
  pthread_join(t, 0);
  return tuck_t_leaf(n) + v;
}
static void *noter(void *a) { (void)a; for (int i = 0; i < 500; i++) tuck_t_note(1); return 0; }
static void *adder(void *a) {
  int64_t *r = a;
  *r = tuck_t_nap(20);
  for (int i = 0; i < 20; i++) *r += tuck_t_addUp(100);
  return 0;
}
int main(void) {
  tuck_t_Host h = {.onSum = on_sum, .onEvent = on_event};
  tuck_t_init();
  tuck_t_init();
  tuck_t_install(&h);
  if (tuck_t_addUp(100) != 10100) return 1;
  tuck_t_later(5);
  for (int i = 0; tuck_t_logged() == 0; i++) {
    if (i == 500) return 2;                 /* nothing runs between calls */
    usleep(10000);
  }
  pthread_t t[8];
  int64_t r[4];
  for (int i = 0; i < 4; i++)
    if (pthread_create(&t[i], 0, noter, 0) || pthread_create(&t[4 + i], 0, adder, &r[i])) return 3;
  if (tuck_t_settled() != 2005) return 4;
  for (int i = 0; i < 8; i++) pthread_join(t[i], 0);
  for (int i = 0; i < 4; i++) if (r[i] != 202020) return 5;
  if (sums != 2 || last != 2004) return 6;
  if (tuck_t_bounce(3) != 73) return 7;
  return 0;
}
"""
# Which thread each call back into the app arrives on (#316): the call's own code
# on the thread that made the call, also after a wait; a task's or an actor's on
# the library's. A task that waits for what never comes takes no processor time.
const WhereLib = """
import time

public:
  direct
  waits
  leaves
  never

extern:
  fn mark({n: int}) -> void [io]

actor Log:
  count: int = 0
  on add({n: int}) [io]:
    count += n
    {n: 40} mark

fn many() -> bool:
  return Log.count > 1000

task work({n: int}) -> {v: int} [io]:
  {n: n} mark
  {ms: 5} time::sleepMs
  {n: n + 1} mark
  return {v: n}

task waiter() [io]:
  Log.waitUntil {pred: :many}

fn direct() [io]:
  {n: 1} mark
  {ms: 5} time::sleepMs
  {n: 2} mark
  Log send add {n: 1}

fn waits() -> int [io]:
  let r = {n: 10} work
  let v = r.v
  {n: 12} mark
  return v

fn leaves() [io]:
  {n: 20} work
  {n: 22} mark

fn never() [io]:
  waiter
"""
const WhereC = """
#define _GNU_SOURCE
#include "t.h"
#include <pthread.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
static pthread_t app, lib;
static int app_said[64], lib_said[64];      /* times each mark was made there */
static void on_mark(int64_t n) {
  if (pthread_equal(pthread_self(), app)) { __atomic_add_fetch(&app_said[n], 1, __ATOMIC_SEQ_CST); return; }
  if (__atomic_load_n(&lib_said[10], __ATOMIC_SEQ_CST) == 0) lib = pthread_self();
  if (!pthread_equal(pthread_self(), lib)) exit(9);   /* the library has one */
  __atomic_add_fetch(&lib_said[n], 1, __ATOMIC_SEQ_CST);
}
static int only(int *here, int *there, int n) {
  for (int i = 0; __atomic_load_n(&here[n], __ATOMIC_SEQ_CST) == 0; i++) {
    if (i == 500) return 0;
    usleep(10000);
  }
  return here[n] == 1 && there[n] == 0;
}
int main(void) {
  tuck_t_Host h = {.mark = on_mark};
  app = pthread_self();
  tuck_t_init();
  tuck_t_install(&h);
  if (tuck_t_waits() != 10) return 1;
  if (!only(lib_said, app_said, 10) || !only(lib_said, app_said, 11)) return 2;
  if (!only(app_said, lib_said, 12)) return 3;
  tuck_t_direct();
  if (!only(app_said, lib_said, 1) || !only(app_said, lib_said, 2)) return 4;
  if (!only(lib_said, app_said, 40)) return 5;
  tuck_t_leaves();
  if (!only(app_said, lib_said, 22)) return 6;
  if (!only(lib_said, app_said, 20) || !only(lib_said, app_said, 21)) return 7;
  tuck_t_never();
  clock_t before = clock();
  usleep(400000);
  if (clock() - before > CLOCKS_PER_SEC / 10) return 8;
  return 0;
}
"""

const CoresLib = """
public:
  meet
  met
  tell
  told
  names
  flood
  heard

extern:
  fn onTold({n: int}) -> int [io]

actor Left:
  here: int = 0
  done: int = 0
  on go():
    here = 1
    for Right.here == 0:
      done = 0
    done = 1

actor Right:
  here: int = 0
  done: int = 0
  on go():
    here = 1
    for Left.here == 0:
      done = 0
    done = 1

actor Teller:
  name: str = "nobody"
  sum: int = 0
  on add({n: int}) [io]:
    name = "teller"
    sum += {n: n} onTold

actor Slow [queue: 2, on_full: wait]:
  count: int = 0
  on add({n: int}):
    count += n

fn meet() [io]:
  Left send go
  Right send go

fn met() -> bool:
  return Left.done == 1 and Right.done == 1

fn tell({n: int}) [io]:
  Teller send add {n: n}

fn told() -> int:
  return Teller.sum

fn names() -> int [io]:
  return Teller.name.len

fn flood({n: int}) [io]:
  for i in 1 .. n:
    Slow send add {n: 1}

fn heard() -> int:
  return Slow.count
"""
  ## A library whose actors have a thread each: two that finish only when both
  ## run at once, one that calls the app, and one whose mailbox stays full.

const CoresC = """
#define _DEFAULT_SOURCE
#include "t.h"
#include <pthread.h>
#include <unistd.h>
static pthread_t lib;
static int inside, wrong;
/* Called for an actor: always on the library's thread, one at a time, and it may
   call in and read what the very actor that called it holds. */
static int64_t on_told(int64_t n) {
  if (inside++ != 0) wrong = 1;
  if (n == 1) lib = pthread_self();
  else if (!pthread_equal(lib, pthread_self())) wrong = 2;
  int64_t len = tuck_t_names();
  inside--;
  return len;
}
static void *flooder(void *a) { (void)a; tuck_t_flood(5000); return 0; }
static int soon(int64_t (*got)(void), int64_t want) {
  for (int i = 0; got() != want; i++) {
    if (i == 1000) return 0;
    usleep(5000);
  }
  return 1;
}
static int64_t met(void) { return tuck_t_met(); }
int main(void) {
  tuck_t_Host h = {.onTold = on_told};
  tuck_t_init();
  tuck_t_install(&h);
  tuck_t_meet();                     /* each waits for the other to have begun */
  if (!soon(met, 1)) return 1;
  for (int i = 1; i <= 200; i++) tuck_t_tell(i);
  if (!soon(tuck_t_told, 1200)) return 2;
  if (wrong) return 2 + wrong;
  pthread_t t[4];
  for (int i = 0; i < 4; i++) if (pthread_create(&t[i], 0, flooder, 0)) return 5;
  for (int i = 0; i < 4; i++) pthread_join(t[i], 0);
  if (!soon(tuck_t_heard, 20000)) return 6;
  return 0;
}
"""

proc buildAndCall(t: var T, name, callerC: string, args = "", stops = "",
                  cMode = "", mode = "") =
  ## Build the current snippet as libt.so on each backend, generate its
  ## header, compile `callerC` against both with every warning an error,
  ## and run it (with `args`): it exits with the number of its first failed
  ## check. With `stops`, the call must instead END the process and say
  ## `stops` on stderr. `cMode` is a flag for the C build alone, `mode` one
  ## for every build: each mode has a folder of its own, for they run at once.
  let dir = t.curDir
  writeFile(dir / "main.c", callerC)
  for b in libBackends():
    let bname = name & " [" & b.label & "]"
    if b.missing != "":
      if t.phase != pCollect: t.skipBackend(b, bname)
      continue
    let o = "out" & (b.flag & mode).multiReplace(("-", "_"), (":", "_"), (" ", ""))
    let script = "set -e; cd " & quoteShell(dir) & "; " &
      (if b.pathDir != "": "PATH=" & quoteShell(b.pathDir) & ":$PATH; " else: "") &
      quoteShell(t.root / "tuck") & " b t.tuck --lib " & b.flag &
      (if b.flag == "--c": cMode else: "") & mode & " -o:" & o & " --root:" &
      quoteShell(t.root) & " >build" & o & ".log 2>&1 || { cat build" & o & ".log; exit 90; }; " &
      "test -f " & o & "/libt.so || { cat build" & o & ".log; exit 91; }; " &
      quoteShell(t.root / "tuck") & " gen t.tuck --with:c-header -o:" & o & " --root:" &
      quoteShell(t.root) & " >gen" & o & ".log 2>&1 || { cat gen" & o & ".log; exit 93; }; " &
      "cc -std=c11 -Wall -Wextra -Werror -I" & o & " -o caller" & o & " main.c -L" & o & " -lt -lpthread " &
      "-Wl,-rpath,\"$PWD/" & o & "\" || exit 92; " &
      (if stops == "": "./caller" & o & " " & args
       else: "if ./caller" & o & " " & args & " 2>err" & o & ".txt; then exit 95; fi; " &
             "grep -qF " & quoteShell(stops) & " err" & o & ".txt || { cat err" & o & ".txt; exit 94; }")
    let idx = t.needCmd(@["sh", "-c", script], vRun)
    if t.phase != pCollect:
      if t.skippedCmd(idx): t.skip bname
      elif findExe("cc") == "": t.skip bname & " (no C compiler)"
      else:
        let (rc, text) = t.resultOf(idx)
        if rc == 0: t.ok bname
        else: t.no bname, "exit " & $rc & " (90 build, 91 no .so, 92 compile/link, 93 gen, " &
                          "94 stderr lacks the reason, 95 did not stop, else the caller's failed check)\n" & text

proc run*(t: var T) =
  t.src """
public:
  onTap
  greet
  parse
  total
  scale
  isEven
  touch

type ParseError:
  | Empty

fn onTap({x: int, y: int}) -> int:
  return x + y

fn greet({name: str}) -> str:
  return "hello " + name

fn parse({s: str}) -> !int [io, error: ParseError]:
  if s == "":
    err Empty
  return 42

fn total({b: Seq[u8]}) -> u32:
  var sum: u32 = 0
  for x in b:
    sum = sum + x ^u32
  return sum

fn scale({v: f64, k: i32}) -> f64:
  return v * k ^f64

fn isEven({n: int}) -> bool:
  return n % 2 == 0

fn touch():
  return
"""
  t.buildAndCall "--lib: a C program calls every boundary kind through lib<module>.so", CallerC

  # TuckHost from C: the app fills the library's table of the fns it
  # supplies; a returned str is the app's malloc'd block, which the library
  # frees (run under valgrind by hand: nothing in use at exit).
  t.src """
public:
  greetUser
  sum3

extern:
  fn userName({id: int}) -> str [io]
  fn addHost({a: int, b: int}) -> int [io]

fn greetUser({id: int}) -> str [io]:
  return "hi " + ({id: id} userName)

fn sum3({a: int, b: int, c: int}) -> int [io]:
  return ({a: a, b: b} addHost) + c
"""
  t.buildAndCall "--lib: Tuck calls the C app's TuckHost functions", HostC

  # A stop inside an export says why through the runtime's one diagnostics
  # line (tuckSay / tuckErrln / tuck_say.d), which is logcat on Android and
  # stderr here: the library's own panic, and a runtime check's.
  const PanicLib = """
public:
  greetUser
  pick
  less

extern:
  fn userName({id: int}) -> str [io]

fn greetUser({id: int}) -> str [io]:
  return "hi " + ({id: id} userName)

fn pick({i: int}) -> int:
  let xs = [10, 20, 30]
  return xs[i]

fn same({i: int}) -> int:
  return i

fn less({i: int}) -> int:
  return {i: i - 1} same
"""
  # A snippet each: one directory per build, or two pool jobs write one .so.
  t.src PanicLib
  t.buildAndCall "--lib: an empty TuckHost slot stops with the library's panic", PanicC,
    "host", "tuck: unhandled error in userName: called before the app installed it"
  t.src PanicLib
  t.buildAndCall "--lib: a runtime check inside an export stops and says why", PanicC,
    "", "index 5 out of bounds for seq of length 3"
  t.src PanicLib
  t.buildAndCall "--lib: an overflow inside an export stops and says why", PanicC,
    "less", "verflow"
  # C has the one mode, so it is named for a run in the other.
  #
  # However its actors run, the app sees the same: one of its fns is called on
  # the thread that called in, or on the library's one (docs/android/DESIGN.md).
  for mode in ["single", "thread", "batch"]:
    t.src AsyncLib
    t.buildAndCall "--lib --actors:" & mode & ": tasks and an actor, called from many threads", AsyncC,
      cMode = " --concurrency:stackless", mode = " --actors:" & mode
    t.src WhereLib
    t.buildAndCall "--lib --actors:" & mode & ": a call's code runs on its thread, tasks and actors on the library's", WhereC,
      cMode = " --concurrency:stackless", mode = " --actors:" & mode
    if mode != "single":
      t.src CoresLib
      t.buildAndCall "--lib --actors:" & mode & ": two actors run at once, and one calls the app", CoresC,
        cMode = " --concurrency:stackless", mode = " --actors:" & mode
  t.finish()
