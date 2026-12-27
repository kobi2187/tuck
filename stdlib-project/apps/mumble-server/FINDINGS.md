# mumble-server — findings

Stage 1 (2026-12-22) is the server's core without a network, stage 2 (2026-12-25) puts it behind
sockets and TLS, stage 3 (2026-12-26) sends voice by UDP, stage 4 (2026-12-26) has channels and
permissions, and stage 5 (2026-12-27) has accounts that last, certificates and bans.

## Stage 5: what lasting found

The compiler broke nowhere: the first stage of which that is true. What was found is in the library and
in the port.

- `parseIso` of `clock` stopped the program on a time like `12:-5:00`. A ban's start is such a text, and
  a client sends it. The clock's own check now holds fifteen of them.
- The first store lost every password: a reader asked a field of bytes whether it was a number. The
  restart in `murmur` showed it at once, since alice could not log in, and the store written again was
  not the same.
- The first test of the door's vetting passed for nothing: it checked a program without a door. The
  honest neighbour beside each careless edit did not show that; the expected refusal did.

**What it was worth.** That every connection was held against the bans is the type of `connect`'s
argument. That a store is complete is not a type; a digest and a test over every byte say so.

**Friction.** A `match` over `Caller.Welcome | Caller.Banned` still wants an arm for `Unknown`, which
cannot come. Two optional values cannot be compared, so whether two bans are about the same is asked of
their texts.

## Stage 4: what permissions found

Fixed, each pinned in `tests/suites/known_bugs.nim`:

- **A417 (#377):** `p ..mute {true}` into a `bool?` field did not build.
- **A418 (#378):** a fn could not be called beside a local of its name.
- **A419 (#379):** a type whose module is not imported could be written, and the build failed.
- **A420 (#381):** a one-line `if`, loop or `match` arm that is a call leaked what its arguments build.
  The leak was in the test's own printing; ordinary programs are full of such lines.

Ruled since: **#380**, an `if` value with a `T?` in one branch and a `T` in the other is refused unless
the type is written.

**What it was worth.** `Permit` puts all these checks in one place, and replaces the
special permit to kick. Mistakes in a ruling itself the types do not see; the questions put to
Mumble's own code do.

**Friction.** A test of several optional fields has to go through a fn (`isGiven`), since `a.ok or
b.ok` is refused wherever a value might be read. A state cannot stand in a payload, so an effect
carries a `Permit` and the server matches it.

## Stage 3: what voice by UDP found

All fixed, each pinned in `tests/suites/known_bugs.nim`.

- **A411 (#369):** a const that is a record or a list did not build on every backend.
- **A412 (#371):** a `public:` list that names an object left its members private.
- **A413 (#373):** an imported object with a member that asks for a state was refused in a module that
  does not import the state's type.
- **A414 (#370):** a field could not be named `tag`, `seal` or `at`, since some import has a fn or a
  member of that name. Ruled since: only the same type's member, or a plain fn of the same module,
  is in the way.
- **A415 (#374):** `p ..at {at}` did not build when a local has the field's name.
- **A416 (#372):** the fields of a value whose type is not imported were said not to exist. They still
  need the import, and the message names it now.

**What it was worth.** That a packet was opened, and that an address was proven, are types. A client's
address can only be made by `meetAt`, which wants an opened packet, which only the cipher makes.

## Stage 2: what the network found

All fixed, each pinned in `tests/suites/known_bugs.nim`. None needed a server to show; a server is
what made them matter.

- **A385 (#336):** a plain value for a member's `T?` parameter passed the check and built nowhere.
- **A386 (#339):** a task that an actor's handler started never ran.
- **A387 (#341):** writing to a client that has left ended the whole program, on Nim and Odin.
- **A388 (#342):** in a task, two loops whose variable has the same name shared one slot. Nim
  answered 90 where 66 was right, and said nothing.
- **A389 (#343):** a member of an object, or a generic fn, that waits stopped the program.
- **A390, A393 (#344, #347):** `let r = fetch` and a bare `rest`, with nothing to give them, were not
  seen as calls that wait.
- **A391 (#345):** D did not build a loop in a task that fills one list from another.
- **A392 (#346):** each read leaked its buffer on Odin and D. 20,000 rounds left 377 MB on D, now 4.

The server was then left under load on each backend: 40 users, 39,000 texts and 300 visits. None was
lost or out of order, and after 36,000 texts memory stands still.

## Stage 2: friction

- **A member that changes its object cannot be called on an element** (#340), again: every handler of
  `Door` takes the link out, changes it and puts it back.
- **`x.m {..}` inside a payload** (#337) and a literal before one (#338) are refused with a message
  that does not say why.
- **There is no `+` for lists.** `append` in `std.iter` does it, and nothing points there.

## Stage 2: what it was worth

The order of closing is where servers go wrong. Here it is one `match` over five states, and the
actor around it has no lock and no wait.

## Stage 1

It is six modules and about 870 lines. It is the first program whose records hold another
module's sums, and whose objects call each other's members across modules. That is where the
compiler broke.

## Compiler bugs it found, fixed (pinned in `tests/suites/known_bugs.nim`)

- **A220:** `self.a.stop` ran another object's `stop`: a member given nothing was looked up by name.
- **A221:** `xs[i] = v` with `v` still in use stored `v` itself, not a copy: freed twice. A crash on
  Nim, silent on Odin and D. It needed no states and no modules, and was on `main`.
- **A222:** a member that keeps its argument, called from another module, freed what the caller still
  held. Within one module the same member did not build on Nim.
- **A223:** a field that two states share, moved out of the second state, was emptied in the first.
  Nim and Odin stopped; D wrote over another field. New with states in signatures.
- **A224:** Odin did not build a `match` on one parameter that moves a field out of another.
- **A225:** Odin did not build `==` on a sum whose payload holds a sum or a record.
- **A226:** Nim did not build a `Seq` of an object that holds a sum of a module not imported here.
- **A227:** Nim did not build two members that call each other.
- **A228:** A222 again for an actor's member, found by looking for the same fault elsewhere.

## Closed by a rule: a login copied to another session

`self.sessions[0] = self.sessions[1]` compiled, and gave one client the other's login. So did
`{c: old.c, release: ""} Session`, and pushing a copy of a session. Moves were checked, but not whose
state it was. Ruled since: a state belongs to the object it is in (TK-TR03). The server needed no
change: it takes a session out, changes it and puts it back where it was, which is what the rule allows.

## Friction

1. **A member that changes its object cannot be called on an element** (TK-TY13), so
   `self.sessions[i].hangUp` is three lines: take the session out, change it, put it back.
2. **A call inside a payload is refused** (TK-PA13, by design): a `let` each time.
3. **A handler has to `match self.c` again after changing it**, to read the new state's data.
   Reading straight from the result of `beginAuth` would do, had it a name of its own.

## What the states were worth

17 of Mumble's 27 handlers open with a macro that checks the sender is logged in, and one that forgot
it would compile. Here that check is the type of `c`, and the handlers have none. The session id a
message carries is never trusted either: `sendText` and `relay` can only name the sender from `c`.
