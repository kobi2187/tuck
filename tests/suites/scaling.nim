## The compiler's own time must grow with the program, not with its square.
##
## Each case is a generated program of one shape: many statements, many types,
## many branches. The cap is on CPU time (`ulimit -t`), so a busy machine does
## not fail it, and sits about three times above what the shape takes now and
## well under what it took when a pass looked through the whole body, module or
## program for each thing in it. A case that hits its cap means some pass does
## that again: profile it with callgrind rather than raising the cap.

import std/strutils
import ../harness

const Main = "fn main() -> int:\n"

proc each(n: int, text: string): string =
  ## `text` n times, `#` being which one.
  for i in 0 ..< n: result.add text.replace("#", $i)

proc within(t: var T, name, verb: string, seconds: int) =
  ## The snippet compiles, in at most `seconds` of CPU time.
  var cmd = "ulimit -t " & $seconds & "; exec " & tuckExe & " " & verb & " " &
            t.curDir & "/t.tuck --root:" & t.root
  if verb == "c": cmd.add " -o:" & t.curDir
  let idx = t.needCmd(@["bash", "-c", cmd], if verb == "c": vEmit else: vCheck)
  if t.phase != pReport: return
  let label = name & ", within " & $seconds & " s of CPU"
  if t.skippedCmd(idx): t.skip label
  else:
    let (rc, text) = t.resultOf(idx)
    if rc == 0: t.ok label else: t.no label, "exit " & $rc & "\n" & text

proc run*(t: var T) =
  # A335: a removed phi was looked for in every block of the body.
  t.src Main & each(150, "  let v# = #\n") & "  var t = 0\n  for t < 9:\n" &
        each(150, "    if t > v#:\n      t = t + 1\n") & "    t = t + 1\n  return t % 7\n"
  t.within "one loop with 150 branches", "ch", 5

  # A336: the live set was copied at each `if`, the backend's copy of the tree
  # kept its seen-table as a list.
  t.src Main & "  var t = 0\n" &
        each(1400, "  let v# = t + #\n  if v# > 5:\n    t = t + v#\n") &
        "  return t % 7\n"
  t.within "one fn of 4200 lines", "c", 9

  t.src "import seq\n\ntype R:\n  name: str\n  xs: Seq[int]\n\n" & Main &
        "  var t = 0\n" & each(1000, "  let xs#: Seq[int] = [1, 2]\n" &
        "  var r# = {name: \"a\", xs: xs#} R\n  r#.name = r#.name + \"b\"\n" &
        "  t = t + r#.xs.len\n") & "  return t % 7\n"
  t.within "1000 records changed in part", "ch", 5

  # A337: a declaration was found by reading the module from the top.
  t.src "import seq\n" & each(1200, "type B#:\n  v: int\n\n" &
        "fn p#[T]({x: T}) -> T:\n  return x\n\n") & Main & "  var t = 0\n" &
        each(1200, "  let b# = {v: #} B#\n  let c# = {x: b#} p#\n" &
        "  t = t + c#.v\n") & "  return t % 7\n"
  t.within "1200 generic fns, each used once", "ch", 6

  t.src "type E:\n  | Bad\n\n" &
        each(900, "fn f#({x: int}) -> int! [io, error: E]:\n  if x < 0:\n" &
        "    return err E.Bad\n  return x + #\n\n") &
        "fn main() -> int [io]:\n  var t = 0\n" &
        each(900, "  let r# = {x: #} f#\n  if r#.ok:\n    t = t + r#.value\n") &
        "  return t % 7\n"
  t.within "900 results tested one after another", "ch", 6

  # A338: the deep end of the same shapes. A chain is as deep a tree as it is
  # long, and each `else` was printed one level further in.
  t.src Main & "  var t = 3\n  if t == 0:\n    t = 1\n" &
        each(1000, "  elif t == 1#:\n    t = #\n") & "  return t % 7\n"
  t.within "an elif chain of 1000 branches", "c", 5
  t.src Main & "  let a = 1\n  let t = a" & each(1000, " + a") & "\n  return t % 7\n"
  t.within "a sum of 1000 terms", "c", 4

  t.finish()
