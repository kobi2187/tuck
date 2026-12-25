## The bare-metal runtime's failure paths, pinned under QEMU.
##
## Each case was a silent wrong answer before it was a test: a `critical:`
## that re-enabled interrupts inside an outer block or after an early
## `return`; an out-of-bounds index and an exhausted frame heap that spun in a
## `while true` the QEMU loop read as a clean run; an ISR slot that overwrote
## an untaken value. The text cases need no toolchain. The QEMU cases SKIP
## cleanly when QEMU, the ARM toolchain or the vendored picolibc is absent.

import std/[os, strutils]
import ../harness

const MetalBackends = ["nim", "odin", "d", "c"]
  ## Every QEMU stage runs on all three backends (bare-metal roadmap Phase 8):
  ## a feature lands on all three or with a pinned, tracked gap.

proc metalOne(t: var T, name, stage, slot: string, wantRc: int,
              wants: seq[string], extra: seq[string], board, input, backend: string) =
  ## Boot `tests/metal/<stage>.tuck` under QEMU via `tuck sim`, built by
  ## `backend`, and assert the exit status and every text in `wants`.
  let exe = t.root / "tuck"
  let src = t.root / "tests" / "metal" / (stage & ".tuck")
  var argv = @["env", "TUCK_OUT_DIR=" & getTempDir() / ("tuck-metal-" & slot & "-" & backend),
               "TUCK_SKIP_TUCK_BUILD=1"]
  if board != "": argv.add "TUCK_BOARD=" & board
  if input != "": argv.add "TUCK_SIM_INPUT=" & input
  # A program expected to be still running shows it in 3 s as well as in 10:
  # the ones that end do so in well under one.
  if wantRc == 124: argv.add "TUCK_SIM_SECONDS=3"
  argv.add @[exe, "sim", src, "--tick:4"] & extra
  case backend
  of "odin": argv.add "--odin"
  of "d": argv.add "--dlang"
  of "c": argv.add "--c"
  of "nim": discard
  else: raiseAssert "no such backend: " & backend
  let idx = t.needCmd(argv, vRun)
  let compilerReady = case backend
                      of "odin": findExe("odin") != ""
                      of "d": findExe("ldc2") != ""
                      else: true
  let metalReady = findExe("qemu-system-arm") != "" and
                   findExe("arm-none-eabi-gcc") != "" and compilerReady and
                   dirExists(t.root / "build" / "picolibc" / "install")
  let label = name & (if backend == "nim": "" else: " [" & backend & "]")
  if t.phase == pCollect:
    if not metalReady: t.work[idx].skipped = true
    return
  if t.skippedCmd(idx): t.skip label; return
  let (rc, text) = t.resultOf(idx)
  var missing: seq[string]
  for w in wants:
    if not text.contains(w): missing.add w
  if rc == wantRc and missing.len == 0:
    t.ok label
  else:
    t.no label, "expected rc=" & $wantRc & " and " & $missing & ", got rc=" &
      $rc & ": " & text

proc metal(t: var T, name, stage, slot: string, wantRc: int,
           wants: seq[string], extra: seq[string] = @[], board = "",
           input = "", backends: openArray[string] = MetalBackends) =
  ## Boot `tests/metal/<stage>.tuck` under QEMU via `tuck sim` on each of
  ## `backends` (all of them unless a stage says otherwise), asserting the exit
  ## status and every text in `wants`. `extra` is passed to `tuck sim`;
  ## `board` picks a board other than the default; `input` is typed on the
  ## board's serial port (printf `%b` escapes).
  for b in backends:
    t.metalOne(name, stage, slot, wantRc, wants, extra, board, input, b)

proc refusedOn(t: var T, name, flags, says: string) =
  ## `tuck ch` refuses the snippet built with `flags`, saying `says`.
  let idx = t.needCmd(@["sh", "-c", "./tuck ch " & t.curDir / "t.tuck " & flags])
  if t.phase == pCollect: return
  let (rc, text) = t.resultOf(idx)
  if rc != 0 and says in text: t.ok name
  else: t.no name, "wanted " & says & ", got rc=" & $rc & ": " & text

proc refusals(t: var T) =
  ## A405 (#362): the checker knows the target, so what a board lacks is refused
  ## at the line that asks, whatever the backend. The host compiler used to say
  ## it (`undeclared identifier: 'sleepMs'`).
  const Board = "--board:lm3s6965evb"
  for (what, code, says) in [
      ("a sleep", "import time\n\nfn main() -> int [io]:\n  {ms: 5} sleepMs\n  return 0\n",
       "t.tuck:4:11: Target Error [TK-TG01]: 'sleepMs' needs a clock"),
      ("a clock read with no payload", "import time\n\nfn main() -> int [io]:\n" &
       "  let t = monoNs\n  if t.ns > 5:\n    return 1\n  return 0\n", "'monoNs' needs a clock"),
      ("a file", "import fs\n\nfn main() -> int [io]:\n  if {path: \"x\"} fileExists:\n" &
       "    return 1\n  return 0\n", "'fileExists' needs files"),
      ("a timeout", "task t({a: int}) -> {r: int} [io]:\n  var c = a\n  on select:\n" &
       "    | timeout {5} -> {}: c = 1\n  return {r: c}\n\nfn main() -> int [io]:\n" &
       "  let r = {a: 1} t\n  return r.r\n", "`on select` on `timeout` needs a clock")]:
    t.src code
    t.okCheck "A405: " & what & " is fine on a computer"
    t.refusedOn "A405: " & what & " is refused on a board", Board, says
  t.src "import time\n\nfn main() -> int [io]:\n  {ms: 5} sleepMs\n  return 0\n"
  t.refusedOn "A405: ...and in a kernel module", "--target:linux-kmod", "in a kernel module does not have"
  t.refusedOn "A405: ...and under --freestanding", "--freestanding", "without an operating system"
  t.src "actor A:\n  n: int = 0\n\n  on add({k: int}):\n    n += k\n\nfn main() -> int:\n  return 0\n"
  t.refusedOn "A405: --actors:thread is refused on a board", Board & " --actors:thread", "runs actors on threads"
  # A library fn is judged where the program calls it, by what it leads to; one
  # that is only imported is not judged at all.
  t.src "import lateness\n\nfn main() -> int [io]:\n  if late:\n    return 1\n  return 0\n"
  t.addFile "std/lateness.tuck", "import time\n\nfn late() -> bool [io]:\n  let t = monoNs\n" &
    "  return t.ns > 5\n\nfn calm() -> int:\n  return 1\n"
  t.refusedOn "A405: a library fn that reads the clock is refused where it is called",
              Board & " --root:" & t.curDir, "'late' calls 'monoNs', which needs a clock"

proc run*(t: var T) =
  t.refusals()
  # --- the lowering, as text: no toolchain ---------------------------------
  t.src """
register FLAG at 0x20000100:
  VALUE: bits 0..7 [read, write]

fn early({x: int}) -> int:
  critical:
    if x > 0:
      return 1
    FLAG.VALUE = 3
  return 0

fn main() -> int:
  return {x: 1} early
"""
  t.emits "Nim: critical: saves the mask it found", "= tuckCriticalEnter\\(\\)"
  t.emits "Nim: the restore is in a finally, so an early return runs it",
          "finally:\\s+tuckCriticalExit\\(tuckCs"
  t.emitsOdin "Odin: the restore is a defer", "defer rt.tuckCriticalExit\\(tuckCs"
  t.emitsD "D: the restore is a scope\\(exit\\)", "scope\\(exit\\) rt.tuckCriticalExit\\(tuckCs"

  # Priority ceilings (bare-metal roadmap 2.4): a block sharing state only
  # with a priority-3 handler raises BASEPRI to 3; one calling an extern may
  # touch anything, so it masks everything; one shared with an unbound
  # handler cannot know its ceiling either.
  t.src readFile(t.root / "tests" / "metal" / "crit_ceiling.tuck")
  t.emits "a block shared with a priority-3 handler masks from 3 down",
          "tuckCriticalEnterAt\\(3\\)[\\s\\S]*tuckCriticalExitAt\\("
  t.emits "a block calling an extern masks everything", "= tuckCriticalEnter\\(\\)"
  t.src readFile(t.root / "tests" / "metal" / "crit_ceiling.tuck").replace(
    "bind GPIOB -> onSlow [priority: 3]\n", "")
  t.omits "an unbound sharer leaves no ceiling", "tuckCriticalEnterAt"

  # --- under QEMU --------------------------------------------------------
  t.metal "nested critical: keeps interrupts masked; an early return unmasks",
          "critical_nest", "nest", 0, @["NEST_OK"]
  t.metal "std/bits on a board: every bit op links, 64-bit counts in Thumb libgcc",
          "bit_ops", "bits", 0, @["BITS_OK"]
  # `--release` on a board is the size-optimised build (Nim -Os, Odin
  # -o:size, LDC -Oz; docs/bare-metal/FOOTPRINT.md). The optimiser must not
  # change what a program does: tasks, ISR handoff, critical sections and
  # the panics that name a failed check, optimised, on all three backends.
  for (stage, rc, want) in [("task_await", 0, "TASK_OK"), ("two_tasks", 0, "STACKLESS_OK"),
                            ("isr_handoff", 0, "ISR_SPSC_OK"), ("critical_nest", 0, "NEST_OK"),
                            ("bit_ops", 0, "BITS_OK"),
                            ("panic_bounds", 1, "PANIC: index out of bounds")]:
    t.metal("size-optimised (--release): " & stage, stage, "rel-" & stage, rc, @[want],
            extra = @["--release"])
  t.metal "a second ISR post to a full slot is dropped and counted",
          "isr_overrun", "overrun", 0, @["OVERRUN_OK"]
  t.metal "an out-of-bounds index panics and names the Tuck line",
          "panic_bounds", "bounds", 1,
          @["PANIC: index out of bounds", "panic_bounds.tuck:9",
            "A runtime check failed"]
  t.metal "an exhausted frame heap panics instead of losing tasks",
          "panic_frame_heap", "heap", 1,
          @["PANIC: tuck frame heap exhausted"]
  t.metal "a Seq that outgrows the heap panics instead of writing through nil",
          "panic_heap", "seqheap", 1, @["PANIC: tuck heap exhausted"]
  t.metal "main's return value is the QEMU exit status",
          "exit_code", "exit", 3, @["qemu exit: 3"]

  # A program's failure is its exit status, and test state lives in the
  # boards' reserved RAM scratch: on stm32vldiscovery 0x40000000 is TIM2,
  # and irq_marker read back a value it never wrote (and still exited 0).
  t.metal("irq_marker passes on the STM32 board (scratch in reserved RAM)",
          "irq_marker", "irq-stm32", 0, @["IRQ_MARKER_OK"],
          board = "stm32vldiscovery")
  t.metal("a delivered interrupt sets the LED", "fault_isr_drop", "isr-plain",
          0, @["FAULT_SAFE_OK"])
  t.metal("a dropped interrupt leaves the safe state", "fault_isr_drop",
          "isr-drop", 0, @["FAULT_SAFE_OK"], extra = @["--fault:isr-drop"])

  # Actors on metal (bare-metal roadmap 2.0): a ring mailbox per actor and a
  # frame on the stackless scheduler; until 2026-11-23 no actor built for a
  # board at all (`Mailbox` undeclared, then `newObj`, `newSeq`).
  for board in ["lm3s6965evb", "stm32vldiscovery"]:
    t.metal("an actor receives its messages on " & board, "actor_mailbox",
            "actor-" & board, 0,
            @["STATE l0=true l1=true", "STATE l0=false l1=true"], board = board)
    t.metal("a full ring waits, and an actor sends to another, on " & board,
            "actor_ring", "ring-" & board, 0, @["ACTOR_RING_OK"], board = board)
  # `bind` (bare-metal roadmap 2.2): a pended NVIC line taken through the
  # generated vector table, its events delivered after the interrupt; a
  # SysTick event loop that sleeps (WFI) between ticks, on both boards.
  t.metal("a bound line: 5 interrupts, a stream of 2 drops 3, a signal merges 5",
          "bind_irq", "bind-irq", 0, @["BIND_OK"], board = "stm32vldiscovery")
  for board in ["lm3s6965evb", "stm32vldiscovery"]:
    t.metal("SysTick drives an event loop that sleeps between ticks on " & board,
            "bind_systick", "systick-" & board, 0, @["BEAT_OK"], board = board)
  t.metal("a line the board does not have is refused with its list (TK-BD06)",
          "bind_irq", "bind-unknown", 1,
          @["TK-BD06", "has no interrupt line 'EXTI0'", "GPIOA"],
          board = "lm3s6965evb")
  # A UART receive interrupt (bare-metal roadmap 2.3): bytes typed on QEMU's
  # serial port reach an actor through `bind UART0`. With nothing typed the
  # program is still waiting when the window closes: 124, never a pass.
  t.metal("bytes typed on the serial port reach an actor via the UART0 line",
          "uart_rx", "uart-rx", 0, @["UART_RX_OK"], board = "lm3s6965evb",
          input = "hello\\n")
  t.metal("with nothing typed the UART program is still waiting (124)",
          "uart_rx", "uart-rx-idle", 124, @["qemu exit: 124"],
          board = "lm3s6965evb")
  t.metal("a ceiling-3 section lets a priority-1 handler in; an extern call's does not",
          "crit_ceiling", "ceiling", 0, @["CEILING_OK"], board = "lm3s6965evb")
  # DMA buffers (bare-metal roadmap 2.0a): an `at` buffer IS the memory at
  # its address (a `register` at the same address reads what was stored), a
  # placed one lands word-aligned in RAM, and the heap is carved around them.
  t.metal("a buffer's .address is its memory; a register there reads it",
          "buffer_dma", "buffer-dma", 0, @["BUFFER_OK"], board = "lm3s6965evb")
  t.metal("an `at` buffer in the stack reserve fails the link, saying so",
          "buffer_stack", "buffer-stack", 1,
          @["a `buffer ... at` address overlaps the stack reserve"],
          board = "lm3s6965evb")
  # Pools on metal (2026-11-24): `Pool.address {h}` is a cell's address as
  # a number for a DMA register; and a pool builds for a board at all now
  # (its misuse check wrote to stderr, which a board has none of).
  for board in ["lm3s6965evb", "stm32vldiscovery"]:
    t.metal("pool cells are DMA targets: aligned RAM addresses on " & board,
            "pool_dma", "pool-dma-" & board, 0, @["POOL_DMA_OK"], board = board)
  # The memory examples run on a board with their host exit codes (cli_smoke
  # pins the same numbers): until 2026-11-24 a chunked slab took a 64 KiB
  # chunk from the 2 KB frame heap and the slab and arena programs panicked.
  for (ex, rc) in [("48-slab-references", 0), ("13-arena-mem", 55),
                   ("25-pools", 4), ("44-recursive-tree", 0),
                   ("49-chat-door", 22)]:
    t.metal("examples/" & ex & " runs on a board, exit " & $rc,
            "../../examples/" & ex, "ex-" & ex, rc, @["qemu exit: " & $rc],
            board = "lm3s6965evb")
  t.metal("values that own storage are freed, copied and kept on a board",
          "owned_values", "owned-values", 7, @["qemu exit: 7"], board = "lm3s6965evb")
  t.metal("A363: std/str works on a board, and its texts are freed", "text", "text", 72,
          @["n=5 -42", "1.5 100.0 1e+21 0.00012 -2.25 0.1", "true 18446744073709551615",
            "ab|cd|e", "qemu exit: 72"], board = "lm3s6965evb")
  # #313: D gave `int` 64 bits here, and the same program another answer.
  t.metal("A362: `int` has 32 bits on a board, `i64` 64", "word_int", "word-int", 37,
          @["qemu exit: 37"], board = "lm3s6965evb")
  t.metal("A397: a number that does not fit converts on a board as on a host",
          "convert_fit", "convert-fit", 15, @["qemu exit: 15"], board = "lm3s6965evb")
  t.metal("A362: an `int` past 32 bits traps on a board", "panic_int32", "panic-int32", 1,
          @["PANIC: arithmetic overflow"], board = "lm3s6965evb")
  t.src "fn main() -> int:\n  let big = 5000000000\n  return 1\n"
  let wide = t.needCmd(@["./tuck", "ch", t.curDir / "t.tuck", "--board:lm3s6965evb"])
  if t.phase != pCollect:
    let (rc, text) = t.resultOf(wide)
    const name = "A362: a number too big for a board's `int` is refused"
    if rc != 0 and "does not fit int" in text: t.ok name
    else: t.no name, "exit " & $rc & ": " & text
  # #322: where the word has 32 bits, `int` and i64 are two types.
  for (what, code, says) in [
      ("an i64 returned as an int", "fn f({w: i64}) -> int:\n  return w\n", "convert it, `~int`"),
      ("an int added to an i64", "fn f({w: i64, n: int}) -> i64:\n  return w + n\n", "convert it, `^i64`"),
      ("an i64 as a range's bound", "fn f({w: i64}):\n  for i in 0 ..< w:\n    discard i\n", "a range counts in int"),
      ("`^int` from a u32", "fn f({n: u32}) -> int:\n  return n ^int\n", "it is written `~int`"),
      ("both directions, written", "fn f({w: i64}) -> int:\n  return w ~int\n\nfn g({n: int}) -> i64:\n  return n ^i64\n\n" &
       "fn h({n: u32, u: u64}) -> int:\n  let s = u ~usize\n  return n ~int + s ~int\n", "")]:
    t.src code & "\nfn main() -> int:\n  return 7\n"
    for (flag, where) in [("--board:lm3s6965evb", "on a board"), ("", "on a host")]:
      let r = t.needCmd(@["sh", "-c", "./tuck ch " & t.curDir / "t.tuck " & flag])
      if t.phase == pCollect: continue
      let (rc, text) = t.resultOf(r)
      let refused = says != "" and flag != ""
      let name = "A384: " & what & (if refused: " is refused " else: " checks ") & where
      if (rc != 0) == refused and (not refused or says in text): t.ok name
      else: t.no name, "exit " & $rc & ": " & text
  t.metal("a stale pool handle panics on metal, naming the pool check",
          "pool_stale", "pool-stale", 1,
          @["PANIC: TUCK POOL: read of slot 0, which nobody holds"],
          board = "lm3s6965evb")
  t.metal("A364: resource tables, with a cap and without, on a board", "resource_table",
          "resources", 7, @["qemu exit: 7"], board = "lm3s6965evb")
  t.metal("A404: exit, echo, print, sqrt and hash need no operating system", "std_fns",
          "std-fns", 7, @["HASH 12638187200555641996", "MATH", "true"], board = "lm3s6965evb")
  # What only an OS or its clock can do is refused by Tuck (#319).
  for (what, code, says) in [
      ("a ping", "actor A:\n  n: int = 0\n\n  on add({k: int}):\n    n += k\n\n" &
       "fn main() -> int:\n  if A.alive {withinMs: 500}:\n    return 7\n  return 1\n",
       "needs a clock"),
      ("`on_finish`", "resources:\n  file [cap: 2, on_finish: flush]\n\nfn main() -> int:\n  return 7\n",
       "calls the operating system")]:
    t.src code
    for (flag, where) in [("--board:lm3s6965evb", "on a board"), ("--board:lm3s6965evb --odin", "on a board"),
                          ("--board:lm3s6965evb --dlang", "on a board"),
                          ("--target:linux-kmod", "in a kernel module")]:
      let r = t.needCmd(@["sh", "-c", "./tuck c " & t.curDir / "t.tuck " & flag & " -o:" & t.curDir / "bare"])
      if t.phase == pCollect: continue
      let (rc, text) = t.resultOf(r)
      let name = "A364: " & what & " is refused by Tuck, " & flag
      if rc != 0 and says in text and where in text: t.ok name
      else: t.no name, "exit " & $rc & ": " & text
  # Renode (tools/metal/renode-run.sh): the Blue Pill's STM32F103, its
  # console on USART1 and its exit a `TUCK_EXIT` line. The same programs as
  # under QEMU, on the chip the device programs were written for.
  if findExe("renode") != "" or fileExists("/opt/renode/renode"):
    for (stage, slot, rc, want) in [("exit_code", "bp-exit", 3, "TUCK_EXIT 3"),
                                    ("bind_systick", "bp-systick", 0, "BEAT_OK"),
                                    ("actor_ring", "bp-ring", 0, "ACTOR_RING_OK"),
                                    ("pool_dma", "bp-pool", 0, "POOL_DMA_OK")]:
      # Nim only so far: Renode is not in this repository's CI, so the Odin
      # and D builds have not been run on it.
      t.metal("on Renode's STM32F103 (bluepill): " & stage, stage, slot, rc,
              @[want], board = "bluepill", backends = ["nim"])
  else:
    t.skip "Renode boards (no renode on PATH or in /opt/renode)"
  # The device programs build for a board and fail CLEANLY with no device on
  # the bus: QEMU models no DS3231 or SD card, so each bounded wait times out
  # and main returns 1, rather than hanging (124) or faulting.
  t.metal("the irrigation controller boots; no RTC on the bus is exit 1",
          "devices/irrigation/irrigation", "irrigation", 1, @["qemu exit: 1"],
          board = "stm32vldiscovery")
  t.metal("the MP3 recorder boots; no SD card is exit 1",
          "devices/recorder/recorder", "recorder", 1, @["qemu exit: 1"],
          board = "stm32vldiscovery")

  # Footprint (docs/bare-metal/FOOTPRINT.md), size-optimised, measured by
  # tools/metal/size-report.sh. The irrigation controller fits a 16 KB / 6 KB
  # part on every backend, with the stack reserve. An empty `main` boots in
  # under 3 KB of RAM on all three, because what the runtime reserves is sized
  # from the program (board_build.metalSizing, F1) and the link drops what
  # nothing references; on Odin it is under 6 KB of flash (F2).
  block:
    let script = t.root / "tools" / "metal" / "size-report.sh"
    let idx = t.needCmd(@["env", "SIZE_OPT=1", "TMPDIR=" & getTempDir() / "tuck-size-guard",
                          script, "tests/metal/devices/irrigation/irrigation.tuck",
                          "tests/metal/boot_nop.tuck"], vRun)
    let ready = findExe("arm-none-eabi-size") != "" and findExe("arm-none-eabi-gcc") != "" and
                findExe("odin") != "" and findExe("ldc2") != "" and
                dirExists(t.root / "build" / "picolibc" / "install")
    if t.phase == pCollect:
      createDir(getTempDir() / "tuck-size-guard")
      if not ready: t.work[idx].skipped = true
    elif t.skippedCmd(idx): t.skip "metal footprint guards"
    else:
      let (_, text) = t.resultOf(idx)
      proc fits(t: var T, text, prog, backend, name: string, flash, ram: int) =
        for line in text.splitLines:
          let f = line.splitWhitespace
          if f.len == 6 and f[0] == prog and f[2] == backend:
            if parseInt(f[3]) <= flash and parseInt(f[5]) <= ram: t.ok name
            else: t.no name, line
            return
        t.no name, text
      for backend in MetalBackends:
        t.fits(text, "irrigation", backend,
               "the irrigation controller fits 16 KB flash / 6 KB RAM [" & backend & "]",
               16384, 6144)
        t.fits(text, "boot_nop", backend,
               "an empty main boots in under 3 KB of RAM [" & backend & "]", high(int), 3072)
      t.fits(text, "boot_nop", "odin", "an empty main on Odin is under 6 KB of flash",
             6144, high(int))

  # `--board:NAME` (roadmap 0.1) is judged before anything is built.
  t.src "fn main() -> int:\n  return 0\n"
  block:
    let bad = t.needCmd(@["./tuck", "ch", t.curDir / "t.tuck", "--board:nope"])
    let stackful = t.needCmd(@["./tuck", "ch", t.curDir / "t.tuck",
                               "--board:lm3s6965evb", "--concurrency:stackful"])
    if t.phase != pCollect:
      let (rc1, out1) = t.resultOf(bad)
      if rc1 != 0 and "available: bluepill, lm3s6965evb, stm32vldiscovery" in out1:
        t.ok "an unknown --board is refused, naming the boards"
      else: t.no "an unknown --board is refused, naming the boards", out1
      let (rc2, out2) = t.resultOf(stackful)
      if rc2 != 0 and "bare metal is stackless" in out2:
        t.ok "--board refuses --concurrency:stackful"
      else: t.no "--board refuses --concurrency:stackful", out2

  # T16, metal half: gdb stops at a Tuck line on the ARM target. SKIPs
  # without an ARM-capable gdb, like the host-gdb case in crash_decode.
  block:
    let name = "gdb breaks at a .tuck line on the QEMU target"
    let script = t.root / "tools" / "metal" / "gdb-run.sh"
    let idx = t.needCmd(@["env", "TUCK_SKIP_TUCK_BUILD=1",
                          "TUCK_OUT_DIR=" & getTempDir() / "tuck-metal-gdb",
                          script, "task_await", "10"], vRun)
    let ready = findExe("qemu-system-arm") != "" and
                findExe("arm-none-eabi-gcc") != "" and
                (findExe("gdb-multiarch") != "" or findExe("arm-none-eabi-gdb") != "")
    if t.phase == pCollect:
      if not ready: t.work[idx].skipped = true
    elif t.skippedCmd(idx): t.skip name
    else:
      let (rc, text) = t.resultOf(idx)
      if rc == 0 and text.contains("task_await.tuck:10"): t.ok name
      else: t.no name, "rc=" & $rc & ": " & text

  t.finish()
