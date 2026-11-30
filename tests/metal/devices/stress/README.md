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

### 1. A lease is only tracked inside one fn (`pingpong_lease_bug.tuck`) (FIXED)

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

### 2. Plain `.address` bypasses leases (`pingpong.tuck`) (FIXED)

The natural first version hands the buffers to DMA with `.address` and
passes every check, while the CPU writes them during the transfer. A buffer
that a DMA register has taken the `.address` of is, in fact, lent.

**Opportunity:** `.address` into a DMA register counts as a lend (or is
refused outside boot), so the unsafe version is not the easy one.

**Fixed (findings 1 and 2), owner ruling 2026-11-30: ownership is passed
explicitly, in the syntax.** `pingpong_owned.tuck` is the result:

```text
system Player:
  synth: Synth
    owns: Ping, Pong                      # at rest, the synth's
  synth -> stream: lends Ping, Pong       # who may lend what to whom
device DmaStream:
  borrows Ping until AudioEvents.PingDone # and when it comes back

on AudioEvents.PingDone():                # in the synth's code
  take Ping from stream
  ... refill ...
  lend Ping to stream
```

The subject is the current part (whose code it is), proved to be the owner
(boot acts for any owner). Ownership is followed across the whole program:
touching a buffer while it is lent, taking it outside the handler of the
event that returns it, a handler that does not lend it back, an address of a
buffer not lent, and a lend no edge declares are each reported (TK-SY16,
TK-SY22). Leases (`B.lend`) stay for a part handing its own buffer to its
own hardware within one fn (the drone's DShot).

### 3. No exclusivity between sessions (`spibus_bug.tuck`) (FIXED)

Each `Transaction` is checked on its own, so two open at once on one bus
(two chip selects low, two chips driving MISO) passes.

Fixed: `handle Transaction [exclusive]` allows at most one value of the
handle type outside its `end:` states at a time, checked by the same
per-value flow; `spibus_bug.tuck` is now reported. Still open: across
actors, a transaction must not span an await (none of these do).

Since 2026-11-30 a `Transaction` is a sum type (`| Idle`, `| Selected`)
and its state is its variant: `choose` returns `Transaction.Selected`,
`t = {t: t} unselect` moves it back, with no `enter` (that names parts
only, whose state the hardware can change behind the code).

### 4. No state an interrupt can own (`motor.tuck`) (FIXED)

Tuck has no module-level variable, so the two control loops share their
target through a "register" placed in SRAM (as `tests/metal/crit_ceiling.tuck`
does). `tuck audit --isr` then finds a real race: `TARGET` and `SUM` share a
word, `onSysTick` (priority 3) read-modify-writes it, and `onAdc` (priority 1)
can preempt it halfway and lose its `SUM` update. `shared: LOOPS` silences
the system layer while the bug stands.

Fixed (owner ruling 2026-11-30: no global state; a light lock that does
not invite shared-state code). A system declares a **share** and the parts
sharing it; code touches it only inside **`lock name:`**, a critical section
at the sharers' priority ceiling that never blocks:

```text
system Drive:
  share target: int = 0 between speed, current [writer: speed]
  share sum: int = 0 between current       # one entry point: private, no lock

lock target:
  want = target
```

So that a share is not an easy way around the system layer, these are
errors whatever `[strict]` says (TK-SY23): a part not listed touching it
(boot included), a touch outside its lock (unless one entry point is its
only user), a send, raise or other part's operation inside a lock, a write
by a part not its `[writer:]`, a `lock` naming no share, and a local that
would hide it; only integer types and `bool`, copied in and out. Sharing is a
connection, so a `never` between two sharers is broken (TK-SY12); a listed
part that never touches it is TK-SY24. `motor.tuck` shares `target` and
keeps `sum` private, and the ISR audit's race is gone.

### 5. `x ^int + 1` parses as a cast to the type `int + 1` (FIXED)

The cast's type reads `+ T` as a union, so `R.B ^int + 1` is refused with
"'union type' is not a numeric type". Fixed: a cast's target is one type
(`numeric_cast` pins it). Still open: `select` is reserved, and every
register field reads as `u32` whatever its width.

### 6. The handler-end rule is too strict for a fault (`motor.tuck`) (FIXED)

After `Fault` the handler disarms, and the rule reports that `Fault` "never
comes again" from `Disarmed`. It can, after the next `arm`.

Reachability through the protocol would be the wrong fix: it would also
accept a handler that never answers (from `Fired`, `ack` reaches `Idle`).
The report was true, too: nothing here re-arms. What was missing is a way to
say that stopping is meant. Fixed: a device's `protocol:` takes `end:`
states, as a per-handle one does, and a handler may leave the part in one
(`motor.tuck` declares `end: Disarmed`).

### 7. A chain sums every bound of a part, not the ones on its path (FIXED)

`chain current -> inverter within 25 us` adds `inverter.onBreak`, the fault
interrupt, which is no part of the current loop.

Fixed: a chain sums what it runs: the fn of the first part that raises or
calls along the first hop, then for each later part what the hop enters (an
event's handler, through an actor's forwarder to its own handler, or the
operation called) and what those entry points call on other parts. The
motor's loop is 13 us without the fault interrupt; the irrigation chain now
also counts the handler's `flowCount` call, which the old sum missed.

### 8. A device's own events move it asynchronously, and the check ignores that (FIXED)

A fault at priority 0 can move the inverter to `Faulted` at any instant of
lower-priority code. After `enter inverter: Armed`, later code is checked as
if it were still `Armed`; a `setDuty` there may be on a faulted inverter.
The current-loop interrupt starts in "any state" and so finds nothing.

Fixed, with a run-time shadow of the protocol state. Every move is written
(`enter`), so the compiler keeps each part's state in a byte (zero is the
protocol's `start`): `enter` stores it and `inverter is Armed` tests it, on
all three backends. A state the part's own events lead to can be there at
any time, so a call such a state does not allow is reported unless the code
tested the state first (`if inverter is Armed:`), which also narrows the
check inside the branch. `motor.tuck` now tests before writing the PWM, and
its break interrupt writes `enter inverter: Faulted`.

The rule found a real hang in the irrigation program as well: it armed the
DS3231 before configuring the alarm line, so a minute passing in between
pulled INT low with no edge seen and no alarm ever came. The line is now
configured first (arming clears the flags last, so INT rises); the old
protocol comment had this backwards.

## Recovery: supervisors (`pingpong_supervised.tuck`)

What if the hardware fails mid-transfer? The model and the hardware would
part ways, so recovery is a restart to a known state, not a repair. The
DMA's transfer error is a failure event (`fails on AudioEvents.DmaError`);
a supervisor (an actor singleton) owns the stream and the synth, which are
coupled by the buffers they pass, and restarts both: the stream's reset
(after which Ping and Pong are the synth's again), `restart synth` (its
fields back to their initial values), then it re-lends the buffers and
starts the stream, acting for its parts. TK-SY25 holds it to that.

## Pins: configured before they are driven

A pin does nothing useful until its mode is set; every pin starts as an
input, and a set/reset write to a pin that is not an output has no effect.
The pin check now decodes the configuration writes (F1 CRL/CRH, F4 MODER)
and holds boot to configuring a pin before driving it, the running system to
driving only pins configured as outputs, and `pins: PA4 [out]` to how the
code configures PA4. It found two programs that never configured their
chip-select pins (the drone's IMU CS, the SPI bus's flash CS, display CS and
DC): every write to them would have done nothing. Both now set the mode.

