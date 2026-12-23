## `["GET", "DEL"]:` — one `match` arm for several values (#196; the spelling
## is the owner's). Any alternative picks the arm, each counts towards covering
## the subject, and a name in brackets is tested, never bound. The runs are on
## all three backends, because each prints an arm's labels its own way.

import ../harness

proc refused(t: var T, name, body, message: string) =
  ## A match of `c` (an enum) or `s` (a str) with the arms `body`.
  t.src "type C = {Red, Green, Blue}\nfn f({c: C, s: str}) -> int:\n  match " &
        body & "\n"
  t.badCheck name, message

proc run*(t: var T) =
  ## Registers the bracket-pattern assertions.
  t.src """
type Color = {Red, Green, Blue, Grey}
type Shape:
  | Box({w: int})
  | Tube({w: int})
  | Dot
type Fault = {Empty, TooBig, Odd}
const LIMIT = 9

fn word({verb: str}) -> int:
  match verb:
    ["GET", "DEL"]: return 1
    "SET": return 2
    _: return 4

fn shade({c: Color}) -> int:
  match c:
    [Red, Green]: return 1
    [Blue, Color.Grey]: return 2

fn width({s: Shape}) -> int:
  match s:
    [Box, Tube]: return s.w
    Dot: return 0

fn num({n: int}) -> int:
  let r = match n:
    [1, -2, LIMIT]: 10
    _: 0
  return r

fn real({x: f64}) -> int:
  match x:
    | [1.5, 2.5] -> return 1
    | _ -> return 0

fn pick({s: Shape}) -> int:
  let r = match s:
    [Dot, Tube]: 3
    Box: 5
  return r

fn risky({n: int}) -> !int [io, error: Fault]:
  if n == 0: return err Fault.Empty
  if n == 1: return err Fault.TooBig
  if n == 2: return err Fault.Odd
  return n

fn code({n: int}) -> int [io]:
  let r = {n: n} risky
  if r.ok: return 0
  match r.err:
    [Empty, Odd]: return 1
    TooBig: return 2

fn a() -> int:
  return ({verb: "DEL"} word) + ({verb: "SET"} word) + ({verb: "x"} word)

fn b() -> int:
  let g = {c: Color.Green} shade
  let h = {c: Color.Grey} shade
  let t = {w: 6} Shape.Tube
  return g + h + ({s: t} width) + ({s: t} pick)

fn c() -> int [io]:
  let n = ({n: 9} num) + ({n: -2} num) + ({n: 3} num)
  return n + ({x: 2.5} real) + ({n: 2} code) + ({n: 1} code)

fn main() -> int [io]:
  return a + b + c
"""
  t.hostRuns "any value in the brackets picks the arm: text, tags, payload " &
             "variants, numbers, consts, floats, errors", 43

  t.src """
type Link:
  | Down
  | Trying({n: int})
  | Up({n: int})
  transitions:
    Down -> Trying
    Trying -> Up
    Up -> Down

fn load({l: Link}) -> int:
  match l:
    [Trying, Up]: return l.n
    Down: return 1

fn main() -> int:
  var l = {n: 5} Link.Trying
  let a = {l: l} load
  l = {n: 6} Link.Up
  return a + ({l: l} load)
"""
  t.hostRuns "a state reached by one of several names keeps what they share", 11

  t.refused "each alternative counts towards covering the subject",
    "c:\n    [Red, Green]: return 1", "missing Blue"
  t.refused "one value cannot be in two arms",
    "c:\n    [Red, Green]: return 1\n    [Green, Blue]: return 2",
    "'Green' is matched twice"
  t.refused "...nor a literal twice in one",
    "s:\n    [\"a\", \"a\"]: return 1\n    _: return 2", "is matched twice"
  t.refused "a name in brackets is never a binding",
    "c:\n    [Red, other]: return 1\n    _: return 2",
    "'other' is not a value this match can test for"
  t.refused "...and a misspelt variant is named",
    "c:\n    [Red, Gren]: return 1\n    _: return 2", "'Gren' is not a variant"
  t.refused "`_` is an arm of its own",
    "s:\n    [\"a\", _]: return 1", "Expected a literal or a name"
  t.refused "one value takes no brackets",
    "s:\n    [\"a\"]: return 1\n    _: return 2", "One value needs no brackets"
  t.refused "empty brackets match nothing",
    "s:\n    []: return 1\n    _: return 2", "matches nothing"

  t.finish()
