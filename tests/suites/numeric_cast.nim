## `x ~T` and `x ^T` — the explicit numeric conversion (issue #16, step 2).
##
## Crossing a numeric type boundary is written in the source, in the author's
## own code (ruled 2026-08-24): `~T` where the conversion can lose a value,
## `^T` where it cannot. The sigil names the direction and is CHECKED, and a
## cast of a value the compiler can fold is checked for range, so `~` means "I
## checked this" wherever the compiler can confirm it.
##
## The runs assertion builds and runs on every backend: the claim is that all
## three convert alike.

import std/[os, strutils]
import ../harness

proc run*(t: var T) =
  ## Registers the cast assertions: the accepted spellings, each refusal, and
  ## one program run on Nim, Odin and D.
  t.src """
fn setDuty({channel: int, permille: u16}) -> int:
  return permille ^int

fn main() -> int:
  let wide: u32 = 1200
  let r = {channel: 1, permille: wide ~u16} setDuty
  let small: u8 = 7
  let w = small ^int
  let k = 300 ~u16
  return r - 1190 + w + (k ^int) - 300
"""
  t.okCheck "a narrowing `~`, a widening `^` and a folded constant check"
  t.hostRuns "...and convert alike on every backend", 17

  t.src """
fn main() -> int:
  let a: u8 = 5
  let b = a ~u16
  return 0
"""
  t.badCheck "`~` on a conversion that cannot lose is refused (TK-TY40)", "TK-TY40"

  t.src """
fn main() -> int:
  let a: int = 5
  let b = a ^u8
  return 0
"""
  t.badCheck "`^` on a conversion that can lose is refused (TK-TY40)", "TK-TY40"

  t.src """
fn main() -> int:
  let a: i16 = 5
  let b = a ~u32
  return 0
"""
  t.okCheck "a sign crossing is a `~`, even into a wider type"

  t.src """
fn main() -> int:
  let b = 70000 ~u16
  return 0
"""
  t.badCheck "a constant that does not fit is an error (TK-TY41)", "TK-TY41"

  t.src """
const Limit = 300

fn main() -> int:
  let b = Limit ~u8
  return 0
"""
  t.badCheck "...and so is a `const` (TK-TY41)", "TK-TY41"

  t.src """
fn main() -> int:
  let b = 1200 ~u16
  return 0
"""
  t.okCheck "a constant that fits passes silently"

  t.src """
fn main() -> int:
  let s = "x"
  let b = s ~u8
  return 0
"""
  t.badCheck "only a number can be cast (TK-TY39)", "TK-TY39"

  t.src """
type Point:
  x: int

fn main() -> int:
  let b = 5 ~Point
  return 0
"""
  t.badCheck "...and only to a numeric type", "TK-TY39"

  # --- no implicit conversion (issue #16, step 1) ---------------------------
  #
  # The repro from the issue: a u32 of 70000 flowed into a u16 parameter with
  # no diagnostic and was mangled at the boundary.
  t.src """
fn setDuty({channel: int, permille: u16}) -> void:
  return

fn main() -> int:
  let wide: u32 = 70000
  {channel: 1, permille: wide} setDuty
  return 0
"""
  t.badCheck "a u32 into a u16 parameter needs a cast", "expects u16 but got u32"

  t.src """
fn main() -> int:
  let b: int = 7
  let c: u8 = b
  return 0
"""
  t.badCheck "...and so does an int binding into a u8", "expects u8 but got int"

  t.src """
fn main() -> int:
  let small: u8 = 7
  let wide: int = small
  return 0
"""
  t.badCheck "...in the widening direction too: widening is written (`^`)",
             "expects int but got u8"

  t.src """
fn main() -> int:
  let a: u8 = 250
  let b: u16 = 5
  let c = a + b
  return 0
"""
  t.badCheck "mixed-width arithmetic is refused", "arithmetic between"

  t.src """
fn main() -> int:
  let a: u8 = 250
  let b: u16 = 5
  let c = (a ^u16) + b
  return 0
"""
  t.okCheck "...and passes with a cast on one side"

  # A literal has no width of its own: it takes the place's, and a value that
  # does not fit the place is an error rather than a silent wrap.
  t.src """
fn main() -> int:
  let a: u8 = 5
  var b: u16 = 7
  b = b + 1
  let xs: Array[16, u8] = [0; 16]
  if a == 0:
    return 1
  if a + 1 > 3:
    return 2
  return 0
"""
  t.okCheck "a literal adopts the width of its place, operand or fill"

  t.src """
fn main() -> int:
  let a: u8 = 300
  return 0
"""
  t.badCheck "a literal that does not fit its place is refused (TK-TY41)", "TK-TY41"

  t.src """
fn main() -> int:
  let a: u8 = 5
  if a == 300:
    return 1
  return 0
"""
  t.badCheck "...in a comparison too", "TK-TY41"

  # --- there is no type `float` --------------------------------------------
  t.src """
fn half({x: float}) -> float:
  return x
"""
  t.badCheck "the type `float` is gone: write f64 or f32 (TK-PA19)", "TK-PA19"

  t.src """
fn area({r: f32}) -> f32:
  let k: f32 = 3.0
  let wide: f64 = 2.5
  let narrow = wide ~f32
  return r * r * k + narrow
"""
  t.okCheck "a float literal takes its place's width, and f64 to f32 is a `~`"

  t.src """
fn main() -> int:
  let x: u8 = 2.5
  return 0
"""
  t.badCheck "...but a float literal never becomes an integer", "expects u8"

  # --- the audit report (issue #16, step 4) ---------------------------------
  #
  # Every `~` is a place the author accepted a possible loss; the compiler
  # already knows them all, so `--report-narrowing` lists them: where, the two
  # types, and whether the value was confirmed to fit (a folded constant) or the
  # risk is the author's. `^` casts lose nothing and are not listed.
  t.src """
import lib

const Limit = 200

fn main() -> int:
  let wide: u32 = 1200
  let a = wide ~u16
  let b = 1200 ~u16
  let c = Limit ~u8
  let w: u8 = 3
  let e = w ^int
  return {v: 5} clip
"""
  t.addFile("lib.tuck", """fn clip({v: int}) -> int:
  let small = v ~u8
  return small ^int
""")
  let rep = t.needCmd(@["./tuck", "ch", t.curDir / "t.tuck",
                        "--root:" & t.root, "--report-narrowing"])
  let quiet = t.needCmd(@["./tuck", "ch", t.curDir / "t.tuck",
                          "--root:" & t.root])
  if t.phase != pCollect:
    let (rc, outp) = t.resultOf(rep)
    if rc != 0: t.no "--report-narrowing lists the casts", "exit " & $rc & ": " & outp
    elif "NARROWING (4 casts):" in outp: t.ok "--report-narrowing counts the `~` casts"
    else: t.no "--report-narrowing counts the `~` casts", outp
    if "u32 -> u16  [unproven]" in outp: t.ok "...a variable is unproven"
    else: t.no "...a variable is unproven", outp
    if "int -> u16  [checked: 1200 fits]" in outp and
       "int -> u8  [checked: 200 fits]" in outp:
      t.ok "...a literal or const is confirmed"
    else: t.no "...a literal or const is confirmed", outp
    if "lib.tuck:2:" in outp and "t.tuck:" in outp:
      t.ok "...in every module, each under its own file"
    else: t.no "...in every module, each under its own file", outp
    if "^" in outp.split("NARROWING")[1].split("SIZE")[0]:
      t.no "...`^` casts are not listed", outp
    else: t.ok "...`^` casts are not listed"
    let (qrc, qout) = t.resultOf(quiet)
    if qrc == 0 and "NARROWING" notin qout: t.ok "...and nothing is printed without the flag"
    else: t.no "...and nothing is printed without the flag", qout

  # A cast's target is one type: `x ^int + 1` is `(x ^int) + 1`. It used to
  # read `+ 1` as a union type and refuse the cast (found by the stress
  # programs, tests/metal/devices/stress/README.md, finding 5).
  t.src """
register R at 0x20000000:
  B: bits 16..31 [read, write]

fn widen({b: u16}) -> int:
  return b ^int + 1

fn main() -> int:
  let a = {b: 4 ~u16} widen
  let n = 6 ~u8
  return a + n ^int * 2 - 0
"""
  t.okCheck "a cast binds to one type: `x ^int + 1` adds after the cast"
  t.hostRuns "...and computes (x ^int) + 1 on every backend", 17

  # A397 (#353): one node for every conversion, decided in lowering_conversions.
  # `~T` and `{value: n} T` were two, with their own code in each backend.
  t.src """
import lib

distinct Wrap = u8 [wrapping]
distinct Clamp = u8 [saturating]
distinct Low = i8 [saturating]
distinct Wide = u64 [saturating]
type Alias = Clamp

const Top = 300 Clamp

fn given({n: int}) -> int:
  return n

fn of[T]({x: T}) -> u8:
  return {value: x} u8

fn same({a: int, b: int, score: int}) -> int:
  if a == b:
    return score
  return 0

fn main() -> int:
  let big = {n: 300} given
  let neg = {n: -7} given
  let f = 300.7
  let g = -300.7
  var s = 0
  s += {a: {value: big} Wrap ^int, b: 44, score: 1} same
  s += {a: {value: big} Clamp ^int, b: 255, score: 1} same
  s += {a: {value: neg} Clamp ^int, b: 0, score: 1} same
  s += {a: {value: big} Low ^int, b: 127, score: 1} same
  s += {a: {value: neg} Low ^int, b: -7, score: 1} same
  s += {a: {value: neg} Wide ~int, b: 0, score: 1} same
  s += {a: {value: f} Clamp ^int, b: 255, score: 1} same
  s += {a: {value: g} Low ^int, b: -128, score: 1} same
  s += {a: {value: g} Wide ~int, b: 0, score: 1} same
  s += {a: {value: big} Level ^int, b: 255, score: 1} same
  s += {a: {value: 300} Wrap ^int, b: 44, score: 1} same
  s += {a: {value: big} Alias ^int, b: 255, score: 1} same
  s += {a: big ~u8 ^int, b: 44, score: 1} same
  s += {a: neg ~u8 ^int, b: 249, score: 1} same
  s += {a: f ~int, b: 300, score: 1} same
  s += {a: g ~int, b: -300, score: 1} same
  s += {a: {x: big} of ^int, b: 44, score: 1} same
  s += {a: Top ^int + 2.9 ~int, b: 257, score: 1} same
  return s
"""
  t.addFile("lib.tuck", """type Level = u8 [saturating]

fn unused({n: int}) -> int:
  return n
""")
  t.hostRuns "A397: a value that does not fit converts alike on every backend", 18

  for (what, line) in {"a named type's value": "let x = {value: n} Duty\n  return x ^int",
                       "a float, into an int": "let f = 1.0e30\n  return f ~int",
                       "a float, into a u8": "let f = 300.7\n  return f ~u8 ^int",
                       "not a number": "let z = 0.0\n  let f = z /f z\n  return f ~int"}:
    t.src "distinct Duty = u8 [trapping]\n\nfn given({n: int}) -> int:\n  return n\n\n" &
          "fn main() -> int:\n  let n = {n: 300} given\n  " & line & "\n"
    t.hostRuns "A397: " & what & " that does not fit stops the program", 1, "conversion"

  t.src """
fn low({n: int}) -> u8:
  return {value: n} u8
"""
  t.badCheck "a variable converts by a sigil", "TK-TY57.*written `~u8`"
  t.src """
fn wide({b: u8}) -> int:
  return b int
"""
  t.badCheck "...`^` where nothing is lost, in either call form", "TK-TY57.*written `\\^int`"
  t.src """
const Limit = 200

fn main() -> int:
  let a = {value: 5} u8
  let b = Limit u8
  let c = 1.5 f32
  return a ^int + b ^int
"""
  t.okCheck "...a value known here may keep the call"
  t.src """
fn main() -> int:
  return {value: 300} u8 ^int
"""
  t.badCheck "...and it has to fit", "TK-TY41.*300 does not fit u8"
  t.src """
distinct Duty = u8

fn main() -> int:
  return 0
"""
  t.badCheck "a distinct integer names its overflow rule", "TK-TY56.*\\[trapping\\]"
  t.src """
distinct Name = str
distinct Celsius = f64

fn main() -> int:
  let c = 21.5 Celsius
  return 0
"""
  t.okCheck "...text and floats need none"

  # std/bits' four bit casts (ruled 2026-12-30): a float and the unsigned
  # integer of its size, each read as the other, printed inline by every
  # backend. 1.0 is 0x3FF0000000000000, 1.5f is 0x3FC00000; -2.5's top bit is
  # its sign.
  t.src """
import bits
fn main() -> int:
  let a = {value: 1.0} f64ToBits
  if a != 4607182418800017408:
    return 1
  let b = {bits: a} f64FromBits
  if b != 1.0:
    return 2
  let n = {value: 0.0 - 2.5} f64ToBits
  let back = {bits: n} f64FromBits
  if back != 0.0 - 2.5:
    return 3
  let h = {value: 1.5} f32
  let c = {value: h} f32ToBits
  if c != 1069547520:
    return 4
  let d = {bits: c} f32FromBits
  if d != h:
    return 5
  let top = {a: n, by: 63} shiftRight
  return top ~int + 6
"""
  t.hostRuns "f64ToBits and its twins read a float's bits, and back", 7
  t.emits "...as a value cast, no runtime call", "cast\\[uint64\\]\\(1\\.0\\)"
  t.emitsOdin "...an Odin transmute", "transmute\\(u64\\)\\(f64\\(1\\.0\\)\\)"
  t.src """
import bits
fnsig ToBits = {value: f64} -> u64
fn apply({f: ToBits, x: f64}) -> u64:
  return {value: x} f
fn main() -> int:
  let b = {f: :f64ToBits, x: 2.0} apply
  if b != 4611686018427387904:
    return 1
  return 9
"""
  t.hostRuns "...and one is a fn like any other, by reference", 9
  t.finish()
