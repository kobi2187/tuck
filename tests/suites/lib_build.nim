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

proc buildAndCall(t: var T, name, callerC: string) =
  ## Build the current snippet as libt.so on each backend, generate its
  ## header, compile `callerC` against both with every warning an error,
  ## and run it: it exits with the number of its first failed check.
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
      "./caller" & o
    let idx = t.needCmd(@["sh", "-c", script], vRun)
    if t.phase != pCollect:
      if t.skippedCmd(idx): t.skip bname
      elif findExe("cc") == "": t.skip bname & " (no C compiler)"
      else:
        let (rc, text) = t.resultOf(idx)
        if rc == 0: t.ok bname
        else: t.no bname, "exit " & $rc & " (90 build, 91 no .so, 92 compile/link, 93 gen, " &
                          "else the caller's failed check)\n" & text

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
  t.finish()
