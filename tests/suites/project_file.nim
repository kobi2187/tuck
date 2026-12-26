## `tuck.toml`, the project's own default flags (compiler/project_file.nim).
##
## Each case is a small project on disk and one command over it: what the file
## sets must show in the result, the command line must win, and a line the file
## gets wrong must be refused with its number, never skipped.
import std/[os, strutils]
import ../harness

const Branchy = """
fn pick({n: int}) -> int:
  if n > 2:
    return 1
  return 0

fn main() -> int:
  return {n: 3} pick
"""

proc says(t: var T, name: string, argv: seq[string], wantOk: bool,
          has: openArray[string], hasNot: openArray[string] = [], verb = vCheck) =
  ## Run `argv`: did it pass as expected, print every `has` and no `hasNot`?
  let idx = t.needCmd(argv, verb)
  if t.phase == pCollect: return
  if t.skippedCmd(idx): t.skip name; return
  let (rc, text) = t.resultOf(idx)
  var good = (rc == 0) == wantOk
  for h in has: good = good and h in text
  for h in hasNot: good = good and h notin text
  if good: t.ok name else: t.no name, "exit " & $rc & "\n" & text

proc project(t: var T, toml: string, source = Branchy): string =
  ## A project whose root holds `toml`, its source in `src/`; the source's path.
  t.src source
  t.addFile "tuck.toml", toml
  t.addFile "src/app.tuck", source
  t.curDir / "src" / "app.tuck"

proc refused(t: var T, name, toml: string, line: int, why: string) =
  let app = t.project(toml)
  t.says name, @["./tuck", "ch", app], false, ["tuck.toml:" & $line & ": ", why]

proc limits(t: var T) =
  let app = t.project("# the team's limits\nmax-complexity = 1   # strict\nmax-fn-lines = 0\n")
  t.says "a limit in tuck.toml applies, from a folder below it",
    @["./tuck", "ch", app], true, ["TK-CX01", "(limit 1)"]
  t.says "the command line wins over tuck.toml",
    @["./tuck", "ch", app, "--max-complexity:9"], true,
    ["OK", "tuck.toml, overridden by the command line: max-complexity = 1 (by --max-complexity:9)"],
    ["TK-CX01"]
  t.says "...and a flag that says the same is no override",
    @["./tuck", "ch", app, "--max-complexity:1"], true, ["TK-CX01"], ["overridden"]
  t.says "--no-project ignores tuck.toml, and says so",
    @["./tuck", "ch", app, "--no-project"], true,
    ["OK", "tuck.toml is ignored: --no-project"], ["TK-CX01"]
  t.says "-v names the project file in use",
    @["./tuck", "ch", app, "-v"], true, ["project settings from ", "tuck.toml"]
  # Its own project: every file is on disk before any command runs.
  discard t.project("max-complexity = 1\n")
  t.addFile "src/tuck.toml", "max-complexity = 9\n"
  t.addFile "src/deep/app.tuck", Branchy
  t.says "the nearest tuck.toml is the one read, whole",
    @["./tuck", "ch", t.curDir / "src" / "deep" / "app.tuck"], true, ["OK"], ["TK-CX01"]

proc library(t: var T) =
  ## A folder named in the file is the project's, from any working directory.
  const Uses = """
import greet

when STDLIB == "mylib":
  fn chosen() -> int:
    return 1

fn main() -> int:
  return hello + chosen
"""
  let app = t.project("stdlib = \"mylib\"\n", Uses)
  t.addFile "mylib/modules/greet.tuck", "fn hello() -> int:\n  return 2\n"
  t.says "stdlib: a folder beside tuck.toml, and its STDLIB blocks",
    @["./tuck", "ch", app], true, ["OK"]
  t.says "...which is not found without the file",
    @["./tuck", "ch", app, "--no-project"], false, ["greet"]

proc targets(t: var T) =
  const Two = """
when TARGET == "blue":
  fn colour() -> int:
    return 1

when TARGET == "red":
  fn paint() -> int:
    return 2

fn main() -> int:
  return colour
"""
  let app = t.project("target = 'blue'\n", Two)
  t.says "target selects the `when TARGET` blocks", @["./tuck", "ch", app], true, ["OK"]
  t.says "...and --target: overrides it",
    @["./tuck", "ch", app, "--target:red"], false, ["colour"]

proc backends(t: var T) =
  let app = t.project("backend = \"odin\"\nactors = \"batch\"\nbatch-count = 8\n" &
                      "concurrency = \"stackful\"\nframes = \"heap\"\n")
  let outDir = t.curDir / "out"
  t.says "backend picks the emitter", @["./tuck", "c", app, "-o:" & outDir], true,
    [".odin"], [".nim"], vEmit
  t.says "--nim picks Nim over tuck.toml", @["./tuck", "c", app, "--nim", "-o:" & outDir],
    true, ["app.nim"], [".odin"], vEmit
  t.says "another backend's flag is not a conflict with it",
    @["./tuck", "c", app, "--dlang", "-o:" & outDir], true, ["app.d"], [".odin"], vEmit
  t.says "--actors: takes the file's batch knobs with it",
    @["./tuck", "ch", app, "--actors:thread"], true,
    ["OK", "batch-count = 8 (by --actors:thread)"]
  t.says "a bare-metal build picks its own concurrency and actors",
    @["./tuck", "ch", app, "--freestanding"], true, ["OK"]

proc environment(t: var T) =
  ## The environment, then tuck.toml, then flags: the last one wins. Static
  ## frames are refused in a stackful build, which shows the mode in force.
  let app = t.project("concurrency = \"stackless\"\n")
  let run = "TUCK_CONCURRENCY=stackful ./tuck ch " & quoteShell(app) & " --frames:static"
  t.says "tuck.toml wins over TUCK_CONCURRENCY", @["sh", "-c", run], true, ["OK"]
  t.says "...and a flag wins over both",
    @["sh", "-c", run & " --concurrency:stackful"], false, ["--concurrency:stackful"]
  t.says "TUCK_CONCURRENCY applies where neither says",
    @["sh", "-c", run & " --no-project"], false, ["--concurrency:stackful"]

proc mistakes(t: var T) =
  t.refused "an unknown key is refused, with the ones there are",
    "\nmax-complexty = 3\n", 2, "max-complexity"
  t.refused "a value outside a key's list is refused", "backend = \"rust\"\n", 1, "nim, odin, d, c"
  t.refused "a limit that is no number is refused", "max-fn-lines = \"8\"\n", 1, "whole number"
  t.refused "a string without quotes is refused", "target = blue\n", 1, "quotes"
  t.refused "a string that never closes is refused", "target = \"blue\n", 1, "closing quote"
  t.refused "a key set twice is refused", "target = \"a\"\ntarget = \"b\"\n", 2, "twice"
  t.refused "a table is refused", "[build]\nbackend = \"c\"\n", 1, "tables"
  t.refused "a line that sets nothing is refused", "backend\n", 1, "key = value"
  t.refused "text after a value is refused", "target = \"a\" b\n", 1, "after the value"

proc propertyRun(t: var T) =
  ## `tuck test` runs the binary of a Nim build, whatever the project targets.
  let app = t.project("backend = \"odin\"\n", """
type Span:
  lo: int
  hi: int
  invariant:
    lo <= hi

fn at({a: u8}) -> Span:
  return {lo: 0, hi: 1} Span
""")
  t.says "tuck test runs in a project of another backend",
    @["./tuck", "test", app, "--properties", "--cases:3",
      "--out:" & t.curDir / "failures.txt"], true, ["3 cases"], [], vBuild

proc run*(t: var T) =
  ## Registers the project-file assertions.
  t.limits()
  t.library()
  t.targets()
  t.backends()
  t.environment()
  t.mistakes()
  t.propertyRun()
  t.finish()
