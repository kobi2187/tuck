## The system layer (docs/design/SYSTEM-DECLARATIONS.md): `device`, `system`
## and `fulfils`, checked by `tuck check` against the code, reported by
## `tuck system FILE`.
##
## The three device programs match their declarations. A small program,
## mutated once per rule, shows each check firing on its side: the code doing
## more (at the code site) or the declaration claiming more (at its line).
## Warnings by default; `system NAME [strict]:` makes `tuck check` fail.

import std/[os, strutils, algorithm]
import ../harness

const Dev = currentSourcePath().parentDir / ".." / "metal" / "devices"
const Supervised = staticRead(currentSourcePath().parentDir / ".." / "metal" / "devices" / "stress" / "pingpong_supervised.tuck")
const Owned = staticRead(currentSourcePath().parentDir / ".." / "metal" / "devices" / "stress" / "pingpong_owned.tuck")

proc says(t: var T, name: string, cmd: string, wanted: seq[string], wantRc = 0,
          file = "", dir = "", extra: seq[string] = @[], absent: seq[string] = @[]) =
  ## `tuck <cmd> FILE [extra]`; every text in `wanted` appears, none in
  ## `absent` does, and the exit status.
  let d = if dir == "": t.curDir else: dir
  let idx = t.needCmd(@["./tuck", cmd, d / (if file == "": "t.tuck" else: file)] & extra)
  if t.phase == pCollect: return
  let (rc, text) = resultOf(t, idx)
  var missing: seq[string]
  for w in wanted:
    if not text.contains(w): missing.add w
  for a in absent:
    if text.contains(a): missing.add "(absent) " & a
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
      enter pinger: Idle
      return
    ack
    enter pinger: Idle

fn main() -> int [fulfils: board]:
  return 0
"""

const Lending = """
buffer Burst: Array[8, u32]

fn complete(l: Lease):
  l.release

fn transfer(x: int) -> int:
  Burst[0] = 3 ~u32
  let lease = Burst.lend
  let a = lease.address
  if x > 3:
    lease.release
    return 2
  defer:
    lease.release
  if a == 0 ~u32:
    return 1
  return 0

fn handOver() -> int:
  let lease = Burst.lend
  complete {l: lease}
  return Burst.len

fn main() -> int:
  var n = 0
  loop:
    let lease = Burst.lend
    n += 1
    if n > 2:
      lease.release
      break
    lease.release
  Burst[1] = 4 ~u32
  let t = transfer {x: 1}
  let h = handOver
  return t + h - 1
"""

const Pins = """
registry Ev:
  | Ping()  [signal]

register GPIOA_BSRR at 0x40010810:
  BSRR: bits 0..31 [write]

register GPIOA_IDR at 0x40010808:
  IDR3: bit 3 [read]

register GPIOA_CRL at 0x40010800:
  PIN4: bits 16..19 [read, write]

const ledOn: u32 = 16

device Tick:
  raises Ev.Ping

device Led:
  serves blink

device Button:
  serves pressed

device Work:

device Board:

system S:
  tick: Tick
    line: EXTI0 [priority: 2]
  led: Led
    pins: PA4 [out]
  button: Button
    pins: PA3 [in]
  work: Work
  board: Board
    phase: boot

  tick -> work: Ev.Ping
  work -> led: blink
  work -> button: pressed

fn onTick() [irq, irq_safe, no_alloc, fulfils: tick]:
  Ev.raise Ping

bind EXTI0 -> onTick [priority: 2]

fn blink() [fulfils: led]:
  GPIOA_BSRR.BSRR = ledOn
  GPIOA_BSRR.BSRR = 1048576

fn pressed() -> bool [fulfils: button]:
  return GPIOA_IDR.IDR3

actor Worker [queue: 4, fulfils: work]:
  n: int = 0
  on Ev.Ping():
    blink
    if pressed:
      n += 1

fn main() -> int [fulfils: board]:
  GPIOA_CRL.PIN4 = 3
  GPIOA_BSRR.BSRR = 16
  return 0
"""

const Sessions = """
device Broker:
  serves connect, publish, close
  handle Session
  protocol per Session:
    start: Closed
    end: Closed
    Closed -> Open: connect
    Open -> Open: publish
    Open -> Closed: close

device App:
  serves run

device Board:

system S:
  broker: Broker
  app: App
  board: Board
    phase: boot

  board -> app: run
  app -> broker: connect, publish, close

type Session:
  | Closed({id: int})
  | Open({id: int})
  transitions:
    Closed -> Open
    Open -> Closed

fn connect({id: int}) -> Session [fulfils: broker]:
  return {id: id} Session.Open

fn publish({s: Session, v: int}) [fulfils: broker]:
  return

fn close({s: Session}) -> Session [fulfils: broker]:
  return {id: 0} Session.Closed

fn run({n: int}) -> int [fulfils: app]:
  var a = {id: 1} connect
  if n > 5:
    a = {s: a} close
    return 1
  var b = {id: 2} connect
  {s: a, v: 5} publish
  {s: b, v: 6} publish
  a = {s: a} close
  b = {s: b} close
  return 0

fn main() -> int [fulfils: board]:
  return {n: 1} run
"""

const Lamp = """
device Lamp:
  serves lightOn, lightOff
  protocol:
    start: Dark
    Dark -> Lit: lightOn
    Lit -> Dark: lightOff

device Board:

system S:
  lamp: Lamp
  board: Board
    phase: boot

  board -> lamp: lightOff, lightOn

fn lightOn() [fulfils: lamp]:
  return

fn lightOff() [fulfils: lamp]:
  return

fn main() -> int [fulfils: board]:
  var n = 0
  if lamp is Dark:
    n += 1
  lightOn
  enter lamp: Lit
  if lamp is Lit:
    n += 2
  if lamp is Dark:
    n += 4
  lightOff
  enter lamp: Dark
  if lamp is Dark:
    n += 8
  return n
"""

const Shared = """
device Counter:
  serves bump

device Board:

device Panel:

system S:
  share hits: int = 5 between counter, board
  counter: Counter
  board: Board
    phase: boot
  panel: Panel

  board -> counter: bump

fn bump() [fulfils: counter]:
  lock hits:
    hits = hits + 1

fn main() -> int [fulfils: board]:
  bump
  bump
  var n = 0
  lock hits:
    n = hits
  return n
"""

const Restart = """
device Work:

device Boss:
  serves reboot

device Board:

system S:
  work: Work
  boss: Boss
    owns: work
  board: Board
    phase: boot

  board -> boss: reboot

actor Worker [queue: 4, fulfils: work]:
  n: int = 3
  on bump():
    n = n + 10

fn reboot() [fulfils: boss]:
  restart work

fn bumped() -> bool:
  return Worker.n == 13

fn main() -> int [fulfils: board]:
  Worker send bump
  Worker.waitUntil {pred: :bumped}
  reboot
  return Worker.n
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
         @["[TK-SY09] bind EXTI0 [priority: 1, queue: -1] disagrees with tick's lines EXTI0 [priority: 2"], wantRc = 1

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

  t.src Prog.replace("  bounds: onTick <= 2 us [assumed]", "  bounds: onTick <= 2 us [assumed], onIdle <= 50 us [assumed]")
  t.says "a chain sums what it runs, not every bound its parts declare", "system",
         @["chain tick -> work -> sensor fits 100 us: 17 us"], absent = @["onIdle"]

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
      enter pinger: Idle
      return""", """    if n > 3:
      return""")
  t.says "a path that skips the answer leaves the device stuck", "system",
         @["[TK-SY15] the Ev.Ping handler can leave pinger in Fired, from which Ev.Ping never " &
           "comes again (Pinger's protocol raises it from Idle; if stopping there is meant, " &
           "declare it `end: Fired`)"]

  t.src Handshake.replace("""    if n > 3:
      ack
      enter pinger: Idle
      return""", """    if n > 3:
      return""").replace("    start: Idle\n", "    start: Idle\n    end: Fired\n")
  t.says "a handler may leave the part in a declared `end:` state on purpose", "system",
         @["The code matches the declaration."]
  t.src Handshake.replace("    start: Idle\n", "    start: Idle\n    end: Stopped\n")
  t.says "an `end:` names a state of the protocol", "system",
         @["[TK-SY18] Pinger's protocol ends at 'Stopped', which no edge names"]
  t.src Handshake.replace("    n += 1\n", "    n += 1\n    ack\n    enter pinger: Idle\n")
  t.says "an answer given twice is out of order from every state", "system",
         @["[TK-SY15] pinger.ack is out of order: Pinger's protocol allows it from Fired, " &
           "and here pinger can only be Idle"]

  # --- leases (TK-SY16): a DMA buffer lent to hardware is affine -----------
  # `defer:` runs when its BLOCK ends (as Nim's defer, Odin's defer and D's
  # scope(exit) do), not at the fn's exit: the buffer is the CPU's again after
  # the `if`. The old lease walk held it to the end of main.
  t.src """
buffer Burst: Array[8, u32]

fn main() -> int:
  var n = 0
  if n == 0:
    let lease = Burst.lend
    defer:
      lease.release
    n += 1
  Burst[0] = 3 ~u32
  return n
"""
  t.okCheck "a `defer:` releases the lease when its block ends"
  t.runs "...and the program runs", 1

  t.src Lending
  t.okCheck "a lease released or handed on, on every path, checks"
  t.emits "Nim: release is the runtime's barrier", "tuckLeaseRelease\\("
  t.hostRuns "a lending program runs the same on every backend", 7
  t.src Lending.replace("  let a = lease.address\n", "  let a = lease.address\n  Burst[2] = 1 ~u32\n")
  t.badCheck "the CPU touching a lent buffer", "TK-SY16.*Burst is lent to hardware .`lease`, line " & $lineOf(Lending, "  let lease = Burst.lend") &
             ". until `lease.release`"
  let leaky = Lending.replace("    lease.release\n    return 2", "    return 2")
  t.src leaky
  t.badCheck "a path that returns with the lease still live",
             "TK-SY16.*`lease` .Burst.lend. can reach the end of transfer .line " &
             $lineOf(leaky, "    return 2") & ". unreleased"
  t.src Lending.replace("  defer:\n    lease.release\n", "  lease.release\n  lease.release\n")
  t.badCheck "a lease released twice", "TK-SY16.*`lease` is already released here, so it cannot be released"
  t.src Lending.replace("  complete {l: lease}\n", "  complete {l: lease}\n  let b = lease.address\n")
  t.badCheck "a lease used after it was handed on", "TK-SY16.*`lease` is already handed on here"
  t.src Lending.replace("  return Burst.len", "  Burst[0] = 1 ~u32\n  return Burst.len")
  t.badCheck "the buffer touched after its lease was handed on",
             "TK-SY16.*the lease was handed on: whoever holds it releases it"
  t.src Lending.replace("    let lease = Burst.lend\n    n += 1", "    let lease = Burst.lend\n    let again = Burst.lend\n    again.release\n    n += 1")
  t.badCheck "a buffer lent twice", "TK-SY16.*Burst is lent already .`lease`"
  t.src Lending.replace("  let a = lease.address\n", "  let a = lease.address\n  let b = Burst.lend.address\n")
  t.badCheck "a lend nobody names cannot be released", "TK-SY16.*Burst.lend makes a lease, which must be named"
  t.src Lending.replace("    if n > 2:\n      lease.release\n      break", "    if n > 2:\n      break")
  t.badCheck "a loop that breaks out with the lease live", "TK-SY16.*can reach the end of main"
  t.src Lending.replace("fn complete(l: Lease):\n  l.release", "fn complete(l: Lease):\n  let a = l.address")
  t.badCheck "a lease parameter is the callee's to release", "TK-SY16.*`l` can reach the end of complete"

  # --- pins (TK-SY17): a GPIO port is owned per pin ----------------------
  t.src Pins
  t.says "each part touches only its own pins (boot configures any)", "system",
         @["The code matches the declaration."]
  t.src Pins.replace("  GPIOA_BSRR.BSRR = ledOn\n", "  GPIOA_BSRR.BSRR = ledOn + 1\n")
  t.says "a set/reset bit for a pin no instance owns", "system",
         @["[TK-SY17] led drives PA0 (GPIOA_BSRR), which no instance owns: claim it with `pins:` in led"], wantRc = 1
  t.src Pins.replace("  return GPIOA_IDR.IDR3", "  GPIOA_BSRR.BSRR = 1048576\n  return GPIOA_IDR.IDR3")
  t.says "a pin another part owns", "system",
         @["[TK-SY17] button drives PA4 (GPIOA_BSRR), which led owns (pins:)"], wantRc = 1
  t.src Pins.replace("    pins: PA3 [in]", "    pins: PA4 [in]")
  t.says "reading a pin another part owns, and a pin claimed twice", "system",
         @["[TK-SY17] button reads PA3 (GPIOA_IDR), which no instance owns",
           "[TK-SY17] PA4 is claimed by both led and button"], wantRc = 1
  t.src Pins.replace("fn blink() [fulfils: led]:\n  GPIOA_BSRR.BSRR = ledOn",
                     "fn blink() [fulfils: led]:\n  var v: u32 = 16\n  GPIOA_BSRR.BSRR = v")
  t.says "a set/reset value the check cannot compute", "system",
         @["[TK-SY17] led writes GPIOA_BSRR with a value the check cannot compute"], wantRc = 1

  # --- every move is written: `enter x: State` (ruled 2026-11-29) --------
  let noCall = Handshake.replace("    ack\n    enter pinger: Idle\n", "    enter pinger: Idle\n")
  t.src noCall
  t.says "entering a state no call on the path leads to", "system",
         @["t.tuck:" & $(noCall.splitLines.len - noCall.splitLines.reversed.find("    enter pinger: Idle")) &
           ": [TK-SY15] enter pinger: Idle, but nothing on every path here makes that move: " &
           "Pinger's protocol enters Idle from Fired by ack, and here pinger can be Fired"]
  t.src Handshake.replace("    ack\n    enter pinger: Idle\n", "    if n > 1:\n      ack\n    enter pinger: Idle\n")
  t.says "a call on only one path does not make the move on both", "system",
         @["[TK-SY15] enter pinger: Idle, but nothing on every path here makes that move"]
  t.src Handshake.replace("    ack\n    enter pinger: Idle\n", "    ack\n")
  t.says "a call alone does not move the device: the handler leaves it Fired", "system",
         @["[TK-SY15] the Ev.Ping handler can leave pinger in Fired"]
  t.src Handshake.replace("    ack\n    enter pinger: Idle\n", "    ack\n    enter pinger: Idel\n")
  t.says "an enter names a state of the protocol", "system",
         @["[TK-SY18] enter pinger: Idel, but Pinger's protocol has no state Idel (it has Fired, Idle)"]
  let booted = Prog.replace("fn main() -> int [fulfils: board]:\n  setupSensor\n",
      "fn main() -> int [fulfils: board]:\n  setupSensor\n  enter sensor: On\n  let first = readSensor\n").replace(
      "  work -> sensor: readSensor\n", "  work -> sensor: readSensor\n  board -> sensor: readSensor\n")
  t.src booted
  t.says "after the setup and its enter, boot may read", "system", @["The code matches the declaration."]
  t.src booted.replace("  enter sensor: On\n", "")
  t.says "without the enter, the sensor is still Off", "system",
         @["[TK-SY15] sensor.readSensor is out of order: Sensor's protocol allows it from On, " &
           "and here sensor can only be Off"]
  t.src "fn main() -> int:\n  enter rtc: Armed\n  return 0\n"
  t.badCheck "an enter with no system names nothing", "TK-SY26.*enter rtc: Armed, but the program declares no system"
  t.src Prog.replace("    On -> On: readSensor", "    On -> On: readSensor ok")
  t.badCheck "a protocol label is one operation; the code enters the state",
             "a protocol label is one operation or event; the code enters the state it leads to"

  # --- many connections: a protocol per value of a handle type -----------
  # A session's state is its variant (owner, 2026-11-30): the type checker
  # follows it, the session check reads it at each operation and exit.
  t.src Sessions
  t.says "two sessions, each opened, used and closed in its own order", "system",
         @["The code matches the declaration."]
  t.hostRuns "a program holding two sessions runs the same on every backend", 0
  let again = Sessions.replace("  b = {s: b} close\n  return 0", "  b = {s: b} close\n  {s: a, v: 9} publish\n  return 0")
  t.src again
  t.says "a closed session used again", "system",
         @["t.tuck:" & $lineOf(again, "{s: a, v: 9} publish") &
           ": [TK-SY15] a.publish is out of order: Broker's Session protocol allows it from Open, " &
           "and here a can only be Closed"]
  let leak = Sessions.replace("  b = {s: b} close\n", "")
  t.src leak
  t.says "a session left open at the end", "system",
         @["t.tuck:" & $lineOf(leak, "  var b = {id: 2} connect") &
           ": [TK-SY15] `b` can reach the end of run (line " & $lineOf(leak, "  return 0") &
           ") as Open: a Session may only be dropped as Closed"]
  t.src Sessions.replace("    a = {s: a} close\n    return 1", "    return 1")
  t.says "an early return leaves the first open", "system",
         @["[TK-SY15] `a` can reach the end of run (line"]
  let loop = Sessions.replace("  {s: a, v: 5} publish\n", "  for i in 0 ..< 3:\n    {s: a, v: i} publish\n    a = {s: a} close\n")
  t.src loop
  t.says "a session closed inside a loop is closed the second time round", "system",
         @["[TK-SY15] a.publish is out of order: Broker's Session protocol allows it from Open, " &
           "and here a can be Closed: `match` it first"]
  let deferred = Sessions.replace("  var b = {id: 2} connect\n", "  defer:\n    a = {s: a} close\n  var b = {id: 2} connect\n").replace("  a = {s: a} close\n  b = {s: b}", "  b = {s: b}")
  t.src deferred
  t.says "a session closed in `defer:` is open until its block ends", "system",
         @["The code matches the declaration."]
  t.src Sessions.replace("  a = {s: a} close\n  b = {s: b}", "  a = {s: a} close\n  enter a: Closed\n  b = {s: b}")
  t.badCheck "`enter` moves a part, not a session", "TK-SY26.*enter a: Closed, but a is not an instance of S.*reassignment"
  let excl = Sessions.replace("  handle Session\n", "  handle Session [exclusive]\n")
  t.src excl
  t.says "an exclusive handle refuses a second one while the first is open", "system",
         @["t.tuck:" & $lineOf(excl, "  var b = {id: 2} connect") &
           ": [TK-SY15] a second Session opened while `a` can still be Open: Broker's " &
           "Session is exclusive (one open at a time)"]
  t.src excl.replace("  var b = {id: 2} connect\n  {s: a, v: 5} publish\n", "  {s: a, v: 5} publish\n  a = {s: a} close\n  var b = {id: 2} connect\n").replace(
                     "  a = {s: a} close\n  b = {s: b}", "  b = {s: b}")
  t.says "...and accepts one after another", "system", @["The code matches the declaration."]
  # A collection mixes states (owner, 2026-11-30): an item taken out can hold
  # any variant, as a parameter can, and `match` narrows it.
  let coll = "import seq\n\n" & Sessions.replace("fn main() -> int [fulfils: board]:", """fn each() -> int [fulfils: app]:
  var xs: Seq[Session] = []
  var a = {id: 1} connect
  xs = {items: xs, value: a} push
  a = {s: a} close
  for x in xs:
    {s: x, v: 1} publish
  return 0

fn main() -> int [fulfils: board]:""").replace("  board -> app: run", "  board -> app: run, each").replace("  serves run\n", "  serves run, each\n").replace("  return {n: 1} run\n", "  return {n: 1} run + each\n")
  t.src coll
  t.says "an item taken out of a collection can hold any state", "system",
         @["[TK-SY15] x.publish is out of order: Broker's Session protocol allows it from Open, " &
           "and here x can be Closed: `match` it first"]
  t.src coll.replace("    {s: x, v: 1} publish\n", "    match x:\n      Open:\n        {s: x, v: 1} publish\n      Closed:\n        discard\n")
  t.says "...and `match` narrows it", "system", @["The code matches the declaration."]
  t.src Sessions.replace("  protocol per Session:", "  protocol per Sesion:")
  t.badCheck "a per-value protocol names the device's handle type", "`protocol per X:` names the device's `handle` type"
  t.src Sessions.replace("    Open -> Closed: close", "    Open -> Shut: close")
  t.says "the protocol's states are the handle's variants", "system",
         @["[TK-SY18] Broker's protocol per Session names Shut, which is no variant of Session (it has Closed, Open)"]
  t.src Sessions.replace("  transitions:\n    Closed -> Open\n    Open -> Closed\n", "")
  t.says "the handle is a sum type with transitions", "system",
         @["[TK-SY18] Broker's handle Session must be a sum type with `transitions:`"]

  # --- no bare edges; the compiler infers what to write (owner, 2026-11-30) --
  t.src Prog.replace("  work -> sensor: readSensor\n", "  work -> sensor\n")
  t.says "a bare edge is an error, with the list the code needs", "check",
         @["System Error [TK-SY20]: the edge work -> sensor names nothing it carries; " &
           "the code needs `work -> sensor: readSensor`"], wantRc = 1
  t.src Prog.replace("  work -> sensor: readSensor\n", "")
  t.says "a missing edge says the line to write", "system",
         @["[TK-SY01] work calls sensor.readSensor, but the system declares no edge " &
           "work -> sensor; the code needs `work -> sensor: readSensor`"]
  t.src Prog.replace("  serves readSensor\n", "  serves readSensor, calibrate\n").replace(
      "  work -> sensor: readSensor\n", "  work -> sensor: readSensor\n").replace(
      "    n += readSensor\n", "    n += readSensor\n    calibrate\n").replace(
      "fn setupSensor() [fulfils: Sensor]:", "fn calibrate() [fulfils: Sensor]:\n  return\n\nfn setupSensor() [fulfils: Sensor]:")
  t.says "an operation the edge does not list: the whole line to write", "system",
         @["[TK-SY02] work calls sensor.calibrate, which the edge work -> sensor does not list; " &
           "the code needs `work -> sensor: calibrate, readSensor`"]
  t.says "--suggest prints every edge the code needs against the declaration", "system",
         @["work -> sensor: calibrate, readSensor", "# declared without calibrate",
           "tick -> work: Ev.Ping", "# declared"], extra = @["--suggest"]
  t.src Prog.replace("  serves readSensor\n", "  serves readSensor, calibrate\n")
  t.says "a served operation nothing implements", "system",
         @["[TK-SY21] Sensor serves 'calibrate', but no fn of sensor implements it"]

  # --- the run-time shadow of a part's state: `x is S` (stress finding 8) --
  t.src Lamp
  t.says "`is` tests and `enter` moves a part's state", "system", @["The code matches the declaration."]
  t.hostRuns "the shadow starts at `start` and follows every enter, on every backend", 11
  t.src Lamp.replace("  if lamp is Lit:\n", "  if lamp is Lt:\n")
  t.says "`is` names a state of the protocol", "system",
         @["[TK-SY18] lamp is Lt, but Lamp's protocol has no state Lt"]
  # TK-SY26: inside a system, a system form names what the system declares.
  t.src Owned.replace("    lend Ping to stream\n", "    lend Pnig to stream\n")
  t.badCheck "a lend names a declared buffer (TK-SY26)",
             "TK-SY26.*lend Pnig to stream, but Pnig is not a declared buffer"
  t.src Owned.replace("    take Ping from stream\n", "    take Ping from strem\n")
  t.badCheck "a take names a part (TK-SY26)",
             "TK-SY26.*take Ping from strem, but strem is not an instance of Player"
  t.src "fn main() -> int:\n  lock x:\n    return 1\n  return 0\n"
  t.badCheck "`lock` with no system names nothing", "TK-SY26.*lock x.*declares no system"
  t.src "fn main() -> int:\n  if rtc is Armed:\n    return 1\n  return 0\n"
  t.badCheck "`is` with no system names nothing", "TK-SY26.*rtc is Armed, but the program declares no system"
  let async = Handshake.replace("  serves ack\n", "  serves ack, reset\n").replace(
      "    Fired -> Idle: ack\n", "    Fired -> Idle: ack\n    Idle -> Idle: reset\n").replace(
      "  work -> pinger: ack\n", "  work -> pinger: ack\n  board -> pinger: reset\n").replace(
      "fn ack() [fulfils: Pinger]:", "fn reset() [fulfils: Pinger]:\n  return\n\nfn ack() [fulfils: Pinger]:").replace(
      "fn main() -> int [fulfils: board]:\n  return 0", "fn main() -> int [fulfils: board]:\n  reset\n  return 0")
  t.src async
  t.says "a part's own event can move it at any time: a call it may then refuse is reported", "system",
         @["t.tuck:" & $lineOf(async, "  reset") &
           ": [TK-SY15] pinger.reset can find pinger already Fired: Ev.Ping can move it there " &
           "at any time, and Pinger's protocol allows reset only from Idle. Test it first: " &
           "`if pinger is Idle:`"]
  t.src async.replace("  reset\n  return 0", "  if pinger is Idle:\n    reset\n  return 0")
  t.says "...and a run-time test of the state answers it", "system", @["The code matches the declaration."]

  # --- buffers change hands explicitly: lend B to X / take B from X ------
  t.src Owned
  t.says "a DMA ping-pong passing its buffers explicitly matches", "system",
         @["The code matches the declaration."]
  t.okCheck "...and checks"
  let forgot = Owned.replace("    take Ping from stream\n", "")
  t.src forgot
  t.says "the owner touching a buffer it lent, without taking it back", "system",
         @["[TK-SY16] synth touches Ping while it is lent to stream: `take Ping from stream` first"]
  t.src Owned.replace("    phase = {phase: phase} fillPing\n    lend Ping to stream\n", "    phase = {phase: phase} fillPing\n")
  t.says "a handler that takes a buffer back must lend it again", "system",
         @["[TK-SY16] the AudioEvents.PingDone handler can end with Ping still synth's: lend it back to stream"]
  t.src Owned.replace("    take Pong from stream\n", "    take Ping from stream\n    take Pong from stream\n")
  t.says "a buffer is taken back only in the handler of the event that returns it", "system",
         @["[TK-SY16] take Ping from stream here, but stream holds it until AudioEvents.PingDone: take it in that event's handler"]
  t.src Owned.replace("  synth -> stream: lends Ping, Pong\n", "  synth -> stream: lends Pong\n")
  t.says "a lend the system does not declare says the edge to write", "system",
         @["[TK-SY22] lend Ping to stream, but the system declares no such lend; the code needs `synth -> stream: lends Ping`"]
  t.src Owned.replace("  lend Ping to stream             # boot", "  DMA1_S4M0AR.M0A = Ping.address\n  lend Ping to stream             # boot")
  t.says "an address is only of a lent buffer", "system",
         @["[TK-SY16] Ping.address in board's code while Ping is synth's: an address is for the part it is lent to"]
  t.src Owned.replace("  borrows Pong until AudioEvents.PongDone\n", "")
  t.says "a buffer is lent only to a part whose device borrows it", "system",
         @["[TK-SY22] lend Pong to stream, but stream's device does not borrow it"]
  t.src Owned.replace("  board: Board\n    phase: boot", "  board: Board\n    owns: Ping\n    phase: boot")
  t.says "a buffer has one owner", "system", @["[TK-SY22] Ping is owned by both synth and board"]
  t.src Owned.replace("    take Ping from stream\n    phase", "    take Ping from stream\n    lend Ping to stream\n    phase").replace(
      "    phase = {phase: phase} fillPing\n    lend Ping to stream\n", "    phase = {phase: phase} fillPing\n")
  t.says "the subject is the current part: the borrower's code may not be touched by the owner", "system",
         @["[TK-SY16] synth touches Ping while it is lent to stream"]

  # --- share / lock: shared state that is hard to misuse --------------
  t.src Shared
  t.says "a share touched only inside its lock, by the parts it is shared with", "system",
         @["The code matches the declaration."]
  t.hostRuns "...starts at its declared value and holds what the locks wrote, on every backend", 7
  t.src Shared.replace("  lock hits:\n    hits = hits + 1\n", "  hits = hits + 1\n")
  t.says "a share touched outside its lock", "check",
         @["System Error [TK-SY23]: counter touches the share hits outside `lock hits:`"], wantRc = 1
  t.src Shared.replace("device Panel:\n", "device Panel:\n  serves peek\n").replace(
      "  board -> counter: bump\n", "  board -> counter: bump\n  board -> panel: peek\n").replace(
      "fn main() -> int [fulfils: board]:\n  bump\n", "fn peek() [fulfils: panel]:\n  lock hits:\n    hits = 0\n\nfn main() -> int [fulfils: board]:\n  peek\n  bump\n")
  t.says "a part the share is not shared with", "system",
         @["[TK-SY23] panel touches the share hits, which only counter, board share"], wantRc = 1
  t.src Shared.replace("between counter, board\n", "between counter, board [writer: counter]\n").replace(
      "  lock hits:\n    n = hits\n", "  lock hits:\n    hits = 0\n    n = hits\n")
  t.says "only the writer writes", "system",
         @["[TK-SY23] board writes the share hits, which only counter writes ([writer: counter])"], wantRc = 1
  t.src Shared.replace("  lock hits:\n    n = hits\n", "  lock hits:\n    bump\n    n = hits\n")
  t.says "a lock holds no other part's operation", "system",
         @["[TK-SY23] inside `lock hits:` board calls counter.bump: a lock holds no other part's operation"], wantRc = 1
  t.src Shared.replace("between counter, board\n", "between counter, board, panel\n")
  t.says "a sharer that never touches it", "system",
         @["[TK-SY24] share hits lists panel, but no code of panel touches it"]
  t.src Shared.replace("  board -> counter: bump\n", "  board -> counter: bump\n  never counter -> board\n")
  t.says "sharing is a connection a `never` forbids", "system",
         @["[TK-SY12] never counter -> board, but they share hits"]
  t.src Shared.replace("  var n = 0\n", "  let hits = 3\n  var n = 0\n")
  t.badCheck "a local may not hide a share", "'hits' would hide the share hits"
  t.src Shared.replace("share hits: int = 5", "share hits: str = 5")
  t.badCheck "a share holds a plain value, never a reference", "a share holds a plain value"
  t.src Shared.replace("  lock hits:\n    n = hits\n", "  lock hitz:\n    n = 1\n")
  t.says "a lock names a declared share", "system",
         @["[TK-SY23] lock hitz, but the system declares no share hitz"], wantRc = 1
  t.src Shared.replace("between counter, board\n", "between counter\n").replace(
      "  lock hits:\n    hits = hits + 1\n", "  hits = hits + 1\n").replace(
      "  lock hits:\n    n = hits\n", "  n = 7\n")
  t.says "one part's one entry point: private memory, no lock needed", "system",
         @["The code matches the declaration."]

  # --- supervisors: an actor singleton owning the parts it restarts -----
  t.src Restart
  t.says "a supervisor owning an actor part may restart it", "system", @["The code matches the declaration."]
  t.hostRuns "`restart` puts the actor's fields back to their initial values, on every backend", 3
  t.src Supervised
  t.says "a supervisor restarting a coupled stream and synth after a DMA error matches", "system",
         @["The code matches the declaration."]
  t.src Supervised.replace("    restart synth                     # its phase back to 0\n", "")
  t.says "one_for_all: the handler restarts every part it owns", "check",
         @["System Error [TK-SY25]: the AudioEvents.DmaError handler does not restart synth (sup restarts one_for_all)"], wantRc = 1
  t.src Supervised.replace("    restarts: one_for_all               # coupled by Ping and Pong\n", "")
  t.says "coupled parts restart together", "system",
         @["[TK-SY25] stream and synth are coupled (lends Ping, Pong): they restart together: `restarts: one_for_all`"], wantRc = 1
  t.src Supervised.replace("    owns: stream, synth                 # parts: only sup restarts them\n    restarts: one_for_all               # coupled by Ping and Pong\n", "")
  t.says "a part that can fail has a supervisor", "system",
         @["[TK-SY25] stream fails on AudioEvents.DmaError, but no supervisor owns it"], wantRc = 1
  t.src Supervised.replace("    take Ping from stream\n", "    stopStream\n    take Ping from stream\n")
  t.says "only a part's supervisor resets it", "system",
         @["[TK-SY25] synth calls stream.stopStream, its reset, but only stream's supervisor may"], wantRc = 1
  t.src Supervised.replace("    Idle -> Idle: stopStream\n", "")
  t.says "a reset leads every state back to start", "system",
         @["[TK-SY25] DmaStream's reset stopStream must lead every state back to Idle, and Idle has no `Idle -> Idle: stopStream`"], wantRc = 1
  t.src Supervised.replace("    enter stream: Idle\n    restart synth", "    restart synth")
  t.says "a reset part's state is entered explicitly", "system",
         @["[TK-SY25] the AudioEvents.DmaError handler resets stream but does not `enter stream: Idle`"], wantRc = 1
  t.src Supervised.replace("    stopStream                        # the stream's reset", "    lend Ping to stream\n    stopStream                        # the stream's reset")
  t.says "the buffers come back only with the reset", "system",
         @["[TK-SY16] lend Ping to stream while Ping can be lent to stream: take it back first"]
  t.src Supervised.replace("    take Pong from stream\n", "    restart synth\n    take Pong from stream\n")
  t.says "only a part's supervisor restarts it", "system",
         @["[TK-SY25] synth restarts synth, but only synth's supervisor may (sup)"], wantRc = 1

  # --- pending edges (TK-SY19) and the connection manifest ---------------
  t.src Prog.replace("  work -> sensor: readSensor\n", "  work -> sensor: readSensor\n  work -> tick: onTick [pending]\n")
  t.says "a [pending] edge is planned: listed, not reported as stale", "system",
         @["The code matches the declaration.", "Pending (planned, not built yet):",
           "work -> tick: onTick"]
  t.src Prog.replace("  work -> sensor: readSensor\n", "  work -> sensor: readSensor [pending]\n")
  t.says "a [pending] edge the code makes is built", "system",
         @["[TK-SY19] work -> sensor: readSensor is marked [pending], but the code makes it"]
  t.src Prog
  t.says "the connection manifest lists what the code does", "system",
         @["call work -> sensor: readSensor", "event tick -> work: Ev.Ping",
           "bind EXTI0 -> onTick [priority: 2, queue: -1]"], extra = @["--manifest"]
  for (dir, prog) in [("drone", "drone"), ("irrigation", "irrigation"), ("recorder", "recorder")]:
    t.says "the " & dir & " program's wiring matches its reviewed manifest", "system",
           @["connection manifest unchanged"],
           file = prog & ".tuck", dir = Dev / dir,
           extra = @["--check:" & Dev / dir / (prog & ".connections")]

  # --- hardware is strict whatever the system says (owner, 2026-11-29) ----
  t.src Prog.replace("bind EXTI0 -> onTick [priority: 2]", "bind EXTI0 -> onTick [priority: 1]")
  t.says "a bind that disagrees with its line fails tuck check, [strict] or not", "check",
         @["System Error [TK-SY09]", "1 disagreement(s) with system S that are always errors"], wantRc = 1

  # --- a pin is configured before it is driven (TK-SY17) ----------------
  t.src Pins.replace("  GPIOA_CRL.PIN4 = 3\n  GPIOA_BSRR.BSRR = 16\n", "  GPIOA_BSRR.BSRR = 16\n  GPIOA_CRL.PIN4 = 3\n")
  t.says "boot driving a pin before configuring it as an output", "check",
         @["System Error [TK-SY17]: boot drives PA4 (GPIOA_BSRR) before anything configures it as an output"], wantRc = 1
  t.src Pins.replace("  GPIOA_CRL.PIN4 = 3\n", "  GPIOA_CRL.PIN4 = 4\n")
  t.says "a pin configured as an input, driven by its part", "system",
         @["[TK-SY17] led drives PA4 (GPIOA_BSRR), which nothing configures as an output",
           "[TK-SY17] led's PA4 is declared [out], but the code configures it only as in"], wantRc = 1
  t.src Pins.replace("  GPIOA_CRL.PIN4 = 3\n", "  GPIOA_CRL.PIN4 = 11\n")
  t.says "an alternate-function pin is not an output either", "system",
         @["[TK-SY17] led's PA4 is declared [out], but the code configures it only as alt"], wantRc = 1

  # --- strictness is opt-in (ruled 2026-11-29) -----------------------------
  t.src Prog.replace("    n += readSensor", "    n += 1")
  t.says "a disagreement is a warning: tuck check still passes", "check",
         @["System Warning [TK-SY08]"], wantRc = 0
  t.src Prog.replace("    n += readSensor", "    n += 1").replace("system S:", "system S [strict]:")
  t.says "under `system S [strict]:` it is an error and tuck check fails", "check",
         @["System Error [TK-SY08]", "1 disagreement(s) with system S [strict]"], wantRc = 1
  t.finish()
