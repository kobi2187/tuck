# Footprint: does a Tuck program fit the part?

Measured 2026-12-01 with `tools/metal/size-report.sh`, which builds each
program for a board on every backend and reads the ELF with
`arm-none-eabi-size`. Rerun it to refresh any number here:

```sh
tools/metal/size-report.sh                      # every tests/metal program, default build
SIZE_OPT=1 tools/metal/size-report.sh           # the --release build (size-optimised)
SIZE_OPT=1 SIZE_TOP=10 tools/metal/size-report.sh tests/metal/devices/irrigation/irrigation.tuck
```

The columns:

- **flash** is `.text` (code, rodata, the vector table and unwind tables)
  plus the `.data` load image. The part's flash must hold all of it.
- **ram** is `.data` plus `.bss` plus the board's 2 KB stack reserve. It is
  the least RAM the program boots in. The heap (Seq, strings) gets whatever
  is left above it.

## MCU classes

| class | flash | RAM | typical parts |
|---|---|---|---|
| tiny | 16–32 KB | 4–8 KB | STM32F030F4 (16 / 4), STM32C011 (32 / 6), STM32G030F6 (32 / 8) |
| small | 64–128 KB | 8–20 KB | STM32F103C8 "Blue Pill" (64 / 20), STM32F100RB (128 / 8, the `stm32vldiscovery` board) |
| mid | 256–512 KB | 32–128 KB | LM3S6965 (256 / 64, the `lm3s6965evb` board), STM32F401 (256–512 / 64–96) |
| large | 1–2 MB | 128 KB–1 MB | STM32F405 (1024 / 192, the drone's), STM32H7 |

The C backend, measured 2026-12-24 the same way (flash / RAM, bytes): the
irrigation controller 6116 / 2672, the MP3 recorder 8296 / 2804, the SPI bus
stress 3768 / 2532, an empty `main` 1808 / 2220.

## The application programs (`--release`, size-optimised)

flash / ram, in KB, measured after F1–F3 (2026-12-01).

| program | written for | Nim | Odin | D | smallest class that fits |
|---|---|---|---|---|---|
| irrigation controller | Blue Pill (64 / 20) | 14.4 / 5.4 | 11.9 / 2.6 | 9.3 / 2.7 | **tiny** (16 / 4 on Odin and D; 16 / 6 on Nim) |
| MP3 recorder | STM32F1 class | 19.1 / 5.4 | 38.3 / 2.8 | 12.2 / 2.9 | tiny (32 / 4 on D; 32 / 6 on Nim; 64 KB flash on Odin) |
| quad (drone) | STM32F405 (1024 / 192) | 23.8 / 6.6 | 42.8 / 5.0 | 18.9 / 5.2 | tiny on D and Nim (32 / 8); small on Odin |
| SPI bus stress | — | 9.6 / 5.0 | 10.0 / 2.6 | 5.5 / 2.6 | tiny |
| an empty `main` | — | 1.9 / 2.2 | 5.8 / 2.2 | 1.7 / 2.2 | the floor: 2 KB of it is the stack |

So an irrigation-class controller (an RTC, a valve and a decision table)
fits the smallest parts there are, on any backend, and even the quad (a
flight loop, a radio parser and four motors) fits a 32 KB / 8 KB part. A
bigger machine needs a mid or large part because of what it does, not
because of Tuck: a roller coaster has many sensors, interlocking actors,
logging and a display. Build the program and measure it; the tool takes any
`.tuck` with a `fn main`.

The default build is unoptimised: Nim at `-O0`, Odin at its default, D at
`-O1`. It is up to 3x bigger. The irrigation controller is 33.6 KB on Nim
and 35.3 KB on Odin by default, against 14.4 KB and 11.9 KB under
`--release`. Measure what you will ship.

## Where the bytes go

**What the runtime reserves in RAM is sized from the program** (F1,
`board_build.metalSizing`):

- the 2 KB frame heap exists only when some fn is a stackless frame (a task,
  or a fn that awaits)
- actor slots are exactly the running actors
- Nim's 1.25 KB event ring is there only when something can post to it:
  frames, actors, `bind`, `critical:`, or an extern implementation (which
  may call the ISR handoff)

These used to be fixed at their largest-test sizes (2 KB of frames, 16
actor slots, the ring), which cost an empty `main` 3.7 KB. **The link drops
what nothing references** (`--gc-sections` on all three backends, with
per-function sections for Nim's C), and that took picolibc's malloc state
and any runtime table a program never touches with it. What is left of an
empty `main`'s RAM is the 2 KB stack reserve.

Nim keeps more RAM than Odin and D in programs with tasks. Its frame heap is
reached through the generic task code, so it stays linked; D and Odin embed
a frame where they can, and their heap is collected when unused.

**Flash:**

- **Nim.** Startup, the fault recorder and the runtime pieces a program
  uses. Soft double arithmetic (`__adddf3`, ~2 KB) appears once a program
  uses `float`.
- **Odin.** An empty `main` is 5.8 KB, after the metal context stopped
  calling `runtime.default_context()` (F2). That call installed the ChaCha8
  random generator, the logger and the temp allocator: about 6 KB of flash
  and 1 KB of RAM. What is left is mostly `udivmod128` (1.5 KB) and libgcc's
  64-bit division. Programs with tasks, actors or pools still reach about 30
  KB. That is Odin's dynamic-array and map procs, and it stays open as F2b.
- **D.** The smallest of the three. libgcc's unwinder (~2.2 KB) is gone (F3):
  LLVM's unwind tables name the EHABI personality routines, and the board
  stubs now define them as a fatal stop, because nothing unwinds on a board.

## Found by measuring, and fixed

1. **Nim board builds linked ARM-mode libgcc.** The Nim build handed the
   link to `arm-none-eabi-gcc` without `-mthumb -mcpu`, so gcc took libgcc's
   default (ARM-mode) multilib. A Cortex-M executes only Thumb. Any program
   that reached a libgcc helper faulted: a 64-bit popcount, a 64-bit
   divide, soft float. The link now names the core (`board_build.nim`), as
   the Odin and D links already did. The `bit_ops` stage pins this.
2. **The D metal runtime had no `std/bits` operations** (`bitAnd`,
   `shiftLeft`, `popCount`, ...), so the drone did not build on D at all.
   They are now in `compiler/tuckrt_d_metal/tuck_rt.d`, and `bit_ops` runs
   on all three backends.
3. **A Nim board build could not be optimised.** `--opt:none` always came
   last on the command line. `--release` on a board is now the
   size-optimised build on every backend: Nim `--opt:size` (gcc `-Os`),
   Odin `-o:size`, LDC `-Oz`. Runtime checks stay on. `tuck sim --release`
   runs it under QEMU, and `metal_runtime` pins that tasks, ISR handoff,
   critical sections and panics behave the same optimised, on all three
   backends.

Guards in `metal_runtime` keep the headline claims true. Size-optimised,
the irrigation controller fits a 32 KB / 6 KB part on every backend, and an
empty `main` boots in under 3 KB of RAM on Nim. (Both have since dropped well
below the guard.)

## Follow-ups

| ID | Work | Exit |
|---|---|---|
| F1 | **Done 2026-12-01.** Size the fixed RAM reservations from the program | an empty `main` boots in under 3 KB of RAM (Nim: 2.5 KB); irrigation fits 6 KB on every backend. A 4 KB part would need the frame heap sized from the frames' actual sizes and the stack reserve from Phase 5.1 |
| F2 | **Done 2026-12-01.** Trim what the Odin metal build links: a context built without `default_context()`, and `--gc-sections` | an empty `main` on Odin under 6 KB of flash (5.8 KB) |
| F2b | Odin programs with tasks, actors or pools link ~25 KB of dynamic-array and map procs | a task program on Odin within 2x of D |
| F3 | **Done 2026-12-01.** Drop the unwinder from Odin and D metal builds (EHABI personality stubs) | `__gnu_unwind_execute` absent from a D metal ELF |
| F4 | A per-program `[flash: N, ram: N]` budget a release build checks, beside Phase 5's stack budget | an over-budget program fails `tuck b --release` naming the section |
