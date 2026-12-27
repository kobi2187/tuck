## `--debug`, `--track`, `--pause-on` and `--assert` (docs/debugging.md):
## what they print, where they stop, what they refuse (compiler/probes.nim,
## compiler/tuck_probe.nim), and that every C line of a fn has a Tuck line
## (compiler/c_lines.nim).
import std/[os, strutils]
import ../harness

proc shell(t: var T, name, script: string, rc: int, says: openArray[string],
           verb = vRun, silent = "") =
  ## Run `script` with F the program, D a directory of its own.
  let d = t.curDir / "out-" & name.multiReplace((" ", "-"), ("'", ""), (":", ""), (",", ""), (";", ""))
  let idx = t.needCmd(@["sh", "-c", "D=" & quoteShell(d) & "; F=" &
    quoteShell(t.curDir / "t.tuck") & "; mkdir -p $D; " & script], verb)
  if t.phase == pCollect: return
  if t.skippedCmd(idx): t.skip name; return
  let (got, text) = t.resultOf(idx)
  for s in says:
    if s notin text: t.no name, "missing: " & s & "\n" & text; return
  if silent != "" and silent in text: t.no name, "says: " & silent & "\n" & text
  elif got != rc: t.no name, "exit " & $got & "\n" & text
  else: t.ok name

proc built(flags: string): string =
  "./tuck b $F -o:$D " & flags & " >$D/build 2>&1 || { cat $D/build; exit 99; }; $D/t 2>&1"

const Search = """
fn find({xs: Seq[int], want: int}) -> int:
  var low = 0
  var high = xs.len - 1
  for low <= high:
    let mid = (low + high) /i 2
    if xs[mid] == want: return mid
    if xs[mid] < want:
      low = mid + 1
    else:
      high = mid - 2
  return -1

fn main() -> int:
  let xs = [1, 3, 5, 7, 9, 11, 13]
  return {xs: xs, want: 3} find
"""

const Shapes = """
import seq

type State:
  | Idle
  | Busy({left: int, who: str})

type Pt:
  x: int
  y: int

actor Counter:
  total: int = 0
  on add({n: int}):
    total += n

task step() -> int:
  var i = 0
  for i < 2:
    i += 1
  return i

fn main() -> int:
  var s = State.Idle
  s = {left: 3, who: "ann"} State.Busy
  var p = {x: 1, y: 2} Pt
  p.x = 5
  var xs = {items: [1], value: 2} push
  xs[0] = 9
  Counter send add {n: 4}
  let r = step
  match s:
    Busy:
      p.y = s.left
    _:
      p.y = 1
  return p.y
"""

proc run*(t: var T) =
  t.src Search
  t.shell "--track prints each change with its line, and the program is the same",
    built("--track:find.low --track:find.high"), 1,
    ["t.tuck:2: find.low = 0", "t.tuck:3: find.high = 6", "t.tuck:10: find.high 6 -> 1", "t.tuck:8: find.low 0 -> 1"]
  t.shell "--pause-on stops at the first change, not at the first value",
    built("--pause-on:find.high"), 1, ["t.tuck:10", "find.high 6 -> 1"]
  t.shell "--assert stops where the condition fails, with the changes that led there",
    built("'--assert:find:high - low > 0'"), 1, ["not true", "high - low > 0", "t.tuck:8", "find.high 6 -> 1", "find.low 0 -> 1"]
  t.shell "a condition that holds stops nothing",
    built("'--assert:find:low >= 0'"), 1, ["find.low 0 -> 1"], silent = "not true"
  t.shell "TUCK_TRACK_LOG takes the changes as JSON lines",
    "export TUCK_TRACK_LOG=$D/log; " & built("--track:find.high") & "; r=$?; cat $D/log; exit $r", 1,
    ["\"kind\": \"change\"", "\"line\": 10", "\"was\": \"6\"", "\"now\": \"1\""]

  t.src Shapes
  t.shell "variants, fields, lists, actors and tasks",
    built("--track:main.s --track:main.p.x --track:main.xs --track:Counter.total --track:step.i"), 3,
    ["main.s Idle -> Busy {left: 3, who: \"ann\"}", "main.p.x 1 -> 5", "main.xs [1, 2] -> [9, 2]",
     "Counter.total", "step.i 1 -> 2"]
  t.shell "--debug: a match of blocks builds, and the program is the same", built("--debug"), 3, []

  # The C the debugger steps through: no line of a Tuck fn is another file's.
  t.shell "an actor's handler has its own line",
    "export TUCK_NIMCACHE=$D/nc; " & built("--debug") & " >/dev/null; grep -m1 -c '^#line 14 ' $D/nc/@mt.nim.c.lines.c", 0, []

  t.src """
fn main() -> int:
  var xs = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
  xs[18] = 7
  xs[18] = 7
  return xs[18]
"""
  t.shell "a change past the items shown is found, once",
    built("--track:main.xs") & " | grep -m1 -c 'past what is shown'", 0, ["1"]

  t.src Search
  t.shell "a name that is not there is named", "./tuck b $F -o:$D --track:find.lwo", 1, ["lwo", "find"], vCheck
  t.shell "so is a fn", "./tuck b $F -o:$D --track:fnd.low", 1, ["fnd"], vCheck
  t.shell "a condition is a bool", "./tuck b $F -o:$D --assert:find:low+1", 1, ["bool"], vCheck
  t.shell "a flag with no variable", "./tuck b $F -o:$D --track:find", 1, ["--track"], vCheck
  t.shell "not with --release", "./tuck b $F -o:$D --debug --release", 1, ["--release"], vCheck
  t.shell "not on Odin", "./tuck b $F -o:$D --debug --odin", 1, ["for the Nim and C backends"], vCheck
  t.shell "tracking is not on C", "./tuck b $F -o:$D --track:find.low --c", 1, ["for the Nim backend only"], vCheck
