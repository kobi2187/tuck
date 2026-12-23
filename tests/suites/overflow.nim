## Integer overflow is a policy the author chose, and trapping is the default
## (issue #16, step 3; ROADMAP 2026-08-25 ruling 4).
##
## A wrapped counter is a hang; a saturated reading is a silently wrong
## measurement; either keeps travelling after the site that made it is
## forgotten. So `+ - *` on an integer TRAPS unless the type says
## otherwise — `[wrapping]` for a sequence number that genuinely wraps,
## `[saturating]` for a reading that genuinely clamps. `int` and `i64` trap
## like the rest (ruling 2026-12-23, #246). Every assertion that runs, runs on all three
## backends, because the claim is that they behave alike (before this, Nim and
## Odin wrapped silently and D did not compile a narrow `+`).

import ../harness

proc run*(t: var T) =
  ## Registers the overflow-policy assertions.
  t.src """
fn main() -> int:
  var x: u8 = 250
  x = x + 10
  return 0
"""
  t.hostRuns "a narrow integer traps on overflow by default", 1,
             "Arithmetic overflow on"

  t.src """
fn main() -> int:
  var x: u8 = 5
  x = x - 10
  return 0
"""
  t.hostRuns "...subtraction below zero traps too", 1, "Arithmetic overflow on"

  t.src """
fn main() -> int:
  var x: u16 = 300
  x = x * 300
  return 0
"""
  t.hostRuns "...and multiplication", 1, "Arithmetic overflow on"

  t.src """
fn main() -> int:
  var x: u8 = 200
  x += 100
  return 0
"""
  t.hostRuns "...a compound `+=` is checked like the `+` it stands for", 1,
             "Arithmetic overflow on"

  t.src """
fn main() -> int:
  let a: u8 = 100
  let b: u8 = 100
  let c = a + b
  let big: int = 9000000000
  let d = big + big
  return (c ^int) - 200 + (d /i 18000000000)
"""
  t.hostRuns "arithmetic that fits is unchanged, `int` included", 1

  t.src """
type Seq16 = u16 [wrapping]

fn main() -> int:
  let s: Seq16 = 65535 Seq16
  let n = s + (1 Seq16)
  return n ^int
"""
  t.hostRuns "[wrapping] wraps: 65535 + 1 is 0", 0

  t.src """
type Strict = i16 [trapping]

fn main() -> int:
  let s: Strict = 32767 Strict
  let n = s + (1 Strict)
  return 0
"""
  t.hostRuns "[trapping] says so out loud, and traps", 1, "Arithmetic overflow on"

  t.src """
fn main() -> int:
  var x: i32 = -2147483647
  x = x - 10
  return 0
"""
  t.hostRuns "a signed type traps below its minimum too", 1,
             "Arithmetic overflow on"

  t.src """
fn main() -> int:
  var x: u64 = 18446744073709551615
  x = x + 1
  return 0
"""
  t.hostRuns "...and u64, which has no wider intermediate to hide in", 1,
             "Arithmetic overflow on"

  t.src """
fn grow({n: int}) -> int:
  return n * 4

fn main() -> int:
  let big = {n: 4611686018427387904} grow
  return big
"""
  t.hostRuns "`int` traps as a narrow integer does (#246)", 1,
             "Arithmetic overflow on int: \\*"

  t.src """
fn main() -> int:
  var x: i64 = 9223372036854775807
  x += 1
  return 0
"""
  t.hostRuns "...and `i64`", 1, "Arithmetic overflow on i64: \\+"

  t.src """
fn neg({n: int}) -> int:
  return -n
fn main() -> int:
  let r = {n: -9223372036854775808} neg
  if r < 0: return 7
  return 1
"""
  t.hostRuns "...and `-n` on the minimum", 1, "Arithmetic overflow on int: -"

  t.src """
const K: int = 6 * 7
const N: i64 = 1000 * 1000

type Hash = int [wrapping]
type Cap = int [saturating]

fn mix({h: i64, k: int}) -> i64:
  return h * 2 + 3

fn main() -> int:
  let a: i64 = 2 * 3

  var t = 0
  t += K * 2
  t -= 4
  let m = {h: a, k: 1} mix
  let h = (9223372036854775807 Hash) + (1 Hash)
  if (h ^int) != -9223372036854775808: return 1
  let c = (9223372036854775807 Cap) + (1 Cap)
  if (c ^int) != 9223372036854775807: return 2
  if N != 1000000: return 3
  if t != 80: return 4
  if m != 15: return 5
  return 42
"""
  t.hostRuns "a 64-bit type wraps or saturates when it says so; constants still fold", 42

  t.finish()
