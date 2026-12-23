## NO OVERFLOW CHECK WHERE NONE CAN FAIL (compiler/arith_fits, bounds_guard).
##
## `+ - *` on `int` traps (#246). Where the operands' ranges show the result
## fits, the check is left out; where they do not, it stays and still stops.
## Each program runs on all three backends.

import ../harness

proc run*(t: var T) =
  ## Registers what loses its check, and what must keep it.
  t.src """
fn fib({n: int}) -> int:
  if n < 2: return n
  return ({n: n - 1} fib) + ({n: n - 2} fib)

fn rng({n: int}) -> int:
  var s = 42
  for i in 0 ..< n:
    s = (s * 41 + 7) % 1000
  return s

fn pairs({xs: Seq[int]}) -> int:
  var t = 0
  for i in 0 ..< xs.len - 1:
    let k = i + 1
    t = t + xs[k] - xs[i]
  return t

fn open({n: int, m: int}) -> int:
  let a = n + 1
  if n > 0 and m < n: return m + 1
  if n == 5: return n * 7
  var g = 0
  for g < 10:
    g = g + 1
  return a - 1

fn main() -> int:
  return ({n: 7} fib) + ({n: 3} rng) % 50 + ({xs: [1, 4, 9]} pairs) + ({n: 5, m: 6} open)
"""
  t.hostRuns "ranges from loops, branches and `%` give the same answers", 99
  t.emits "a base case makes the recursion's `n - 1` fit", """\(n - 1\)"""
  t.emits "a loop's name plus one fits", """ˑi \+ 1\)"""
  t.emits "a remainder's range is kept across a loop", """ˑs \* 41\) \+ 7\)"""
  t.emits "nothing is known of a parameter", """tuckArith\(n, 1, ovAdd, ovTrap"""

  t.src """
fn climb({lim: int}) -> int:
  var g = 0
  var s = 0
  for g < lim:
    s = s + 2 * (g % 9)
    g += 1
  if g > 5:
    g = g * 2
    g = g + 1
  return g + s

fn cross({n: int}) -> int:
  var a = n
  if a < 3:
    a = 9223372036854775807
    if n == 100: a = 1
    let b = a - 1
    return b % 100
  for a < 20:
    for a < 10:
      a = 9223372036854775806
      a = a + 1
    return a % 100
  return 0

fn main() -> int:
  let xs = [3, 1]
  return ({lim: 7} climb) + ({n: 1} cross) + ({n: 4} cross) + xs[xs.len - 1]
"""
  t.hostRuns "a local written in a loop or a branch", 71
  t.emits "a counter below its bound can take one more", """ˑg = \(tuckˑvˑg \+ 1\)"""

  t.src """
fn bad({n: int}) -> int:
  var a = n
  if a < 3:
    a = 9223372036854775807
    return a + 1
  return 0

fn main() -> int:
  return {n: 1} bad
"""
  t.hostRuns "a condition says nothing of a name written after it", 1,
             "Arithmetic overflow on int: \\+"

  t.src """
fn f({xs: Seq[int], big: int}) -> int:
  var s = 0
  for j in 0 ..< 3:
    s = s + xs[(j + big) - big]
  return s

fn main() -> int:
  let xs = [1, 2, 3]
  let a = {xs: xs, big: 4} f
  if a != 6: return 9
  return {xs: xs, big: 9223372036854775807} f
"""
  t.hostRuns "an index's inner sum still stops when only the whole is in range",
             1, "Arithmetic overflow on int: \\+"

  t.finish()

  t.src """
import seq

fn main() -> int:
  let rows = [[1, 2, 3], [4, 5, 6, 7]]
  var total = 0
  for i in 0 ..< rows.len:
    let row = rows[i]
    total += row[0]
  for i in 0 ..< rows.len:
    let row = rows[i]
    for j in 0 ..< row.len - 1:
      total += row[j] * row[j + 1]
  for i in 0 ..< rows.len:
    let row = rows[1 - i]
    let n = row.len - 1
    for j in 0 ..< n:
      total += row[j + 1]
  return total
"""
  t.hostRuns "a loop's bounds name the local they were written for", 128
