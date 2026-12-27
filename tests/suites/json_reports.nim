## `--format:json`: each report as one JSON document and nothing else on
## stdout, with the file and line of every entry (compiler/check_report.nim,
## compiler/report_json.nim). The text beside it goes to stderr.
import std/[json, os, strutils]
import ../harness

proc reads(t: var T, name: string, argv: seq[string], rc: int,
           holds: proc (j: JsonNode): bool, verb = vCheck) =
  ## Run `argv`, stderr dropped: is stdout one document for which `holds`?
  var quoted: seq[string]
  for a in argv: quoted.add quoteShell(a)
  let idx = t.needCmd(@["sh", "-c", quoted.join(" ") & " 2>/dev/null"], verb)
  if t.phase == pCollect: return
  if t.skippedCmd(idx): t.skip name; return
  let (got, text) = t.resultOf(idx)
  let good = try: got == rc and holds(parseJson(text)) except CatchableError: false
  if good: t.ok name else: t.no name, "exit " & $got & "\n" & text

proc entry(j: JsonNode, key, value: string): JsonNode =
  ## The first object of the list `j` whose `key` is `value`.
  for e in j:
    if e[key].getStr == value: return e
  raise newException(ValueError, "no entry with " & key & " = " & value)

const Small = """
fn main() -> int:
  return 0
"""

proc checks(t: var T) =
  t.src """
pending:
  fn later({n: int}) -> int

fn pick({n: int, m: int}) -> u8:
  if n > 2:
    return n ~u8
  return 0

fn main() -> int:
  return 0
"""
  let f = t.curDir / "t.tuck"
  let ch = @["./tuck", "ch", f, "--format:json", "--max-complexity:1"]
  t.reads "ch: a program that checks, with its pending fns, casts and size", ch, 0,
    proc (j: JsonNode): bool =
      j["ok"].getBool and j["diagnostics"].len == 0 and
        j["pending"][0]["line"].getInt == 2 and
        j["pending"][0]["path"].getStr.endsWith("t.tuck") and
        j["narrowing"][0]["line"].getInt == 6 and
        j["size"].entry("name", "pick")["complexity"].getInt == 2 and
        j["limits"]["complexity"].getInt == 1
  t.reads "timing: the pending and size reports are not in the document",
    @["./tuck", "timing", f, "--format:json"], 0,
    proc (j: JsonNode): bool = j.kind == JObject
  t.reads "iface --json: nor here",
    @["./tuck", "iface", f, "--json"], 0, proc (j: JsonNode): bool = j.kind == JObject
  t.reads "effects: what each fn declares and could promise, at its line",
    @["./tuck", "effects", f, "--format:json"], 0,
    proc (j: JsonNode): bool =
      let p = j["facts"].entry("name", "pick")
      p["line"].getInt == 4 and p["pure"].getBool and
        j["callables"].entry("name", "t.pick")["line"].getInt == 4

  t.src "fn main() -> int:\n  return \"a\"\n"
  t.reads "ch: an error, taken apart", @["./tuck", "ch", t.curDir / "t.tuck", "--format:json"], 1,
    proc (j: JsonNode): bool =
      let d = j["diagnostics"][0]
      not j["ok"].getBool and d["line"].getInt == 2 and d["severity"].getStr == "error" and
        d["path"].getStr.endsWith("t.tuck") and "expects int" in d["message"].getStr
  t.src "fn main( -> int:\n"
  t.reads "ch: a syntax error, the same way",
    @["./tuck", "ch", t.curDir / "t.tuck", "--format:json"], 1,
    proc (j: JsonNode): bool =
      let d = j["diagnostics"][0]
      d["line"].getInt == 1 and d["col"].getInt > 1 and d["path"].getStr.endsWith("t.tuck")
  t.src "import nowhere\n\n" & Small
  t.reads "ch: an import that is not there names the file",
    @["./tuck", "ch", t.curDir / "t.tuck", "--format:json"], 1,
    proc (j: JsonNode): bool = j["diagnostics"][0]["path"].getStr.endsWith("t.tuck")

proc features(t: var T) =
  t.src """
type Door:
  | Open
  | Shut
  transitions:
    Open -> Shut: close

fn close({d: Door.Open}) -> Door:
  return Door.Shut

registry AppEvents:
  | Rang({n: int})

on AppEvents.Rang({n: int}):
  let x = n

fn ring() -> void:
  AppEvents.raise Rang {n: 1}

fn main() -> int:
  return 0
"""
  let f = t.curDir / "t.tuck"
  t.reads "protocol: an edge with its ends and the fns that make it",
    @["./tuck", "protocol", f, "--format:json"], 0,
    proc (j: JsonNode): bool =
      let e = j["entries"].entry("kind", "edge")
      e["from"].getStr == "Open" and e["to"].getStr == "Shut" and
        e["by"][0].getStr == "close" and e["line"].getInt == 1
  t.reads "audit --events: who raises and who handles, with lines",
    @["./tuck", "audit", f, "--events", "--format:json"], 0,
    proc (j: JsonNode): bool =
      let ev = j["registries"].entry("name", "AppEvents")["events"][0]
      ev["raisers"][0]["line"].getInt == 17 and ev["handlers"][0]["line"].getInt == 13

  t.src """
extern [c, header: "<stdlib.h>"]:
  fn abs({n: i32}) -> i32

fn size({n: i32}) -> i32:
  return {n: n} abs

fn main() -> int:
  return 0
"""
  t.reads "mock: each extern a fn reaches, and whether --mock stubs it",
    @["./tuck", "mock", t.curDir / "t.tuck", "--from:size", "--format:json"], 0,
    proc (j: JsonNode): bool =
      let e = j["externs"].entry("name", "abs")
      e["stubbed"].getBool and e["line"].getInt == 2
  t.reads "system: parts, edges and findings",
    @["./tuck", "system", "tests/metal/devices/irrigation/irrigation_system.tuck",
      "--format:json"], 1,
    proc (j: JsonNode): bool =
      j["instances"].entry("name", "rtc")["line"].getInt == 10 and
        j["edges"].len > 0 and j["findings"][0]["path"].getStr.endsWith(".tuck")
  t.src """
task tick() -> int [io]:
  return 1

fn main() -> int:
  let n = tick
  return n
"""
  t.reads "frames: each frame, at its line",
    @["./tuck", "frames", t.curDir / "t.tuck", "--format:json"], 0,
    proc (j: JsonNode): bool =
      j["frames"].entry("name", "tick")["line"].getInt == 1

proc properties(t: var T) =
  t.src """
type Span:
  lo: int
  hi: int
  invariant:
    lo <= hi

fn at({a: u8}) -> Span:
  return {lo: a ^int, hi: 3} Span
"""
  let argv = @["./tuck", "test", t.curDir / "t.tuck", "--properties", "--format:json",
               "--out:" & t.curDir / "fails.txt"]
  t.reads "test --cases:0 lists the targets without a build", argv & "--cases:0", 0,
    proc (j: JsonNode): bool = j["targets"].entry("name", "at")["line"].getInt == 7
  t.reads "test: the calls that failed", argv & "--cases:20", 1,
    proc (j: JsonNode): bool = "at" in j["targets"][0]["failures"][0].getStr, vBuild
  let away = t.curDir / "built"
  t.reads "test -o:DIR builds the generated tests there", argv & "--cases:20" & ("-o:" & away), 1,
    proc (j: JsonNode): bool =
      j["targets"][0]["buildError"].getStr == "" and fileExists(away / "t_props_at.nim"), vBuild

proc codes(t: var T) =
  t.reads "explain all: every code with its explanation",
    @["./tuck", "explain", "all", "--format:json"], 0,
    proc (j: JsonNode): bool =
      j.len > 100 and j.entry("code", "TK-TY05")["explanation"].getStr.len > 20

proc refusals(t: var T) =
  t.src Small
  let idx = t.needCmd(@["./tuck", "protocol", t.curDir / "t.tuck", "--format:sarif"], vCheck)
  const name = "a format a report does not have is refused, not ignored"
  if t.phase == pCollect: return
  let (rc, text) = t.resultOf(idx)
  if rc != 0 and "no --format:sarif" in text: t.ok name else: t.no name, text

proc run*(t: var T) =
  ## Registers the JSON report assertions.
  t.checks()
  t.features()
  t.properties()
  t.codes()
  t.refusals()
  t.finish()
