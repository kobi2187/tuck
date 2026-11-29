## The system layer PROTOTYPE (docs/design/SYSTEM-DECLARATIONS.md):
## `tuck system FILE --decl:X.system` compares a program to a declaration of
## how it is meant to work, and says which side disagrees.
##
## The three device programs each check clean against their declarations
## (tests/metal/devices/*/*.system). A small program, mutated once per rule,
## shows each check firing, and on the right side: "the code does more" at the
## code, "the declaration claims more" at the declaration line.

import std/[os, strutils]
import ../harness

const Dev = currentSourcePath().parentDir / ".." / "metal" / "devices"

proc systemSays(t: var T, name, decl: string, wanted: seq[string],
                dir = "", prog = "t.tuck", strict = false, wantRc = 0) =
  let d = if dir == "": t.curDir else: dir
  var argv = @["./tuck", "system", d / prog, "--decl:" & d / decl]
  if strict: argv.add "--strict"
  let idx = t.needCmd(argv)
  if t.phase == pCollect: return
  let (rc, text) = resultOf(t, idx)
  var missing: seq[string]
  for w in wanted:
    if not text.contains(w): missing.add w
  if rc == wantRc and missing.len == 0: t.ok name
  else: t.no name, "rc=" & $rc & ", missing " & $missing & ": " & text

const Prog = """
registry Ev:
  | Ping()  [signal]

fn onTick() [irq, irq_safe, no_alloc]:
  Ev.raise Ping

bind EXTI0 -> onTick [priority: 2]

fn readSensor() -> int:
  return 7

fn setupSensor():
  return

actor Worker [queue: 4]:
  n: int = 0
  on Ev.Ping():
    n += readSensor

fn main() -> int:
  setupSensor
  return 0
"""

const Decl = """
device Tick:
  raises Ev.Ping
  bounds: onTick <= 2 us [assumed]

device Sensor:
  serves readSensor
  setup setupSensor
  bounds: readSensor <= 5 us [measured]

device Work:
  bounds: Ping <= 10 us [assumed]

device Board:

system S:
  tick: Tick
    members: t.onTick
    line: EXTI0 [priority: 2]
  sensor: Sensor
    members: t.readSensor, t.setupSensor
  work: Work
    members: actor Worker
  board: Board
    members: t.main
    phase: boot

  tick -> work: Ev.Ping
  work -> sensor: readSensor

  never tick -> sensor
  chain tick -> work -> sensor within 100 us
"""

proc run*(t: var T) =
  # --- the three device programs match their declarations -----------------
  for (dir, prog, decl) in [("drone", "drone.tuck", "quad.system"),
                            ("irrigation", "irrigation.tuck", "irrigation.system"),
                            ("recorder", "recorder.tuck", "recorder.system")]:
    t.systemSays("the " & dir & " program matches its declaration", decl,
                 @["The code matches the declaration."], dir = Dev / dir, prog = prog)

  # --- the small program, as declared -------------------------------------
  t.src Prog
  t.addFile "s.system", Decl
  t.systemSays "a program that matches its declaration", "s.system",
               @["The code matches the declaration.",
                 "chain tick -> work -> sensor fits 100 us: 17 us",
                 "2 assumed, 1 measured"]

  # --- the code does more than declared: reported at the code -------------
  t.src Prog
  t.addFile "s.system", Decl.replace("  work -> sensor: readSensor\n", "")
  t.systemSays "an undeclared call is reported at the call", "s.system",
               @["The code does more than declared",
                 "t.tuck:18: work calls sensor.readSensor, but the system declares no edge work -> sensor"]

  t.src Prog
  t.addFile "s.system", Decl.replace("    members: t.onTick\n", "    members: t.onTick, t.readSensor\n").replace(
    "    members: t.readSensor, t.setupSensor\n", "    members: t.setupSensor\n")
  t.systemSays "a call to an operation the device does not serve", "s.system",
               @["does not serve 'readSensor'"]

  t.src Prog.replace("bind EXTI0 -> onTick [priority: 2]", "bind EXTI0 -> onTick [priority: 1]")
  t.addFile "s.system", Decl
  t.systemSays "a bind that disagrees with the instance's line", "s.system",
               @["bind EXTI0 [priority: 1, queue: -1] disagrees with tick's lines EXTI0 [priority: 2"]

  t.src Prog
  t.addFile "s.system", Decl.replace("    members: actor Worker\n", "    members: t.main\n")
  t.systemSays "an actor in no instance (the closed world)", "s.system",
               @["actor Worker belongs to no instance"]

  t.src Prog.replace("""fn onTick() [irq, irq_safe, no_alloc]:
  Ev.raise Ping""", """fn onTick() [irq, irq_safe, no_alloc]:
  Ev.raise Ping
  let x = readSensor""").replace("fn readSensor() -> int:", "fn readSensor() -> int [irq_safe, no_alloc]:")
  t.addFile "s.system", Decl
  t.systemSays "a `never` the code breaks", "s.system",
               @["never tick -> sensor, but the code has tick -> sensor"]

  t.src Prog.replace("    n += readSensor", "    n += readSensor\n    setupSensor")
  t.addFile "s.system", Decl
  t.systemSays "a setup operation called outside boot", "s.system",
               @["work calls sensor.setupSensor, a setup operation, outside boot"]

  # --- the declaration claims more than the code does: at the declaration --
  t.src Prog.replace("    n += readSensor", "    n += 1")
  t.addFile "s.system", Decl
  t.systemSays "a declared edge no code backs is reported at the declaration", "s.system",
               @["The declaration claims more than the code does",
                 "s.system:28: declared work -> sensor: readSensor, but no code does it"]

  t.src Prog
  t.addFile "s.system", Decl.replace("within 100 us", "within 10 us")
  t.systemSays "a chain whose bounds add up past its budget", "s.system",
               @["chain tick -> work -> sensor EXCEEDS 10 us: 17 us"]

  # --- strictness is opt-in (ruled 2026-11-29) -----------------------------
  t.src Prog.replace("    n += readSensor", "    n += 1")
  t.addFile "s.system", Decl
  t.systemSays "a disagreement is a warning by default", "s.system",
               @["no code does it"], wantRc = 0
  t.systemSays "...and fails the run under --strict", "s.system",
               @["no code does it"], strict = true, wantRc = 1
  t.finish()
