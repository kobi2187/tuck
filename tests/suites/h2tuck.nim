## `tuck h2tuck`: a C header as a Tuck extern module (docs/android/DESIGN.md
## step 4, compiler/h2tuck.nim). It reads clang's JSON AST, so every case
## SKIPs where clang is absent.
##
## Five claims:
##   - the bindings for examples/cffi/point.h are the ones written by hand in
##     examples 35-37: a record, an enum with its explicit values, a callback
##     fnsig and an opaque handle;
##   - a program importing those generated bindings builds and runs;
##   - a real system header (zlib.h) binds, and a program calls it;
##   - the round trip holds: a Tuck library's exports (`tuck iface --json`),
##     through the header `tuck gen --with:c-header` writes, read back by
##     `tuck h2tuck --json`, agree on symbol, parameter names, kinds, result,
##     `fails` and effects (the header's `tuck-sig:` doc comment carries the
##     last two);
##   - what cannot be bound is named, with its reason, not dropped.

import std/[os, strutils, json, algorithm]
import ../harness

const PointProgram = """
import point

fn addTwo({a: i32, b: i32}) -> i32:
  return a + b

fn main() -> int [io]:
  let p = {x: 3, y: 7} makesPoint
  if ({p: p} takesPoint) != 307:
    return 1
  if ({cb: :addTwo, a: 40, b: 2} callBack) != 1042:
    return 2
  let h = {start: 100} counterNew
  let n = {c: h, by: 5} counterBump
  {c: h} counterFree
  if n != 105:
    return 3
  return 0
"""
  # applyOp is left out until A207 (an imported extern enum's tags cannot be
  # named) is fixed; tests/suites/known_bugs.nim pins it.

const Library = """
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

const Unbindable = """
int logf2(const char* fmt, ...);
char* name(void);
long double ld(void);
void takeName(const char* s);
"""

proc tuckCmd(t: T): string = quoteShell(t.root / "tuck")

proc shell(t: var T, script: string, verb: Verb): int =
  t.needCmd(@["sh", "-c", "set -e; cd " & quoteShell(t.curDir) & "; " & script], verb)

proc outcome(t: var T, idx: int, name: string): (bool, string) =
  ## The command's output when it ran and exited 0; otherwise the assertion is
  ## recorded (SKIP or FAIL) here and the caller does nothing more.
  if t.phase == pCollect: return (false, "")
  if t.skippedCmd(idx): t.skip name; return (false, "")
  if findExe("clang") == "": t.skip name & " (no clang)"; return (false, "")
  let (rc, text) = t.resultOf(idx)
  if rc != 0: t.no name, "exit " & $rc & "\n" & text; return (false, "")
  (true, text)

proc pointText(t: var T) =
  t.src "fn main():\n  return\n"
  let name = "h2tuck: point.h as the hand-written bindings of examples 35-37"
  let idx = t.shell(t.tuckCmd & " h2tuck " &
    quoteShell(t.root / "examples" / "cffi" / "point.h") &
    " --lib:cffi/point.c --pure -o:point.tuck && cat point.tuck", vCheck)
  let (ran, text) = t.outcome(idx, name)
  if not ran: return
  for want in ["extern [c, header: \"point.h\", lib: \"cffi/point.c\"]:",
               "  type Point = {x: i32, y: i32}",
               "  type Op = {OP_ADD = 10, OP_MUL = 20, OP_NEG = 30}",
               "  fnsig BinOp = {p0: i32, p1: i32} -> i32",
               "  type Counter = {}",
               "  fn takesPoint({p: Point}) -> i32",
               "  fn applyOp({op: Op, a: i32, b: i32}) -> i32",
               "  fn callBack({cb: BinOp, a: i32, b: i32}) -> i32",
               "  fn counterNew({start: i32}) -> Counter"]:
    if want notin text:
      t.no name, "missing `" & want & "` in:\n" & text
      return
  t.ok name

proc pointRuns(t: var T) =
  t.src PointProgram
  let name = "h2tuck: a program built against the generated point bindings runs"
  # `--header:cffi/point.h`: the build stages the header under the path the
  # extern spells, so point.c's own `#include "point.h"` finds its sibling.
  createDir(t.curDir / "cffi")
  for f in ["point.h", "point.c"]:
    copyFile(t.root / "examples" / "cffi" / f, t.curDir / "cffi" / f)
  let idx = t.shell(t.tuckCmd & " h2tuck cffi/point.h --lib:cffi/point.c --header:cffi/point.h --pure " &
    "-o:point.tuck >gen.log 2>&1 || { cat gen.log; exit 90; }; " &
    t.tuckCmd & " b t.tuck -o:out --root:" & quoteShell(t.root) &
    " >build.log 2>&1 || { cat build.log; exit 91; }; ./out/t", vRun)
  let (ran, _) = t.outcome(idx, name & " (90 h2tuck, 91 build, else main's check)")
  if ran: t.ok name

proc zlibRuns(t: var T) =
  ## A real system header, not one written for the test: zlib.h's macros,
  ## includes and typedef chains go through clang, and what comes out is
  ## callable. example 33's call, against generated bindings.
  t.src """
import zlib

fn main() -> int [io]:
  return ({sourceLen: 1000} compressBound) ~int - 1000
"""
  let name = "h2tuck: the system zlib.h binds, and compressBound is callable"
  let header = "/usr/include/zlib.h"
  let idx = t.shell(t.tuckCmd & " h2tuck " & header & " --lib:z -o:zlib.tuck " &
    ">gen.log 2>&1 || { cat gen.log; exit 90; }; " &
    t.tuckCmd & " b t.tuck -o:out --root:" & quoteShell(t.root) &
    " >build.log 2>&1 || { cat build.log; exit 91; }; ./out/t || exit $?; exit 1", vRun)
  if t.phase != pCollect and not fileExists(header):
    t.skip name & " (no zlib.h)"
    return
  if t.phase == pCollect: return
  if t.skippedCmd(idx): t.skip name; return
  if findExe("clang") == "": t.skip name & " (no clang)"; return
  let (rc, text) = t.resultOf(idx)
  if rc == 13: t.ok name
  else: t.no name, "exit " & $rc & " (90 h2tuck, 91 build; 13 = 1013 - 1000 wanted)\n" & text

proc shape(e: JsonNode): JsonNode =
  ## What both sides of the round trip must agree on, and nothing more: the
  ## export side carries Tuck spellings the header cannot.
  proc kind(x: JsonNode): JsonNode =
    %*{"kind": x["kind"], "bits": x{"bits"}, "signed": x{"signed"}}
  var params = newJArray()
  for p in e["params"]: params.add %*[p["name"], kind(p["type"])]
  var effects: seq[string]
  for x in e{"effects"}.getElems: effects.add x.getStr
  effects.sort()
  %*{"symbol": e["symbol"], "params": params, "result": kind(e["result"]),
     "fails": e{"fails"}.getBool, "effects": effects}

proc roundTrip(t: var T) =
  t.src Library
  let name = "h2tuck: iface exports survive c-header and h2tuck unchanged"
  let idx = t.shell(t.tuckCmd & " iface t.tuck --json >exports.json 2>/dev/null; " &
    t.tuckCmd & " gen t.tuck --with:c-header -o:out >/dev/null 2>&1; " &
    t.tuckCmd & " h2tuck out/t.h --json >imports.json; " &
    "cat exports.json; echo '@@'; cat imports.json", vEmit)
  let (ran, text) = t.outcome(idx, name)
  if not ran: return
  let halves = text.split("@@")
  let exports = parseJson(halves[0])["exports"]
  let imports = parseJson(halves[1])["imports"]
  var back: seq[JsonNode]
  for i in imports: back.add shape(i)
  if exports.len == 0:
    t.no name, "no exports in:\n" & halves[0]
    return
  for e in exports:
    let want = shape(e)
    var found = false
    for b in back:
      if b["symbol"] == want["symbol"]:
        found = true
        if b != want:
          t.no name, "export:  " & $want & "\nread back: " & $b
          return
    if not found:
      t.no name, $want["symbol"] & " is not among the imports:\n" & halves[1]
      return
  t.ok name

proc skipReasons(t: var T) =
  t.src "fn main():\n  return\n"
  t.addFile "u.h", Unbindable
  let name = "h2tuck: what it cannot bind is listed with the reason"
  let idx = t.shell(t.tuckCmd & " h2tuck u.h -o:u.tuck && cat u.tuck", vCheck)
  let (ran, text) = t.outcome(idx, name)
  if not ran: return
  for want in ["fn takeName({s: cstring}) -> void [io]", "#   logf2: variadic",
               "#   name: result: a returned `char*`", "#   ld: result: type `long double`"]:
    if want notin text:
      t.no name, "missing `" & want & "` in:\n" & text
      return
  t.ok name

proc run*(t: var T) =
  t.pointText()
  t.pointRuns()
  t.zlibRuns()
  t.roundTrip()
  t.skipReasons()
  t.finish()
