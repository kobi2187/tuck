# mumble-server — findings (2026-12-22)

Stage 1 is six modules and about 870 lines. It is the first program whose records hold another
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
