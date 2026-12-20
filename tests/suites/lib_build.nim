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
  if (tuck_t_parse((TuckStr){"", 0}, &v) == 0) return 4;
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

const CompoundC = """
#include <string.h>
#include "t.h"
int main(void) {
  tuck_t_init();
  tuck_t_Point a = {1, 2}, b = {3, 6};
  tuck_t_Point m = tuck_t_mid(a, b);
  if (m.x != 2 || m.y != 4) return 1;
  tuck_t_Shape c = {.tag = tuck_t_Shape_tag_Circle, .as.Circle = {2.0, {0, 0}}};
  if (tuck_t_area(c) != 12.0) return 2;
  tuck_t_Shape e = {.tag = tuck_t_Shape_tag_Empty};
  if (tuck_t_area(e) != 0.0) return 3;
  if (tuck_t_flip(tuck_t_Door_Closed) != tuck_t_Door_Open) return 4;
  tuck_t_Poly sq = tuck_t_square((tuck_t_Point){10, 10}, 4);
  if (sq.pts.len != 4 || sq.pts.data[2].x != 12 || sq.pts.data[0].y != 8 ||
      sq.door != tuck_t_Door_Open || sq.name.len != 6 ||
      memcmp(sq.name.data, "square", 7) != 0) return 5;
  if (tuck_t_count(sq) != 4) return 6;
  tuck_t_Point p;
  if (tuck_t_firstPt(sq, &p) != 0 || p.x != 8 || p.y != 8) return 7;
  tuck_t_release_Poly(&sq);
  tuck_t_Poly none = {{"", 0}, {NULL, 0}, tuck_t_Door_Closed};
  if (tuck_t_firstPt(none, &p) == 0) return 8;
  tuck_t_Shape l = tuck_t_label((TuckStr){"hi there", 8});
  if (l.tag != tuck_t_Shape_tag_Label || l.as.Label.text.len != 8 ||
      memcmp(l.as.Label.text.data, "hi there", 8) != 0) return 9;
  tuck_t_Shape arr[3] = {c, l, e};
  tuck_t_Seq_Shape ss = {arr, 3};
  tuck_t_Seq_str ns = tuck_t_names(ss);
  if (ns.len != 3 || memcmp(ns.data[0].data, "circle", 6) != 0 ||
      memcmp(ns.data[1].data, "hi there", 8) != 0 ||
      memcmp(ns.data[2].data, "empty", 5) != 0) return 10;
  tuck_t_release_Shape(&l);
  tuck_t_release_Seq_str(&ns);
  return 0;
}
"""

const OwnedC = """
#include <string.h>
#include "t.h"
int main(void) {
  tuck_t_init();
  TuckStr k = tuck_t_keep((TuckStr){"kept, not freed twice", 21});
  if (k.len != 21 || memcmp(k.data, "kept, not freed twice", 21) != 0) return 1;
  tuck_t_free((void*)k.data);
  uint8_t b[] = {1, 2, 3};
  TuckBytes kb = tuck_t_keepBytes((TuckBytes){b, 3});
  if (kb.len != 3 || kb.data[2] != 3) return 2;
  tuck_t_free((void*)kb.data);
  if (tuck_t_size((TuckStr){"borrowed, dropped once", 22}) != 22) return 3;
  return 0;
}
"""

const PanicC = """
#include <string.h>
#include "t.h"
int main(int argc, char** argv) {
  tuck_t_init();
  if (argc > 1 && strcmp(argv[1], "host") == 0) {
    TuckStr r = tuck_t_greetUser(7);   /* no install: the slot is empty */
    return (int)r.len;
  }
  return (int)tuck_t_pick(5);          /* three elements */
}
"""

proc underValgrind(b: LibBackend): string =
  ## The caller's prefix under `valgrind`, when it is installed: a bad read,
  ## a bad or double free (exit 96) and, but on D, whose runtime itself
  ## leaks at startup, a block the library lost (exit 97).
  if findExe("valgrind") == "": return ""
  "valgrind -q --error-exitcode=96 " &
    (if b.label == "D": "--leak-check=no "
     else: "--leak-check=full --errors-for-leak-kinds=definite ")

proc buildAndCall(t: var T, name, callerC: string, args = "", stops = "",
                  memcheck = false) =
  ## Build the current snippet as libt.so on each backend, generate its
  ## header, compile `callerC` against both with every warning an error,
  ## and run it (with `args`): it exits with the number of its first failed
  ## check. With `stops`, the call must instead END the process and say
  ## `stops` on stderr. With `memcheck`, it runs under valgrind.
  let dir = t.curDir
  writeFile(dir / "main.c", callerC)
  for b in libBackends():
    let bname = name & " [" & b.label & "]"
    if b.missing != "":
      if t.phase != pCollect: t.skipBackend(b, bname)
      continue
    let o = "out" & b.flag.replace("-", "_")
    let script = "set -e; cd " & quoteShell(dir) & "; " &
      (if b.pathDir != "": "PATH=" & quoteShell(b.pathDir) & ":$PATH; " else: "") &
      quoteShell(t.root / "tuck") & " b t.tuck --lib " & b.flag & " -o:" & o & " --root:" &
      quoteShell(t.root) & " >build" & o & ".log 2>&1 || { cat build" & o & ".log; exit 90; }; " &
      "test -f " & o & "/libt.so || { cat build" & o & ".log; exit 91; }; " &
      quoteShell(t.root / "tuck") & " gen t.tuck --with:c-header -o:" & o & " --root:" &
      quoteShell(t.root) & " >gen.log 2>&1 || { cat gen.log; exit 93; }; " &
      "cc -std=c11 -Wall -Wextra -Werror -I" & o & " -o caller" & o & " main.c -L" & o & " -lt " &
      "-Wl,-rpath,\"$PWD/" & o & "\" || exit 92; " &
      (if stops == "": (if memcheck: underValgrind(b) else: "") & "./caller" & o & " " & args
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
                          "94 stderr lacks the reason, 95 did not stop, 96 valgrind, else the caller's failed check)\n" & text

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

  # Records, enums, payload sums and lists (DESIGN.md §4b): passed by value,
  # read and deep-copied in; returned deep-malloc'd and released by the
  # caller with tuck_t_release_T. Under valgrind: nothing read after it is
  # freed, nothing freed twice, and nothing lost.
  t.src """
public:
  mid
  area
  flip
  square
  count
  firstPt
  label
  names

import seq

type Point:
  x: f64
  y: f64

type Door:
  | Closed
  | Open

type Shape:
  | Circle({r: f64, center: Point})
  | Label({text: str})
  | Empty

type Poly:
  name: str
  pts: Seq[Point]
  door: Door

type PolyError:
  | NoPoints

fn mid(a: Point, b: Point) -> Point:
  Point{x: (a.x + b.x) /f 2.0, y: (a.y + b.y) /f 2.0}

fn area(s: Shape) -> f64:
  match s:
    Circle: return 3.0 * s.r * s.r
    Label: return 0.0
    Empty: return 0.0

fn flip(d: Door) -> Door:
  match d:
    Closed: return Open
    Open: return Closed

fn corner(c: Point, dx: f64, dy: f64) -> Point:
  Point{x: c.x + dx, y: c.y + dy}

fn square(c: Point, side: f64) -> Poly:
  let h = side /f 2.0
  let lo = 0.0 - h
  var pts: Seq[Point] = []
  for d in [[lo, lo], [h, lo], [h, h], [lo, h]]:
    let p = {c: c, dx: d[0], dy: d[1]} corner
    pts = {items: pts, value: p} push
  Poly{name: "square", pts: pts, door: Door.Open}

fn count(p: Poly) -> int:
  p.pts.len

fn firstPt(p: Poly) -> !Point [io, error: PolyError]:
  if p.pts.len == 0:
    err NoPoints
  return p.pts[0]

fn label(t: str) -> Shape:
  Shape.Label {text: t}

fn names(ss: Seq[Shape]) -> Seq[str]:
  var out: Seq[str] = []
  for s in ss:
    match s:
      Circle: out = {items: out, value: "circle"} push
      Label: out = {items: out, value: s.text} push
      Empty: out = {items: out, value: "empty"} push
  out
"""
  t.buildAndCall "--lib: records, enums, sums and lists cross both ways, nothing lost",
    CompoundC, memcheck = true

  # Regression (fixed 2026-12-15): an argument the export's body OWNS (rule
  # P: `keep` returns it) was dropped by the wrapper after the call as well,
  # on all three backends: the result read freed memory and the block was
  # freed twice. The wrapper now hands an owned argument over (Decl.
  # ownedParams, "owned" in the build's report) and drops only borrowed
  # ones (`size`). Under valgrind, so a double free fails rather than passes.
  t.src """
public:
  keep
  keepBytes
  size

fn keep(s: str) -> str:
  s

fn keepBytes(b: Seq[u8]) -> Seq[u8]:
  b

fn size(s: str) -> int:
  s.len
"""
  t.buildAndCall "--lib: an argument the export owns is handed over, not freed twice",
    OwnedC, memcheck = true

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

extern:
  fn userName({id: int}) -> str [io]

fn greetUser({id: int}) -> str [io]:
  return "hi " + ({id: id} userName)

fn pick({i: int}) -> int:
  let xs = [10, 20, 30]
  return xs[i]
"""
  # A snippet each: one directory per build, or two pool jobs write one .so.
  t.src PanicLib
  t.buildAndCall "--lib: an empty TuckHost slot stops with the library's panic", PanicC,
    "host", "tuck: unhandled error in userName: called before the app installed it"
  t.src PanicLib
  t.buildAndCall "--lib: a runtime check inside an export stops and says why", PanicC,
    "", "index 5 out of bounds for seq of length 3"
  t.finish()
