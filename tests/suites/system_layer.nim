## The system layer (docs/design/SYSTEM-DECLARATIONS.md): `device`, `system`
## and `fulfils`, checked by `tuck check` against the code, reported by
## `tuck system FILE`.
##
## The three device programs match their declarations. A small program,
## mutated once per rule, shows each check firing on its side: the code doing
## more (at the code site) or the declaration claiming more (at its line).
## Warnings by default; `system NAME [strict]:` makes `tuck check` fail.

import std/[os, strutils]
import ../harness

const Dev = currentSourcePath().parentDir / ".." / "metal" / "devices"

proc says(t: var T, name: string, cmd: string, wanted: seq[string], wantRc = 0,
          file = "", dir = "") =
  ## `tuck <cmd> FILE`; every text in `wanted` appears, and the exit status.
  let d = if dir == "": t.curDir else: dir
  let idx = t.needCmd(@["./tuck", cmd, d / (if file == "": "t.tuck" else: file)])
  if t.phase == pCollect: return
  let (rc, text) = resultOf(t, idx)
  var missing: seq[string]
  for w in wanted:
    if not text.contains(w): missing.add w
  if rc == wantRc and missing.len == 0: t.ok name
  else: t.no name, "rc=" & $rc & ", missing " & $missing & ": " & text

proc lineOf(src, needle: string): int =
  let lines = src.splitLines
  for i, l in lines:
    if needle in l: return i + 1

const Prog = """
registry Ev:
  | Ping()  [signal]

device Tick:
  raises Ev.Ping
  bounds: onTick <= 2 us [assumed]

device Sensor:
  serves readSensor
  setup setupSensor
  bounds: readSensor <= 5 us [measured]
  protocol:
    start: Off
    Off -> On: setupSensor
    On -> On: readSensor

device Work:
  bounds: Ping <= 10 us [assumed]

device Board:

system S:
  tick: Tick
    line: EXTI0 [priority: 2]
  sensor: Sensor
  work: Work
  board: Board
    phase: boot

  tick -> work: Ev.Ping
  work -> sensor: readSensor

  never tick -> sensor
  chain tick -> work -> sensor within 100 us

fn onTick() [irq, irq_safe, no_alloc, fulfils: tick]:
  Ev.raise Ping

bind EXTI0 -> onTick [priority: 2]

fn readSensor() -> int [irq_safe, no_alloc, fulfils: Sensor]:
  return 7

fn setupSensor() [fulfils: Sensor]:
  return

actor Worker [queue: 4, fulfils: work]:
  n: int = 0
  on Ev.Ping():
    n += readSensor

fn main() -> int [fulfils: board]:
  setupSensor
  return 0
"""

const Handshake = """
registry Ev:
  | Ping()  [signal]

device Pinger:
  raises Ev.Ping
  serves ack
  protocol:
    start: Idle
    Idle -> Fired: Ev.Ping
    Fired -> Idle: ack

device Work:

device Board:

system S:
  pinger: Pinger
    line: EXTI0 [priority: 2]
  work: Work
  board: Board
    phase: boot

  pinger -> work: Ev.Ping
  work -> pinger: ack

fn onTick() [irq, irq_safe, no_alloc, fulfils: pinger]:
  Ev.raise Ping

bind EXTI0 -> onTick [priority: 2]

fn ack() [fulfils: Pinger]:
  return

actor Worker [queue: 4, fulfils: work]:
  n: int = 0
  on Ev.Ping():
    n += 1
    if n > 3:
      ack
      return
    ack

fn main() -> int [fulfils: board]:
  return 0
"""

proc run*(t: var T) =
  # --- the three device programs match their declarations -----------------
  for (dir, prog) in [("drone", "drone.tuck"), ("irrigation", "irrigation.tuck"),
                      ("recorder", "recorder.tuck")]:
    t.says("the " & dir & " program matches its system declaration", "system",
           @["The code matches the declaration."], file = prog, dir = Dev / dir)

  # --- the small program, as declared -------------------------------------
  t.src Prog
  t.okCheck "device, system and fulfils check as declarations"
  t.says "a program that matches its declaration", "system",
         @["The code matches the declaration.",
           "chain tick -> work -> sensor fits 100 us: 17 us",
           "2 assumed, 1 measured"]
  t.omits "the system layer emits nothing", "readSensorX"

  # --- the code does more than declared: at the code ----------------------
  let noEdge = Prog.replace("  work -> sensor: readSensor\n", "")
  t.src noEdge
  t.says "an undeclared call is reported at the call, by tuck check", "check",
         @["t.tuck:" & $lineOf(noEdge, "n += readSensor") & ":1: System Warning [TK-SY01]: " &
           "work calls sensor.readSensor, but the system declares no edge work -> sensor"]

  t.src Prog.replace("  serves readSensor\n", "")
  t.says "a call to an operation the device does not serve", "system",
         @["[TK-SY03] sensor (Sensor) does not serve 'readSensor'"]

  t.src Prog.replace("bind EXTI0 -> onTick [priority: 2]", "bind EXTI0 -> onTick [priority: 1]")
  t.says "a bind that disagrees with its instance's line", "system",
         @["[TK-SY09] bind EXTI0 [priority: 1, queue: -1] disagrees with tick's lines EXTI0 [priority: 2"]

  t.src Prog.replace("actor Worker [queue: 4, fulfils: work]:", "actor Worker [queue: 4]:")
  t.says "an actor in no instance (the closed world)", "system",
         @["[TK-SY11] actor Worker belongs to no instance"]

  t.src Prog.replace("  Ev.raise Ping", "  Ev.raise Ping\n  let x = readSensor")
  t.says "a `never` the code breaks", "system",
         @["[TK-SY12] never tick -> sensor, but the code has tick -> sensor"]

  t.src Prog.replace("    n += readSensor", "    n += readSensor\n    setupSensor")
  t.says "a setup operation called outside boot", "system",
         @["[TK-SY14] work calls sensor.setupSensor, a setup operation, outside boot"]

  # --- the declaration claims more: at the declaration line ---------------
  t.src Prog.replace("    n += readSensor", "    n += 1")
  t.says "a declared edge no code makes is reported at the declaration", "system",
         @["The declaration claims more than the code does",
           "t.tuck:" & $lineOf(Prog, "work -> sensor: readSensor") &
           ": [TK-SY08] declared work -> sensor: readSensor, but no code does it"]

  t.src Prog.replace("within 100 us", "within 10 us")
  t.says "a chain whose bounds add up past its budget", "system",
         @["[TK-SY13] chain tick -> work -> sensor EXCEEDS 10 us: 17 us"]

  # --- fulfils ------------------------------------------------------------
  t.src Prog.replace("[irq, irq_safe, no_alloc, fulfils: tick]", "[irq, irq_safe, no_alloc, fulfils: tock]")
  t.says "fulfils naming no instance or device", "system",
         @["[TK-SY18] fulfils names 'tock', which is neither an instance of S nor a device"]

  t.src Prog.replace("  sensor: Sensor\n", "  sensor: Sensor\n  spare: Sensor\n")
  t.says "fulfils naming a device with two instances must name one", "system",
         @["fulfils Sensor: the system has 2 instances of it (sensor, spare); name one: fulfils S.sensor"]

  t.src Prog.replace("fn readSensor() -> int [irq_safe, no_alloc, fulfils: Sensor]:",
                     "fn readSensor() -> int [irq_safe, no_alloc, fulfils: S.sensor]:")
  t.says "fulfils may name the instance, qualified by its system", "system",
         @["The code matches the declaration."]

  # --- protocol order (TK-SY15): typestate over the device's protocol ------
  t.src Prog.replace("fn main() -> int [fulfils: board]:\n  setupSensor",
                     "fn main() -> int [fulfils: board]:\n  let early = readSensor\n  setupSensor")
  t.says "boot uses an operation before its setup", "system",
         @["[TK-SY15] sensor.readSensor is out of order: Sensor's protocol allows it from On, " &
           "and here sensor can only be Off"]

  t.src Prog.replace("    On -> On: readSensor", "    On -> On: readSenser")
  t.says "a protocol naming an operation the device does not have", "system",
         @["[TK-SY18] Sensor's protocol names 'readSenser'"]

  t.src Handshake
  t.says "a handler that always answers its device leaves it ready for the next event",
         "system", @["The code matches the declaration."]

  t.src Handshake.replace("""    if n > 3:
      ack
      return""", """    if n > 3:
      return""")
  t.says "a path that skips the answer leaves the device stuck", "system",
         @["[TK-SY15] the Ev.Ping handler can leave pinger in Fired, from which Ev.Ping never " &
           "comes again (Pinger's protocol raises it from Idle)"]

  t.src Handshake.replace("    n += 1\n", "    n += 1\n    ack\n")
  t.says "an answer given twice is out of order from every state", "system",
         @["[TK-SY15] pinger.ack is out of order: Pinger's protocol allows it from Fired, " &
           "and here pinger can only be Idle"]

  # --- strictness is opt-in (ruled 2026-11-29) -----------------------------
  t.src Prog.replace("    n += readSensor", "    n += 1")
  t.says "a disagreement is a warning: tuck check still passes", "check",
         @["System Warning [TK-SY08]"], wantRc = 0
  t.src Prog.replace("    n += readSensor", "    n += 1").replace("system S:", "system S [strict]:")
  t.says "under `system S [strict]:` it is an error and tuck check fails", "check",
         @["System Error [TK-SY08]", "1 disagreement(s) with system S [strict]"], wantRc = 1
  t.finish()
