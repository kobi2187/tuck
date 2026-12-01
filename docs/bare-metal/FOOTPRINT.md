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

## The application programs (`--release`, size-optimised)

flash / ram, in KB. The irrigation row is measured after F1; the others before it,
so their RAM is about 2 KB lower now.

| program | written for | Nim | Odin | D | smallest class that fits |
|---|---|---|---|---|---|
| irrigation controller | Blue Pill (64 / 20) | 14.5 / 5.6 | 24.5 / 5.3 | 26.0 / 5.3 | **tiny** (32 / 6) on all three |
| MP3 recorder | STM32F1 class | 19.1 / 7.6 | 50.9 / 5.9 | 29.6 / 7.8 | tiny on Nim and D; Odin needs small (64 KB flash) |
| quad (drone) | STM32F405 (1024 / 192) | 24.6 / 8.8 | 56.3 / 8.1 | 39.3 / 10.1 | small *by flash*, but more than 8 KB of RAM: a 16–20 KB-RAM part at least |
| SPI bus stress | — | 10.1 / 7.2 | 22.5 / 5.7 | 21.4 / 7.6 | tiny |
| an empty `main` | — | 1.8 / 6.1 | 16.5 / 4.9 | 18.4 / 7.5 | the floor |

So an irrigation-class controller (an RTC, a valve and a decision table)
fits the smallest parts that carry an RTC alarm line, on any backend. A
bigger machine needs a mid or large part because of what it does, not
because of Tuck: a roller coaster has many sensors, interlocking actors,
logging and a display. The drone shows where that starts. Its flash is
modest, but its event rings, actor state and frames pass 8 KB of RAM. Build
the program and measure it; the tool takes any `.tuck` with a `fn main`.

The default build is unoptimised: Nim at `-O0`, Odin at its default, D at
`-O1`. It is between 1.3× and 2.5× bigger. The irrigation controller is 33.5
KB on Nim by default and 14.5 KB under `--release`. Measure what you will
ship.

## Where the bytes go

**What the runtime reserves in RAM is sized from the program** (F1, done
2026-12-01, `board_build.metalSizing`):

- the 2 KB frame heap exists only when some fn is a stackless frame (a task,
  or a fn that awaits)
- actor slots are exactly the running actors
- Nim's 1.25 KB event ring is there only when something can post to it:
  frames, actors, `bind`, `critical:`, or an extern implementation (which
  may call the ISR handoff)

Before F1 these were fixed at their largest-test sizes (2 KB of frames, 16
actor slots, the ring), which cost an empty `main` 3.7 KB. Now an empty
`main` boots in **2.5 KB** of RAM on Nim (the 2 KB stack plus ~0.5 KB), 4.9 KB on
Odin and 5.2 KB on D. The irrigation controller needs **5.5–5.8 KB on every
backend** (was 7.6–7.9), so it fits a 32 KB / 6 KB part (STM32C011 class).
What is left on Odin and D is runtime state: picolibc's 1 KB malloc state,
and on Odin the random generator's 1 KB (F2).

**Flash floors differ by backend.**

- **Nim (1.8 KB).** Startup, the fault recorder and the runtime pieces a
  program actually uses. Soft double arithmetic (`__adddf3`, ~2 KB) appears
  once a program uses `float`.
- **Odin (16.5 KB).** Mostly the Odin runtime, linked even when nothing calls
  it: 128-bit division (`udivmod128`), the default random generator (ChaCha8,
  with 1 KB of state in `.data`), `memory_compare`/`memory_equal`, type-info
  equality procs, and malloc. Programs with tasks or pools pass 40 KB. That
  is the dynamic-array and map procs, and it is follow-up F2.
- **D (18.4 KB).** libgcc's unwinder (`__gnu_unwind_execute`,
  `_Unwind_VRS_Pop` and the personality routine, ~2.2 KB), even though
  betterC has no exceptions. Also picolibc's malloc, and runtime checks such
  as `slabStale`. This is follow-up F3.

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
empty `main` boots in under 3 KB of RAM on Nim.

## Follow-ups

| ID | Work | Exit |
|---|---|---|
| F1 | **Done 2026-12-01.** Size the fixed RAM reservations from the program | an empty `main` boots in under 3 KB of RAM (Nim: 2.5 KB); irrigation fits 6 KB on every backend. A 4 KB part would need the frame heap sized from the frames' actual sizes and the stack reserve from Phase 5.1 |
| F2 | Trim what the Odin metal build links: no default random generator, no 128-bit division unless used | an empty `main` on Odin under 6 KB of flash |
| F3 | Drop the unwinder from D metal builds (no unwind tables in betterC objects) | `__gnu_unwind_execute` absent from a D metal ELF |
| F4 | A per-program `[flash: N, ram: N]` budget a release build checks, beside Phase 5's stack budget | an over-budget program fails `tuck b --release` naming the section |
