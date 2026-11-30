# System declarations: how the system works, checked against the code

Status: **built 2026-11-29**, stages A to E of §11 (§12 says exactly what
exists, what was chosen where §10 left a question open, and what is not
built). Owner rulings are in §10. The worked examples (§6) use the three
device programs in `tests/metal/devices/`, which are now written this way.

## 1. The point

A developer should be able to **declare, in high-level terms, how the system
works**: its parts, who talks to whom, in what order, what each part owns,
and how fast a chain must be. They should also be able to **look at it**.
That declaration lives beside the functional code. It is not a comment, and
it is not a schema someone keeps in step by hand.

The declaration relates to the code the way an **interface relates to its
implementation**:

- The declaration **compiles down** to constructs the code must satisfy:
  component contracts, local protocols and resource tokens.
- The code states which contract it fulfils, as explicitly as `satisfies`
  (conformance in Tuck is explicit, never structural).
- The compiler checks the two against each other. When they disagree it says
  **which side is wrong**, using the same blame rule Tuck already applies to
  effects:

| | Effects today | System declarations |
|---|---|---|
| The code does **more** than declared | TK-EF01, an **error at the code**: "declare `[io]` or don't call it" | an error at the code site: an undeclared raise, call, send, write or bind |
| The declaration claims **more** than the code does | TK-EF02, a **warning at the declaration**: "remove `[io]`" | a warning at the declaration line: stale, or not built yet (`pending`) |

## 2. The formal basis, and what each part covers

These are the established theories that cover the most of the design. Each
one earns its place by covering a large part of it.

| Concept | What it is | What it covers here | Already in Tuck |
|---|---|---|---|
| **Multiparty session types** (Honda, Yoshida, Carbone 2008) | One *global* protocol for all participants. *Projection* turns it into a *local* protocol per participant; each participant is checked against its projection. If all conform, there is no deadlock and no out-of-order message | **The compile-down itself:** the `system` block's interactions are the global protocol, each component gets its local one, and its code is checked against that | — |
| **Typestate** (Strom & Yemini 1986) | The operations allowed on a value depend on the state it is in | Ordering inside one component: init before use, arm before enable | `transitions:` with flow analysis (branch joins, `match` narrowing) |
| **Affine types** (from linear logic; Wadler 1990) | A value may be used at most once. *Linear*: exactly once | Resources: a buffer lent to DMA, a bus transaction, a lease returned on completion | The ownership checker already tracks live / moved / dropped on every path, internally |
| **Interface automata** (de Alfaro & Henzinger 2001) | Each component is an automaton of inputs and outputs; two are compatible if some environment can make them work together | Reusable `device` parts: are two parts' protocols compatible when wired? | — |
| **AADL flow latency** (SAE AS5506) | End-to-end latency is the sum of each element's worst case along a declared flow | Timing, kept realistic: **a sum of declared upper bounds**, compared to the chain's budget | — |

Projection is the important one. "The system block compiles down to
constructs, like interfaces to implementation" is exactly what projection
does, and the theory already says what a well-formed global protocol is and
what conformance guarantees. We don't have to invent the semantics.

## 3. Three layers, three small languages

Tuck already uses a different small syntax per layer: `mixin`, `object`,
`registry`, `register`, `bind`. The system layer adds two, and reuse works
through `+`, as it does for objects and mixins.

### `device`: a reusable part's contract (an interface for hardware)

A `device` says what a part needs from the board, what it tells the system,
what may be asked of it, in what order, and how long its steps take at most.
It says nothing about its code.

```text
device Ds3231:
  needs bus: I2c [address: 0x68]
  needs alarm: Line [edge: falling]
  raises Minute [signal]                       # what it tells the system
  serves armMinuteAlarm, acknowledge, readClock    # what may be asked of it
  protocol:                                    # its local protocol, a typestate
    Unarmed -> Armed: armMinuteAlarm
    Armed -> Alarmed: Minute
    Alarmed -> Armed: acknowledge
    Alarmed -> Alarmed: readClock
  bounds:
    acknowledge <= 400 us [assumed]            # 4 bytes at 100 kHz, plus margin
    readClock <= 900 us [assumed]
```

Reuse with `+`, the same set-union composition as records and objects:

```text
device PulseCounter:
  needs timer: Timer [mode: external_clock]
  serves count
  bounds:
    count <= 1 us

device FlowMeter: + PulseCounter
  facts: 450 pulses per litre                  # YF-S201: F = 7.5 x Q
```

### `system`: the instances, the wiring, the global protocol, the budgets

```text
system Irrigation:
  rtc:    Ds3231 on bus I2C1, alarm EXTI0 [priority: 3]
  flow:   FlowMeter on timer TIM2
  valve:  ServoValve on pwm TIM3.CH1
  garden: Controller

  boot:                                        # the init phase: ordered
    valve.close; rtc.armMinuteAlarm; rtc.enableLine
  loop:                                        # the run phase: the global protocol
    rtc.Minute -> garden
    garden -> rtc: acknowledge, then readClock
    garden -> flow: count
    garden -> valve: open | close

  never garden waits                           # a prohibition over reachability
  chain rtc.Minute -> garden -> valve within 5 ms
```

### The code side: `fulfils`, as explicit as `satisfies`

```text
# ds3231.tuck, the driver
fulfils Ds3231

# irrigation.tuck
actor Garden [queue: 4]:
  fulfils Irrigation.garden
  ...
```

The code names the contract it implements. The system names the instances.
`bind` (and D12's instance binding, once built) is how the board's actual
lines, buses and timers reach the code, so `rtc: Ds3231 on bus I2C1, alarm
EXTI0` and today's `bind EXTI0 -> onRtcAlarm` are two views of one fact.
**The `bind` stays hand-written, and the system checks it** (owner,
2026-11-29): line, priority and queue must agree.

## 4. Connections are effects (owner, 2026-11-29)

The interaction check is **not** code analysis. It works exactly like
effects, which "originate only at declared signatures" (overview §11): each
call is checked against what the caller has declared, and nothing is
inferred from what a body happens to do. Connections are one more family of
tags with the same mechanics:

| A tag comes from | Declared where | Example |
|---|---|---|
| calling an operation a device `serves` | the device's `serves` line | `readClock` carries `[talks: rtc]` for the instance it was bound to |
| raising an event, sending a message | the registry, the actor | `ClockEvents.raise Minute` carries `[raises: Minute]` |
| touching a register | the register's declaration, once a device claims it in `needs` | `TIM2_CNT` carries `[hw: clock]` |
| a `bind` | the `bind` | `bind EXTI0 -> onRtcAlarm` carries `[line: EXTI0]` |

A component's declared edges are its **allowed set**, the way a fn's
`[io: ...]` is. The check is the effect check:

- **A member reaches a tag its component doesn't declare:** reported at the
  call, raise or register access, like TK-EF01. The drone's `onUsart2`
  reading `TIM2_CNT` carries `[hw: clock]`, and `radio` declares no edge to
  `clock`, so finding F3 falls out of a tag comparison, not an analysis.
- **The component declares an edge no member reaches:** reported at the
  declaration line, like TK-EF02.
- **Strictness is opt-in** (owner, 2026-11-29): warnings by default; errors
  when the project opts in, as the `errors` policy does.

Type checking, effects and everything else keep working unchanged: this is
an additional family of tags, checked by the same pass at the same call
edges (`calleeDecl`), across modules and from the cache, as effects are.
A **connection manifest** would follow the effect manifest (`tuck effects
--write / --check`), so a change to the system's wiring is a reviewed diff in
CI.

What stays outside the effect model, each on machinery Tuck already has:

- **Order** (local protocols): flow analysis, the `transitions:` checker.
- **Leases** (§5): the ownership checker's live / moved / dropped analysis.
- **Budgets** (§8): addition over declared bounds.

## 4a. What the system compiles down to

| Declared | Compiles to | Checked how |
|---|---|---|
| `device D` | a **component contract**: needs, raises, serves, local protocol, bounds | code that `fulfils D` must provide every `serves` and raise every `raises`, and nothing undeclared; effects as a subset, like interface conformance |
| `x: D on ...` | an **instance**: D's contract with the board resources attached | the resources exist on the board (TK-BD06 style); no resource is claimed twice; every hand-written `bind` agrees with it (owner: check, don't generate) |
| `loop:` and `boot:` | the **global protocol**, projected into a local protocol per component | each component's handlers and calls are checked against its projection: flow analysis over its code, the same machinery as `transitions:` |
| `lends` and buffers (§5) | an **affine token type** per lent resource | the ownership checker: the token is moved exactly once, never used after hand-off, and returned |
| `never ...` | a reachability obligation | over call, send and raise edges (`calleeDecl`) and effects |
| `chain ... within T` | a **budget sum**: the bounds along the chain, plus queueing | arithmetic over the declarations; every bound marked `assumed` or `measured` |

## 5. Ownership hand-off with affine tokens

This is where the affine types from the earlier notes land, and it is the one
place the system layer reaches into function signatures:

```text
system Quad:
  motors: DshotOut
  motors owns Tim4Burst, lends to DMA1.S6 until DMA1.S6.Done
```

That compiles to a token type `Lease[Tim4Burst]`:

- `DMA1_S6CR.EN = true` (starting the stream) **takes** the token. Until
  `Done` returns it, any write to `Tim4Burst` is an error at the write:
  roadmap 6.3, "using a buffer during its transfer is a compile error".
- The completion event carries it back, `on DMA1.S6.Done({lease})`, as an
  actor message or an event payload: the one-way hand-off Tuck already has.
- A token can't be duplicated or dropped on any path. That is the ownership
  checker's existing live / moved / dropped analysis, exposed as a type.

The one new piece of function-level syntax this needs, here and for local
protocols, is a **state in a signature**:
`fn finish({t: Transfer.Armed}) -> Transfer.Done`. Today a parameter starts
at the full variant set, so the state is lost at every call.

## 6. Tested against the three device programs

Each program is declared as in §3. Then every architecture-relevant element
in its code (each `bind`, `[irq]` fn, actor, handler, raise, register block,
buffer and extern) is traced to the declaration line that accounts for it.
What does **not** trace is the finding.

### 6.1 Irrigation controller (`tests/metal/devices/irrigation/`)

The declaration is the `system Irrigation` above, with `ServoValve` and
`Controller` declared like `Ds3231`.

| Code element | Accounted for by |
|---|---|
| `bind EXTI0 -> onRtcAlarm [priority: 3]` | `rtc: Ds3231 ... alarm EXTI0 [priority: 3]`, which checks it |
| `fn onRtcAlarm` clears `EXTI_PR`, raises `ClockEvents.Minute` | `Ds3231 raises Minute` |
| `actor Garden`, `on ClockEvents.Minute` | `garden: Controller`; `rtc.Minute -> garden` |
| `acknowledgeAlarm`, then `readClock` in the handler | `garden -> rtc: acknowledge, then readClock`; the order is checked against the projection |
| `flowCount` reads `TIM2_CNT` | `garden -> flow: count`; `flow ... on timer TIM2` |
| `servoUs` writes `TIM3_CCR1` | `garden -> valve: open \| close` |
| main: `setupServoPwm(closed)`, then `armMinuteAlarm`, then `setupAlarmLine` | `boot:` order: arm **before** enabling the line, or the first alarm is lost |
| `schedule.tuck`, `plan`, `dueSlot`, `step` | **not accounted for, and shouldn't need to be**: pure code (finding F1) |
| `setupClocksAndPins`, `setupI2c` touch `RCC_APB2ENR` and the GPIO configuration registers | **not accounted for** (finding F2) |

### 6.2 MP3 voice recorder (`tests/metal/devices/recorder/`)

```text
system Recorder:
  buttons: ButtonPad on lines EXTI0, EXTI1, EXTI2 [priority: 3, queue: 4]
  tick:    Ticker on timer TIM2 [1 kHz, priority: 2]
  codec:   Vs1063 on spi SPI1, dreq PB1
  card:    SdCard on spi SPI2
  knob:    Encoder on timer TIM4
  app:     RecorderApp

  loop:
    buttons.Pressed -> app
    tick.Tick -> app
    app -> codec: startRecording, then (wordsWaiting, nextWord)*, then
                  cancelEncoding, then encoderStopped, then endFillByte
    app -> card: writeBlock* | readBlock*
    app -> codec: sendAudio*
    app -> knob: count

  never codec and card share a bus          # SPI1 and SPI2: different buses
```

| Code element | Accounted for by |
|---|---|
| three `bind`s at priority 3 with `queue: 4`, one handler each | `buttons: ButtonPad on lines EXTI0..2`: one **device with three lines** (finding F4) |
| `bind TIM2 -> onTimer [priority: 2]`, raises `Tick` | `tick: Ticker on timer TIM2` |
| `actor Recorder`, handlers `Pressed` and `Tick` | `app`, the two event edges |
| `session.Mode [sealed]` and its `transitions:` | **already a local protocol**, written by hand. The system's `app -> codec` sequence would project to the same order. Two declarations of one order is the risk (finding F5) |
| the VS1063 encode sequence: start, poll HDAT1, cancel, wait for stop, read `endFillByte` | `app -> codec: ...`; the datasheet's §11.6 procedure, declared once in `device Vs1063` |
| SD `writeBlock` / `readBlock` on SPI2 | `app -> card` |
| `EXTI_PR` written by all three button handlers | **not accounted for**: a shared, write-1-to-clear register (finding F2) |
| `RCC_APB1ENR` / `RCC_APB2ENR`, GPIO and AFIO writes in `setupPins` / `setupSpi` | **not accounted for** (finding F2) |

### 6.3 Radio-controlled quad (`tests/metal/devices/drone/`)

```text
system Quad:
  radio:  CrsfReceiver on uart USART2 [priority: 2, queue: 64]
  imu:    Icm42688 on spi SPI1, ready EXTI4 [priority: 1]
  clock:  MicrosClock on timer TIM2
  motors: DshotOut on timers TIM4.CH1-2, TIM3.CH3-4
  flight: FlightController

  loop:
    radio.Byte -> flight
    imu.Ready -> flight
    flight -> imu: readGyro
    flight -> motors: write

  motors owns Tim4Burst, Tim3Burst, lends to DMA1 until done
  never radio -> motors                     # the sticks reach the motors only through flight
  chain imu.Ready -> flight -> motors within 1 ms
```

| Code element | Accounted for by |
|---|---|
| `bind USART2 -> onUsart2 [priority: 2, queue: 64]` | `radio: ... [priority: 2, queue: 64]` |
| `bind EXTI4 -> onImuReady [priority: 1]` | `imu: ... ready EXTI4 [priority: 1]` |
| `onUsart2` reads `USART2_DR` **and `TIM2_CNT`** | `radio`, but it reads `clock`'s timer: an undeclared edge, `radio -> clock`. The check would **catch this**, and it's a real dependency worth seeing (finding F3) |
| `actor Flight`, its two handlers | `flight`, the two event edges |
| `readGyro`, called synchronously inside Flight's handler | `flight -> imu: readGyro`. It runs in **flight's** context (finding F6) |
| `dshotWrite` fills the bursts and starts DMA1 streams 2 and 6 | `flight -> motors: write`; `motors owns ... lends to DMA1`; the affine lease (§5) |
| `flight.tuck`: CRSF parsing, PID, mixer, DShot frames | pure (finding F1) |
| `setupPeripherals`, `setupDshot`: RCC, GPIO, timers, DMA | `boot:` (finding F2) |

## 7. What the examples found

- **F1. Pure code needs no place in the system.** `schedule`, `session` and
  `flight` (all the decision-making) have no effects and no state, so they
  can't take part in an interaction. Rule: anything effect-free and
  stateless is exempt from accounting. That keeps the declaration short,
  and it rewards the pure-module split all three programs already use.
- **F2. Shared board registers belong to no single component.** RCC enable
  bits, GPIO and AFIO configuration, `EXTI_PR`: every driver's setup touches
  them, and every button handler writes `EXTI_PR`. They need a `board` part
  with an access rule per register: `EXTI_PR [w1c]` (ruled D3, not built)
  needs no ownership, because a write-1-to-clear write can't disturb another
  line, and RCC writes are allowed in `boot:` only. **The system has phases**:
  `boot:` may configure everything, `loop:` may not. That is typestate on the
  system itself.
- **F3. The check finds real hidden edges.** The drone's radio handler
  timestamps bytes with the microsecond timer, so `radio` depends on `clock`.
  Nobody would draw that edge, and it matters: the radio's correctness
  depends on the clock's prescaler. This is the payoff case for "the code does
  more than declared".
- **F4. One device can need several lines.** Three buttons on three EXTI
  lines are one part: `on lines EXTI0, EXTI1, EXTI2`. The device's `needs`
  must allow a list.
- **F5. Two declarations of one order is a risk.** The recorder's sealed
  `Mode` transitions and a system-level codec sequence describe overlapping
  facts. Rule: the device's `protocol:` **is** a sealed state type, and code
  may name it (`var mode: Vs1063.Protocol`) instead of declaring its own.
  Declare once, use from both layers.
- **F6. A component isn't an execution context.** `readGyro` belongs to
  `imu` but runs inside `flight`'s handler. Edges must say whether they are
  events (the receiver's context), messages (the receiver's queue) or calls
  (the **caller's** context). Only that lets the budget sum (§8) and the ISR
  audit attribute time and preemption correctly.
- **F7. `bind` and the system overlap.** Every `bind` in the three programs
  is fully determined by the system's `on ... [priority, queue]`. Ruled:
  `bind` stays, and the system checks it.

## 8. Timing: a sum of upper bounds, nothing cleverer

Realistic, and always checkable:

1. **Every element on a chain declares an upper bound:** a handler's
   worst case, a bus transaction, a queue's wait (at most its depth times its
   consumer's period, when the period is declared).
2. **The checker adds them along `chain ... within T`.** If the sum exceeds
   `T`, that's an error on the chain line, listing every term. The developer
   sees what eats the budget.
3. **Every bound is either `[assumed]` or `[measured]`.** A measured bound
   names its evidence: a Renode run's cycle count (#232's direction), or a
   trace. The report says "within 1 ms (3 of 5 terms assumed)" and never
   hides the assumption.
4. **Preemption by more urgent handlers is added once per chain**, which is
   honest when their periods are unknown. It's pessimistic, but it's an
   upper bound. Real response-time analysis is a later refinement, possible
   only where periods are declared.

For the drone's `chain imu.Ready -> flight -> motors within 1 ms`, the terms
are: the EXTI4 handler, signal delivery, Flight's `GyroReady` handler
(`readGyro`'s SPI burst, three PID steps, the mixer, the DShot frame
building), and `dshotWrite`'s stream start. Each is a bound a developer can
estimate and Renode can measure.

## 9. Seeing it

The same checked model, rendered:

- **The system picture:** components, typed edges, priorities, owned
  resources. Declared-but-absent edges are dashed; undeclared code edges are
  red; `pending` edges are grey.
- **Zoom:** a component's members, then the code sites behind one edge.
- **Projections:** dataflow, events and priorities, ownership and leases,
  one chain's budget terms, everything upstream of one queue.
- **A protocol view per component:** its projected local protocol, drawn as
  the state machine its code must follow.

Because every view is a filter over one model that is checked against the
code, no two views can disagree, and none can disagree with the binary.

## 9a. The prototype (2026-11-29): what fitting it to real code taught

The prototype, `tuck system FILE --decl:X.system`, checked a program against
a declaration in a separate `.system` file. It has since been replaced by the
in-language `device` / `system` / `fulfils` (`compiler/system_check.nim`,
`tests/suites/system_layer.nim`); what it taught stands. The checks are the effect-style tag comparison of
§4, plus binds, the closed world, `never` and budget sums. All three device
programs now match a declaration written from intent
(`tests/metal/devices/*/*.system`). Getting there found:

- **Real disagreements, on both sides.**
  - *The code was wrong:* the drone's radio handler read `TIM2_CNT`, the
    clock's register. The fix went into the code: the radio asks the clock
    (`micros`, now `[irq_safe]`, which the ISR rules then required). The
    declaration states the dependency (`radio -> clock: micros`).
  - *The declaration was wrong:* boot also sets up DShot, and the declaration
    left that out.
  - *The intent was wrong, twice.* "Never buttons ~> card" was false: a press
    reaches the card through the app, and that is the design. "Never radio ->
    motors" meant "not directly".
- **Refinements the code forced:**
  - **`setup` operations.** Boot calls every part's setup function, and
    requiring an edge for each was pure ceremony. A device lists them
    (`setup setupI2c, armMinuteAlarm`). Boot code may call any instance's
    setup operations, and setup code may configure shared registers. A setup
    operation called from the running system is an error. That is phases
    (F2) in practice.
  - **`never a -> b` means no direct edge; `never a ~> b` means not
    reachable at all.** Both were needed in the first hour.
  - **An instance may have several lines** (F4, confirmed): the recorder's
    button pad.
  - **F8: ownership is per pin, not per register.** The codec and the card
    both write `GPIOB_BSRR`, an atomic set/reset register, each for its own
    pins. The prototype lists such registers as `shared:`. The real design
    should claim pins (`pins: PA4, PB1`) and judge the value written.
- **The tags are the ones the checker already records.** Calls with no
  arguments are written as a bare name; the checker's side table
  (`Resolution.call`) holds the call it resolved, so the comparison never
  re-derives a callee from a name.

## 10. Decisions

Ruled 2026-11-29:

- **`bind` is checked, not generated.** It stays hand-written; the system
  checks its line, priority and queue.
- **Blame strictness is opt-in.** Warnings by default, errors when a project
  opts in, as the errors policy works.
- **No `--accept`.** The declaration is never rewritten from the code. A
  change to the architecture is an edit to the declaration, made by a person.
  `pending` (planned, not drift) stays. The connection manifest (§4) makes
  every change a reviewed diff.
- **Connections are checked like effects:** declaration against tags, not by
  analysing the code (§4).

Ruled later on 2026-11-29:

- **Every protocol move is written:** `enter x: State`. A call does not
  change a device's state; it makes the edges it labels possible, and the
  code enters the new state once it knows the operation did its work. The
  check allows an `enter` only where a call on every path to it made that
  move possible. Staying in a state needs nothing, and a device's own event
  moves it on arrival (the hardware moved, not the code). This replaced the
  provisional `op ok` / `op err` edges.
- **No bare edges (2026-11-30).** An edge lists what it carries (`garden ->
  rtc: acknowledgeAlarm, readClock`): the operation names are written on
  both sides on purpose, so a call the edge does not list and a listed
  operation no code uses are each found. The compiler helps by inferring:
  a bare edge (TK-SY20, always an error), a missing edge (TK-SY01) and an
  unlisted operation (TK-SY02) each say the line the code needs, and
  `tuck system FILE --suggest` prints every edge the code needs against the
  declaration. It never writes the declaration (no `--accept`).
- **Ownership is passed explicitly (2026-11-30).** A buffer is owned by a
  part (`owns:`), lent along a declared edge (`synth -> stream: lends
  Ping`) to a part whose device `borrows Ping until AudioEvents.PingDone`,
  and the code says each handover: `lend Ping to stream`, `take Ping from
  stream`. The subject is implicit, the part whose code it is, and the
  check proves it is the owner.
- **No global state; shares and locks instead (2026-11-30).** A system
  declares `share x: T = v between a, b [writer: a]`; code touches it only
  inside `lock x:` (a critical section at the sharers' priority ceiling,
  never blocking). The rules that keep it from being a way around the
  system layer are errors whatever `[strict]` says (TK-SY23).
- **Supervisors (2026-11-30).** Recovery is a restart, not a repair: a
  supervisor is an actor singleton whose instance `owns:` the parts it
  restarts (`restarts: one_for_one` or `one_for_all`); a device declares
  `fails on Event` and its `reset` operation; `restart x` puts an actor
  part's fields back to their initial values. Checked, not generated:
  every failure handled, the strategy's parts reset and entered at
  `start`, coupled parts restarted together, only the owner resets or
  restarts, ownership of buffers rewinds at the reset. No restart counting
  (ruled out as not needed yet).
- **No `[allow]`.** A disagreement kept on purpose is declared instead: an
  edge, a `shared:` register, a `pending` edge. Hardware rules are strict
  anyway, so there is nothing left for an exception marker to cover.
- **Hardware is strict:** a disagreement about registers (TK-SY06, 07), an
  interrupt line (TK-SY09, 10) or a pin (TK-SY17) is an error whether or not
  the system is `[strict]`; the rest stays opt-in. Leases (TK-SY16) were
  errors already.

Still open:

1. **The three constructs and their names:** `device`, `system`, `fulfils`.
2. **Where a component's membership lives:** `fulfils` in the code
   (interface style, explicit, recommended), a member list in the system
   block (one place to read), or both checked against each other.
3. **Phases (`boot:` and `loop:`) as system-level typestate** (F2).
4. **The state-in-signature syntax** (`{t: Transfer.Armed}`), which local
   protocols and affine leases both need.

## 11. A build order, once ruled

1. **The model and the report, no new checks.** `tuck system FILE` derives
   the as-built graph (most of it exists: `audit --events`, `audit --isr`,
   call edges, binds) and renders it. No syntax yet, and it shows what real
   programs look like.
2. **`device` + `system` + `fulfils`, membership and edges only.** A new tag
   family in the effect checker (§4), with the blame rule and opt-in
   strictness, plus the connection manifest. F3-style findings start
   appearing.
3. **Local protocols by projection.** Built on the `transitions:` flow
   analysis, plus state in signatures.
4. **Affine leases for `lends`.** Built on the ownership checker; closes
   roadmap 6.3.
5. **Budgets.** The sum, assumed vs measured, then Renode evidence for
   measured bounds.

## 12. As built (2026-11-29)

Every check below runs in `tuck check` and is pinned in
`tests/suites/system_layer.nim`; the three device programs match.

| Construct | Where | Diagnostics |
|---|---|---|
| `device NAME[: + Part]:` with `raises`, `serves`, `setup`, `bounds:`, `protocol:` | `compiler/system_syntax.nim` (its own line grammar, inside a Tuck module) | parse errors at the line |
| `system NAME [strict]:` with instances (`hw:`, `pins:`, `line:`, `phase:`), edges, `never ->` / `~>`, `chain ... within N us`, `shared:` | the same | |
| `fulfils X` (module), `fulfils: x` (actor attribute), `[fulfils: x]` (fn); the most specific wins; X is an instance, `System.instance`, or a device with one instance | `compiler/system_check.nim` | TK-SY11, TK-SY18 |
| connections, declaration against tags (§4): calls, raises, registers, binds | `compiler/system_check.nim` | TK-SY01..10, 12, 14 |
| budgets: the sum of upper bounds along a chain, assumed vs measured | the same | TK-SY13 |
| protocol order: typestate over each device's `protocol:` at every caller | `compiler/system_protocol.nim` | TK-SY15 |
| leases: `B.lend` an affine `Lease`, `lease.address`, `lease.release` | `compiler/system_lease.nim`, every program, errors | TK-SY16 |
| pins: GPIO accesses decoded to pins, held to `pins:` | `compiler/system_pins.nim` | TK-SY17 |
| explicit moves: `enter rtc: Armed`, allowed where a call on every path made the move possible (its own node, `exkEnter`; emits nothing) | `compiler/parser_expr.nim`, `compiler/system_protocol.nim` | TK-SY15, TK-SY18 |
| many connections: `handle Session` and `protocol per Session:` (with `end:` states) in a device; the handle type is a sum type with `transitions:` whose variants are the states (owner, 2026-11-30): a value's state is its variant, followed by the type checker (branches, loops to a fixpoint, `defer:` where it runs, `match` narrowing, an item from a collection at every variant); each operation needs every variant the value can hold to allow it, and a value a fn binds is in an `end:` state at every exit; `enter` names parts only | `compiler/system_session.nim` | TK-SY15, TK-SY18 |
| no bare edges (TK-SY20, always an error); every missing or incomplete edge names the line the code needs; `tuck system FILE --suggest`; a served operation no fn implements (TK-SY21) | `compiler/system_check.nim` | TK-SY01, 02, 05, 20, 21 |
| a pin is configured before it is driven: configuration writes decoded per pin (F1 CRL/CRH, F4 MODER), boot checked in order, the running system drives only pins configured as outputs, a declared `[out]`/`[in]`/`[alt]` matches | `compiler/system_pins.nim` | TK-SY17 |
| supervisors: `owns:` parts and `restarts:` on the supervisor's instance, `fails on` and `reset` on a device, `restart x` (lowered to the actor's field resets); checks in TK-SY25 (always an error) | `compiler/system_super.nim` | TK-SY25 |
| shares and locks: `share x: T = v between a, b [writer: a]`, `lock x:` (a critical section at the sharers' ceiling); a slot each in the runtime, typed at use; a share with one entry point is private memory | `compiler/system_share.nim` | TK-SY12, TK-SY23, TK-SY24 |
| buffer ownership between parts: `owns:`, `-> X: lends B`, `borrows B until Event`, `lend B to X` / `take B from X` (a barrier at each), followed program-wide; an address only of a lent buffer | `compiler/system_owner.nim` | TK-SY16, TK-SY22 |
| a run-time shadow of each part's protocol state: `enter` stores it, `x is S` tests it (a byte per part, `start` is 0); a state the part's own events lead to can be there at any time, so a call it does not allow needs `if x is S:` first; `end:` states in a device protocol; `handle T [exclusive]`; chains sum what they run | `compiler/system_protocol.nim`, `compiler/system_session.nim`, `compiler/system_check.nim`, the three runtimes | TK-SY15, TK-SY18 |
| hardware rules (registers, lines, pins) always errors | `compiler/system_check.nim` (`HardwareRules`), `tuck.nim` | TK-SY06, 07, 09, 10, 17 |
| `a -> b: op [pending]`: planned, not stale; reported once the code makes it | `compiler/system_check.nim` | TK-SY19 |
| the connection manifest: `tuck system FILE --manifest / --write:PATH / --check:PATH` (the wiring as built, a reviewed diff); the three programs carry theirs | `compiler/system_manifest.nim` | exit 1 on a change |
| `tuck system FILE [--mermaid]` | `tuck.nim` | |

Chosen where §10 left a question open (the owner's to confirm or change):

1. The names are `device`, `system` and `fulfils`.
2. Membership lives in the code (`fulfils`), interface style; the system
   block lists instances, not members.
3. Phases are only `phase: boot` (boot code may call setup operations and
   touch any register or pin); no `loop:` typestate.
4. No state in signatures yet: the protocol is checked by following calls
   into helpers instead, and a lease's state is tracked per variable.


Not built: projection of one global protocol onto several parts (§5; today
each device's own protocol is checked at its callers); measured evidence from Renode for bounds;
sessions kept in a collection (a `Seq[Session]` is not followed, element by
element).

