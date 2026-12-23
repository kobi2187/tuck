## Decision tables are LOWERED (ROADMAP M4.2), not built by the emitters.
##
## `lowering_decisions` turns a table into an ordinary body before any backend
## sees it: a `match` over a packed integer key when every column is
## enumerable, an `if` chain ending in the catch-all row otherwise. The three
## emitters used to build the table themselves and had drifted — D packed a
## table of any size where Nim and Odin fell back to a chain above 4096
## combinations. What a backend still spells its own way is the ORDINAL of an
## enum or bool (`exkOrdinal`), and that is asserted here per backend.
##
## Every runtime assertion is `hostRuns`: the same program, the same answer,
## on all three.

import ../harness

proc run*(t: var T) =
  ## Registers the decision-table assertions: packed and chained lowering,
  ## the emitted `match`, and the tables' results when run.
  # --- packed: every column enumerable ---------------------------------------
  #
  # Eight combinations, three outcomes, first match wins: `High _ true` is
  # listed before `High _ false`, and the `big` column only matters for Low.
  # Each combination's answer is folded into one number, so a single wrong
  # combination anywhere changes the printed result.
  t.src """
import console
import str

type Priority:
  | High
  | Low

type Action:
  | Secure
  | Fast
  | Now

decision classify({urgency: Priority, big: bool, encrypted: bool}) -> Action:
  | High  _     true  -> Secure
  | High  _     false -> Fast
  | Low   true  _     -> Now
  | Low   false _     -> Fast

fn code({a: Action}) -> int:
  match a:
    Secure: return 1
    Fast: return 2
    Now: return 3

fn one({p: Priority, b: bool, e: bool}) -> int:
  let a = {urgency: p, big: b, encrypted: e} classify
  return {a: a} code

fn main() -> int [io]:
  var n = 0
  n = n * 4 + {p: High, b: false, e: false} one
  n = n * 4 + {p: High, b: false, e: true} one
  n = n * 4 + {p: High, b: true, e: false} one
  n = n * 4 + {p: High, b: true, e: true} one
  n = n * 4 + {p: Low, b: false, e: false} one
  n = n * 4 + {p: Low, b: false, e: true} one
  n = n * 4 + {p: Low, b: true, e: false} one
  n = n * 4 + {p: Low, b: true, e: true} one
  {text: n.toStr} printLine
  return 0
"""
  # 2,1,2,1 then 2,2,3,3 in base 4: 0b10_01_10_01_10_10_11_11 = 39343.
  t.hostRuns "packed: every combination answers its first matching row", 0,
             "39343"
  t.emits "packed: Nim spells the ordinal ord()", r"ord\(urgency\)"
  t.emitsOdin "packed: Odin spells an enum's ordinal int()", r"int\(urgency\)"
  t.emitsOdin "packed: ...and a bool's as a ternary", r"\(encrypted \? 1 : 0\)"
  t.emitsD "packed: D spells the ordinal as a cast", r"cast\(long\)\(urgency\)"
  t.emits "packed: combinations with one outcome share an arm",
          r"of \d+, \d+"
  t.omits "packed: no comparison chain", r"elif"

  # --- chained: an open column ----------------------------------------------
  #
  # An int column cannot be enumerated, so the rows become guards in order
  # and the table must end in a catch-all (the checker demands it).
  t.src """
import console
import str

decision fee({units: int, member: bool}) -> int:
  | 0  _     -> 0
  | 1  true  -> 5
  | 1  false -> 7
  | _  true  -> 9
  | _  _     -> 11

fn main() -> int [io]:
  var n = 0
  n = n * 16 + {units: 0, member: false} fee
  n = n * 16 + {units: 1, member: true} fee
  n = n * 16 + {units: 1, member: false} fee
  n = n * 16 + {units: 2, member: true} fee
  n = n * 16 + {units: 3, member: false} fee
  {text: n.toStr} printLine
  return 0
"""
  # 0,5,7,9,11 in base 16: 0x0579B = 22427.
  t.hostRuns "chained: rows fire in order, the catch-all last", 0, "22427"
  t.omitsOdin "chained: an open column is never packed", r"switch"

  # --- one outcome ----------------------------------------------------------
  #
  # Every combination answers the same: there is nothing to dispatch on, and
  # the lowered body is a bare return rather than a match with one arm.
  t.src """
decision always({a: bool}) -> int:
  | true  -> 4
  | false -> 4

fn main() -> int:
  return {a: true} always
"""
  t.hostRuns "one outcome: the table is a plain return", 4
  t.omits "one outcome: no case at all", r"case"

  # --- a table called from above its declaration ------------------------------
  #
  # A lowered table is an ordinary fn, so the Nim backend now gives it a
  # forward declaration like any other (its own emitter wrote a header of its
  # own and was skipped there). Nim's code reordering already carried this
  # simple shape; the assertion is that the change keeps it working.
  t.src """
fn main() -> int:
  return {a: false} pick

decision pick({a: bool}) -> int:
  | true  -> 1
  | false -> 6
"""
  t.hostRuns "a table is callable from a fn declared above it", 6

  # --- columns whose variants carry data --------------------------------------
  #
  # A column tests WHICH variant a value is, never what it carries, so a sum
  # with data is as enumerable as one without. These tables used to check and
  # then build on no backend: the chain compared a whole value with a tag.
  # `keyed` packs; `chained` has an open column and compares ordinals; `single`
  # is a sum of one variant, whose tag a backend may store differently.
  t.src """
import wire

type Only:
  | One({n: int})

type Phase:
  | Fresh({who: str})
  | Live({who: str, n: int})

decision keyed({p: Phase, m: Msg}) -> int:
  | Fresh Auth -> 1
  | Live  Text -> 2
  | _     Ping -> 3
  | _     _    -> 4

decision chained({m: Msg, n: int, ok: bool}) -> int:
  | Auth 7 true  -> 1
  | Text _ false -> 2
  | Ping _ _     -> 3
  | _    _ _     -> 4

decision single({o: Only, ok: bool}) -> int:
  | One true -> 1
  | One false -> 2

fn asked({m: Msg}) -> int:
  let f = {who: "x"} Phase.Fresh
  let l = {who: "x", n: 1} Phase.Live
  let a = {p: f, m: m} keyed
  let b = {p: l, m: m} keyed
  let c = {m: m, n: 7, ok: true} chained
  let d = {m: m, n: 7, ok: false} chained
  return a * 1000 + b * 100 + c * 10 + d

fn main() -> int:
  let ma = {name: "n"} Msg.Auth
  let mt = {text: "n"} Msg.Text
  let mo = {n: 5} Only.One
  let a = {m: ma} asked
  let t = {m: mt} asked
  let p = {m: Msg.Ping} asked
  let o = {o: mo, ok: false} single
  if a == 1414 and t == 4242 and p == 3333 and o == 2: return 42
  return 1
"""
  t.addFile "wire.tuck", """
type Msg:
  | Auth({name: str})
  | Text({text: str})
  | Ping
"""
  t.okCheck "data columns: checked"
  t.hostRuns "data columns: packed, chained and one-variant tables agree", 42
  t.emits "data columns: Nim keys on the tag", r"ord\(m\.kind\)"

  const sums = """
type Msg:
  | Auth({name: str})
  | Text({text: str})
  | Ping

"""
  t.src sums & """
decision route({m: Msg, live: bool}) -> int:
  | Auth _    -> 1
  | Text true -> 2
  | Ping _    -> 3
"""
  t.badCheck "data columns: a gap is proven, and named",
    r"has a gap — no row matches \(m: Text, live: false\)"
  t.src sums & """
decision route({m: Msg}) -> int:
  | Auth -> 1
  | Text -> 2
  | Ping -> 3
"""
  t.okCheck "data columns: complete without a catch-all"
  t.src sums & """
decision route({m: Msg}) -> int:
  | Auth -> 1
  | _    -> 2
  | Ping -> 3
"""
  t.badCheck "data columns: a row after the catch-all is unreachable", "unreachable"
  # A name that is no variant was only looked for when EVERY column could be
  # listed; beside an int it reached the backends.
  t.src sums & """
decision route({m: Msg, n: int}) -> int:
  | Auht 1 -> 1
  | _    _ -> 2
"""
  t.badCheck "a misspelt variant beside an open column is refused",
    "'Auht' is not a value of Msg"
  t.src sums & """
decision route({m: Msg, n: int}) -> int:
  | Auth 1 -> 1
  | _    _ -> 2
"""
  t.okCheck "the same row spelt right is accepted"
