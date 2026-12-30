## Guarded buffers: bytes a C fn reads (`BufRead`) or writes (`BufWrite`),
## compiler/extern_bufs.nim (owner, 2026-12-30).
##
## What is held here is the guarantee, on every backend: the runtime maps each
## buffer for its one call (tuckrt_c/tuck_region.c), so a C fn that writes one
## byte past its room, writes what it only reads, steps back past its start or
## uses a pointer after its call is stopped by the processor, at that access
## (SIGSEGV, exit 139); a length past the room brings no bytes back. And the
## shape of a declaration: the refusals of TK-PA24, a board's TK-TG01.
import std/[os, strutils, sequtils]
import ../harness

const Misbehaves = """
#include <stdint.h>
/* A C library that misbehaves on purpose, one way per fn. */
uint64_t fill(uint8_t *dst, uint64_t cap, uint64_t n) {   /* n past cap: an overrun */
  (void)cap;
  for (uint64_t i = 0; i < n; i++) dst[i] = 'x';
  return n;
}
uint64_t scribble(const uint8_t *src, uint64_t len) { ((uint8_t *)src)[0] = 1; return len; }
static const uint8_t *kept;
uint64_t keep(const uint8_t *src, uint64_t len) { kept = src; return len; }
uint64_t use_kept(void) { return kept[0]; }
uint64_t lie(uint8_t *dst, uint64_t cap) { dst[0] = 7; return cap + 1; }
void len_back(uint8_t *dst, uint64_t *len) { dst[0] = 'a'; dst[1] = 'b'; dst[2] = 'c'; *len = 3; }
uint64_t sum(const uint8_t *src, uint64_t len) {
  uint64_t s = 0;
  for (uint64_t i = 0; i < len; i++) s += src[i];
  return s;
}
uint64_t before(const uint8_t *src, uint64_t len) { (void)len; return src[-5000]; }
uint64_t wild(void) { return *(volatile uint8_t *)16; }   /* no buffer's fault */
"""

const Header = """
#include <stdint.h>
uint64_t fill(uint8_t *dst, uint64_t cap, uint64_t n);
uint64_t scribble(const uint8_t *src, uint64_t len);
uint64_t keep(const uint8_t *src, uint64_t len);
uint64_t use_kept(void);
uint64_t lie(uint8_t *dst, uint64_t cap);
void len_back(uint8_t *dst, uint64_t *len);
uint64_t sum(const uint8_t *src, uint64_t len);
uint64_t before(const uint8_t *src, uint64_t len);
uint64_t wild(void);
"""

const Program = """
import seq sys
extern [c, header: "bad.h", lib: "bad.c"]:
  fn fill({dst: BufWrite [size: cap], cap: u64, n: u64}) -> u64 [gives: dst, length: result]
  fn scribble({src: BufRead [size: len], len: u64}) -> u64
  fn keep({src: BufRead [size: len], len: u64}) -> u64
  fn use_kept() -> u64
  fn lie({dst: BufWrite [size: cap], cap: u64}) -> u64 [gives: dst, length: result]
  fn len_back({dst: BufWrite [size: len], len: u64}) [gives: dst, length: len]
  fn sum({src: BufRead [size: len], len: u64}) -> u64
  fn before({src: BufRead [size: len], len: u64}) -> u64
  fn wild() -> u64

fn three() -> Seq[u8]:
  var xs: Seq[u8] = []
  xs ..push {value: 1}
  xs ..push {value: 2}
  xs ..push {value: 3}
  return xs

fn writes({what: str}) -> int:
  if what == "fits":
    let r = {dst: 100, n: 100} fill
    return r.dst len
  if what == "over":
    let r = {dst: 100, n: 101} fill
    return r.dst len
  if what == "lie":
    let r = {dst: 10} lie
    return r.dst len + 40
  let r = {dst: 8} len_back
  let got = r.dst
  let first = {items: got, index: 0} at
  return got len * 10 + first ^int - 97 + 50

fn reads({what: str, xs: Seq[u8]}) -> int:
  if what == "scribble":
    return {src: xs} scribble ~int
  if what == "kept":
    let k = {src: xs} keep
    return use_kept ~int
  if what == "before":
    return {src: xs} before ~int
  if what == "wild":
    let s = {src: xs} sum
    return wild ~int + s ~int
  return {src: xs} sum ~int

fn main() -> int [io]:
  let a = {index: 1} argAt
  let xs = three
  let what = a.arg
  if what == "sum" or what == "scribble" or what == "kept" or what == "before" or what == "wild":
    return {what: what, xs: xs} reads
  return {what: what} writes
"""

const Cases = [("sum", 6, "reads the bytes it is given", ""),
               ("fits", 100, "writes all of its room, and they come back", ""),
               ("back", 80, "says the length through the size's address (zlib's way)", ""),
               ("lie", 40, "says a length past its room: no bytes come back", ""),
               ("over", 139, "writes one byte past its room: stopped there, and named",
                "guarded buffer `dst` of fill (100 bytes): C reached past its end, at byte 100"),
               ("scribble", 139, "writes what it only reads: stopped, and named",
                "guarded buffer `src` of scribble (3 bytes): C wrote into it, and it only reads it, at byte 0"),
               ("before", 139, "reads before its start, a page back: stopped, and named",
                "guarded buffer `src` of before (3 bytes): C reached before its start, at byte -5000"),
               ("kept", 139, "uses a pointer after its call: stopped, and named",
                "guarded buffer `src` of keep (3 bytes): used after the call returned, through a pointer C kept"),
               ("wild", 139, "faults anywhere else: no buffer is blamed", "!guarded buffer")]
  ## (arg, exit code, what it shows, what the fault says: "!x" for "never says x")

proc guarantee(t: var T) =
  ## One program per backend, run once per case.
  t.srcNamed "g.tuck", Program
  t.addFile "bad.c", Misbehaves
  t.addFile "bad.h", Header
  var script = ""
  for (flag, exe) in [("", "g"), ("--odin", "g_odin"), ("--dlang", "g_d"), ("--c", "g_c")]:
    let dir = "o" & (if flag == "": "-nim" else: flag[2 .. ^1])
    script.add absolutePath("./tuck") & " b g.tuck " & flag & " -o:" & dir & " --root:" & t.root &
      " > " & dir & ".log 2>&1 || { echo build " & dir & "; tail -5 " & dir & ".log; exit 1; }; "
    for (arg, want, _, says) in Cases:
      script.add "timeout 10 " & dir & "/" & exe & " " & arg & " > said 2>&1; rc=$?; " &
        "[ $rc = " & $want & " ] || { echo \"" & dir & " " & arg & ": exit $rc, want " & $want &
        "; said:\"; cat said; echo \"core_pattern: $(cat /proc/sys/kernel/core_pattern)\"; exit 1; }; "
      if says.startsWith("!"):
        script.add "! grep -qF " & quoteShell(says[1 .. ^1]) & " said || { echo \"" & dir & " " &
          arg & " says:\"; cat said; exit 1; }; "
      elif says != "":
        script.add "grep -qF " & quoteShell(says) & " said || { echo \"" & dir & " " & arg &
          " does not name its buffer:\"; cat said; exit 1; }; "
  # No core dumps from the cases that fault. Where the kernel pipes them to a
  # helper (systemd-coredump on CI), `ulimit -c 0` is not obeyed and every
  # page reserved is written, untouched ones as zeros: the 6-8 GiB the Odin
  # and D runtimes reserve (#420) outlasted the 10s timeout. A limit of one
  # BYTE is the value a piped dump refuses, and too small for a file one;
  # `prlimit` sets it, where the shell's `ulimit -c` counts 512-byte blocks.
  let r = t.needCmd(@["prlimit", "--core=1", "sh", "-c", "cd " & t.curDir & " && " & script &
                      "echo ok"], verb = vRun)
  if t.phase == pCollect: return
  let name = "a C fn that " & Cases.mapIt(it[2]).join("; that ")
  if t.skippedCmd(r): t.skip "guarded buffers on Nim, Odin, D and C"; return
  let (rc, output) = t.resultOf(r)
  if rc == 0: t.ok "guarded buffers, on Nim, Odin, D and C: " & name
  else: t.no "guarded buffers on Nim, Odin, D and C", output.strip

proc shapes(t: var T) =
  ## What a declaration must say, and says once (TK-PA24).
  for (sig, says) in [
      ("fn a({dst: BufWrite, cap: u64}) -> u64 [gives: dst, length: result]",
       "names no size"),
      ("fn a({dst: BufWrite [size: n], cap: u64}) -> u64 [gives: dst, length: result]",
       "names no parameter of a"),
      ("fn a({dst: BufWrite [size: cap], cap: str}) -> u64 [gives: dst, length: result]",
       "so it is an integer"),
      ("fn a({dst: BufWrite [size: cap], cap: u64, src: BufRead [size: cap]}) -> u64 [gives: dst, length: result]",
       "the size of two buffers"),
      ("fn a({d: BufWrite [size: c], c: u64, b: BufWrite [size: n], n: u64}) -> u64 [gives: d, length: result]",
       "one written buffer at most"),
      ("fn a({dst: BufWrite [size: cap], cap: u64}) -> u64",
       "say it gives its bytes back"),
      ("fn a({dst: BufWrite [size: cap], cap: u64}) -> void [gives: dst, length: result]",
       "returns no integer"),
      ("fn a({dst: BufWrite [size: cap], cap: u64, n: u64}) -> u64 [gives: dst, length: n]",
       "the length is `result`"),
      ("fn a({src: BufRead [size: n], n: u64}) -> u64 [gives: src, length: result]",
       "writes no buffer")]:
    t.src "extern [c, header: \"x.h\"]:\n  " & sig & "\n"
    t.badCheck "refused: " & says, "TK-PA24[^\\n]*\\n[^\\n]*" & says.multiReplace(("`", "\\`"))
  t.src "extern:\n  fn a({src: BufRead [size: n], n: u64}) -> u64\n"
  t.badCheck "refused: a runtime extern taking one", "only a C fn does"
  t.src "fn f({b: BufRead}) -> int:\n  return 1\n"
  t.badCheck "refused: a guarded buffer outside an extern", "TK-TY08"
  # What Tuck calls it with: the bytes to read, the room to write, and the
  # sizes filled in; never a pointer.
  t.src """
import seq
extern [c, header: "x.h"]:
  fn pack({dst: BufWrite [size: cap], cap: u64, src: BufRead [size: n], n: u64}) -> u64 [gives: dst, length: result]

fn main() -> int:
  let xs: Seq[u8] = []
  let r = {dst: 64, src: xs} pack
  let out = r.dst
  return r.result ~int + out len
"""
  t.okCheck "called with the bytes and the room, it gives `{result, dst}`"

proc targets(t: var T) =
  ## A board and a kernel have no pages to map: refused at the call.
  t.src """
import seq
extern [c, header: "x.h"]:
  fn sum({src: BufRead [size: n], n: u64}) -> u64

fn main() -> int:
  let xs: Seq[u8] = []
  return {src: xs} sum ~int
"""
  for (flag, where) in [("--board:lm3s6965evb", "on a board"), ("--target:linux-kmod", "in a kernel module")]:
    let r = t.needCmd(@[absolutePath("./tuck"), "ch", t.curDir / "t.tuck", flag])
    if t.phase == pCollect: continue
    let (rc, output) = t.resultOf(r)
    let name = "refused " & where & ": a guarded buffer needs pages it maps (TK-TG01)"
    if rc != 0 and "TK-TG01" in output and "takes a guarded buffer" in output: t.ok name
    else: t.no name, "exit " & $rc & ": " & output.strip

proc run*(t: var T) =
  t.shapes()
  t.targets()
  t.guarantee()
  t.finish()
