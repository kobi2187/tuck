# compiler/project_file.nim
#
# `tuck.toml`: the flags a project always wants, written once, so a terminal,
# CI and an editor all get the same answer for the same file.
#
#   stdlib = "stdlib-project"
#   max-complexity = 10
#
# A key is a FLAG by its own name, and this module only turns the file into
# those flags: `projectFlags` returns what the command line did not already say,
# and the driver reads them like any other. No later stage knows the file exists.
#
# The nearest `tuck.toml` at or above the source file's folder is the one read.
# Only what decides the RESULT of a check or a build belongs here. What one run
# asks for (`--release`, `-o:`, `--board:`, `--mock`) stays a flag.
#
# The format is the part of TOML those keys need, `key = value` and comments;
# anything else is refused with its line, never skipped: a misspelled key that
# did nothing would be a limit nobody enforces.
import std/[os, strutils, sequtils]
import actor_mode, concurrency, kernel_target

const ProjectFileName* = "tuck.toml"

type
  ProjectError* = object of ValueError
    ## A `tuck.toml` that cannot be read, as `path:line: what is wrong`.

  ValueKind = enum vkText, vkFolder, vkNumber, vkChoice

  Setting = object
    key: string
    kind: ValueKind
    choices: seq[string]    ## vkChoice: the values it takes

  Entry = object
    setting: Setting
    value: string

proc settings(): seq[Setting] =
  ## Every key, in the order an error message lists them.
  @[Setting(key: "stdlib", kind: vkFolder),
    Setting(key: "root", kind: vkFolder),
    Setting(key: "target", kind: vkText),
    Setting(key: "backend", kind: vkChoice, choices: @["nim", "odin", "d", "c"]),
    Setting(key: "actors", kind: vkChoice, choices: ActorMode.toSeq.mapIt($it)),
    Setting(key: "batch-count", kind: vkNumber),
    Setting(key: "batch-timeout", kind: vkNumber),
    Setting(key: "concurrency", kind: vkChoice,
            choices: ConcurrencyMode.toSeq.mapIt($it)),
    Setting(key: "frames", kind: vkChoice, choices: @["heap", "static"]),
    Setting(key: "max-complexity", kind: vkNumber),
    Setting(key: "max-fn-lines", kind: vkNumber),
    Setting(key: "isr-check", kind: vkChoice, choices: @["warn", "error"])]

proc refuse(at, msg: string) {.noreturn.} =
  raise newException(ProjectError, at & ": " & msg)

proc findProjectFile*(source: string): string =
  ## The nearest `tuck.toml` at or above the folder of `source`, or "".
  for dir in parentDirs(absolutePath(source).normalizedPath.parentDir):
    if fileExists(dir / ProjectFileName): return dir / ProjectFileName

# --- reading a line ---------------------------------------------------------

proc quotedValue(at, raw: string): string =
  ## A TOML string on one line: `"..."`, or `'...'`, which reads backslashes
  ## as they are.
  let close = raw.find(raw[0], 1)
  if close < 0: refuse(at, "this string has no closing quote")
  result = raw[1 ..< close]
  if raw[0] == '"' and '\\' in result:
    refuse(at, "escapes are not read here. Fix: put the value in single quotes")
  let rest = raw[close + 1 .. ^1].strip
  if rest != "" and not rest.startsWith("#"):
    refuse(at, "unexpected text after the value: " & rest)

proc checkedNumber(at, key, raw: string): string =
  result = raw.split('#')[0].strip
  if result == "" or not result.allCharsInSet(Digits):
    refuse(at, "`" & key & "` takes a whole number, 0 or more, got: " & result)

proc settingNamed(at, key: string): Setting =
  let all = settings()
  for s in all:
    if s.key == key: return s
  refuse(at, "no such setting: `" & key & "`\n  available: " &
             all.mapIt(it.key).join(", "))

proc checkedValue(at: string, s: Setting, raw: string): string =
  ## The value of one line, as text, once it is of the kind the key takes.
  if s.kind == vkNumber: return checkedNumber(at, s.key, raw)
  if raw == "" or raw[0] notin {'"', '\''}:
    refuse(at, "`" & s.key & "` takes a string. Fix: put the value in quotes")
  result = quotedValue(at, raw)
  if result == "": refuse(at, "`" & s.key & "` is empty")
  if s.kind == vkChoice and result notin s.choices:
    refuse(at, "`" & s.key & "` has no value \"" & result & "\"\n  available: " &
               s.choices.join(", "))

proc entryOn(at, line: string): Entry =
  if line.startsWith("["):
    refuse(at, "tables are not read here: every setting is `key = value`")
  let eq = line.find('=')
  if eq < 0: refuse(at, "expected `key = value`, got: " & line)
  let s = settingNamed(at, line[0 ..< eq].strip)
  Entry(setting: s, value: checkedValue(at, s, line[eq + 1 .. ^1].strip))

proc readEntries(path: string): seq[Entry] =
  var n = 0
  for raw in readFile(path).splitLines:
    inc n
    let line = raw.strip
    if line == "" or line.startsWith("#"): continue
    let at = path & ":" & $n
    let e = entryOn(at, line)
    if result.anyIt(it.setting.key == e.setting.key):
      refuse(at, "`" & e.setting.key & "` is set twice")
    result.add e

# --- becoming flags -----------------------------------------------------------

proc flagOf(e: Entry, dir: string): string =
  ## The flag an entry stands for. A folder is the project's own when it has
  ## one of that name, so the answer does not depend on the working directory;
  ## otherwise it is a name for `--stdlib:` to look up.
  if e.setting.key == "backend":
    return case e.value
      of "nim": "--nim"
      of "d": "--dlang"
      else: "--" & e.value
  var value = e.value
  if e.setting.kind == vkFolder and
     (e.setting.key == "root" or dirExists(absolutePath(value, dir))):
    value = absolutePath(value, dir).normalizedPath
  "--" & e.setting.key & ":" & value

proc settled(cli: seq[string], key: string): bool =
  ## Did the command line decide `key`, itself or by what it asks for? A knob
  ## of a mode goes with the mode, and a bare-metal or kernel build picks how
  ## tasks and actors run. TUCK_CONCURRENCY re-runs a build in the other mode
  ## without editing anything, so it wins over the file too.
  proc says(name: string): bool = cli.anyIt(it.startsWith("--" & name & ":"))
  let bare = says("board") or "--freestanding" in cli or kernelTargetOf(cli) != ktNone
  let paused = says("concurrency") or getEnv("TUCK_CONCURRENCY") != ""
  case key
  of "backend": cli.anyIt(it in ["--nim", "--odin", "--dlang", "--c"])
  of "actors": says(key) or bare
  of "batch-count", "batch-timeout": says(key) or says("actors") or bare
  of "concurrency": paused or bare
  of "frames": says(key) or paused
  else: says(key)

proc projectFlags*(source: string, cli: seq[string]):
    tuple[file: string, flags: seq[string]] =
  ## The project file that applies to `source` ("" when none does, or under
  ## `--no-project`) and the flags it adds to `cli`. Raises ProjectError.
  if "--no-project" in cli: return
  result.file = findProjectFile(source)
  if result.file == "": return
  for e in readEntries(result.file):
    if not cli.settled(e.setting.key):
      result.flags.add flagOf(e, result.file.parentDir)
