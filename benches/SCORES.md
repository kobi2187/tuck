# Benchmark scores

Speed ledger for spotting major regressions. Not a pass/fail gate. Re-run with
`bash benches/run.sh`; compare against the baseline below. Numbers are
machine-specific (Linux, this box) — what matters is the ratio to baseline, not
the absolute figure. A >2x slowdown on any line is worth investigating.

## Baseline — 2026-07-24 (commit c67ffe1 + arsenal 353546d)

| Bench | Metric | Score |
|---|---|---|
| async runtime scale | coroutine spawn | 0.25 M coros/sec |
| async runtime scale | context switch | 1.67 M switches/sec |
| actor throughput | messages drained | ~21 M msgs/sec |

**2026-09-18 — thread-per-actor changed this number and the bench.** An actor
now runs on its own OS thread, so `send` crosses a thread boundary instead of
pushing onto a same-thread ready queue. Measured on the rewritten bench (the old
one flooded a bare `seq` from main while the actor drained it — safe under
cooperative scheduling, a genuine race once the actor has a thread, and no
longer the program codegen emits):

| | msgs/sec |
|---|---|
| cooperative (previous model) | ~21–24.7 M |
| thread-per-actor, first cut | 6.95 M |
| thread-per-actor, after the idle fast path | 11–17.5 M (noisy) |

The first cut was 3x down because `tuckNotifySend` took two locks and signalled
a condvar on EVERY message. A busy actor needs no wake — it will come back
round its drain loop and find the message — so the wake is now skipped unless
an actor is genuinely parked (`gIdleActors`, one atomic read on the hot path).

What remains is inherent: a shared mailbox lock and cross-thread handoff cost
more than a same-thread queue push, and the wide variance is two threads
contending on that lock. The trade is correctness — under the old model a
`send` was never delivered at all unless main happened to yield (#8).

**2026-09-20 — the bench now measures the real mailbox, and the lock changed.**
The bench had been flooding a hand-rolled `seq` + `Lock` that stood in for the
mailbox; it never called `enqueue`/`dequeue`, so nothing it printed could move
when the runtime's own mailbox did. It now instantiates
`tuck_rt.Mailbox[int, Cap]` and drains it with the same `while dequeue(...)`
loop `genActorDrain` emits, so this line tracks the code real programs run.
(Cap is sized past N on purpose: this measures drain throughput, not the
`[queue: N]` drop policy.)

Ten interleaved A/B rounds, N=1M, same binary but for the lock type:

| mailbox lock | msgs/sec (mean of 10) |
|---|---|
| `std/locks.Lock` (pthread mutex) | 7.65 M |
| spinlock (`Atomic[bool]`) | 22.7 M |

The spinlock led in 8 of the 10 individual rounds. The section it guards is a
bounds check, one array write and an index bump, so a busy actor finding the
lock free pays an atomic exchange rather than a futex round trip.

Measured and REJECTED on the way: draining the whole ring under one lock hold
instead of one acquire per message ran at 2–3 M/sec against 6–7 for
per-message. Holding the lock across a batch starves the sender for the length
of the batch; short sections released often win here. Nothing landed for it.

**2026-09-20 — the swap mailbox, and why the bench had to change twice.**
The ring is now two buffers: senders fill one, the actor flips an index and
owns the other outright, draining it with no lock held and nothing copied
out. Paired with a bounded spin before an idle actor parks, because the two
only pay TOGETHER — see below.

Real messages are envelope structs, so this is measured on a 32-byte message,
`tuck_rt.Mailbox` itself, four interleaved rounds:

| 32B envelope | ring (per-message lock + copy) | swap + spin |
|---|---|---|
| 3 senders | 1.09–1.32 M/sec | **1.95–2.31 M/sec** (won 4 of 4) |
| 1 sender | 4.34–6.47 M/sec | 3.41–7.06 M/sec (noise) |

The win is CONTENTION-shaped: one sender is never the bottleneck, so the
drain's costs do not rank the designs. Several senders all want the mailbox
lock, and then what the drain does with it decides throughput.

THE TRAP, measured twice before it was believed. Each half of this change,
alone, is neutral or a regression:

| 64B, 3 senders | straight to park | spin before park |
|---|---|---|
| ring | 0.94–1.30 M/sec | 0.88–0.97 M/sec |
| swap | 0.37–0.39 M/sec | **2.01–2.24 M/sec** |

The swap mailbox ALONE is 3x slower. Instrumented, the reason is exact: over
a million messages the ring's actor found an empty mailbox 2–351 times, the
swap's found one **~168,000** times. A drain that cheap exhausts its mailbox
constantly, and each exhaustion paid a futex sleep plus a full wake path at
the next sender. The mailbox protocol was never the bottleneck — the WAKE
protocol was, and making the drain faster is what exposed it.

Sizing matters as much as shape: on `int` messages the two designs rank
EQUAL (8 bytes is no copy worth avoiding), and with Cap sized past N the
bench measures DRAM rather than the mailbox. The bench now uses an envelope
and a Cap of 131072 for that reason.

## 2026-12-24 — four backends compared: build time and speed

`benches/compare.py`, one 4-core machine, nothing else running, the compiler
itself built with optimisation. Best of three; every program's output is
checked against the C reference before it is timed.

**Build time.** `tcc` is the C backend's default build; `clang -O0` is what it
uses where there is no `tcc`. "After an edit" changes one line and builds again.

| program | lines | check, ms | build | backend | from scratch, ms | after an edit, ms |
|---|---|---|---|---|---|---|
| fib | 25 | 97 | dev | Nim | 1616 | 1821 |
| fib | 25 | 97 | dev | Odin | 989 | 859 |
| fib | 25 | 97 | dev | D | 902 | 802 |
| fib | 25 | 97 | dev | C tcc | 216 | 213 |
| fib | 25 | 97 | dev | C clang -O0 | 422 | 435 |
| fib | 25 | 97 | --release | Nim | 2193 | 2148 |
| fib | 25 | 97 | --release | Odin | 4147 | 3671 |
| fib | 25 | 97 | --release | D | 6879 | 7018 |
| fib | 25 | 97 | --release | C | 783 | 734 |
| richards | 275 | 146 | dev | Nim | 2035 | 1853 |
| richards | 275 | 146 | dev | Odin | 1054 | 944 |
| richards | 275 | 146 | dev | D | 976 | 1005 |
| richards | 275 | 146 | dev | C tcc | 268 | 269 |
| richards | 275 | 146 | dev | C clang -O0 | 476 | 507 |
| richards | 275 | 146 | --release | Nim | 3150 | 2841 |
| richards | 275 | 146 | --release | Odin | 4301 | 3847 |
| richards | 275 | 146 | --release | D | 8748 | 8920 |
| richards | 275 | 146 | --release | C | 935 | 1073 |
| jsonparse | 159 | 110 | dev | Nim | 2024 | 1597 |
| jsonparse | 159 | 110 | dev | Odin | 867 | 940 |
| jsonparse | 159 | 110 | dev | D | 928 | 979 |
| jsonparse | 159 | 110 | dev | C tcc | 258 | 263 |
| jsonparse | 159 | 110 | dev | C clang -O0 | 462 | 451 |
| jsonparse | 159 | 110 | --release | Nim | 2995 | 2603 |
| jsonparse | 159 | 110 | --release | Odin | 4236 | 4430 |
| jsonparse | 159 | 110 | --release | D | 6069 | 5701 |
| jsonparse | 159 | 110 | --release | C | 858 | 741 |
| pidigits | 78 | 103 | dev | Nim | 1603 | 1366 |
| pidigits | 78 | 103 | dev | Odin | 858 | 952 |
| pidigits | 78 | 103 | dev | D | 851 | 984 |
| pidigits | 78 | 103 | dev | C tcc | 260 | 305 |
| pidigits | 78 | 103 | dev | C clang -O0 | 415 | 472 |
| pidigits | 78 | 103 | --release | Nim | 2528 | 2232 |
| pidigits | 78 | 103 | --release | Odin | 3774 | 4169 |
| pidigits | 78 | 103 | --release | D | 6838 | 7152 |
| pidigits | 78 | 103 | --release | C | 924 | 773 |

- About half of a `tcc` build is Tuck's own checking (the `check` column);
  `tcc` itself takes 15 to 20 ms.

**Speed of a `--release` build**, against hand-written C:

| program | gcc -O2 | clang -O2 | Nim | Odin | D | C |
|---|---|---|---|---|---|---|
| ackermann | 0.234 | 1.232 (5.27x) | 1.699 (7.26x) | 1.226 (5.24x) | 1.351 (5.78x) | 1.286 (5.50x) |
| binarytrees | 0.334 | 0.390 (1.17x) | 0.869 (2.60x) | 2.047 (6.13x) | 0.654 (1.96x) | 1.313 (3.93x) |
| brainfuck | 0.024 | 0.021 (0.86x) | 0.046 (1.88x) | 0.027 (1.11x) | 0.032 (1.32x) | 0.031 (1.26x) |
| collatz | 0.707 | 0.390 (0.55x) | 0.913 (1.29x) | 0.734 (1.04x) | 0.854 (1.21x) | 0.883 (1.25x) |
| divisors | 13.031 | 9.093 (0.70x) | 10.522 (0.81x) | 9.483 (0.73x) | 8.471 (0.65x) | 8.752 (0.67x) |
| fannkuch | 0.278 | 0.259 (0.93x) | 0.431 (1.55x) | 0.377 (1.36x) | 0.286 (1.03x) | 0.369 (1.33x) |
| fasta | 0.510 | 0.493 (0.97x) | 0.535 (1.05x) | 0.647 (1.27x) | 0.540 (1.06x) | 0.496 (0.97x) |
| fib | 0.095 | 0.147 (1.54x) | 0.272 (2.86x) | 0.274 (2.88x) | 0.262 (2.75x) | 0.264 (2.78x) |
| floatloop | 0.319 | 0.318 (1.00x) | 0.314 (0.99x) | 0.305 (0.96x) | 0.300 (0.94x) | 0.307 (0.96x) |
| gcdsum | 1.792 | 1.420 (0.79x) | 1.577 (0.88x) | 1.641 (0.92x) | 1.599 (0.89x) | 1.608 (0.90x) |
| hashmap | 0.113 | 0.116 (1.03x) | 0.250 (2.21x) | 0.166 (1.47x) | 0.338 (3.00x) | 0.153 (1.35x) |
| havlak | 0.050 | 0.056 (1.13x) | 0.110 (2.21x) | 0.110 (2.21x) | 0.130 (2.61x) | 0.086 (1.72x) |
| heapsort | 0.201 | 0.197 (0.98x) | 0.428 (2.13x) | 0.276 (1.38x) | 0.259 (1.29x) | 0.259 (1.29x) |
| jsonparse | 0.157 | 0.148 (0.95x) | 0.197 (1.26x) | 0.499 (3.18x) | 0.317 (2.02x) | 0.323 (2.06x) |
| knucleotide | 0.217 | 0.163 (0.75x) | 0.443 (2.04x) | 0.325 (1.50x) | 0.471 (2.17x) | 0.402 (1.85x) |
| lcs | 0.036 | 0.030 (0.83x) | 0.110 (3.03x) | 0.273 (7.51x) | 0.184 (5.06x) | 0.051 (1.41x) |
| levenshtein | 0.057 | 0.051 (0.90x) | 0.139 (2.43x) | 0.185 (3.24x) | 0.264 (4.62x) | 0.123 (2.16x) |
| life | 0.067 | 0.014 (0.21x) | 0.140 (2.10x) | 0.075 (1.12x) | 0.084 (1.25x) | 0.091 (1.37x) |
| mandelbrot | 4.967 | 6.677 (1.34x) | 5.207 (1.05x) | 5.220 (1.05x) | 5.312 (1.07x) | 5.446 (1.10x) |
| matmul | 0.045 | 0.043 (0.96x) | 0.154 (3.40x) | 0.062 (1.36x) | 0.094 (2.08x) | 0.066 (1.45x) |
| nbody | 0.304 | 0.355 (1.17x) | 0.382 (1.26x) | 0.381 (1.25x) | 0.330 (1.09x) | 0.447 (1.47x) |
| permute | 0.204 | 0.204 (1.00x) | 0.515 (2.52x) | 0.276 (1.35x) | 0.251 (1.23x) | 0.323 (1.58x) |
| pidigits | 1.396 | 0.784 (0.56x) | 1.620 (1.16x) | 1.301 (0.93x) | 0.906 (0.65x) | 1.155 (0.83x) |
| qsort | 0.127 | 0.121 (0.95x) | 0.153 (1.20x) | 0.138 (1.09x) | 0.111 (0.88x) | 0.116 (0.92x) |
| queens | 0.030 | 0.034 (1.12x) | 0.042 (1.39x) | 0.038 (1.25x) | 0.036 (1.18x) | 0.040 (1.30x) |
| records | 0.063 | 0.041 (0.66x) | 0.143 (2.28x) | 0.121 (1.93x) | 0.095 (1.51x) | 0.105 (1.67x) |
| regexredux | 0.117 | 0.109 (0.93x) | 0.347 (2.95x) | 0.599 (5.10x) | 0.325 (2.77x) | 0.464 (3.95x) |
| revcomp | 0.155 | 0.141 (0.91x) | 0.260 (1.67x) | 0.251 (1.62x) | 0.205 (1.32x) | 0.187 (1.20x) |
| richards | 0.088 | 0.082 (0.94x) | 0.364 (4.13x) | 0.187 (2.12x) | 0.185 (2.10x) | 0.125 (1.42x) |
| scheduler | 0.261 | 0.218 (0.84x) | 0.942 (3.61x) | 0.506 (1.94x) | 0.995 (3.82x) | 0.848 (3.25x) |
| sieve | 0.131 | 0.125 (0.95x) | 0.187 (1.43x) | 0.190 (1.45x) | 0.171 (1.30x) | 0.146 (1.12x) |
| slabtrees | 0.326 | 0.359 (1.10x) | 0.544 (1.67x) | 1.668 (5.11x) | 0.481 (1.48x) | 0.311 (0.95x) |
| spectralnorm | 0.234 | 0.235 (1.00x) | 0.520 (2.22x) | 0.343 (1.46x) | 0.306 (1.31x) | 1.472 (6.28x) |
| strbuild | 0.120 | 0.159 (1.33x) | 0.091 (0.76x) | 0.246 (2.05x) | 0.156 (1.31x) | 0.128 (1.07x) |
| tak | 0.186 | 0.205 (1.10x) | 0.274 (1.47x) | 0.191 (1.02x) | 0.218 (1.17x) | 0.163 (0.87x) |
| wordcount | 0.005 | 0.004 (0.66x) | 0.100 (18.49x) | 0.103 (19.03x) | 0.070 (12.86x) | 0.098 (18.11x) |
| **geometric mean** | **1.00x** | **0.94x** | **1.95x** | **1.87x** | **1.69x** | **1.64x** |

- `spectralnorm` on C was a real gap: at `-O2` clang did not inline the small
  fn its inner loop calls. `--release --c` now asks for `-O3`. Re-timed at both
  levels on the same emitted C: `spectralnorm` 1.45 s to 0.32 s, about 6% faster
  over 34 programs, `mandelbrot` unchanged, `divisors` about 8% slower. The table
  above is from before, at `-O2`.
- `wordcount` runs for 5 ms in C, so its ratio is mostly start-up.

**Speed of a default (development) build**, against the same `gcc -O2`:

| program | gcc -O2 | Nim | Odin | D | C tcc | C clang -O0 |
|---|---|---|---|---|---|---|
| ackermann | 0.204 | 7.784 (38.08x) | 2.673 (13.08x) | 3.056 (14.95x) | 3.489 (17.07x) | 2.866 (14.02x) |
| binarytrees | 0.288 | 5.224 (18.12x) | 7.707 (26.73x) | 2.789 (9.67x) | 3.549 (12.31x) | 2.167 (7.51x) |
| brainfuck | 0.020 | 0.730 (36.87x) | 0.346 (17.44x) | 0.261 (13.15x) | 0.343 (17.34x) | 0.241 (12.18x) |
| collatz | 0.640 | 14.920 (23.29x) | 6.293 (9.83x) | 5.297 (8.27x) | 6.072 (9.48x) | 4.550 (7.10x) |
| divisors | 13.011 | > 60 s | 49.175 (3.78x) | 41.810 (3.21x) | > 60 s | 43.751 (3.36x) |
| fannkuch | 0.292 | 5.679 (19.48x) | 4.198 (14.40x) | 2.079 (7.13x) | 4.099 (14.06x) | 2.300 (7.89x) |
| fasta | 0.547 | 2.093 (3.82x) | 1.543 (2.82x) | 1.283 (2.35x) | 1.935 (3.54x) | 1.229 (2.25x) |
| fib | 0.099 | 2.015 (20.40x) | 0.562 (5.68x) | 0.594 (6.01x) | 0.654 (6.61x) | 0.535 (5.41x) |
| floatloop | 0.300 | 3.099 (10.33x) | 3.160 (10.53x) | 1.604 (5.35x) | 2.756 (9.18x) | 3.029 (10.10x) |
| gcdsum | 1.816 | 4.294 (2.36x) | 3.335 (1.84x) | 2.946 (1.62x) | 2.532 (1.39x) | 3.137 (1.73x) |
| hashmap | 0.126 | 1.149 (9.09x) | 0.809 (6.40x) | 0.622 (4.93x) | 0.806 (6.38x) | 0.706 (5.58x) |
| havlak | 0.049 | 0.760 (15.56x) | 0.507 (10.38x) | 0.315 (6.44x) | 0.394 (8.06x) | 0.307 (6.29x) |
| heapsort | 0.183 | 3.672 (20.08x) | 2.755 (15.06x) | 1.292 (7.06x) | 2.236 (12.22x) | 1.949 (10.66x) |
| jsonparse | 0.126 | 1.005 (8.00x) | 1.264 (10.06x) | 0.689 (5.48x) | 1.060 (8.43x) | 0.485 (3.86x) |
| knucleotide | 0.212 | 4.682 (22.05x) | 2.918 (13.74x) | 1.877 (8.84x) | 3.183 (14.99x) | 1.291 (6.08x) |
| lcs | 0.034 | 1.145 (34.07x) | 1.249 (37.17x) | 0.682 (20.31x) | 0.801 (23.84x) | 0.335 (9.98x) |
| levenshtein | 0.044 | 3.172 (72.24x) | 1.459 (33.22x) | 1.212 (27.60x) | 0.984 (22.42x) | 1.049 (23.88x) |
| life | 0.067 | 2.676 (39.68x) | 0.623 (9.24x) | 0.886 (13.14x) | 0.956 (14.17x) | 0.634 (9.40x) |
| mandelbrot | 5.016 | 15.314 (3.05x) | 13.662 (2.72x) | 11.337 (2.26x) | 14.183 (2.83x) | 13.697 (2.73x) |
| matmul | 0.047 | 11.351 (238.99x) | 2.361 (49.70x) | 2.754 (57.98x) | 3.961 (83.39x) | 1.875 (39.48x) |
| nbody | 0.325 | 4.718 (14.53x) | 4.604 (14.18x) | 2.218 (6.83x) | 1.835 (5.65x) | 1.915 (5.90x) |
| permute | 0.203 | 9.232 (45.38x) | 6.895 (33.89x) | 3.464 (17.02x) | 7.112 (34.96x) | 4.088 (20.09x) |
| pidigits | 1.436 | 22.799 (15.88x) | 9.510 (6.62x) | 5.743 (4.00x) | 8.806 (6.13x) | 6.984 (4.86x) |
| qsort | 0.119 | 0.800 (6.73x) | 0.469 (3.95x) | 0.310 (2.61x) | 0.651 (5.49x) | 0.447 (3.77x) |
| queens | 0.030 | 0.348 (11.52x) | 0.131 (4.35x) | 0.097 (3.20x) | 0.138 (4.57x) | 0.132 (4.36x) |
| records | 0.065 | 0.980 (15.00x) | 0.406 (6.22x) | 0.437 (6.68x) | 0.511 (7.82x) | 0.373 (5.70x) |
| regexredux | 0.115 | 4.786 (41.79x) | 3.099 (27.06x) | 1.405 (12.27x) | 2.228 (19.46x) | 1.185 (10.35x) |
| revcomp | 0.146 | 3.365 (23.06x) | 1.340 (9.18x) | 0.779 (5.34x) | 1.522 (10.43x) | 0.768 (5.26x) |
| richards | 0.073 | 4.047 (55.34x) | 2.530 (34.60x) | 1.250 (17.09x) | 2.334 (31.91x) | 1.247 (17.05x) |
| scheduler | 0.206 | 7.408 (36.01x) | 6.187 (30.08x) | 4.508 (21.91x) | 9.442 (45.89x) | 2.553 (12.41x) |
| sieve | 0.118 | 2.816 (23.85x) | 1.260 (10.66x) | 0.676 (5.72x) | 0.888 (7.52x) | 0.640 (5.42x) |
| slabtrees | 0.255 | 3.181 (12.45x) | 6.838 (26.77x) | 1.750 (6.85x) | 6.276 (24.57x) | 4.309 (16.87x) |
| spectralnorm | 0.250 | 16.810 (67.15x) | 4.056 (16.20x) | 3.476 (13.88x) | 7.389 (29.52x) | 4.173 (16.67x) |
| strbuild | 0.132 | 0.817 (6.20x) | 0.788 (5.98x) | 0.504 (3.83x) | 0.630 (4.78x) | 0.307 (2.33x) |
| tak | 0.166 | 1.396 (8.39x) | 0.445 (2.67x) | 0.509 (3.06x) | 0.617 (3.71x) | 0.610 (3.67x) |
| wordcount | 0.006 | 0.618 (101.28x) | 0.534 (87.52x) | 0.229 (37.49x) | 0.438 (71.78x) | 0.213 (34.93x) |
| **geometric mean** | **1.00x** | **19.67x** | **11.43x** | **7.67x** | **11.41x** | **7.49x** |

## 2026-10-12 — the same apps with no memory manager on any backend

Nim `--mm:none -d:useMalloc`, D with the collector off, Odin as before: every
backend frees exactly where the ownership rules drop (`benches/mm_cost.sh`,
`--release`, best of 3, peak RSS). The previous entry's figures are in
brackets.

| app | Nim | Odin | D |
|---|---|---|---|
| matching_engine | 19 ms, 6 MB (ARC: 217 ms, 21 MB) | 10 ms, 2 MB (16 ms, 2 MB) | 60 ms, 6 MB (GC: 60 ms, 3 MB) |
| world_server | 87 ms, 8 MB (ARC: 326 ms, 78 MB) | 67 ms, 10 MB (109 ms, 9 MB) | 328 ms, 10 MB (GC: 4 807 ms, 18 MB) |

Read:
- **Taking the memory manager out made Nim 4-11x faster and 3-10x leaner on
  both apps.** ARC was copying where the rules move and counting where they
  drop; printing the rules' own moves and drops does neither.
- **D lost its collector and kept its memory**: `world_server` 4.8 s -> 0.33 s
  at 10 MB, where "collector off" without the drops was 0.64 s at 715 MB.
- Odin is still the fastest, now by a smaller margin (its time also fell:
  the same rules, fewer copies after the loop-variable and append fixes).

## 2026-10-11 — what memory management costs, per backend

The two bench apps (`benches/apps/`), built `--release`, best of 3, with each
backend's memory management on and, where it can be, off. Odin has no "off":
its drops are written into the program by the ownership rules
(`compiler/ownership_write.nim`), which became Odin's only path on this date.

| app | Nim ARC | Nim `--mm:none` | Odin (rules' drops) | D GC | D GC disabled |
|---|---|---|---|---|---|
| matching_engine | 217 ms, 21 MB | killed at 13 GB | **16 ms, 2 MB** | 60 ms, 3 MB | 60 ms, 3 MB |
| world_server | 326 ms, 78 MB | killed at 13.6 GB | **109 ms, 9 MB** | 4 807 ms, 18 MB | 642 ms, 715 MB |

Read:
- **Nim `--mm:none` is not an option as it stands.** Nothing frees, and both
  apps ran out of memory. It only becomes one if the Nim tree takes the
  rules' drops too, as Odin's does.
- **D's collector is most of `world_server`'s time.** With the collector off
  it runs 7.5x faster, at 40x the memory. D with the rules' drops written in
  (`@nogc`, a drop as a free) would aim at both halves. That is the case for
  unifying D onto Odin's path.
- **Odin, with the rules' explicit drops, is the fastest and leanest of the
  three on both apps.** (Nim ARC also copies where the rules would move; the
  gap is not investigated here.)

Re-run with `bash benches/mm_cost.sh` (needs nim, odin and dmd on PATH); the
peak is VmHWM sampled every 5 ms.

## 2026-09-20 — bake-off against the published designs

Tuck's mailbox is not a special problem, so the alternatives were built and
measured rather than argued about: Vyukov's bounded MPSC, CAF's stack-swap
mailbox, the arm-and-recheck wake protocol, adaptive spinning. Pinned
threads (actor on cpu0, senders on cpu1+), 32-byte envelope, medians of 7.

### Axis 1 — the mailbox, saturated, 2 senders

| design | median M/s | note |
|---|---|---|
| two buffers + spinlock (shipped) | 2.70–3.10 | |
| ...+ cache-line padding | 3.08–3.15 | **taken** — free 10% |
| Vyukov bounded lock-free MPSC | 3.37–3.66 | **+25%**, tightest spread |

The lock-free queue wins and wins CONSISTENTLY (no lock, so no convoy: its
min, 3.18, beats the spinlock's median). Not taken yet only because it wants
a power-of-two capacity, which would quietly reshape what `[queue: N]`
means. It fits behind the existing `messages` iterator without touching
codegen, so it stays a runtime-only decision.

### Axis 2 — the spin, and why fixed budgets cannot win

A fixed budget is two bets on two workloads. Real runtime, 8 light actors,
200us send gap:

| spin | CPU | wall |
|---|---|---|
| fixed 2000 | 2.19–2.30 cores | 67–70 ms |
| adaptive | 0.79–0.84 cores | 99–106 ms |

and saturated, adaptive costs 8–11% against fixed. Adaptive was taken: a
runtime that cannot know the workload should not burn 2.3 cores on actors
with nothing to do.

### Axis 3 — the wake, which paid for the spin's latency

Adaptive parks more often, so the wake path started to matter. It was
O(actors) behind a global lock, because `tuckNotifySend()` took no argument
and had to signal every actor to reach one. Naming the actor at the send
site:

| 8 light actors | CPU | wall |
|---|---|---|
| fixed spin + broadcast wake (before) | 2.19–2.30 cores | 67–70 ms |
| adaptive + broadcast | 0.78–0.82 cores | 99–106 ms |
| **adaptive + targeted** | **0.37–0.39 cores** | **67–68 ms** |

Same latency as the start, **6x less CPU**. The two changes only work
together: adaptive alone trades latency for CPU, targeted alone does
nothing much, and both together take the CPU without paying the latency.

### `--actors:single` — what the mode is worth

The first mode the flag actually selects. A real Tuck program (an actor
summing 500,000 sends, `[queue: 1048576]` so nothing is dropped, then a
`waitUntil`), `--release`, one sender:

| | wall |
|---|---|
| `--actors:thread` | 77–121 ms |
| `--actors:single` | **23–26 ms** |

**3-5x**, and the reason is that every cost thread-per-actor pays is absent
rather than cheap: `strace -c` counts ONE `clone3` in thread mode and **zero**
in single mode, and the mailbox lock is compiled out entirely
(`tuck_rt.MailboxNeedsLock`), so a send is an array write and an index bump
with no atomic anywhere.

Stated honestly, part of the gap is batching: main runs to completion before
the scheduler gets the thread back, so the actor drains all 500k in one pass
with no interleaving forced on it. That is not a measurement artefact — it is
what cooperative scheduling buys, and the reason the mode suits I/O-bound and
event-driven programs. What it cannot do is use a second core.

### `--actors:batch` — and what testing caught

Same program as above (500,000 sends, then a `waitUntil`), `--release`:

| | wall |
|---|---|
| `--actors:thread` | 95–178 ms |
| `--actors:single` | 26–32 ms |
| **`--actors:batch --batch-count:64`** | **22–30 ms** |

Batch matches single mode's throughput while keeping every actor on its own
OS thread, which is the combination neither of the other two offers. Per
message it costs an array write and a counter bump; the lock, and the wake
behind it, are paid once per batch.

TWO CUTS HUNG BEFORE THIS ONE, both on capacity, and the reason is worth
keeping because it is not the obvious one.

Staging began as a PRIVATE ring per (thread, actor). Fixed at 4 batches,
`[queue: 1048576]` bought a sender only `4 * 64 = 256` messages before it
started dropping, so the benchmark's predicate could never come true.
Scaling the ring from `Cap` and capping it at 64 batches moved the cliff to
4096 messages — and it still hung, for the same reason.

The binding constraint is not how many threads there are. That set is small
and known at compile time: main, plus one per actor. It is WHERE private
storage lives — staging is a threadvar, so its depth is paid out of every
thread's TLS and therefore has to be bounded by a constant rather than by
`[queue: N]`.

So the batches live in ONE pool per actor instead, sized `Cap div
batch-count`, and a sender BORROWS one. `[queue: N]` means what it says,
nothing comes out of TLS, and the storage is smaller than thread mode's
`2 * Cap`. Borrowing and returning cost one lock acquire per BATCH — which
is why the mode still lands at parity with single mode, where there are no
locks at all.

### Savina ports — the modes measured on somebody else's benchmark

`benches/savina/` ports two benchmarks from Imam & Sarkar's actor suite
(AGERE! 2014), the one everybody compares Akka and friends against. Same
program, `--release`:

| | PP (40k round trips) | THR (ring of 6, 60k hops) |
|---|---|---|
| `--actors:single` | **11 ms** | **10 ms** |
| `--actors:thread` | 49-87 ms | 796-823 ms |
| `--actors:batch` | 1050 ms | 2450 ms |
| `--actors:pool`, 4 workers (2026-12-31) | **12 ms** | **10 ms** |

**80x** between single and thread on the ring. Pool (#222) closes it: a send
from inside a turn queues the woken actor to run next on the same core, so a
one-message chain never crosses one, and pool runs within ~5 ms of single
while the other cores stay free for work that can use them. Both are chains of
one-message-at-a-time handoffs, so every hop in thread mode is a cross-thread
wake — a futex round trip, microseconds — against a coroutine switch in
nanoseconds. Every benchmark in this file until now was fan-IN under load,
where thread mode looks fine; these are the shape it is worst at, and they
are the shape a lot of real actor code has.

Batch is worst on both, exactly as its contract says: with one message in
flight a batch never fills, so every message waits for a flush point. Kept as
the honest lower bound on what batching costs when the workload is latency
rather than throughput.

Ported faithfully except for ring size — see benches/savina/README.md for
what Tuck cannot express (dynamic actor creation rules out roughly a third of
the suite).

### Measured, not taken

- **Signal only on the empty -> non-empty edge.** No measurable difference:
  once the spin absorbs the lulls, parks fall to 1–9 per million messages
  either way, so there is nothing left for the protocol to save.
- **CAF's stack-swap mailbox.** Producers push a LIFO with one exchange, the
  consumer takes the whole stack in one exchange and reverses it privately.
  Elegant, and the closest published design to the swap mailbox here, but it
  is node-based: it wants either allocation or a node pool with its own
  recycling, and the freestanding targets have no heap.

| compiler front-end | lex+parse+check | ~23k lines/sec |

## 2026-09-13 — what the TRANSPILER costs: Tuck-emitted vs hand-written Nim

Every other bench here measures the runtime. This one measures the gap between
what Tuck emits and what a programmer would have written by hand for the same
job, in the same language, with the same flags — "am I paying for the
abstraction?", asked directly. `bash benches/transpile/run.sh`.

Three kernels, 40–60 M iterations each, `--release` against `-d:release`. Each
pair returns its accumulator as the exit code, so a divergence in the answer
shows up before any timing is believed.

| Kernel | What it isolates | Tuck | hand-written Nim |
|---|---|---|---|
| payload call | `{a: i, b: acc} mix` vs `mix(i, acc)` | 0.183 s | 0.183 s |
| record pass | a 6-field record crossing a call | 0.159 s | 0.159 s |
| sum dispatch | `match` over a 3-variant sum | 0.078 s | 0.077 s |

**No measurable overhead on any of them**, and the reason is visible in the
emitted code rather than inferred from the clock:

- The payload is **exploded at compile time**. `{a: i, b: acc} mix` emits
  `tuck_mix(tuck_i, tuck_acc)` — a plain two-argument call. There is no struct
  to build, so the one calling convention costs nothing against the ordinary
  one.
- A record parameter emits `proc tuck_score*(r: tuck_Reading): int` — the same
  signature the hand-written version has. The value guarantee is in the
  checker (TK-TY15), so codegen has nothing to add.

### The dispatch design pays, against the alternative it replaces

The row above compares Tuck's interface lowering against the *same shape*
hand-written. The question worth asking is what that shape buys over the one a
Nim programmer would reach for — inheritance and `method`:

| dispatch, same answer (exit 62) | time |
|---|---|
| Tuck tagged variant | 0.078 s |
| hand-written tagged variant | 0.077 s |
| Nim `method` + `ref object` | 2.24 s |

**29x.** Stated carefully: that figure is two costs together, not one. The
`ref` design allocates per iteration AND dispatches through a vtable, and a
programmer choosing `method` gets both — which is the point, since the
comparison is between designs a person would actually write. It is not a claim
that vtable dispatch alone costs 29x.

This is the measurement behind `docs/interfaces.md`'s "no function table, no
thunks, no pointers — and the optimizer can see through the whole thing".
Previously that was a description of the emitted code; now it has a number.

### Found while measuring

`--release` REJECTS a function over the size budget (`TK-CX02`), rather than
reporting it — the dispatch kernel had to be split and then built with
`--max-fn-lines:20`. Spec §6.3's "ruling: hard error" is therefore implemented
for release builds, which `ROADMAP.md` listed under Missing. Corrected there.

## D runtime joins — 2026-08-29

Third backend on the same vendored minicoro. Same bench, same N=10000 K=100,
`-O -release -inline`. The spawn figure is the one that matters for the
portability claim: it is dominated by minicoro's stack allocation, so all
three agreeing at ~0.18–0.19 M/sec is evidence the shared engine really is
doing the work rather than each backend having its own.

| Bench | Metric | Nim | Odin | D |
|---|---|---|---|---|
| async scale | coroutine spawn | 0.18 M/sec | 0.18 M/sec | 0.19 M/sec |
| async scale | context switch | 1.27–1.33 M/sec | 1.94–2.09 M/sec | 3.48–3.55 M/sec |

The switch figure is HIGHER than both, and it is not claimed as a win: the
Nim and Odin rows were measured 2026-07-28 on a different machine state, so
only the D row is same-session. What it does establish is the absence of a
large gap in the wrong direction, which is what a porting bug would look
like. Re-run all three interleaved before treating the ordering as real.

### 2026-09-01 — re-run interleaved, same session: the D switch lead is real

Built and ran all three fresh, back to back, same box, same N=10000 K=100:

| Bench | Metric | Nim | Odin | D |
|---|---|---|---|---|
| async scale | coroutine spawn | 0.19–0.22 M/sec | 0.23–0.24 M/sec | 0.16–0.24 M/sec |
| async scale | context switch | 2.41–2.43 M/sec | 2.87–2.97 M/sec | 3.30–3.54 M/sec |

Spawn agrees within noise (shared minicoro stack alloc, same C on all three —
the portability check this bench exists for). Switch does not: D beats Odin
by ~20%, Nim by ~45%, consistently across three runs each. Found by reading
each scheduler's hot path, not guessing:

- **Nim pays ARC refcounts.** The readyQueue is `Deque[Coroutine]` with
  `Coroutine = ref CoroutineObj` — every `addLast`/`popFirst` bumps a
  refcount. Already identified 2026-07-28 below ("1.55x the cost of a
  pointer deque"); this just reconfirms it under a fresh build.
- **Odin pays a map lookup this workload never needs.** `runNext`'s
  post-resume line is `if !isFinished(coro) && !coro_parked(coro) { queue.push_back(...) }`,
  and `coro_parked` does `gLoop.inited && (rawptr(c) in gLoop.parked)` — a
  hash-map probe on EVERY switch. `tuckAsyncInit` calls `initLoop()`
  unconditionally, so `gLoop.inited` is always true and a pure-`tuckYield`
  program (no I/O, no timers, no `on select`) pays a lookup into a
  permanently empty map on every single context switch. This is real,
  general overhead, not specific to select/await use — every Odin program
  pays it.
- **D pays neither.** The ready queue is a raw malloc'd `Coroutine*` ring
  (no GC, so no refcounting — same reason the ready queue can't be GC
  memory at all: a coroutine's own stack isn't scanned). `tuckYield`
  explicitly re-schedules itself before suspending, so nothing needs to ask
  "was this one parked?" after a resume — unlike Odin's generic `runNext`,
  which has to serve both the plain-yield path and the reactor-parked path
  through one function and uses the map check to tell them apart.

Not a bug on Odin's side — its design trades a small per-switch cost for a
single, uniform requeue path that also handles I/O parking. D's ring buffer
is faster here only because plain yielding and I/O parking are two separate
call sites that each already know which case they're in, so nothing needs
checking after the fact.

### 2026-09-01 — Nim: Deque[ref Coroutine] → manual pointer ring

Applied the same fix to Nim that D and Odin's rings already had: `Coroutine`
was `ref CoroutineObj` (ARC-managed), and the ready queue was
`Deque[Coroutine]` — every `addLast`/`popFirst` genuine incref/decref, the
exact cost already identified 2026-07-28 below ("1.55x the cost of a
pointer deque"), just never acted on until now.

`Coroutine` is now `ptr CoroutineObj`, allocated with `alloc0`/freed with
`dealloc`, matching tuck_coro.d's `Coroutine*` exactly. Safe for the same
reason D's and Odin's raw pointers are: `--mm:arc` is pure deterministic
refcounting, never a tracing/scanning collector, so there is no "GC can't
find this root on an unregistered coroutine stack" hazard the way a
tracing GC has — ARC tracks liveness by explicit inc/dec at assignment
sites, not by scanning, so moving the CONTAINER off the GC heap changes
nothing about how the closure captured in `entryPoint` stays alive. The one
thing manual allocation loses that ARC's `=destroy` gave for free: running
field destructors on free. `dealloc` doesn't do that, so the new
`destroyCoroutine` resets `entryPoint` to nil (decref-ing its closure
environment) before freeing the block — otherwise a captured environment
would leak silently.

`destroyCoroutine` is called explicitly wherever `runNext` observes a
coroutine finished — the ONE case Nim didn't already handle for free via
ARC's automatic destructor, since raw `ptr` values are never automatically
destructed.

Interleaved-adjacent (same session as the Odin fix and D benchmarks above):

| Bench | Metric | Nim (before) | Nim (after) |
|---|---|---|---|
| async scale | coroutine spawn | 0.19–0.22 M/sec | 0.20–0.23 M/sec |
| async scale | context switch | 2.41–2.43 M/sec | 2.59–2.70 M/sec |

~10% faster — real, but smaller than Odin's ~25% gain from removing its
map lookup. Consistent with the queue being only ONE of several costs on
Nim's switch path (closure invocation, other ARC bookkeeping in `resume`/
`coroYield`'s surrounding code) rather than the dominant one, unlike
Odin's map probe which WAS the dominant one. Nim still trails D (~3.3–3.5
M/sec) and the now-fixed Odin (~3.6–3.7 M/sec) — the remaining gap is
somewhere else in the switch path, not chased further this session.

Verified: `./tests/run` full suite green (every actor/task/select example
compiles AND runs under the Nim backend, the suite's default mode). Direct
runs of 26-actor-run (55), 28-async-task (42), 29-task-timeout (2), and
30-async-read (1) all confirmed by hand, not just via the suite.

**This bench earned its keep immediately.** At the default N=10000 the first
D run SEGFAULTED where Nim and Odin are fine. gdb put it in the GC:
appending to the GC-allocated run queue from inside a coroutine triggered a
collection, and D's conservative GC then scanned a minicoro stack it had
never been told about (0xdeaddeaddeaddead frame). The queue is now
hand-managed malloc memory. The smaller tests — two coroutines interleaving
— never allocated enough to trip it.

## Nim vs Odin runtime — 2026-07-28

Both backends drive the SAME vendored minicoro, so this is not a language
shootout: it checks that the Odin port carries the engine's characteristics
across. Interleaved runs, same machine state, `-d:release` / `-o:speed`.

| Bench | Metric | Nim | Odin |
|---|---|---|---|
| async scale | coroutine spawn | 0.18 M/sec | 0.18 M/sec |
| async scale | context switch | 1.27–1.33 M/sec | **1.94–2.09 M/sec** |
| actor throughput | messages drained | ~24.7 M/sec | **~64–106 M/sec** |
| build (23-units) | compile time | 783 ms | **145 ms** |
| build (23-units) | binary size | 64.4 KB | **45.7 KB** |

**Spawn matching to two decimals is the validation.** It is dominated by
minicoro's stack allocation — shared C on both sides — so identical numbers
say the port is faithful. Every other line is where the languages differ.

Context switch is ~55% faster on Odin, consistently across interleaved runs.
The plausible cause is what the port removed rather than anything it added:
no GC write barriers, no ARC, and no stack-walker constraint (tuck_async.nim
must build `--stackTrace:off --lineTrace:off` or Nim's walker corrupts the
switched stack; Odin has no analogue). Not profiled, so treat the *cause* as
a hypothesis and the *number* as measured.

Actor throughput is 3–4x, with one caveat worth stating: the first draft of
the Odin bench notified once per ring-full BATCH while the Nim bench notifies
per message, which reported a flattering 347 M/sec. Matching the workload
(one `tuckNotifySend` per send) brought it to ~64–106 M/sec. The remaining
shape difference is real and unavoidable: Nim's bench mailbox is a growable
`seq[int]`, Odin's is the runtime's fixed-capacity ring — which is what
codegen actually emits for an actor, so the Odin figure reflects the emitted
path while the Nim one reflects a hand-written stand-in.

Odin benches live in `benches/odin_async_scale/` and
`benches/odin_actor_throughput/`; build with `odin build <dir> -o:speed`.

### 2026-07-28 — Nim coroutine wrapper: 13.1 → 23.5 M switches/sec

Reading the GENERATED C found it, after six wrong guesses (ORC vs ARC,
try/finally, exceptions, a 72-byte by-value copy, refcounted deques — each
measured, each worth ~1%). `coroYield`'s five lines compiled to a call to
`eqcopy` plus an `nimErrorFlag()` fetch and a branch after every statement,
twice per switch:

    eqcopy___...(&c_1, activeCoroutine, NIM_FALSE);
    if (NIM_UNLIKELY((*nimErr_))) { goto LA1_; }

Two fixes, isolated by measuring one at a time:

| change | raw switch |
|---|---|
| baseline | 13.1 M/sec |
| `{.raises: [].}` + trap instead of raise | 18.9 M/sec |
| `activeCoroutine` as `ptr` instead of `ref` | **23.5 M/sec** |

The second is what removed the `eqcopy` call — the C is now a plain load.
It is safe because activeCoroutine is a VIEW, never an owner: a running
coroutine is kept alive by `resume`'s own ref parameter and by the
scheduler's readyQueue. Verified under ASan (`--mm:orc -d:useMalloc
-fsanitize=address`): no use-after-free, no leaks.

Full-path async scale moved only 1.32 → 1.49 M/sec, because the scheduler
dominates there — `Deque[Coroutine]` refcounts on every push/pop, measured
at 1.55x the cost of a pointer deque. Actor throughput was unchanged
(~23 M msgs/sec), same reason. Odin still leads on the full path (2.10),
which is consistent with it emitting LLVM IR directly rather than going
through C.

### 2026-07-24 — coroutine stack 256KB → 128KB

First cut: halved the per-coroutine stack 256KB→128KB. 128KB is malloc's mmap
threshold: stacks ≥128KB are mmap'd + lazily faulted, so spawn stays at full
speed AND resident memory drops sharply. Dropping to 64KB was a TRAP — arena
malloc instead of mmap, 4x slower spawn (0.06M/sec) and *higher* committed RSS.

### 2026-07-24 — VMEM allocator + 1MB nominal stacks (superseded 128KB)

arsenal now builds minicoro with `MCO_USE_VMEM_ALLOCATOR` (raw mmap). Stacks
are virtual reservations — only touched pages fault in — so `TuckStackSize`
went to **1MB** at the SAME physical cost as 128KB and the same speed:

- 40k coroutines: **~329MB** peak RSS (1MB nominal each = 40GB *virtual*, ~329MB
  *resident*), spawn 0.24M/sec, switch 1.70M/sec — all unchanged from 128KB.
- Removes the fixed-depth cap: deep user recursion just faults more pages
  instead of overflowing a small stack.

Honest caveat: on Linux, glibc `calloc` of ≥1MB is *already* lazy (mmap + CoW
zero-page), so 1MB was cheap even without the define — measured 165MB at 20k.
The `MCO_USE_VMEM_ALLOCATOR` define makes the lazy behaviour explicit and robust
across libc/sizes/platforms rather than relying on calloc's large-alloc path.

## Notes on what each measures

- **async scale** (`bench_async_scale.nim`): N live coroutines each yielding K
  times, all on one cooperative thread. Spawn is dominated by the 256KB
  minicoro stack alloc per coroutine (~90µs each) — NOT scheduler enqueue (a
  Deque, O(1)). So N live coroutines reserve N*256KB; 10k default ≈ 2.5GB peak.
  Switch throughput is the headline number. CEILING: fat stacks cap how many
  coroutines fit in RAM; a smaller/segmented stack would lift spawn+density.
- **actor throughput** (`bench_actor_throughput.nim`): one actor, N messages
  enqueued + drained through the exact primitives codegen emits
  (mailbox seq, drain proc, tuckStartActor, tuckNotifySend, waitUntil).
  Single-thread, no locks — the fast path.
- **compiler front-end** (`bench_compiler.sh`): N independent type+fn pairs,
  `tuck ch` timed (2nd run, warm msgpack cache). Linear ~23k lines/sec up to
  12k fns tested — no superlinear cliff observed. Codegen not included.

## History

<!-- append a dated row here each time a run shifts the numbers materially -->

## Value semantics vs reference semantics — 2026-08-11

**The question this answers:** Tuck's central bet is that every record is a
VALUE (spec §7.1 Tier 1 — copied, no `ref`, no heap). Does that cost
performance? `benches/bench_value_vs_ref.nim` holds everything constant —
same Nim, same allocator, same flags, same workload — and changes only
`object` to `ref object`.

`-d:release --opt:speed --mm:arc`. Ratio > 1.00 means VALUE semantics is
faster.

| record | shape | value µs | ref µs | ratio | winner |
|---|---|---|---|---|---|
| 16 B | S1 read-param | 38968 | 48258 | 1.24x | value |
| 16 B | S2 build-return | 4251 | 43277 | **10.18x** | value |
| 16 B | S3 iterate | 21979 | 22277 | 1.01x | tie |
| 16 B | S4 copy-assign | 1636 | 14306 | **8.74x** | value |
| 256 B | S1 read-param | 41441 | 47789 | 1.15x | value |
| 256 B | S2 build-return | 20500 | 124048 | **6.05x** | value |
| 256 B | S3 iterate, 1 field of 32 | 101250 | 68420 | **0.68x** | ref |
| 256 B | S3 iterate, all fields | 285686 | 690791 | **2.42x** | value |
| 256 B | S4 copy-assign | 1615 | 14086 | **8.72x** | value |

**Value semantics wins 8 of 9 shapes, and the losses are not where the
folklore says.** The three things worth carrying:

1. **Passing is already free, at any size.** Nim compiles a large non-`var`
   object parameter to a POINTER — verified in the emitted C: `byVal(Big)`
   and `byVar(var Big)` produce byte-identical signatures. Value semantics
   never copies to pass. S1's margin is `ref` paying refcount traffic that
   value semantics does not have.
2. **The copy value semantics is accused of mostly does not happen.** S4 is
   `var b = a` on a 256-byte record and value is 8.7x FASTER — the copy is
   dead and the optimizer deletes it, while `ref` cannot delete an increment
   and a decrement. Construction (S2) is the same story one level up: `ref`
   must call the allocator, value semantics must not.
3. **The one loss is a LAYOUT problem, not a semantics problem.** Reading 1
   field out of 32 across 200k records strides a cache line per element;
   the array-of-pointers happens to pack denser. Neither `ref` nor value
   fixes that — splitting the record or an SoA layout does. It is the
   classic AoS access pattern, and it would cost the same in C.

**Consequence for the language:** value semantics needs no defending on
performance grounds, and needs no copy-elimination machinery to be
competitive. The copy-elision work that motivated this bench
(`-O:chain-inplace`) addresses the builder pattern specifically — a real
528-byte-stack-frame case — but the bench shows that pattern is not where the
cost of value semantics lives, because for the common shapes there is no cost
to remove.

Caveat on target: measured on x86-64 with a large cache. On a Cortex-M with
no cache and no allocator the case is *stronger*, not weaker — `ref` needs a
heap that Tier 1 deliberately does not have.

## Memory stress across backends — 2026-09-25

`bash benches/memory/run.sh [N]` runs six programs, one per heap path the
ownership pass decides, at N and 2N on every backend, release builds. Each
program checks its own answer. **RSS(N) against RSS(2N) is the leak
reading**: the same number twice means nothing accumulates. Time is compared
ACROSS backends; the t(2N)/t(N) ratio should be ~2.

| pattern | path it exercises |
|---|---|
| copy_loop | #77: a copy a binding must make; the old value freed at the overwrite |
| chain | #82: a two-`Seq` record threaded through moved twins; per-slot frees |
| overwrite | a value replaced by one built from it: freed after, not before |
| value_copy | `var t = xs` in a callee must copy; the copy freed at scope exit |
| transfer | a local takes a twin's parameter at its last read: one owner |
| str_temps | `toStr` and a chained `+`: allocating runtime procs, freed |

N=200000 (str_temps runs 10N turns), after this date's fixes:

| pattern | Nim t(N) ms | Odin | D | peak RSS N / 2N (MB), Nim · Odin · D |
|---|---|---|---|---|
| copy_loop | 12 | 97 | 372 | 1.3/1.3 · 1.7/1.7 · 6.8/6.8 |
| chain | 831 | 182 | 502 | 1.4/1.4 · 1.7/1.7 · 6.8/6.8 |
| overwrite | 286 | 215 | 2422 | 1.3/1.3 · 1.7/1.7 · 4.8/4.8 |
| value_copy | 111 | 51 | 169 | 1.3/1.3 · 1.7/1.7 · 6.8/7.0 |
| transfer | 131 | 87 | 699 | 1.3/1.3 · 1.7/1.7 · 3.8/3.8 |
| str_temps | 448 | 467 | 382 | 1.3/1.3 · 1.8/1.8 · 3.8/3.8 |

**Memory: flat on all three, every pattern.** Every time ratio long enough to
read is 1.8–2.4 (Nim's copy_loop finishes too fast to measure one).

**It found a leak on its first run.** str_temps on Odin was 123 MB at N and
244 MB at 2N — two strings a turn (the `s` a concatenation read, and the
unnamed `s + "-"`), valgrind 4,000 blocks definitely lost at 2,000 turns.
Fixed the same day (`lowering_strtemps`, and an allocating call no longer
passes a binding's seal to its operands); now 1.8 MB at both sizes, and
guarded in `known_bugs`.

**Time is NOT similar yet, and the gaps are not investigated.** Recorded as
measured, causes unconfirmed:
- copy_loop: Nim 12 ms against Odin 97 and D 372 — Nim does far less work
  per turn, most likely moving the buffer into `bump` where the other two
  copy it.
- chain: Nim is the slowest, 4.6x Odin.
- overwrite and transfer: D is 8–11x the others; both push element by
  element into a fresh `Seq` each turn.

### With automatic memory management OFF — 2026-09-25

The same six programs with the collectors switched off, beside the backends
as they ship. N=200000; every run capped at 3 GB of address space, and a run
that exhausts it reads OOM.

- `nim-arc` — `--mm:arc`: reference counting with no cycle collector.
- `nim-none` — `--mm:none`: nothing is ever freed.
- `d-nogc` — `--DRT-gcopt=disable:1`: D's collector does not run. (It still
  collects when an allocation would fail, which is why it plateaus at the cap
  instead of dying there.)

| pattern | nim | nim-arc | nim-none | odin | d | d-nogc |
|---|---|---|---|---|---|---|
| copy_loop | 11 ms · 1.3 MB | 13 · 1.3 | OOM | 150 · 1.7 | 365 · 6.8 | 3465 · 3025 |
| chain | 874 · 1.4 | 1004 · 1.4 | OOM | 175 · 1.7 | 532 · 7.0 | 4865 · 3025 |
| overwrite | 283 · 1.3 | 317 · 1.3 | 1794 · 2059, OOM at 2N | 232 · 1.7 | 2433 · 4.8 | 3305 · 1574, OOM at 2N |
| value_copy | 103 · 1.3 | 134 · 1.3 | 1848 · 2347, OOM at 2N | 82 · 1.7 | 185 · 6.8 | 1906 · 2350 |
| transfer | 158 · 1.3 | 125 · 1.3 | 436 · 468 | 90 · 1.7 | 736 · 3.8 | 1016 · 388 |
| str_temps | 377 · 1.3 | 432 · 1.3 | 424 · 271 | 500 · 1.8 | 351 · 3.8 | 402 · 65 |

(time at N · peak RSS at N. At 2N every surviving no-free run doubled its
RSS: transfer 468 → 933 MB on nim-none, 388 → 773 on d-nogc.)

What it says:

- **Not freeing is not faster; it is usually far slower.** Every heap-heavy
  pattern slows down without frees: nim-none's overwrite is 6x Nim's, d-nogc's
  copy_loop and chain are 9–10x D's. A fresh page has to be faulted in where a
  freed block would have been reused, so the memory work these programs do is
  cheaper done than skipped.
- **ORC's cycle collector costs nothing here.** `nim` and `nim-arc` are within
  noise of each other on all six; these programs build no cycles.
- **Odin's static frees hold their own.** With nothing at run time but the
  `delete`s the ownership pass decided, Odin is the fastest of the three on
  chain, overwrite, value_copy and transfer, and holds 1.7 MB on all six.

### Under valgrind, collectors off — 2026-09-25

`bash benches/memory/valgrind.sh [N]` runs the same six programs under
memcheck (N=2000), each backend in the configuration memcheck can see through:
Nim with `-d:useMalloc` (ORC, and `--mm:none`), Odin as it ships, D with
collection disabled. INVALID counts reads/writes of memory the program does
not own and bad frees — a wrong program; "all errs" adds uninitialised-value
reports.

| pattern | nim invalid · lost | nim-none lost (never freed) | odin invalid · lost | d-nogc invalid |
|---|---|---|---|---|
| copy_loop | 0 · 0 | 49.3 MB | 0 · 0 | 0 |
| chain | 0 · 0 | 147.8 MB | 0 · 0 | 0 |
| overwrite | 0 · 0 | 12.6 MB | 0 · 0 | 0 |
| value_copy | 0 · 0 | 16.4 MB | 0 · 0 | 0 |
| transfer | 0 · 0 | 4.4 MB | 0 · 0 | 0 |
| str_temps | 0 · 0 | 1.5 MB | 0 · 0 | 0 |

- **No invalid access and no bad free on any backend, any pattern.** Nim's
  ORC build is spotless outright (0 errors of any kind).
- **Odin frees every block it allocates** — mallocs equal frees on all six.
  Its "all errs" column (1,023 on copy_loop, 510,255 on overwrite) is Odin's
  own allocator: a plain Odin `append` loop with no Tuck in it reports the
  same "conditional jump depends on uninitialised value" inside
  `runtime::heap_allocator_proc` on every growth.
- **D** reports ~90 uninitialised-value errors per program, constant across
  N — runtime start-up. Its heap is the GC's own pools, so memcheck cannot
  count D's leaks.
- **nim-none's "lost" is the whole allocation volume** — what a memory
  manager, or the ownership pass, has to give back: 148 MB for 2,000 turns of
  the threading chain.

**It found two leaks on its first run, both fixed the same day.** Odin lost
exactly one block on copy_loop, overwrite and transfer — the value a local
ENDS with:
- an OVERWRITTEN local (step 5 frees each old value at the overwrite; the
  last one belonged to no rule) — now also freed at scope exit;
- a local THREADED through a moved twin (`a = {xs: a} drop`: the twin frees
  each old value; the last was never freed, since a moved argument counted as
  gone for good) — step 5b frees it at scope exit.
One buffer a scope — a fn with either shape, called 200,000 times, peaked at
107 MB on Odin before and 1.8 MB after (`known_bugs`).

## Container copying — 2026-09-11

`bash benches/containers/run.sh [N]` builds each pattern at N and 2N on all
three backends. **The RATIO is the reading**, not the seconds: ~2 is linear,
~4 is a copy per iteration. Absolute times are machine-specific and the
patterns are deliberately small so the suite stays quick.

Value semantics makes every container verb return a new container, so the
naive emission copies on each call. Three mechanisms remove the copies where
nothing can observe them: an append assigned back to itself becomes a native
append, a threaded-container fn gets a MOVED twin (Odin, D), and `sink` says
the same thing to Nim.

At N=8000, every pattern is linear on every backend except one:

| pattern | what it exercises | Nim | Odin | D |
|---|---|---|---|---|
| seq_push | `xs = {items: xs, ...} push` | linear | linear | linear |
| rec_thread | record-wrapped container, plain call | linear | linear | linear |
| chain_form | the `..` builder spelling | linear | linear | linear |
| generic_box | `Box[T]` — a GENERIC container | linear | linear | linear |
| two_fields | record with two Seq fields | linear | linear | linear |
| seq_setat | element writes through a record | linear | linear | linear |
| read_only | container in, scalar out | linear | linear | linear |
| str_concat | building a string by `+` | linear | **3.0x** | linear |
| str_builder | alloc.string's Builder | linear | linear | linear |

**str_concat on Odin stays quadratic on purpose.** `str` is outside the twin:
the wrapper's copy helper is Seq-shaped, and emitting it for a string
parameter gave "Cannot assign 'rt.tuckSeqCopy(title)' of type '[dynamic]T' to
'string'". The answer is a BUILDER, not a wider twin — `alloc.string` holds
its pieces in a `Seq[str]` (already linear) and joins once, and the
str_builder row is that, measured. Widening the mechanism to cover strings
would have bought the same thing and cost a new copy helper.

Three of these lines were found BY this bench rather than by reasoning:
`chain_form` was quadratic on Odin and D because the chain emitter writes its
own assignment and never reached the twin routing, and `generic_box` was
quadratic on NIM because its `sink` predicate had not learned that a generic
application owns whatever its declared body owns. Both are fixed above; the
row that remains is the honest one.

**Re-measured 2026-10-04: it had rotted, three ways, unseen.** The bench is
timed by hand and nothing ran it for three weeks. At N=8000, before the
fixes:
- `seq_setat` and `read_only` built on no backend: each wrote a call in a
  payload, which TK-PA13 refused after they were written. They bind first now.
- `generic_box` segfaulted on Odin. A generic record's Seq field was
  invisible to the escape analysis (`seqFieldNames`), so `return {items: xs}
  Box` deleted `xs` on the way out.
- `rec_thread`, `two_fields`, `generic_box` and `str_builder` were
  quadratic on Nim (3.5–4.1). No parameter read through a field was `sink`
  any more. The SSA mirror stamps a final read on the path (`b.items`), and
  `sink` read only the root stamp the pass before it also made.

After the fixes, at N=20000 vs 40000, every pattern is linear or below the
timer on every backend again, except the one above: `str_concat` on Odin,
3.8, on purpose. `tests/suites/containers_bench.nim` now holds the bench to
this table without timing it. It generates the patterns with this
directory's `gen.sh`, requires each to check, and requires the `sink` in each
threading fn's Nim signature, plus its absence from `read_only`'s reader.

## R6: what checking a send's result costs — 2026-09-28

The ruling (R6, #7): block a sender at a full mailbox if that adds no
overhead, otherwise keep dropping and let the sender check the result. The
overhead in question is on the FAST path — a send into a mailbox with room.
Today every send site is `discard enqueue(mb, msg)`; a blocking send is
`if not enqueue(mb, msg): <wait>`, the bool `enqueue` already computes plus a
branch into a cold, non-inlined wait path.

Measured on those two lines alone: one emitted Nim program, 1,000,000 sends
from `main` into an actor whose mailbox holds 1,100,000 (so it never fills and
the branch is never taken), `--release`, the variant built from the same
emitted file with only the send line changed. Interleaved runs, 4 cores.

| mode | runs | `discard` median | branch median | ratio | IQR, discard / branch |
|---|---|---|---|---|---|
| `--actors:single` | 15 | 36.3 ms | 36.5 ms | 1.003 | — |
| `--actors:thread` | 41 | 122.5 ms | 127.9 ms | 1.044 | 81–172 / 94–146 ms |

Single mode: no difference. Thread mode: the two distributions overlap
entirely (the branch variant's fastest run, 36 ms, beats the baseline's, 50
ms); the spread is the OS scheduling the actor thread, not the branch. The
fast-path check costs nothing measurable.

When the mailbox DOES fill, the two are not comparable: dropping finishes
sooner because it does less work. The cost of blocking is semantic — a
sender that waits on a mailbox nothing will drain waits forever (an actor
sending to itself; two actors whose full mailboxes wait on each other) —
and is a design question, not a measurement.

## Trees — 2026-09-29

`bash benches/trees/run.sh [DEPTH] [ROUNDS]` builds a balanced `Expr` tree to
depth D and evaluates it ROUNDS times, at D and D+1, on all three backends.
The question was the owner's: should `lowering_recursive`, which boxes every
recursive edge in a one-element `Seq`, become a slab — one node array per
tree, children as indices — if that is faster?

**The representation, alone** (`benches/trees/repr.nim`, hand-written Nim,
`-d:release --mm:orc`, 10 rounds, ms):

| depth 20 (2.1M nodes) | build | eval ×10 | copy + eval ×10 |
|---|---|---|---|
| boxed edges | **81** | 173 | 1424 |
| one node array per tree | 791 | 170 | **152** |

(Depth 18: 27 / 24 / 277 against 117 / 24 / 39 — the same shape.)

**Not a clear win, so not switched.** A node array copies ~9x faster (one
array copy instead of an allocation per node) and reads the same, but BUILDS
4–10x slower: `Expr.Add {left: l, right: r}` over two independent subtrees
has to merge two arrays (the smaller appended into the larger, so any shape
is O(n log n), never O(n²)). Which one wins turns on whether a program builds
trees or copies them. What would win at all three is a node array SHARED by
every tree of a type, with nodes never changed in place (so a copy is the
root index): build is one append, copy is O(1), eval unchanged. It needs its
nodes reclaimed — reference counts, or an arena's lifetime — which is the
open freeing question of the `slab` keyword itself (ROADMAP item 9).

**What the bench found instead: two Nim emission bugs, one catastrophic.**
Tuck-emitted code, `--release`, seconds, depth 14 → 15:

| variant | Nim before | Nim after | Odin | D |
|---|---|---|---|---|
| boxed | 0.143 → 0.287 | **0.009 → 0.014** | 0.012 → 0.028 | 0.013 → 0.027 |
| slab_merge | 17.8 → 87.3 | **0.019 → 0.043** | 0.033 → 0.084 | 0.042 → 0.067 |
| slab_thread | 20.0 → 97.3 | 1.88 → 11.7 | segfault (A38) | 0.85 → 3.80 |

(2026-10-04: A38 fixed — `slab_thread` runs on Odin now: depth 12 → 13,
0.266 → 0.860 s, ratio 3.2, against Nim 4.0 and D 3.9 at the same depths.
Still a copy per step on all three; the threading cost below is unchanged.)

1. **`sink` on a parameter the fn only READS.** `paramIsMovable` marked a
   parameter `sink` whenever the body had a final read of it, never asking
   whether that read keeps it. A caller then COPIES a still-live argument
   into a `sink` parameter — so `eval(ns, n.left) + eval(ns, n.right)` copied
   the whole node array on every call. It now follows the final read that
   KEEPS the value (bound, stored, returned, sent, or handed to a parameter
   that keeps it — the least fixed point over the module's fns;
   `codegen_common.keptAt`). Leaving `sink` off only ever gives up a move.
2. **`tuckAt` returned the element BY VALUE.** A boxed edge is read as
   `tuckAt(e.left, 0)`, and the element is the whole subtree, so a walk
   copied every subtree it passed through. `tuckAt` now returns `lent T` (a
   borrow); a caller that keeps the element still gets its own copy.

Each fix alone moves boxed almost nothing (0.248 → 0.222 s without `sink`,
0.251 s with `lent`), because each copy hides the other; together, 0.011 s.
`benches/containers/run.sh` reads the same before and after, so no move the
container verbs rest on was lost. It does NOT read what "Container copying"
recorded on 2026-09-11, and the difference predates this change: at N=8000,
five patterns now scale 3–5x per doubling on Nim (`rec_thread`, `chain_form`,
`generic_box`, `two_fields`, `str_builder`), `seq_setat` and `read_only`
build on no backend, and `generic_box` does not build on Odin. A regression
to bisect; the bench is not in any gate, which is how it went unseen.

`slab_thread` stays quadratic on Nim and D for a third reason, the
container-threaded-through-a-record shape: `{ns: l.nodes, ..} build` passes
`l.nodes` on while `l.slot` is still read, so the field cannot be moved out
and is copied. On Odin the same shape is a double free (A38).

**2026-10-04, re-measured; that reason was half right.** On Nim the copy was
not `l.nodes`, which Nim moves (its last-read analysis follows paths). It was
the record built on every return, `{nodes: out, slot: out.len - 1}`. Nim
evaluates an object constructor's fields as written, and `out.len` follows
`nodes: out`, so that read is not the last one and the whole array was
copied. `lowering_field_order` (Nim only) now evaluates a field that takes a
container after the fields that read it again, when those cannot change
anything. Depth 14 → 15, `--release`:

| variant | Nim | Odin | D |
|---|---|---|---|
| slab_thread | **0.010 → 0.016** | 4.11 → 18.2 | 0.88 → 6.04 |

Odin and D copy at `var out = r.nodes` instead. Their copy decision
(`lowering_seqcopy`) copies every field read, because a local's field taken
without a copy has to be withdrawn from the local's own frees, or Odin frees
it twice.

**Tried 2026-10-04 and shelved, with what it taught.** The take itself is
easy to decide. The SSA graph (lowered stage) shows `r.nodes` at its final
read, with `r` bound from a call, a construction or a literal. Nothing may
be read out of the field afterwards: `r.nodes.len` is filed under its own
place, and the graph does not count it as a read of `r.nodes`. Taking it
removed the copy, and `slab_thread` turned linear. Withdrawing the slot
from `r`'s frees is the hard part.
- Marking it ESCAPED (never freed) is per name, not per path. A take in
  one branch leaked `r.nodes` on the other; a tracked run proved it.
- The sound form is a RESET: `r.nodes = []` written into the tree right
  after the take, with `r`'s ordinary free kept on every path. On the taken
  path it frees an empty array; elsewhere, the real one. The lowered SSA
  graph is cached and fingerprinted, so the insertion must drop that
  cache entry.

Turning `TUCK_TRACK` on for real (`dd3211e`) first showed this bench's `main`
leaking the tree it built: its binding copied a result the wrapper had
already made private. That is fixed (MISSING-FEATURES §E), so a tracked
`slab_thread` now reports nothing on Odin.

### Slab storage: doubling vs chunks — 2026-09-29

`benches/trees/storage.nim`: one node array SHARED by every tree (so a
construction is one append, no merge), grown to 2^(D+1)-1 nodes, then walked
as a tree ×10 and read once in a scrambled order. `-d:release --mm:orc`, ms.

| 8.4M nodes | build | worst append | peak RSS | walk ×10 | scattered |
|---|---|---|---|---|---|
| Seq, doubling, Nim's allocator | 2870 | 1178 | 373 MB | 856 | 156 |
| Seq, doubling, `-d:useMalloc` | 370 | 0.23 | 130 MB | 784 | 134 |
| chunks of 4096 cells | ~120 | 0.3 | 130–138 MB | 709–890 | 189 |

(2.1M nodes: the same shape — chunks 25 ms to build against 272 / 44.)

- **Contiguous growth is only as good as the allocator's realloc.** glibc
  remaps a large block's pages (`mremap`) instead of copying them, which is
  why doubling looks free under `-d:useMalloc`; Nim's allocator copies, and
  one append at 8.4M nodes stalled 1.2 s with a 2.7x memory peak. Neither
  Odin's nor D's allocator was measured here, and a target without virtual
  memory has no remap to fall back on.
- **Chunks give the same answer everywhere:** no copy on growth, no pause,
  the lowest peak, and cells that never move — so a cell's ADDRESS is stable,
  which an extern (DMA, `Pool.addr`) needs and contiguous growth cannot give.
- **What chunks cost:** one extra dependent load per access. A tree walk
  sits inside the run-to-run noise; a read with no locality at all is
  ~20–40% slower. A chunk-by-chunk loop pays nothing.

**Two levels (ruled 2026-09-29, slab proposal Q8).** `storage.nim dir2`: a
FIXED top of 64 directory pages, each 1024 chunk pointers, each chunk 4096
cells — 256M cells before anything is copied, every allocation one of two
fixed sizes, made when first needed. 8.4M nodes, three runs each:

| | build | worst append | walk ×10 | scattered |
|---|---|---|---|---|
| one level, `-d:release` | 105–264 | 0.07–0.56 | 789–821 | 149–172 |
| two levels, `-d:release` | 102–107 | **0.03–0.05** | 1081–1175 | 142–191 |
| one level, `-d:danger` | 106–197 | 0.06–0.16 | 840–884 | — |
| two levels, `-d:danger` | 114–127 | 0.06–0.14 | **805–822** | — |

The two levels' 40% on the walk under `-d:release` is BOUNDS CHECKS on the
two fixed arrays, not the extra load: with them off it is as fast or faster.
Those indices are in range by construction (a shift and a mask of an index
the slab has already checked against its length), so the runtime's accessor
skips them and the second level costs nothing measurable.

## Emit time against the number of types (#23), 2026-10-19

`tuck c` wall clock over `n` trivial types (`type Tn: an: int`), best of one run,
no host compiler. Measured at `n` doubling, so a quadratic curve reads as ~4x a step.

| n | nim before | odin before | d before | nim after | odin after | d after |
|---|---|---|---|---|---|---|
| 1000 | 0.21s | 0.29s | 0.19s | 0.12s | 0.10s | 0.09s |
| 2000 | 0.48s | 0.92s | 0.53s | 0.20s | 0.18s | 0.17s |
| 4000 | 1.57s | 2.17s | 1.50s | 0.44s | 0.40s | 0.39s |
| 16000 | — | — | — | 2.06s | 2.08s | 2.22s |

The cause was not in the emitters: `decl_index.buildDeclIndex`, the cache that
exists to avoid scanning the declaration list, scanned it twice per type itself
(`hasInvariants`, `saturatingType` each call `findDecl`), so building the index
was quadratic on every backend. It now reads the answers off the declaration
it is already visiting. Odin's `genRecordType` also built a throwaway context
per type, and a context holds its module by value, so each one copied every
declaration; it is now built only for a type that has an invariant.

## Benchmarks Game (2026-10-27)

`benches/game/run.sh`: the Benchmarks Game programs in idiomatic Tuck, NOT
tuned; every speed-up goes into the compiler (`benches/game/README.md`).
Best of 3, release builds, against `gcc -O2` of the same algorithm.

**Release builds, before anything else.** n-body at 5M steps:

| | C | Nim | Odin | D |
|---|---|---|---|---|
| first build | 0.53 s | 4.80 s (9x) | 0.59 s | 18.76 s (35x) |
| Nim `-flto`, D `-inline` | | 0.80 s | | 12.86 s |
| D `tuckAt` returns `ref T` | | | | 1.25 s |

Two causes, both every program's. Nim emits one C file per module, so with no
link-time optimisation nothing in tuck_rt (`tuckAt`, its bounds check, `sqrt`)
could inline into a loop: `--release` now passes `-flto`. dmd inlines nothing
across modules without `-inline`, and D's `tuckAt` returned the element BY
VALUE, so every `xs[i].field` read copied the whole element (Nim's returns
`lent T`); it returns `ref T` now.

**Baseline after those two** (seconds, and the ratio to C):

| program | C | Nim | Odin | D |
|---|---|---|---|---|
| binary-trees 16 | 0.373 | 1.648 (4.4x) | 5.154 (13.8x) | 6.191 (16.5x) |
| fannkuch-redux 10 | 0.251 | 1.999 (7.9x) | 2.711 (10.8x) | 5.297 (21.1x) |
| n-body 5M | 0.471 | 0.742 (1.5x) | 0.508 (1.0x) | 1.034 (2.1x) |
| spectral-norm 2000 | 0.230 | 0.631 (2.7x) | 0.279 (1.2x) | 0.482 (2.0x) |

Gaps the programs hit, to fix in the language rather than work around: no
exponent float literals (`4.84e+00` lexes as `4.84` then a call of `e`), and
no fixed-precision float format (each program carries a `fixed9`).

**fannkuch-redux: a copy per flip, and calls the C compiler would not inline.**

| fannkuch 10 | Nim | Odin | D |
|---|---|---|---|
| baseline | 1.999 (7.9x) | 2.711 (10.8x) | 5.297 (21.1x) |
| reads lifted ahead of a sink | 1.427 (5.7x) | 1.143 (4.6x) | 1.208 (4.8x) |
| inline accessors, block copy | 0.854 (3.5x) | 1.145 (4.7x) | 1.094 (4.5x) |

`p = {p: p, k: p[0]} flipped` copied the whole Seq every flip: `p[0]` is read
after the argument `p` (rule E, left to right), so the sink was not p's final
use. The ownership pass now binds such a read, a plain value with no effect,
to a temporary ahead of the statement, and the sink moves
(`ownership_write.liftReadsBeforeSink`). Every `x = f(x, x.field)` gets it.

Then the profile: 40% of the Nim run was calls to `tuckAt`/`tuckSetAt` that
did not inline even under LTO, because the bounds check built its error
message in line. The message moved to a cold `{.noinline.}` proc and the
accessors are `{.inline.}`. And `tuckCopy` of a Seq of plain values is one
`copyMem` rather than Nim's element-by-element `genericAssign`.

**Next.** binary-trees: a recursive edge is a one-element `[dynamic]`, and
Odin's drop and copy walk every value through runtime type info, re-walking
the element TYPE (`tuckHasHeap`) for every element.

**binary-trees, the slab way** (`benches/game/slabtrees`). A tree that is a
structure of cells, not a value, lives in a slab in Tuck: `slab Nodes = Node`,
linked by `NodesRef?`, freed per cell, as the C reference does.

| binary-trees 16 | Nim | Odin | D |
|---|---|---|---|
| recursive sum type (`binarytrees`) | 3.4x | 10.5x | 12.7x |
| slab of nodes (`slabtrees`) | 2.4x | 3.7x | 2.9x |

Both stay: the slab is how fast a Tuck tree is; the sum type is what a VALUE
tree costs, whose one-element Seq per edge is #205.

**mandelbrot** (`benches/game/mandelbrot`, 8000, prints the count inside rather
than a PBM bitmap): C 3.48s, Nim 1.0x, Odin 1.0x, D 2.5x. The emitted D is the
same loop as the C one (`foreach` over a range, scalar doubles, no calls
left); the gap is dmd's floating-point codegen, which is #208's ldc2 question.

**fasta** (`benches/game/fasta`, 2.5M): C 0.34s, Nim 1.5x, Odin 1.4x, D 3.6x. Output is
byte-identical to C on all three. Each line is a fresh `Seq[u8]` pushed one
byte at a time, then `fromBytes`; D's share is the GC-allocated line per 60
letters (#208), and the push-then-convert shape is what #210 (reserve) targets.

**k-nucleotide** (`benches/game/knucleotide`, 1M letters; the sequence comes from
fasta's generator instead of stdin; k-mers are 2-bit codes in `Table[int, int]`):
C 0.22s, Nim 3.1x, Odin 2.2x, D 2.8x, output identical.

Two things came out of it, both in the compiler or stdlib, neither in the program:
- `alloc/map`'s Table scanned every entry (#204). It is now an open-addressing
  index over dense, insertion-ordered entries, on a `hashKey[T]` primitive (a str
  by FNV-1a, an integer/bool/enum by a splitmix64 finalizer), identical on every
  backend.
- The first Odin and D run took 38s and 27s at 20000 letters against 0.2s on
  Nim: `table = {t: table, ..} set` copied the whole table, because the pass that
  picks the moved twin found a callee with `m.findFn(name)`, which sees only the
  current module (A102, the third pass to learn only some spellings after A100
  and A101). It asks `calleeDecl` now.

**reverse-complement** (`benches/game/revcomp`, 20M letters, generated; prints the
complemented, reversed sequence in lines of 60): C 0.16s, Nim 4.5x, Odin 2.7x,
D 16.8x, output identical. Linear on every backend (D: 0.97s at 8M, 2.6s at
20M). The program is three loops that each push one byte per iteration (build,
complement, split into lines), so the cost is the per-element push: on D it is a
druntime `~=` call plus a pointer compare per byte (`tuckPush`). Both #210
(reserve when the length is known: here `n`, `dna.len` and `Width`) and a
cheaper D push are aimed at it; neither is done yet.

**pidigits** (`benches/game/pidigits`, 3000 digits; a base-10^9 limb bignum of our
own, `bignat.tuck`, because the stdlib has none and the C reference could not use
GMP here either - there is no gmp.h on the machine, so C runs the same limb
algorithm): C 1.19s, Nim 3.6x, Odin 1.6x, D 15.5x, digits identical. Every
operation builds a fresh Seq limb by limb with `push`, so D's gap is again the
per-element `~=` call (reverse-complement shows the same 15-17x). The Tuck
program is the unbounded spigot as written in the game; its accumulator goes
negative after a digit, which is why `bignat` has a signed `Big` beside the
natural numbers.

**regex-redux** (`benches/game/regexredux`, 400000 letters, generated; counts nine
variant patterns and makes five substitutions through std.regex; C reference is
glibc's POSIX `regexec`): C 0.13s, Nim 25.9x, Odin 34x, D 71x. Counts and lengths
are identical on all three. Callgrind on Nim: 45% is `genericAssign`, memcpy and
malloc/free. The VM's loop does `let ins = re.prog[pc]` and `let t =
threads[sp]` on every step; each binding is a DEEP COPY of a record that owns a
Seq (`Inst.ranges`, `Thread.caps`), plus a `defer` that frees it. The binding is
only ever read. Filed as a performance idea: a `let` of an element that is only
read should borrow, not copy.

## Benchmarks Game, after the view-binding and counted-fill passes (2026-10-28)

All eleven programs, output identical to C on every backend. The machine was ~1.5x
slower than during the first round (C binary-trees 0.40s against 0.25s), so compare
ratios, not seconds; an A/B of the compiler before and after (binary-trees, Nim:
1.67s and 1.65s, same minute) shows the compiler did not slow it.

| program | Nim | Odin | D |
|---|---|---|---|
| n-body | 1.6x | 1.2x | 2.3x |
| spectral-norm | 2.3x | 1.2x | 2.0x |
| mandelbrot | 0.9x | 1.0x | 1.8x |
| fannkuch-redux | 2.9x | 4.3x | 4.0x |
| binary-trees, sum type | 4.0x | 12.0x | 14.6x |
| binary-trees, slab | 1.9x | 4.7x | 2.4x |
| fasta | 1.1x | 1.4x | 1.6x |
| k-nucleotide | 2.9x | 2.7x | 3.4x |
| reverse-complement | 2.6x | 2.2x | 6.4x |
| pidigits | 2.4x | 1.4x | 9.8x |
| regex-redux | 11.1x | 19.3x | 51.4x |

Two compiler changes did it, neither touching a program (one program, reverse-
complement, now spells two counting loops as ranges):

- **A `let` that only reads is a view (#213).** `let ins = prog[pc]` no longer deep-
  copies a record that owns a Seq and frees the copy. regex-redux Nim 25.9x -> 11.1x,
  Odin 34x -> 19.3x, D 71x -> 51.4x; callgrind on Nim 558M -> 255M instructions.
- **A counted loop that pushes reserves once (#210).** reverse-complement Nim 4.5x ->
  2.6x, D 16.8x -> 6.4x; fasta D 3.6x -> 1.6x; pidigits D 15.5x -> 9.8x. Nim's
  `tuckPush` is inline for the common case, and growing is out of line.

What is left, by size: regex-redux (the engine allocates a captures Seq per thread),
the sum-type binary-trees (#205, #206), pidigits and reverse-complement on D (pushes
in loops that are not counted `for` ranges), fannkuch (#207).

## Odin: derived drops and exact Seq literals (2026-11-01)

Wall-clock ratios in this file move with the machine (C binary-trees took 0.40s in one
round and 0.27s in the next, on the same box), so this entry is in callgrind
instructions, which do not. binary-trees 10, sum-type tree, Odin:

| step | instructions |
|---|---|
| before | 247.8M |
| Seq literal as one exact allocation (`rt.tuckSeqFrom`) | 224.8M (-9%) |
| + `S_drop` derived from the sum type, replacing the type-info walk | 161.8M (-35%) |
| + non-zeroed allocation (the elements are written at once) | 129.7M (-48%) |
| + drop iterates by reference | 119.5M (-52%) |

Wall-clock, same minute: ~12x C before, ~8.5-10x after. What is left is allocation
(malloc, free, the allocator proc: ~60%): each node still holds two one-element Seqs.
A heap box for a recursive edge (#205) would cut the per-edge header; the slab
version of the same tree stays the fast one (4.3x here).

D has the same tree at 15-19x. It already derives a typed `tuckFree` per type; its cost
is the collector's allocation path itself (a lock, a block-info lookup and an atomic
per `GC.malloc`/`GC.free`), so the lever there is the allocator, not the drop.

Found on the way, by the test written for it: iterating a Seq of unions BY VALUE
in Odin (`for el in xs`) reads past the element (valgrind: invalid read, 8 bytes
after the block). The generated drop iterates by reference (`for &el in xs`).

## Found by profiling the generated code (2026-11-01)

Every change below came from `valgrind --tool=callgrind` on the emitted program (a
`nim` wrapper adding `--debugger:native` for line-level data on Nim; `odin build -debug`
on Odin), not from reading code and guessing. Counts are instructions at the sizes
shown, which do not move with the machine.

| program (size) | backend | before | after | what the profile found |
|---|---|---|---|---|
| fannkuch 8 | Nim | 49.7M | 24.0M | 789k calls to `nimCopyMem` (14%) to move one word; `tuckAt` left a call by gcc despite `{.inline.}` |
| fannkuch 8 | Odin | 75.3M | 24.1M | `tuckSetAt` ran the reflective `tuckDrop` on every replaced element: 42% on a Seq of ints; `tuckSeqCopy` was a resize and a zero-fill |
| k-nucleotide 20000 | Odin | 81.5M | 59.0M | the same walk, for a struct of ints; now answered once per type |
| pidigits 300 | D | 703M | 146.6M | the loops bounded by `a.len` were not being reserved (the commonest bound was refused by the pass) |
| reverse-complement 20000 | D | 8.39M | 3.99M | the counted-fill pass and range loops |
| pidigits 300 | Odin | 170.2M | 162.0M | `append` inside a reserved loop |

One thing profiling ruled out: fannkuch is NOT bound by bounds checks. Removing them
entirely made the Nim count go UP (49.7M -> 60.1M); on Odin, `-no-bounds-check
-disable-assert` moved the time by 3%. #207 (drop provable bounds checks) would not
have helped this program.

Wall-clock after all of it, same run (C in seconds):

| program | Nim | Odin | D |
|---|---|---|---|
| n-body | 2.3x | 1.1x | 2.2x |
| spectral-norm | 2.1x | 1.2x | 2.1x |
| mandelbrot | 0.9x | 0.9x | 1.9x |
| fannkuch-redux | 1.4x | 1.4x | 3.9x |
| binary-trees, sum type | 4.5x | 8.5x | 16.1x |
| binary-trees, slab | 2.7x | 4.4x | 3.4x |
| fasta | 1.0x | 1.1x | 1.5x |
| k-nucleotide | 2.8x | 1.4x | 2.8x |
| reverse-complement | 2.0x | 2.0x | 2.7x |
| pidigits | 1.8x | 1.0x | 1.6x |
| regex-redux | 7.2x | 16.7x | 62.7x |

(n-body and spectral-norm read worse on Nim than the earlier round only because C
ran faster this time; their instruction counts did not change.)

## D: a size-class arena for Seq blocks (callgrind instructions)

Every D Seq block was allocated and freed through the collector (~340 and ~250
instructions). `tuck_arena.d` serves blocks up to 4 KB from mmap'd size-class
segments (no headers; class from address; spinlock per class); list literals go
through `rt.tuckSeqOf`, copies/pushes/reserves through the arena.

| program | before | after |
|---|---|---|
| binary-trees (sum type) 10 | 297M | 92.6M |
| regex-redux 6000 | 662.6M | 384.7M |
| fannkuch 8 | 67.4M | 67.8M (no change) |

Follow-up: Seq `.dup` copies also go through the arena (`rt.tuckDupSeq`):
fannkuch 8: 67.8M -> 33.7M (C: 10.7M); regex-redux 6000: 385M -> 167M
(from 662M); binary-trees 10: 92.6M (C: 28.9M).

Arena lock with acquire/release instead of seq-cst: fannkuch 8 32.4M, binary-trees 10 83.3M.

Per-thread free lists in the arena (no lock on the hot path): fannkuch 8 30.9M, binary-trees 10 73.6M (from 297M), regex-redux 6000 136M (from 662M).

## Odin: the same arena as the allocator (callgrind instructions)

`tuck_arena.odin` wraps the heap allocator: blocks up to 4 KB from mmap size-class segments with thread-local free lists; the rest, and over-aligned requests, go to the heap. binary-trees 10: 119.5M -> 75.5M; fannkuch 8: 24.1M -> 19.8M. Output equal to C on all four programs checked.

## Wave 2 (19 new programs) — first measurements, wall seconds (C / Nim / Odin / D)

Worst ratios found: D levenshtein 22x and lcs 29x (pushes into blocks past the arena's 4 KB, then the collector's `~=`), Nim matmul 6.7x, Odin/D ackermann 4-5x, D fib 3.4x, D hashmap 3.5x. Fixed in this pass: the D arena now serves blocks to 1 MB (levenshtein/lcs 1.1s -> 0.3s); Nim's second bounds check inside tuckAt/tuckSetAt removed (matmul 15.3M -> 10.8M instructions); Nim `queens` did not build (an empty list argument lifted to an untyped temp) — fixed.

strbuild (`s = s + n.toStr + ","` in a loop): Nim was quadratic (2M appends > 13 min); the chain is now regrouped as `s + (a + b)` so it appends in place: Nim 0.23s, Odin 0.43s, D 0.98s.

D strings through the arena (tuckCat, tuckStrAppend, str copy): wordcount 80.0M -> 43.9M instr (0.58s -> 0.36s); strbuild 0.98s -> 0.52s. Remaining wordcount cost is the stdlib Table and toStr. Wave-2 table (C / Nim / Odin / D, wall s): wordcount 0.008 / 11.5x / 24.3x / 72.3x before this change (C uses a counter array, so not like-for-like); floatloop 0.277 / 0.9x / 1.0x / 2.8x; queens 0.025 / 1.5x / 1.4x / 1.4x.

## Nim: a small-block allocator over glibc (release builds)

`compiler/tuck_malloc.c`, linked by tuck_mem.nim in release builds on Linux: size-class segments, no headers, per-thread free lists; big blocks and aligned requests go to glibc. Wall seconds before -> after: wordcount 0.122 -> 0.080, binary-trees 1.18 -> 0.87, slabtrees 0.94 -> 0.73; k-nucleotide and regex-redux within noise.

Nim release: -U_FORTIFY_SOURCE (memcpy was compiled to __memcpy_chk, 8% of regex-redux): regex-redux 0.705 -> 0.652 s, binary-trees 0.87 -> 0.76 s.

Odin: a derived `_drop` for records that own storage (like payload sums), instead of the reflective walk: regex-redux 6000: 206M -> 171M instructions.

## Full table, ranked worst-first (taken before the Nim allocator, FORTIFY and Odin record-drop changes above)

Worst ratios to C (Nim / Odin / D): wordcount 15 / 25 / 49 (C is a counter array, not like-for-like), regex-redux 6 / 13 / 13, lcs 3.8 / 2.6 / 6.3, levenshtein 3.5 / 2.9 / 6.1, ackermann 1.4 / 4.8 / 5.7, slabtrees 3.4 / 5.6 / 3.6, binary-trees 3.3 / 4.7 / 4.4, strbuild 1.0 / 2.2 / 3.8, n-body 1.6 / 1.3 / 3.7, matmul 3.5 / 1.1 / 2.2, records 2.8 / 2.4 / 3.4, k-nucleotide 3.2 / 1.5 / 3.4, fib 1.2 / 1.3 / 3.4. Everything else is within 2.5x; collatz, divisors, gcdsum, life and tak match or beat C.

```
program                 C              Nim             Odin                D
ackermann           0.152     0.222 (1.4x)     0.742 (4.8x)     0.873 (5.7x)
binarytrees         0.355     1.184 (3.3x)     1.674 (4.7x)     1.571 (4.4x)
collatz             0.536     0.669 (1.2x)      0.351 (.6x)     0.645 (1.2x)
divisors           11.230    11.259 (1.0x)      7.967 (.7x)     11.167 (.9x)
fannkuch            0.248     0.362 (1.4x)     0.307 (1.2x)     0.408 (1.6x)
fasta               0.446     0.450 (1.0x)     0.484 (1.0x)     0.629 (1.4x)
fib                 0.085     0.108 (1.2x)     0.114 (1.3x)     0.290 (3.4x)
floatloop           0.310      0.295 (.9x)      0.282 (.9x)     0.788 (2.5x)
gcdsum              1.556     1.588 (1.0x)      1.345 (.8x)     1.565 (1.0x)
hashmap             0.121     0.280 (2.3x)     0.251 (2.0x)     0.403 (3.3x)
heapsort            0.165     0.333 (2.0x)     0.234 (1.4x)     0.257 (1.5x)
knucleotide         0.216     0.692 (3.2x)     0.326 (1.5x)     0.752 (3.4x)
lcs                 0.042     0.161 (3.8x)     0.112 (2.6x)     0.265 (6.3x)
levenshtein         0.049     0.172 (3.5x)     0.146 (2.9x)     0.301 (6.1x)
life                0.062     0.062 (1.0x)      0.028 (.4x)     0.090 (1.4x)
mandelbrot          6.506      6.407 (.9x)      6.229 (.9x)    12.307 (1.8x)
matmul              0.067     0.236 (3.5x)     0.079 (1.1x)     0.151 (2.2x)
nbody               0.318     0.520 (1.6x)     0.432 (1.3x)     1.200 (3.7x)
pidigits            1.375     2.458 (1.7x)      1.359 (.9x)     1.776 (1.2x)
qsort               0.098     0.138 (1.4x)     0.124 (1.2x)     0.166 (1.6x)
queens              0.027     0.042 (1.5x)     0.033 (1.2x)     0.036 (1.3x)
records             0.053     0.153 (2.8x)     0.128 (2.4x)     0.182 (3.4x)
regexredux          0.116     0.726 (6.2x)    1.546 (13.3x)    1.517 (13.0x)
revcomp             0.140     0.298 (2.1x)     0.264 (1.8x)     0.324 (2.3x)
sieve               0.236     0.338 (1.4x)     0.313 (1.3x)     0.361 (1.5x)
slabtrees           0.274     0.937 (3.4x)     1.545 (5.6x)     0.996 (3.6x)
spectralnorm        0.243     0.632 (2.6x)     0.283 (1.1x)     0.372 (1.5x)
strbuild            0.132     0.142 (1.0x)     0.295 (2.2x)     0.512 (3.8x)
tak                 0.163     0.215 (1.3x)     0.180 (1.1x)     0.176 (1.0x)
wordcount           0.008    0.122 (15.2x)    0.199 (24.8x)    0.393 (49.1x)
```

Nim release: --overflowChecks:off. The spec leaves int/i64 unchecked (ruling 2026-08-25) and narrow integers trap through the compiler's own overflowPlan, so Nim's native checks only cost time: matmul 0.236 -> 0.105 s (3.5x -> 1.6x C), permute 0.789 -> 0.678 s.

## Wave 3 (after Are-We-Fast-Yet and kostya/benchmarks), wall seconds (C / Nim / Odin / D)

```
program                 C              Nim             Odin                D
brainfuck           0.020     0.042 (2.1x)     0.034 (1.7x)     0.040 (2.0x)
jsonparse           0.143     0.179 (1.2x)     0.466 (3.2x)     0.613 (4.2x)
scheduler           0.263     1.753 (6.6x)     0.296 (1.1x)    2.883 (10.9x)
permute             0.172     0.789 (4.5x)     0.192 (1.1x)     0.479 (2.7x)
```

scheduler (a sum-type task passed through a tasks Seq, 100M steps) is the one real outlier: 6.6x on Nim and 10.9x on D, 1.1x on Odin. Instructions per step are only 3-4x C's; the wall-clock gap is a dependency chain through memory (each step's result addresses the next step's task, passing through 40-byte Step/Task copies). Odin keeps them in registers. Nim and D would need scalar replacement of those aggregates; not done. permute is bounds checks (17% of instructions) plus Nim's overflow checks (now off).

## Wave 4: Richards and Havlak, and what they found

richards (full Are-We-Fast-Yet port; 2322 queued / 928 held verified) and havlak (loop recognition) were 88-116x C and "did not finish" when first written. Both pointed at copies the compiler made and the author never asked for:

- `return {w: v, next: v.n}`, `v = f(v, v.n)` and `let a = f(v, v.n); v = a.w`: a value handed on whole beside a read of itself was deep-copied (the read ran after the move, so the sink was not the final use). The read is now bound ahead and the sink moves; a first dry pass runs before parameter consumption is memoised, so `f(w, w.n)` makes `w` an owned parameter. Richards: 0 deep copies (was 5 per step).
- `x.f = {items: x.f, value: v} push` copied the whole Seq per push (only plain names appended in place). Havlak, 150k edges in a record: over a minute -> 0.15 s.

Measured after both (wall s, C / Nim / Odin / D):

```
program                 C              Nim             Odin                D
richards            0.077    1.759 (22.8x)    0.841 (10.9x)    2.220 (28.8x)
havlak              0.058     0.125 (2.1x)     0.127 (2.1x)     0.195 (3.3x)
scheduler           0.181     1.637 (9.0x)     0.282 (1.5x)    2.633 (14.5x)
permute             0.178     1.008 (5.6x)     0.180 (1.0x)     0.557 (3.1x)
matmul              0.057     0.110 (1.9x)     0.076 (1.3x)     0.163 (2.8x)
jsonparse           0.150     0.156 (1.0x)     0.607 (4.0x)     0.468 (3.1x)
binarytrees         0.427     0.786 (1.8x)     1.730 (4.0x)     1.518 (3.5x)
wordcount           0.007    0.090 (12.8x)    0.192 (27.4x)    0.420 (60.0x)
```

Richards is still 11-29x. Its `World` is a 12-field record handed through ~6 calls a step; each hop moves ~300 bytes with memcpy, where C passes a pointer. Next lead: a consumed parameter that comes back in the result (`w = f(w)`) could be passed by reference and mutated in place; the existing moved-twin machinery (twin_calls) is the place to start. scheduler (9x Nim, 14.5x D) is the same shape with small sum types. std/bits gained popCount, leadingZeros, trailingZeros, rotate*, byteSwap and int forms in this round.

## Toolchains: clang for Nim release builds, LDC for D (wall s, same emitted code)

| | gcc / dmd | clang / LDC |
|---|---|---|
| scheduler, Nim | 1.61 | 0.26 |
| scheduler, D | 2.73 | 0.17 |
| richards, Nim | 1.62 | 0.51 |
| richards, D | 2.62 | 0.98 |
| nbody, D | 1.20 | 0.33 |
| binary-trees, D | 1.47 | 0.66 |

clang is the default for `--release` Nim when installed (TUCK_CC=gcc keeps gcc); it is slower than gcc on recursion-heavy code (ackermann 5.6x C vs 1.4x, fib 2.3x vs 1.2x). ldmd2 is preferred over dmd for D (TUCK_DC names one). Odin `-microarch:native`: richards 0.83 -> 0.63 s, permute 0.24 -> 0.18 s; gcc `-march=native` helps richards (1.6 -> 0.78 s) and nothing else; strict-aliasing and IPA flags helped nothing.

## What an in-place scheduler would win (experiment, not a benchmark)

`benches/game/richards/inplace.tuck` is Richards with the scheduler in an `object` whose members change `self`, which is what passing a consumed parameter that comes back in the result by reference would generate. Same answer (232200928 per run), 2000 iterations, best of 3:

| | value-style | in-place | gain | vs C (0.068 s) |
|---|---|---|---|---|
| Nim, clang | 0.504 | 0.268 | 1.9x | 7.4x -> 3.9x |
| Odin | 0.799 | 0.128 | 6.2x | 11.7x -> 1.9x |
| D, LDC | 0.797 | 0.131 | 6.1x | 11.7x -> 1.9x |

## `-d:danger` instead of `-d:release` (Nim): no gain

Measured on matmul, heapsort, life, permute, qsort, levenshtein, sieve and
richards (clang, release flags otherwise identical). After repeating the noisy
ones five times each, every difference was within run-to-run noise. Overflow
checks are already off in release, and the hot bounds checks are Tuck's own
`tuckAt`/`tuckSetAt` (removed by the bounds-guard pass), which the flag does not
touch. Not adopted; it would only disable Nim's range/nil/assert checks in the
runtime. A Tuck-level `--unchecked` would be the way to drop checks everywhere.

## Benchmarks Game with the C99 backend beside the others (2026-12-25)

`benches/game/run.sh`, best of three, `--release` (Nim by clang, D by LDC, C99
by the default C compiler), each against hand-written C under `gcc -O2`.

```
program                 C              Nim             Odin                D         Tuck --c
ackermann           0.244     1.403 (5.7x)     1.326 (5.4x)     1.106 (4.5x)     1.116 (4.5x)
binarytrees         0.376     0.809 (2.1x)     1.512 (4.0x)     0.585 (1.5x)     0.951 (2.5x)
brainfuck           0.023     0.044 (1.9x)     0.027 (1.1x)     0.037 (1.6x)     0.030 (1.3x)
collatz             0.674     0.938 (1.3x)      0.617 (.9x)     0.858 (1.2x)     0.710 (1.0x)
divisors           12.713      9.846 (.7x)      8.773 (.6x)      8.272 (.6x)      8.778 (.6x)
fannkuch            0.296     0.556 (1.8x)     0.359 (1.2x)     0.343 (1.1x)     0.396 (1.3x)
fasta               0.501     0.525 (1.0x)     0.523 (1.0x)     0.543 (1.0x)      0.472 (.9x)
fib                 0.103     0.309 (3.0x)     0.283 (2.7x)     0.258 (2.5x)     0.318 (3.0x)
floatloop           0.319      0.316 (.9x)      0.294 (.9x)     0.366 (1.1x)     0.320 (1.0x)
gcdsum              1.816      1.451 (.7x)      1.435 (.7x)      1.410 (.7x)      1.444 (.7x)
hashmap             0.131     0.265 (2.0x)     0.161 (1.2x)     0.232 (1.7x)     0.160 (1.2x)
havlak              0.036     0.088 (2.4x)     0.075 (2.0x)     0.093 (2.5x)     0.058 (1.6x)
heapsort            0.202     0.456 (2.2x)     0.207 (1.0x)     0.218 (1.0x)     0.206 (1.0x)
jsonparse           0.112     0.149 (1.3x)     0.454 (4.0x)     0.233 (2.0x)     0.331 (2.9x)
knucleotide         0.195     0.354 (1.8x)     0.313 (1.6x)     0.463 (2.3x)     0.287 (1.4x)
lcs                 0.045     0.109 (2.4x)     0.090 (2.0x)     0.089 (1.9x)     0.060 (1.3x)
levenshtein         0.044     0.124 (2.8x)     0.121 (2.7x)     0.115 (2.6x)     0.118 (2.6x)
life                0.071     0.105 (1.4x)      0.069 (.9x)     0.080 (1.1x)     0.080 (1.1x)
mandelbrot          5.016     5.182 (1.0x)     5.431 (1.0x)     5.434 (1.0x)     5.644 (1.1x)
matmul              0.063     0.169 (2.6x)     0.089 (1.4x)     0.083 (1.3x)     0.096 (1.5x)
nbody               0.320     0.419 (1.3x)     0.442 (1.3x)      0.304 (.9x)     0.399 (1.2x)
permute             0.212     0.657 (3.0x)     0.348 (1.6x)     0.295 (1.3x)     0.248 (1.1x)
pidigits            1.400      1.139 (.8x)      1.210 (.8x)      0.913 (.6x)      0.946 (.6x)
qsort               0.121     0.164 (1.3x)     0.121 (1.0x)     0.124 (1.0x)      0.112 (.9x)
queens              0.030     0.038 (1.2x)     0.049 (1.6x)     0.037 (1.2x)     0.041 (1.3x)
records             0.037     0.119 (3.2x)     0.097 (2.6x)     0.070 (1.8x)     0.086 (2.3x)
regexredux          0.125     0.322 (2.5x)     0.563 (4.5x)     0.332 (2.6x)     0.395 (3.1x)
revcomp             0.158     0.255 (1.6x)     0.254 (1.6x)     0.186 (1.1x)     0.165 (1.0x)
richards            0.091     0.269 (2.9x)     0.117 (1.2x)     0.151 (1.6x)     0.168 (1.8x)
scheduler           0.247     0.855 (3.4x)     0.465 (1.8x)     0.859 (3.4x)     0.805 (3.2x)
sieve               0.135     0.192 (1.4x)     0.181 (1.3x)     0.175 (1.2x)     0.169 (1.2x)
slabtrees           0.287     0.483 (1.6x)     0.400 (1.3x)     0.396 (1.3x)     0.300 (1.0x)
spectralnorm        0.263     0.598 (2.2x)     0.320 (1.2x)     0.313 (1.1x)     0.355 (1.3x)
strbuild            0.124      0.106 (.8x)     0.192 (1.5x)     0.136 (1.0x)      0.115 (.9x)
tak                 0.173     0.338 (1.9x)     0.178 (1.0x)     0.218 (1.2x)     0.215 (1.2x)
wordcount           0.008    0.099 (12.3x)    0.148 (18.5x)     0.067 (8.3x)    0.094 (11.7x)
```

- **A loop that pushes to a Seq it also indexes** (`row[j - 1]`, the rolling rows
  of `lcs` and `levenshtein`) reserves its room once, and one guard before the
  loop answers for its reads: the Seq grows as fast as the index. `lcs` on Odin
  0.263 -> 0.090 s, on D 0.162 -> 0.089 s; `levenshtein` on D 0.199 -> 0.115 s.
- **Odin's slab** worked out its chunk size in a loop at every access, which LLVM
  did not fold. `slabtrees` on Odin 1.834 -> 0.400 s.
- `ackermann`, `fib`: most of the distance is clang against gcc on the same C
  file (`ackermann.c` 1.27 s by clang, 0.27 s by gcc). `wordcount.c` counts in
  an array of 1000 numbers where the Tuck program hashes text.
- What leads the rest on Odin is the number of small blocks (`binarytrees`,
  `jsonparse`, `regexredux`: 28-41% in the block allocator).
- **A recursive edge is a pointer on C and Odin (#205)**, where it was a list of
  one (24 and 40 bytes). `binarytrees` after it, 97 -> 33 MB on Odin and
  65 -> 33 MB on C:

```
binarytrees         0.257     0.655 (2.5x)     0.823 (3.2x)     0.475 (1.8x)     0.705 (2.7x)
```
- **C puts a sum's tag after its payload.** Built field by field and passed on 16
  bytes at a time, a tag in front made the first load wait for two stores.
  `scheduler` on C 0.753 -> 0.196 s (hand-written C 0.29 s) by clang; gcc
  gains little (1.15 -> 1.00 s). D (LDC) gained nothing from the same order,
  and Nim lays its own objects out.

## Odin's arena called directly, and Nim without the error flag (2026-12-25)

CPU seconds, `--release`, before and after; the outputs are the same.

**Odin.** `append`, `delete` and `make` reached the arena through two calls and a
switch per block, and `make` zeroed what was about to be overwritten. The runtime
now calls the arena itself: `jsonparse` 0.332 -> 0.240, `regexredux` 0.562 -> 0.386.

**Nim.** With `--exceptions:goto` a caller reads an error flag after every call
that may raise, and an index or a `+` counted, though a Tuck program error always
ends the program. The stops now go through a C fn, which Nim takes never to raise,
and are marked `noreturn` for the C compiler; every build has `--panics:on`,
which says the same of Nim's own defects. The checks themselves all stay.

```
                    before     after
scheduler            0.863     0.402
richards             0.259     0.117
permute              0.416     0.196
spectralnorm         0.458     0.271
matmul               0.115     0.045
life                 0.078     0.027
heapsort             0.305     0.188
ackermann            1.485     1.031
fib                  0.226     0.235
```

## The element a loop pushed last (2026-12-25)

`levenshtein` was 2.7 times C on all four backends with no bounds check left. The
overflow checks were not it: handwritten C with the same checks takes 0.035-0.040
under clang, against 0.035 without. The cost was one read, `cur[j - 1]`, of what the
turn before had stored: each turn waited for that store. `fill_last` keeps the
element in a local where the text shows that the index is the last one.

```
                    C      Nim             Odin            D               Tuck --c
levenshtein before  0.037  0.099 (2.6x)    0.104 (2.8x)    0.102 (2.7x)    0.100 (2.7x)
levenshtein after   0.038  0.063 (1.6x)    0.058 (1.5x)    0.078 (2.0x)    0.058 (1.5x)
```

## Lists of records (2026-12-25)

`records` builds a new list of a million 24-byte records eight times; the C it is
compared with writes over one array, so part of the gap is the program's own.

- **Nim, 0.166 -> 0.129 s.** `tuckPush` passed the element's address to its slow
  path, so each record was written to the stack in 8-byte pieces and read back in
  16-byte ones, which waits for the writes. The slow path now only makes room.
  And `for x in xs` uses the runtime's iterator: Nim's own asks after every turn
  whether the list changed length, which the ownership rules rule out.
- **Odin, 0.132 -> 0.115 s.** `tuckReserve` went through `calloc`; it now takes a
  block that is not zeroed, as a push does.

Not done: keeping freed blocks (`M_TRIM_THRESHOLD`) halves the page faults and
saves 0.013-0.018 s here, and would keep memory a program has finished with.

## Sum types through a call (2026-12-25)

`scheduler` passes a sum type to one fn and stores what comes back.

- **D, 0.79 -> 0.21 s.** Every emitted fn is public to D, so LDC cannot see that
  one is called from a single place and leaves the call. A release build now
  links with `-flto=full` (LDC, where gold is installed; about a second more to
  build). It also helps `hashmap` 0.32 -> 0.17, `knucleotide` 0.42 -> 0.29,
  `regexredux` 0.29 -> 0.22 and `levenshtein` 0.052 -> 0.044.
- **Nim, 0.39 -> 0.245 s.** A variant smaller than the largest left the rest of
  the value unset; clang joined the arms' different stores into one with a
  computed address, which keeps the value on the stack. `tuckSum` clears a small
  sum first, and the clearing itself is optimised away.

- **Odin, 0.365 -> 0.245 s.** `xs[i] = v` drops the element it replaces, and for
  a struct or a union the runtime can only ask while running whether there is
  anything to drop. The compiler knows: it emits `tuckPutAt`, a plain store, for
  an element that provably owns nothing.

Tried on Nim, and no help: a wider tag (so there is no padding to copy),
`.noinit.` results, arms without their `if true:`, and forcing the fn inline,
which doubled the time.

## Comparing records that own storage (2026-12-25, #206)

Ten million pairs of `==` on a record of an int, two texts and a list: Odin
took 0.54 s where Nim took 0.087, D 0.041 and `--c` 0.058, because
`rt.tuckEqual` walks Odin's type information. A record that owns storage now
gets `R_eq` beside its `R_drop`, and `odinEq` picks the comparison from the type
for fields, Seqs and edges. The same loop now takes 0.007 s, most of which is
the optimiser seeing that the answer never changes; read it as "no longer the
slow one", not as a rate.

Copying such a record was measured too (`rt.tuckCopy`, also a walk): 0.135 s for
three million, the same as `--c`'s 0.136, so it stays.

## Build time: only the library a program uses (2026-12-25, #303)

Two costs, both paid for code that never runs. A build gave the backend every fn
of every imported library module, tests included; it now takes the ones the
program names (`library_reach`), 771 lines of Nim for `havlak` in place of 4,837.
And a program that reads its command line brought in the OS half of the Nim
runtime (files, processes), because `argCount` and `argAt` lived there.

Best of 5, whole `tuck b`, `--stdlib:stdlib-project`, with a `tuck` built without
`-d:release` (an optimised one takes 0.2 s of `havlak`, this one 0.6):

| | before | after |
|---|---|---|
| havlak, Nim | 2.42 s | 1.25 s |
| havlak, Odin | 1.95 s | 1.24 s |
| havlak, D | 1.66 s | 1.10 s |
| `trim` and `printLine`, Nim | 0.60 s | 0.56 s |

**Tried and rejected: Nim's incremental mode (`--ic:on`).** Now that a build
reads less, it loses on every program of more than a few lines. Rebuild after an
edit, best of 4 or more:

| | normal | `--ic:on` |
|---|---|---|
| `return 3` | 0.38 s | 0.31 s |
| matching_engine | 0.47 s | 0.52 s |
| world_server | 0.52 s | 0.71 s |
| havlak | 1.89 s | 2.44 s |
| 1,500 small fns | 5.6 s | 7.1 s |

A first build takes 3 to 11 s with it, against 0.5 to 6.3.

## Benchmarks Game re-measured after PR #425 (2027-01-01)

`benches/game/run.sh`, same setup as 2026-12-25 (best of three, `--release`,
hand-written C under `gcc -O2`). Since then: main's tasks spread over the
pool, an Odin edge skips the allocator interface (#206), D's edge is one
pointer (#205), and one drop plan per type (#427).

```
program                 C              Nim             Odin                D         Tuck --c
ackermann           0.188     1.059 (5.6x)     1.030 (5.4x)     1.036 (5.5x)     1.027 (5.4x)
binarytrees         0.233     0.602 (2.5x)     0.525 (2.2x)     0.417 (1.7x)     0.639 (2.7x)
brainfuck           0.020     0.024 (1.2x)     0.024 (1.2x)     0.022 (1.1x)     0.021 (1.0x)
collatz             0.555     0.614 (1.1x)     0.683 (1.2x)     0.616 (1.1x)     0.596 (1.0x)
divisors           12.421      7.592 (.6x)      7.600 (.6x)      7.627 (.6x)      7.724 (.6x)
fannkuch            0.261     0.309 (1.1x)     0.286 (1.0x)     0.272 (1.0x)     0.333 (1.2x)
fasta               0.477      0.422 (.8x)     0.480 (1.0x)      0.437 (.9x)      0.397 (.8x)
fib                 0.076     0.237 (3.1x)     0.213 (2.8x)     0.262 (3.4x)     0.206 (2.7x)
floatloop           0.292      0.289 (.9x)      0.290 (.9x)      0.289 (.9x)      0.288 (.9x)
gcdsum              1.735      1.407 (.8x)      1.388 (.8x)      1.388 (.8x)      1.380 (.7x)
hashmap             0.078     0.118 (1.5x)     0.094 (1.2x)     0.117 (1.5x)     0.106 (1.3x)
havlak              0.034     0.063 (1.8x)     0.051 (1.5x)     0.079 (2.3x)     0.055 (1.6x)
heapsort            0.170     0.192 (1.1x)     0.204 (1.2x)     0.184 (1.0x)     0.197 (1.1x)
jsonparse           0.107     0.138 (1.2x)     0.223 (2.0x)     0.225 (2.1x)     0.241 (2.2x)
knucleotide         0.196     0.254 (1.2x)     0.223 (1.1x)     0.311 (1.5x)     0.237 (1.2x)
lcs                 0.033     0.077 (2.3x)     0.061 (1.8x)     0.035 (1.0x)     0.050 (1.5x)
levenshtein         0.042     0.080 (1.9x)     0.065 (1.5x)     0.050 (1.1x)     0.064 (1.5x)
life                0.067      0.030 (.4x)      0.061 (.9x)      0.060 (.8x)      0.059 (.8x)
mandelbrot          4.594     4.992 (1.0x)     4.834 (1.0x)     5.089 (1.1x)     5.011 (1.0x)
matmul              0.035     0.045 (1.2x)     0.047 (1.3x)     0.067 (1.9x)     0.055 (1.5x)
nbody               0.274     0.373 (1.3x)     0.332 (1.2x)      0.258 (.9x)     0.344 (1.2x)
permute             0.187     0.192 (1.0x)     0.200 (1.0x)     0.201 (1.0x)     0.203 (1.0x)
pidigits            1.321      1.150 (.8x)      0.944 (.7x)      0.700 (.5x)      1.030 (.7x)
qsort               0.100     0.102 (1.0x)     0.108 (1.0x)     0.102 (1.0x)     0.108 (1.0x)
queens              0.025     0.033 (1.3x)     0.035 (1.4x)     0.032 (1.2x)     0.036 (1.4x)
records             0.029     0.057 (1.9x)     0.057 (1.9x)     0.038 (1.3x)     0.058 (2.0x)
regexredux          0.106     0.318 (3.0x)     0.525 (4.9x)     0.342 (3.2x)     0.437 (4.1x)
revcomp             0.138     0.201 (1.4x)     0.201 (1.4x)     0.168 (1.2x)     0.164 (1.1x)
richards            0.074     0.118 (1.5x)     0.114 (1.5x)     0.118 (1.5x)     0.110 (1.4x)
scheduler           0.184     0.355 (1.9x)     0.360 (1.9x)     0.200 (1.0x)     0.191 (1.0x)
sieve               0.109     0.160 (1.4x)     0.126 (1.1x)     0.119 (1.0x)     0.131 (1.2x)
slabtrees           0.238     0.364 (1.5x)     0.334 (1.4x)     0.388 (1.6x)     0.291 (1.2x)
spectralnorm        0.229     0.277 (1.2x)     0.277 (1.2x)     0.275 (1.2x)     0.277 (1.2x)
strbuild            0.116      0.080 (.6x)     0.128 (1.1x)      0.099 (.8x)      0.110 (.9x)
tak                 0.165     0.170 (1.0x)     0.198 (1.2x)     0.203 (1.2x)     0.170 (1.0x)
wordcount           0.007    0.074 (10.5x)    0.076 (10.8x)     0.066 (9.4x)    0.097 (13.8x)
```

30 of the 36 programs are within 1.5x of C on every backend, and the backends
agree within a few percent on most. What is left above 1.5x:

- **`ackermann` (5.5x), `fib` (3x): the C compiler, not Tuck.** The reference
  `ackermann.c` takes 0.19 s by gcc and 1.05 s by clang; Tuck's C by gcc
  (`TUCK_CC=gcc`) takes 0.24 s. Every backend here is LLVM (clang for Nim and
  C, Odin, LDC), which keeps clang's number. clang stays the default for the
  reasons under "Toolchains" (scheduler, richards 3-6x). The rest of `fib`
  under clang (0.206 s against the clang-built reference's 0.127 s) is the
  trapping add: clang turns `fib(n-1) + fib(n-2)` into an accumulating loop
  only for an add that may wrap.
- **Bounds checks cost little (#207, closed).** The C runtime built with
  `tk_index` made a no-op: nbody 345 -> 341 ms, spectralnorm 277 -> 276,
  fannkuch 332 -> 324, matmul, queens unchanged, lcs and levenshtein slower.
  Only heapsort gains (195 -> 167 ms), and its sift-down indexes (`2*i + 1`) are
  not loop indexes a deduction over `for i in a ..< xs.len` would prove.
- `wordcount`: the C reference counts in an array of 1000 numbers where the
  Tuck program hashes text (unchanged).
- Still open: `regexredux` (3-4.9x), `binarytrees` (1.7-2.7x), `jsonparse`
  (2x but Nim 1.2x), `records` (1.3-2x).
