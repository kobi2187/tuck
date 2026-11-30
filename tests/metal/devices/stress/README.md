# Stress programs for the system layer

Three tightly coupled programs, written the natural way first, to find where
the system layer (docs/design/SYSTEM-DECLARATIONS.md) cannot say what they
need, or says the wrong thing. They are checked, not run.

| Program | What it couples |
|---|---|
| `pingpong.tuck`, `pingpong_lease.tuck` | DMA double buffering: the DMA plays one half while the CPU refills the other; each transfer-complete interrupt swaps them |
| `spibus.tuck` | one SPI bus, two chips (flash, display), two actors, each a transaction of select / transfer / deselect |
| `motor.tuck` | a 20 kHz current loop in the ADC interrupt (25 us budget), a hardware fault input at priority 0, a 1 kHz speed loop sharing the target current |

The `_bug` variants carry the mistake each finding is about. Every one of
them passes `tuck check` today, which is the finding.

## Findings (2026-11-30)

### 1. A lease is only tracked inside one fn (`pingpong_lease_bug.tuck`)

A DMA buffer in double-buffer mode stays lent across interrupts, so its lease
has to live in an actor field. From there the lease checker no longer knows
the buffer is lent: `pingpong_lease_bug.tuck` refills `Ping` without
releasing it, while the DMA may be playing it, and nothing is reported.

Related friction: a `Lease` field must be `Lease? = none`, released through
`if ping.ok: ping.value.release`, and `ping = Ping.lend` is refused (a lend
must be a `let`), so it takes a throwaway local.

**Opportunity: a buffer's owner as program-wide typestate.** Each buffer has
an implicit protocol (`Cpu -> Lent: lend`, `Lent -> Cpu: release`, or a
device event that hands it back), checked across handlers with the protocol
machinery: a handler of the transfer-complete event starts with that half
back on the CPU side, the other one still lent. Then the lease need not be
carried in a field at all: the event returns it.

### 2. Plain `.address` bypasses leases (`pingpong.tuck`)

The natural first version hands the buffers to DMA with `.address` and
passes every check, while the CPU writes them during the transfer. A buffer
that a DMA register has taken the `.address` of is, in fact, lent.

**Opportunity:** `.address` into a DMA register counts as a lend (or is
refused outside boot), so the unsafe version is not the easy one.

### 3. No exclusivity between sessions (`spibus_bug.tuck`)

Each `Transaction` is checked on its own, so two open at once on one bus
(two chip selects low, two chips driving MISO) passes.

**Opportunity: `handle Transaction [exclusive]`** (or a capacity): at most
one value of the handle type outside its `end:` states at a time, checked by
the same per-value flow. Across actors this also says where a transaction
may not span an await.

### 4. No state an interrupt can own (`motor.tuck`)

Tuck has no module-level variable, so the two control loops share their
target through a "register" placed in SRAM (as `tests/metal/crit_ceiling.tuck`
does). `tuck audit --isr` then finds a real race: `TARGET` and `SUM` share a
word, `onSysTick` (priority 3) read-modify-writes it, and `onAdc` (priority 1)
can preempt it halfway and lose its `SUM` update. `shared: LOOPS` silences
the system layer while the bug stands.

**Opportunity: state owned by an instance**, declared with who writes it
(`state target: int [writer: speed, readers: current]`). A single writer
with word-sized fields is a lock-free handoff the checker can accept; two
writers, or a shared word, need `critical:`. The system layer then says
which part owns each piece of shared state, as it does for registers and pins.

### 5. `x ^int + 1` parses as a cast to the type `int + 1`

The cast's type reads `+ T` as a union, so `R.B ^int + 1` is refused with
"'union type' is not a numeric type". Parentheses are the workaround. A
language bug, not the system layer's; also `select` is reserved and every
register field reads as `u32` whatever its width.

### 6. The handler-end rule is too strict for a fault (`motor.tuck`)

After `Fault` the handler disarms, and the rule reports that `Fault` "never
comes again" from `Disarmed`. It can, after the next `arm`.

**Fix:** the event must still be REACHABLE from where the handler ends,
through the protocol's graph, not raisable from there directly.

### 7. A chain sums every bound of a part, not the ones on its path

`chain current -> inverter within 25 us` adds `inverter.onBreak`, the fault
interrupt, which is no part of the current loop.

**Fix:** sum the bounds of what the chain carries: each hop's operations
and events (the edge's list), plus the first part's own entry.

### 8. A device's own events move it asynchronously, and the check ignores that

A fault at priority 0 can move the inverter to `Faulted` at any instant of
lower-priority code. After `enter inverter: Armed`, later code is checked as
if it were still `Armed`; a `setDuty` there may be on a faulted inverter.
The current-loop interrupt starts in "any state" and so finds nothing.

**Opportunity: a run-time shadow of the protocol state.** Every move is now
written (`enter`), so the compiler can keep each part's state in a variable
for free. Then `if inverter is Armed:` is a real run-time test that also
narrows the typestate inside its branch, and the checker can require one
wherever an asynchronous event could have moved the part since its last
known state.
