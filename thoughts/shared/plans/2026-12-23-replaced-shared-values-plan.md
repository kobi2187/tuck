# Freeing a value that others may be reading (#277, #281, audit C2)

Status: Part 1 (slab cells) is built, 2026-12-23. Part 2 (actor fields) is next.

Ruled by the owner the same day:
- code outside an actor may not write its fields (#283);
- reading a public field from outside is allowed and takes no lock;
- reading a text, list or record of another actor may wait until that actor
  finishes its current message; a number never waits;
- a match arm that reads the old variant's fields after its subject may have been
  replaced is refused (#284).

## The rule

> **The owner frees the old value as soon as it is replaced. Whoever still needs
> it has a copy, made before it could be replaced.**

For values one body owns, #267 already does this. What is left is the storage
that more than one part of a program can name: slab cells and actor fields.

## What was tested

Probes on Nim, Odin and D, on `7544a12`.

| case | today |
|---|---|
| a cell's text passed to a fn that `set`s the cell | Odin, D: freed memory is read (#281) |
| the same, but another **task** `set`s it while the fn waits | Odin, D: the same |
| the same, but through a fn value (`act: :wipe`) | Odin, D: the same |
| `for x in r.items:` whose body `set`s the cell | Odin, D: the same |
| `match r.sh:` whose arm calls a fn that `set`s the cell | Odin: the same |
| a cell's list passed to a fn that `free`s the cell | all three |
| the same loop over a local, an object's field, a handler's own field | correct |
| a cell's text handed to a new task; `let x = r.items[1]` | correct (copied) |
| reading `Log.name` while the handler replaces it | Odin ~1,700, D ~1,000 wrong reads in one run; Nim 0 there, but nothing protects it |
| reading a record of four `int`s the same way | wrong on all three |
| `Log.name = "zz"` in `main` | accepted |

So freeing on replacement does not create these faults. It makes them common:
in emitted Odin patched by hand, freeing at once gave about 1,000,000 wrong
reads a run. With a short lock around the swap and around the read it gave 0,
and memory stayed at 13 MB instead of 93.

**The lock's price:** about 8 ns for each replaced value when nobody reads, and
about 4x for a handler that does nothing but replace a text while another thread
does nothing but read it.

**Who pays it:** in 335 `.tuck` files with 61 actors, 47 actor fields read from
outside are a plain number or `bool`. Two are not: an enum, and the order book in
`benches/apps/matching_engine.tuck`, read once at the end.

## Ideas that do not work

- **Copy only if the called fn changes the slab.** Misses the task, the fn
  value, the loop and the match above.
- **Generations.** They say whether a cell was handed on to someone else. Here
  it is still the same cell, and only the text in it was replaced. Raising the
  generation would break every good reference to the cell.
- **Keep old values until the message ends.** A reader on another thread can
  outlast the message, and a wait can last for ever.
- **Refuse such reads from outside.** A send has no reply, so this read is how
  `main` gets a result back (`Book.st`).
- **A lock around each change and each read.** It works (measured above), but
  every handler pays for it, a change in place needs the lock for its whole
  statement, and an actor is meant to need no locks.
- **Publish a copy after each message.** Copies the whole order book per order.

## Part 1: slab cells (#281, half of #277) — built

What building it changed in the plan below:

- **The question is asked per field, not per slab** (`compiler/cell_changes.nim`).
  A tree walk that sets `r.depth` does not make `for c in r.kids` copy its list.
- **Plain records and arrays need the copy too.** A record of five numbers goes to
  a fn by its address, so Nim and Odin read the replaced one (9 instead of 1).
- **Matches are refused, not copied** (step 4; `compiler/arm_subject.nim`,
  TK-SC05). The same goes for a store in the arm itself, which read rubbish on
  Odin and D.
- **A value that may move or replace the place it is stored in is computed first**
  (#286), and an interface call's arguments are taken once for all its arms (#287).

A cell lent to a call, a loop or a match is **copied first if, before the lend
ends, something may change that slab, or the task may wait.** Otherwise it is
lent as today, for free.

Why that is enough: only the slab's owner may touch it (TK-AC08), and tasks
switch only at a wait. So during the lend a cell can change only through a call
made inside it, or through another task during a wait.

1. **One question, in one place.** `eval_order` has `writesSlab` and
   `changesSomething`. Move them to a module of their own that answers "may this
   call change this slab, or wait?", per slab, with these gaps closed:
   - a call through a fn value or an interface counts as every fn it could be
     (`slab_owner` already follows fns named as values);
   - a store through a reference counts as a change of that slab.
2. **Arguments:** `eval_order` protects what is read earlier in the expression,
   but not the call's own arguments. Copy those that are only lent.
3. **Loops:** `walkCopy` (`ownership_views`) copies a list its body changes, but
   looks at names, and a cell changes without its name. Ask question 1.
4. **Matches:** the arm must see the value that was matched, so the subject is
   copied first when the arms may change the cell. Reading "the cell as it is
   now" is wrong: if its variant changed, the arm reads a text where a number
   is (Nim stops, D crashes, Odin reads rubbish). Plain objects have that fault
   today (#284).
5. **Then free on replacement** in `r.name = ..` and deeper paths: build the new
   value, take the old one out, store, free. In that order, `r.name = r.name + "x"`
   and `r.name = other.name` with both naming one cell are right.

## Part 2: actor fields (C2, the other half of #277)

The mailbox makes a *send* safe. A read of `Log.name` from `main` does not use
it: it goes straight to the actor's memory, on `main`'s thread, while the handler
may be replacing the value.

- **A number, a `bool`, a plain enum:** one machine word. Read directly, as today.
  No lock, no wait.
- **A text, a list, a record:** the actor makes the copy itself, on its own
  thread, between two messages, and hands it to the reader. No lock.

The second is what `Actor.pingUs` does now: a request is a word in the actor's
slot, not a message, so it passes everything waiting in the queue, and the actor
answers it between messages (`tuckPingUs`, one load and one compare per message).
Here the answer carries a value.

1. **Refuse a write from outside** (ruled; #283), pointing to `send`.
2. **The request:** the reader names the part it wants (`Book.st.trades` copies
   one number), wakes the actor, and waits as `pingUs` does: a task lets other
   tasks run. The index in `Log.items[f()]` is worked out first.
3. **Handlers do not change.** Only the actor's thread ever touches the actor's
   state, so `st = {b: st, ..} applyBuy` still updates in place, and nothing is
   paid when nobody reads.
4. **An actor waiting for an answer also gives answers,** so two actors reading
   each other do not wait for ever. The same holds while it waits for room in a
   full mailbox.
5. **An actor reading its own field by name** (`Log.name` inside `Log`, or in a
   `waitUntil` predicate it runs) reads directly.
6. **`--actors:single` and one-core boards:** one thread, so the reader copies
   directly.
7. **Then free on replacement** in every actor field. The actor is the only one
   that can be reading.

What a reader gets: the value as it was between two messages, never half-way
through one. That is more than the spec promises.

**The price:** the reader waits for the current message to finish. A handler that
never ends would never answer, so this read is not for watching one work. A
number is, and still costs nothing.

## Order, and how each step is proved

| step | proof |
|---|---|
| 1a. Copy before a lend that may outlive the value | every failing slab row above becomes a regression test on three backends |
| 1b. Free replaced cell fields | leak probe at 0; `r.name = r.name + ..`; two references to one cell |
| 2a. Refuse writes from outside | a new diagnostic with `tuck explain` text; examples unchanged |
| 2b. The actor answers reads, nothing freed yet | the two race programs give 0 wrong reads on three backends, in all three actor modes; two actors reading each other finish |
| 2c. Free replaced actor fields | the race programs again, and flat memory over 3 million messages |

Each step is its own commit. 1a and 1b are one pull request, 2a to 2c a second.

**Speed limits:** `matching_engine`, `slabtrees` and `richards` within 5% of
before on each backend.

## Checks still to make while building

- An extern that lends a view of its argument (`[view: x]`): the view outlives
  the call, so the lend does too.
- An actor part restarted by its supervisor: the resets must run on its thread.
- Values freed at exit while an actor's thread still runs.
- Stackless tasks (`TUCK_CONCURRENCY=stackless`): the copy must live in the frame.

## Not included

Single numbers read across threads stay as they are.

A contiguous slab that grows while a member writes an object in one of its cells
still loses that write (#291). A guard (`if r.o.ok:`) still survives a call that
clears the field (#290).
