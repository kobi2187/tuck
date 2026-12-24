# Bare-metal roadmap

Status: rebuilt 2026-11-22 from the four earlier plans, the review
(`REVIEW-2026-11-22.md`) and `VISION.md`. **This is the only file that says
what to do next on the metal track.** It replaces `EXECUTION-PLAN.md` (now in
`archive/`). The main `ROADMAP.md`'s work queue points here.

Ordering rule (the owner's, applied to this track): **bugs first, then
finish partial features, then design decisions, then new features.** Every
phase below ends in an observed result on a named rung of the evidence
ladder (VISION §4.9), never "code written".

| Rung | Means |
|---|---|
| ch | `tuck ch` / a check-level suite assertion |
| host | `tuck sim --host`, all three backends |
| qemu | `tuck sim` (QEMU), exit status + output asserted |
| renode | Renode script, peripheral state asserted |
| hw | a real board through a probe |

---

## Where it stands (2026-11-22)

**Works, pinned by tests** (suites in brackets):

- Freestanding Nim build for Cortex-M3: picolibc (Thumb), startup, two QEMU
  boards (`lm3s6965evb`, `stm32vldiscovery`) [`sim_tick`, `metal_runtime`].
- Stackless tasks interleave on metal; fire-and-forget tasks drain after
  `main` [qemu, two_tasks, task_await, task_fire_forget].
- `register` access incl. SVD-generated modules across module boundaries, on
  three backends [`svd_import`].
- `[irq]` marker, ISR reachability, `tuck audit --isr` (text/JSON/SARIF),
  TK-EF10 gate under `--isr-check:error`, TK-EF11 (no I/O, waits or
  allocation inside `critical:`), tasks and two-handler sharing included
  [`isr_discipline`].
- `critical:` saves/restores PRIMASK and restores on every exit, three
  backends [`metal_runtime`].
- Loud failures: bounds/heap/arena/overflow/Nim panic → `PANIC:` + FAULT +
  the Tuck line; QEMU exit status = main's return; 124 = still running
  [`metal_runtime`].
- Crash decoding: CFSR/HFSR in words, PC/LR → `.tuck` line via DWARF
  (`--debug-lines`), SARIF TK-CR01 [`crash_decode`].
- One-word ISR hand-off with overrun counting; event ring (IRQ-safe,
  wrapping) with a count over semihosting [`metal_runtime`].
- `tuck timing`: critical nesting, approximate stack, coarse cycle score
  (report only) [`timing_report`].
- Source breakpoints: host gdb, and gdb-multiarch on the QEMU target
  (`gdb-run.sh`) [`crash_decode`, `metal_runtime`].
- `tuck sim --host` byte-identical output on Nim/Odin/D [`sim_host`].
- **Every QEMU stage on all three backends** (Phase 8, 2026-12-01): `tuck b
  --board:NAME --odin` / `--dlang` builds the ELF with the Odin and D metal
  runtimes, and `metal_runtime` runs each stage on Nim, Odin and D
  [`metal_runtime`].

**Not there yet** (ranked in the review): no real interrupt is ever taken;
no timed wait or `WFI` idle; register writes read-modify-write w1c registers;
-O0 builds; ~4.6 KB hidden RAM; QEMU-grade linker scripts; semihosting-only
output (faults on hardware without a debugger); host sim
is 64-bit only; and **nothing is reusable across applications yet**: each
register instance is its own global (`USART1_SR`, `USART2_SR`) and `[irq]`
is written on the handler, so a driver cannot be shared (VISION §2a).

---

## Phase 0 — Make the metal path a `tuck` feature, then merge

The experiment is a branch with shell scripts. The longer it stays one, the
further it drifts from `main` (it already failed to build on the CI toolchain
once). Merge early, behind a clear boundary.

| ID | Work | Exit | Rung |
|---|---|---|---|
| 0.1 | ~~`--freestanding` / `tuck build --board:NAME`~~ **DONE 2026-11-22**: `--board:NAME` reads `boards/NAME/board.conf`, compiles the board objects, links picolibc and `board.ld`, writes the panic override, and implies stackless + `--actors:single` + `--debug-lines`; it refuses `--concurrency:stackful` and `--odin`/`--dlang`. `qemu-run.sh` is a wrapper (`tuck b --board` + QEMU). Not the same ELF as before, on purpose: the host's `--threads:on` used to be appended after the board's `--threads:off`, and no longer is (see 1.2) | `tuck b tests/metal/task_await.tuck --board:lm3s6965evb` builds an ELF that boots; every metal program green on both boards | qemu |
| 0.2 | ~~Board files split per board~~ **DONE 2026-11-22**: each board is a directory, `boards/<board>/board.ld` + `board.conf`; the Cortex-M core is shared in `boards/common/`. The runtime reaches the console and exit only through `tuck_board_puts` / `tuck_board_exit` (QEMU: `common/semihosting.c`), so a real board swaps one file; the initial SP is `_estack` from the board's own linker script, not a `-D` kept in step by hand. Not one startup per board: the startup is identical, and copies would drift | adding a board is a directory; all ten QEMU programs green on both boards | qemu |
| 0.3 | ~~**D10**: picolibc as pinned tarball + SHA-256~~ **DONE 2026-11-22**: `boards/picolibc/build.sh` fetches the 1.8.12 release (byte-identical to the vendored tree, `diff -rq` empty) and checks its SHA-256 | the 4,193 vendored files are gone; QEMU suites green on the fetched build | qemu |
| 0.4 | ~~CI job for the metal toolchain~~ **DONE 2026-11-22**: CI installs `qemu-system-arm gcc-arm-none-eabi gdb-multiarch meson ninja-build` and builds picolibc once (cached). On PR #226 the metal suites ran on GitHub, not SKIP: `metal_runtime` 10/10 (incl. the gdb breakpoint on the target), `sim_tick` 6/6, `crash_decode` 13/13 | green on a PR; metal suites never SKIP in CI | qemu |
| 0.5 | ~~**D11**: move to `boards/`, `tools/metal/`, `tests/metal/` stages~~ **DONE 2026-11-22**: `testing_experiment/` is gone; docs in `docs/bare-metal/`, programs renamed by what they prove | `git grep testing_experiment` only in the archive | ch |
| 0.6 | ~~Merge to `main`; spec + overview sections; roadmap pins~~ **DONE 2026-11-22**: merged as #226; `tuck-spec.md` §8.4 and `LANGUAGE-OVERVIEW.md` §20 say what holds on metal and what does not; `tests/suites/roadmap.nim` (`metalItems`) pins four claims `featureDone` and 1.3 `featureMissing`. Items whose spelling waits on the design round (interrupt binding, w1c, priorities) have no pin: there is no assertion to write until there is syntax | `./tests/run` + `roadmap` green on main | ch |

## Phase 1 — Correct foundations (finish what exists)

**1.0 comes first and is design, not code.** Per VISION §2a, interrupt
binding, frame homes, register-block instances, priorities and deadlines
are application-level choices a reusable driver must never make. No
spelling lands before the owner rules on them.

**D13, D1, D3 and D12 are ruled (2026-11-22):** interrupts are registry events, in
the shape of `DESIGN-interrupt-events.md` §5: the driver owns a registry per
module, a `decision` table over the status bits, and one `[irq]` fn; the
application writes `bind LINE -> module.fn [priority: N, queue: N]`;
reactions are ordinary `on` handlers; a register layout is a type and a peripheral an instance of it. D2 and D8 are still open, and
the reuse-test programs are written only in the ruled shape.

| ID | Work | Exit | Rung |
|---|---|---|---|
| 1.0 | **Design round** for D13 (leading direction: interrupts as registry events, `DESIGN-interrupt-events.md`, questions E-Q1..E-Q7), then D1, D2, D8, D12: write the reuse-test programs (one unchanged UART driver; two applications on two boards with different instances, lines, priorities and load) in pseudo-Tuck under two or three competing designs; compare what the application must write in the common case and how the error reads when the compiler cannot infer | a short design note in `docs/` with the candidates side by side, and the owner's ruling recorded in the main `ROADMAP.md` rulings ledger. **D13, D1, D3, D12 RULED 2026-11-22** (design note §5, ledger entry "interrupts are events"); D2, D8 open | — |
| 1.0a | **Finish the event registry to its spec** (no ruling needed): more than one handler per event, in declaration order (E1); `latest` (E2); handlers inside an actor, delivered as messages once E-Q2's reading is confirmed (E3); behavioural tests on all three backends (E4) | the three `featureMissing` "Part 10" pins in `roadmap.nim` flip to `featureDone` | host |
| 1.1 | `-Os -ffunction-sections -fdata-sections -Wl,--gc-sections` for metal builds | every metal program green at -Os; flash for `task_await` drops (record before/after) | qemu |
| 1.2 | ~~Remove the TLS/GOT hack~~ **DONE 2026-11-22** (found while doing 0.1): Nim emitted thread-local storage because the driver appended the host's `--threads:on` after the metal `--threads:off`. With the board build owning its flags, `__aeabi_read_tp` has 0 callers; `aeabi_read_tp.s` and the 1 KB `tuck_tls` block are gone, and `.data` shrank (20 → 4 bytes for `task_await`) | `tuck_tls`, the asm `__aeabi_read_tp` deleted; both boards green | qemu |
| 1.3 | **D2** (after 1.0): static frame homes, counts inferred from the whole program where knowable, an application-level bound where not; `--frames:static` becomes the metal default; the bump heap goes | `task_fire_forget` compiles with no annotation (two spawn sites, count inferred); `panic_frame_heap`'s data-dependent spawn is refused with an error naming the site and asking the application for a bound; `freestandingHeap` gone | ch + qemu |
| 1.4 | Generated linker script from board regions: reserved + checked stack, `ALIGN(4)` section ends, `.noinit` crash record, flip-link layout | a deliberate stack overflow faults instead of corrupting `.bss`; the crash record survives a reset | qemu |
| 1.5 | RAM/flash budget printed by `tuck build`, error over budget | budget for `task_await` matches `arm-none-eabi-size` within the stack reservation | qemu |
| 1.6 | **D3** (after 1.0) w1c / write-only fields as chip-package facts; svd2tuck keeps `modifiedWriteValues`; codegen never RMWs such a register | a w1c status register write emits a single store of the mask (emits pin); STM32 USART SR fields generated as w1c | ch |
| 1.7 | **D4** 32-bit host sim for metal boards | an `int` overflow at 2^31 traps in `tuck sim --host` as it does on QEMU | host |
| 1.8 | Fault handler picks MSP/PSP from EXC_RETURN; decoder fixes: `--debug-lines` no longer attributes the entry wrapper to the `.tuck` file | gdb backtrace shows no `.tuck` line past the file's length | qemu |
| 1.9 | ISR audit: protection required on the preemptible side only (a name-keyed collision between a local and a register was checked and cannot happen: the checker refuses the local) | an ISR's own access no longer needs `critical:` | ch |
| 1.10 | ~~Stage hygiene~~ **DONE 2026-11-22**: each board's linker script reserves 64 bytes of scratch at the start of RAM, and every test program's scratch `register` lives there (it was in peripheral space, or inside `.bss`); every `_BAD` path exits 1. This caught `irq_marker` printing `IRQ_MARKER_BAD` with exit 0 on the STM32 board, and `fault_isr_drop` passing only because the LM3S watchdog register did not read back. LED stages still cannot observe GPIO (QEMU models none here): that waits for Renode | no test writes peripheral space as scratch; a failed program exits non-zero | qemu |
| 1.11 | **D12** (ruled 2026-11-22: `register Uart:` is the layout, `register USART1: Uart at ADDR [facts]` an instance, `bind` supplies it): register blocks as instance-generic types; svd2tuck maps `derivedFrom` onto one layout with several instances | one UART driver module drives USART1 and USART2 in one program, emitted code identical in cost to the hand-specialised version; existing `register NAME at ADDR` programs unchanged | ch + qemu |

## Phase 2 — Real interrupts

Depends on Phase 1.4 (vector table lives in the generated layout).

| ID | Work | Exit | Rung |
|---|---|---|---|
| 2.0 | ~~**Actors on metal**~~ **DONE 2026-11-23**. `compiler/tuck_actors_metal.nim` (included by tuck_rt on freestanding builds): a ring per actor, `[queue: N]` messages plus two 16-bit indices, every access under `critical:`; each actor a frame on the stackless scheduler, a send re-queues it, a drain takes what was waiting when it began; `on_full: wait` runs the scheduler, `waitUntil` too, and a wait nothing can satisfy stops with a `PANIC:`. The singleton is static storage on every backend now (`type A = ptr AState`), not a `ref`, which needed Nim's heap. On the way: board builds are `--os:any` so `Seq` and strings work (picolibc `malloc` over a heap each `board.ld` defines), GCC is told `-mno-unaligned-access` (it copied a 3-byte message with a word store, which `CCR.UNALIGN_TRP` traps), `.text` is word-aligned with the unwind tables inside it (`.data`'s load address was odd), the entry now registers foreign handlers too, and the slot table is sized to the program's actors. **Measured in the ELF:** the irrigation actor is 28 B of state and mailbox plus a 24 B slot | `actor_mailbox` and `actor_ring` run under QEMU on both boards (`metal_runtime`); the irrigation and recorder device programs build for a board (30 KB and 44 KB of flash) and exit 1 cleanly with no device on the bus; the drone waited on 2.0a (done) | qemu |
| 2.0a | ~~**DMA buffers**~~ **DONE 2026-11-23** (spelling ruled the same day): `buffer NAME: Array[N, T] [at ADDR]`, indexed like an array; `NAME.address` is a `u32` (a `dmb` first), never a pointer. TK-BF01..04 (element u8/u16/u32, alignment, overlap, count). A board build makes an `at` buffer the memory at ADDR and passes its span to the linker (`__tuck_at_low/high`): the heap ends below it, an overlap with data/bss or the stack reserve fails the link with a sentence; a placed buffer is an aligned global. Nim, Odin and D | `buffer_dma` and `buffer_stack` under QEMU (`metal_runtime`); the drone's `dshotWrite` is Tuck now: TIM4/TIM3 burst DMA from two buffers on the pins Betaflight's target gives (which also moved its radio to USART2). The drone still has no F405 board file to build against (the 8 KB F100 board cannot hold it) | ch + qemu |
| 2.0b | ~~**Pool cells as DMA targets; pools, slabs and arenas on metal**~~ **DONE 2026-11-24** (owner ruling): `Pool.address {h}` → `u32` beside the extern-only `Pool.addr`. Pools, slabs and arenas had never built for a board: their checks wrote to stderr (now `tuckStop`, a `PANIC:` on metal), and a chunked slab took 64 KiB chunks from the 2 KB frame heap (now 256-byte chunks from picolibc's heap). `tuck sim` finds an ELF whose file starts with a digit | `pool_dma` on both boards, `pool_stale` panics naming the check, and `examples/48-slab-references`, `13-arena-mem`, `25-pools` exit 0, 55 and 4 under QEMU, as on a host | qemu |
| 2.1 | ~~Vector table from the board's interrupt list~~ **DONE 2026-11-23** (with 2.2): `boards/<board>/interrupts.conf` (`NAME = IRQ`; the STM32 table from the F103 SVD, corrected for the F100 QEMU models) generates `vectors.c` per build: one weak `tuck_irq_<LINE>` per line, a naked stub branching to the fault recorder, so an unbound line reports itself. Still open: svd2tuck emitting the list itself rather than a hand step | `nm` shows `tuck_irq_EXTI0` strong at vector 22, its neighbours weak | qemu |
| 2.2 | ~~**D1**: `bind`~~ **DONE 2026-11-23**: `bind LINE -> module.fn [priority: N, queue: N]` is its own declaration (dkBind); TK-BD01..06 (not an `[irq]` fn, a line or a fn bound twice, `as Name` not built, settings, a line the board lacks). On a board build the fn becomes the line's vector entry and `tuck_bind_init` sets priority (NVIC_IPR / SHPR3 for SysTick) and enables the line before main. A `[stream]`/`[signal]`/`[latest]` raise on metal POSTS (a ring sized by the bind's `queue`, a counter, a slot) and wakes the registry's delivery frame, which runs the handlers after the interrupt returns; hosted builds deliver at once. `runTasksUntil` is the metal event loop: run what is ready, WFI otherwise. The three device programs use it. `as Name` channels remain (TK-BD04) | `bind_irq`: five pended EXTI0 interrupts, a stream of 2 drops 3, a signal merges 5, handlers in an actor; `bind_systick`: a SysTick event loop sleeping between ticks on both boards (metal_runtime) | qemu |
| 2.3 | ~~UART RX interrupt (PL011 on lm3s, fed through QEMU's serial)~~ **DONE 2026-11-24**: `bind UART0 -> onUart0`, the handler reads DR (clearing RXIS) and raises a `[stream]` event an actor gathers. `tuck sim` types `TUCK_SIM_INPUT` (printf `%b` escapes) on the board's serial port; QEMU feeds it only as fast as the UART takes it, so nothing is lost before the interrupt is enabled | `uart_rx` with `hello\n` reaches the actor (5 bytes, sum 532); with nothing typed it is still waiting at the window's end, 124 (`metal_runtime`) | qemu |
| 2.4 | ~~Priorities from the application's bindings; ceiling analysis over the composed program; `critical:` lowers to a BASEPRI raise to the resource's ceiling (PRIMASK on M0)~~ **DONE 2026-11-24, except the M0 run**: after checking, each `critical:` block of the entry module gets a ceiling, the most urgent bound priority among the handlers sharing the state it touches (through its calls); it lowers to `tuckCriticalEnterAt(N)`, a `BASEPRI_MAX` raise to N shifted into the board's `prio_bits`. No ceiling, so PRIMASK as before: an extern or builtin call in the block, an unbound or priority-0 sharer, no sharer, a block in another module; and every block under `-d:tuckArmV6m` (Cortex-M0/M0+/M1, set from the board's cpu). **Not verified:** an M0 run, for want of an M0 board file (QEMU `microbit`) | `crit_ceiling` under QEMU: inside a ceiling-3 block a pended priority-1 handler runs and the priority-3 one waits, while an extern-calling block holds both; a control variant whose fast handler also touches the state fails as it must. Text pins for the three cases (`metal_runtime`) | qemu |
| 2.5 | ~~ISR audit uses priorities: two-handler sharing gated exactly when priorities differ~~ **DONE 2026-11-24**: `tuck audit --isr` lists each handler of a shared state with its bind's priority (an unset one is the NVIC reset 0) and a verdict: one priority, safe; different priorities with every preemptible access in `critical:`, safe; different and unprotected, RACE, refused under `--isr-check:error` as TK-EF13 naming both priorities; an unbound handler, unknown | the caveat is gone; `isr_discipline` pins all four verdicts and the gate; the recorder's three buttons sharing `EXTI_PR` at priority 3 read "Safe" | ch |
| 2.6 | Fault injection from outside: an interrupt storm and a dropped interrupt driven by the harness (QEMU gdbstub / Renode), not by the program | `fault_isr_drop` rewritten without `faultIsrDrop()`; the injected run is reproducible | qemu |
| 2.7 | **The reuse test, for real:** the 1.0 programs as Tuck. One unchanged UART driver in two applications on the two QEMU boards, different instances, lines and priorities | both build and run; each gets its own correct ceilings; `git diff` of the driver between the two is empty | qemu |

## Phase 3 — Waiting on hardware (the metal reactor)

Depends on Phase 2.2. Closes spec §9's "not designed yet".

| ID | Work | Exit | Rung |
|---|---|---|---|
| 3.1 | Runtime contract §4.6 written in `docs/`; `park`/`wake`/`idle` in the Nim runtime | contract doc + one runtime test exercising each call | qemu |
| 3.2 | Monotonic 64-bit clock on SysTick; `sleep` parks the frame | two tasks blinking at 100 ms and 250 ms interleave in the right order and the ready list empties between ticks | qemu |
| 3.3 | `WFI` idle with the race-free sequence | instruction count (`-icount`) during a 1 s sleep is near zero, not a busy loop | qemu |
| 3.4 | Typed ISR queues (generalise the one-word slot); a task awaits one | UART echo through a queue, overruns counted | qemu |
| 3.5 | `on select` over queues and timers | "echo UART, blink at 1 Hz, time out after 5 s idle" in one program | qemu |
| 3.6 | Extern waits declared against a wait source; nothing on metal uses a helper stack | `--frames:static` accepts `two_blinkers` and `actor_mailbox` once their HAL waits are declared | ch + qemu |

## Phase 4 — Observability on real transports

Depends on Phase 3.2 (timestamps) and 0.2 (per-board console).

| ID | Work | Exit | Rung |
|---|---|---|---|
| 4.1 | **D5** console channel per board: semihosting (QEMU), UART, RTT | the same program prints on QEMU (semihosting) and on Renode (UART) | qemu + renode |
| 4.2 | Deferred-format logging: strings in the ELF, id + args on the wire; `tuck log` decodes | a `say` with interpolation costs one record on the device | qemu |
| 4.3 | Event ring egress over the channel with timestamps; `tuck trace` → JSON + CTF | Babeltrace 2 reads a QEMU trace showing two tasks interleaving (old T5/T20 exit) | qemu |
| 4.4 | Crash record in `.noinit`, reported on next boot; "explain my crash" joins fault + last ring records | a watchdog-reset run reports the previous fault and the task that was running | qemu |

## Phase 5 — Proven budgets

| ID | Work | Exit | Rung |
|---|---|---|---|
| 5.1 | Stack from `-fstack-usage` joined to the call graph and ISR priority levels; `[stack: N]` a hard error | the reported worst case is ≥ the measured high-water mark (stack painting) on every stage | qemu |
| 5.2 | Measured cycles per stage and handler (QEMU `-icount`; DWT on hardware) beside the static score | report shows both; the static score is calibrated or dropped | qemu |
| 5.3 | **D8** (as ruled in 1.0): periods and deadlines stated by the application; a library may state guarantees; utilisation and longest masked interval | a task set over 100% utilisation is flagged (old T11 exit), with the driver unchanged between two applications | ch |
| 5.4 | Footprint (FOOTPRINT.md): F1–F3 done 2026-12-01 (reservations sized from the program, Odin context trimmed, no unwinder, --gc-sections); open: F2b (Odin task programs), F4 (a `[flash:, ram:]` budget) | FOOTPRINT.md's exits | qemu |

## Phase 6 — Peripherals as types

| ID | Work | Exit | Rung |
|---|---|---|---|
| 6.1 | Peripheral singletons + sealed `transitions:` for sequencing. **PARTIAL 2026-11-29** (the system layer): a pin is owned by one instance (`pins:`, TK-SY17) and a device's operations follow its `protocol:` (TK-SY15); both are warnings unless the system is `[strict]`. Still open: a pin's own configure-before-use order | writing a pin before configuring it is a compile error; two drivers on one pin is a compile error | ch |
| 6.2 | Clock tree declaration (old T9) | a wrong PLL divider is a compile error; generated writes match today's hand-written setup | ch + renode |
| 6.3 | ~~DMA transfers as owned values~~ **DONE 2026-11-29**: `B.lend` gives an affine `Lease` (`lease.address`, `lease.release`); touching a lent buffer, a double lend and a lease live at any exit are errors (TK-SY16, `compiler/system_lease.nim`, `system_layer` suite); the drone's DShot bursts use it | using a buffer during its transfer is a compile error | ch |
| 6.4 | Board self-checks in simulation (old T10), JUnit output | registered in a suite; Renode runs them | renode |
| 6.5 | `extern [c]` against a vendor SDK (STM32Cube HAL or pico-sdk) | one stage calls a vendor C HAL function and links | qemu |

## Phase 7 — Real hardware

| ID | Work | Exit | Rung |
|---|---|---|---|
| 7.1 | `tuck flash` / `tuck run --board` over probe-rs or OpenOCD, RTT console (old T15) | one command flashes a Blue Pill and shows its log | hw |
| 7.2 | Blue Pill: LED, UART echo, SysTick blink, a fault decoded from hardware | the four stage results match QEMU | hw |
| 7.3 | RP2040 (Cortex-M0+, different vendor: PRIMASK only, a second SVD) | same four results | hw |
| 7.4 | **The real firmware** (VISION §1): 5–10k lines, sensor node | runs a week on a bench without a reset; built on two boards | hw |

## Phase 8 — Backends in tandem on metal (parallel lane)

Starts once the runtime contract (3.1) is written. Owner rule: a feature
lands on all three backends or with a pinned, tracked gap.

| ID | Work | Exit | Rung |
|---|---|---|---|
| 8.1 | ~~D via LDC `-betterC -mtriple=thumbv7m-none-eabi` against the contract~~ **DONE 2026-12-01**: `tuck b --board:NAME --dlang` compiles the program with LDC in betterC against `compiler/tuckrt_d_metal/tuck_rt.d` (frames from a fixed frame block, mailboxes as rings, picolibc's heap for Seqs and slabs, `strict-align`) and links it with the board's objects through a C `main` that calls the emitted `tuck_main` (`compiler/board_build.nim`). On a board a C `long` is 32 bits, so a C extern taking an `int` is wrapped | `task_await`, `critical_nest`, `panic_bounds` green on QEMU in D | qemu |
| 8.2 | ~~Odin `-target:freestanding_arm32` against the contract~~ **DONE 2026-12-01**: `--odin` compiles with `-target:freestanding_arm32 -no-crt -no-entry-point` against `compiler/tuckrt_metal/` plus the hosted runtime's pure `tuck_values.odin`; Odin's type table lives in flash and its thread-local block in `.data` (`__aeabi_read_tp` in startup). The emitters write `bind` vectors, interrupt-raised event delivery, `at` buffers (an external symbol the link defines at its address) and priority ceilings on a board, and tag each statement with its Tuck line so a PANIC names it (`tuck sim` reads it back) | same three stages in Odin | qemu |
| 8.3 | ~~`metal_runtime` runs every QEMU stage on every metal backend~~ **DONE 2026-12-01**: every QEMU stage, the device programs and the memory examples included, on Nim, Odin and D (Renode's board stays Nim-only until Renode is in CI) | three-backend metal parity, like `sim_host` | qemu |
| 8.4 | **DONE 2026-12-24**: `tuck b --board:NAME --c` compiles the program with arm-none-eabi-gcc against `compiler/tuckrt_c/tuck_metal.c`, `#line` naming the Tuck line of a fault | every QEMU stage of `metal_runtime` on C too | qemu |

## Phase 9 — Safety features

| ID | Work | Exit | Rung |
|---|---|---|---|
| 9.1 | Watchdog + `safeState` declarations (old T17) | an injected hang (2.6) resets into `safeState`, reported by 4.4 | qemu |
| 9.2 | MPU regions from `platform.boot` (old T12) | a wild write faults with MemManage, decoded | qemu |
| 9.3 | Power-state effects (what wakes from `stop`, clocks restored) | waking with the wrong clock is a compile error | ch |

## Independent lanes (no metal dependency)

- **Q notation (old T13, D9).** Type surface + range checks, three backends.
- **Virtual board / `pending:` for hardware (old T14).** The `platform.*`
  host doubles plus Renode as the "board that does not exist yet".
- **`[irq_safe]` audit of the stdlib** (vision §8.3 #16 of the old plan):
  every stdlib path reachable from an ISR checked, SARIF report.

---

## Dependency graph

``text
Phase 0 (feature + merge) ──► Phase 1 (foundations)
                                 │
                 1.4 layout ─────┼──► Phase 2 (interrupts) ──► Phase 3 (reactor)
                                 │          │                     │
                 1.3 instances ──┘          ├──► 2.6 injection    ├──► Phase 4 (observe)
                                            │                     ├──► Phase 5 (budgets)
                                            └──► 2.4 priorities ──┘
Phase 3.1 contract ──► Phase 8 (D, Odin on metal)        Phase 6 needs 1.6 + 2.2
Phase 7 (hardware) needs 1.4 + 2.2 + 4.1                 Phase 9 needs 2.6 + 4.4
``

Critical path to the flagship ("blink + UART echo, interrupt-driven, idle
CPU, on hardware, with a reusable driver"): 0.1 → **1.0** + 1.0a → 1.4 → 2.1 → 2.2 →
2.7 → 3.2 → 3.3 → 3.4 → 4.1 → 7.1 → 7.2. Everything in Phase 0 and items
1.1, 1.2, 1.4, 1.5, 1.7–1.10 can proceed while 1.0 is being decided.

## Old task IDs → new

| Old | Was | Now |
|---|---|---|
| T1–T4 | picolibc, link, vectors, tasks on metal | done; 0.3 replaces the vendoring |
| T5 | event ring | ring done; egress + CTF → 4.3 |
| T6 | crash decoder | done; 1.8 + 4.4 extend it |
| T7 | virtual time + injection | clock done; real injection → 2.6; timed waits → 3.2 |
| T8 | SVD → registers | registers done; instance-generic blocks → 1.11; interrupts → 2.1; w1c → 1.6; typestate → 6.1 |
| T9 / T10 | clock tree / board self-checks | 6.2 / 6.4 |
| T11 | `tuck timing` | report done; real numbers → 5.1/5.2; deadlines → 5.3 |
| T12 | MPU | 9.2 |
| T13 | Q notation, A51 | A51 done; Q → independent lane |
| T14 | virtual board | independent lane |
| T15 | probe CLI | 7.1 |
| T16 | source GDB | done (QEMU); hardware → 7.1 |
| T17 | watchdog + safe state | 9.1 |
| T18 / T19 | `tuck sim`, `--host` | done; 32-bit host → 1.7 |
| T20 | fault-injected trace | 2.6 + 4.3 |

## Decisions (from VISION §7)

Design questions (through 1.0, judged by the reuse test): D13 first, then
D1 → 2.2, D2 → 1.3, D3 → 1.6, D8 → 5.3, D12 → 1.11; D9 → independent lane.
Plumbing (recommendations in VISION §7): D4 → 1.7, D5 → 4.1, D6 → 4.1/6.x,
D7 → Phase 8, D10 → 0.3, D11 → 0.5. Phase 0 needs only D10 and D11.

## How to work on this track

``sh
nim c --hints:off -o:tuck tuck.nim
./tests/run metal_runtime sim_tick crash_decode isr_discipline   # metal gate
TUCK_SKIP_TUCK_BUILD=1 ./tuck sim tests/metal/PROGRAM.tuck  # one program, QEMU
./tuck sim tests/metal/PROGRAM.tuck --host                  # three backends
./tools/metal/gdb-run.sh STAGE LINE                      # break on target
``

Each item ends with: the named suite green, the stage's QEMU output pasted
into the commit message or the review log with a what/why/fix line, and this
file's row marked done with the commit id.

## Traps (each has cost a session)

1. **A test that cannot fail.** Every metal stage must fail visibly when
   wrong: assert the exit status, not just a printed marker. A silent hang
   once read as success for every stage.
2. **Stale Nim cache after an enum change** (`compiler/diagnostics.nim`):
   codes shift by one. `rm -rf ~/.cache/nim/tuck_d` before trusting a result.
3. **Freestanding edits in hosted-only code** (and vice versa): ask which
   builds include a file before editing it (`tuck_rt_stdlib_externs.nim` is
   hosted-only).
4. **A C fault handler is not naked**: its prologue shifts the stacked frame
   and prints R2 as the PC. Keep the handler naked.
5. **Addresses stay numeric** through the decoder; formatting then reparsing
   turned `0x15a` into `0x346`.
6. **QEMU ignores stores to unmapped addresses** on these boards; use
   `CCR.UNALIGN_TRP` for a precise fault.
7. **The toolchain pin is the toolchain.** Build with the CI's Nim: a
   newer Nim hid a missing `findIt` and a doubled `panic` for 30 commits.
8. **-O0 hides ordering bugs.** When 1.1 lands, expect volatile and barrier
   bugs to surface; they were always there.
9. **A board fact in a driver** (an instance, a line, a priority, a count) is
   a reuse bug even when it works. The reuse test (2.7) is the check.
