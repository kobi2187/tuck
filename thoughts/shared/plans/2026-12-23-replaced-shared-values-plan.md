# Freeing a value that others may be reading (#277, #281, audit C2)

Status: proposal, 2026-12-23. Waiting for the owner on the two questions at the end.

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
- **Lock for a whole message.** Reading would wait for a long handler to end,
  and two actors reading each other would wait for ever.
- **Publish a copy after each message.** Copies the whole order book per order.

## Part 1: slab cells (#281, half of #277)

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
4. **Matches:** Odin's `callsChangeIt` gets the same question, so an arm reads
   the cell as it is now, as #278 does for locals.
5. **Then free on replacement** in `r.name = ..` and deeper paths: build the new
   value, take the old one out, store, free. In that order, `r.name = r.name + "x"`
   and `r.name = other.name` with both naming one cell are right.

## Part 2: actor fields (C2, the other half of #277)

A field is **guarded** if it is read from outside its actor and is more than one
machine word (a text, a list, a record). Only guarded fields change.

1. **Refuse a write from outside** (question 1). Everything below depends on the
   actor being the only writer: that is what lets a handler read its own fields
   without the lock.
2. **A read from outside is always a copy,** taken under the actor's lock, of the
   smallest part asked for (`Book.st.trades` copies one number). The index in
   `Log.items[f()]` is worked out before locking.
3. **A handler's store:** build the new value, lock, swap, unlock, free the old.
4. **A change in place** (`push`, `items[i] = v`, a member of the field, and
   `st = {b: st, ..} applyBuy`, which updates the book without copying it):
   - if nothing in the statement can wait, send, or read a guarded field, the
     lock is held for that statement, and it stays as fast as now;
   - otherwise it works on a copy, and only the final store is locked.
5. **Unlock on every way out,** including an error passed up from the statement.
6. **`--actors:single` and one-core boards** need no lock. The copy stays, as a
   value read before a wait can be replaced during it. Boards that run actors on
   two cores use the mailbox's lock.
7. **Then free on replacement** in every actor field.

Why it cannot lock up: nothing done under the lock can wait or take another
lock, so nobody holds one while asking for one.

What a reader gets: each field is whole, from some recent moment, as the spec
promises. Two fields read one after the other may be from different moments, as
today.

## Order, and how each step is proved

| step | proof |
|---|---|
| 1a. Copy before a lend that may outlive the value | every failing slab row above becomes a regression test on three backends |
| 1b. Free replaced cell fields | leak probe at 0; `r.name = r.name + ..`; two references to one cell |
| 2a. Refuse writes from outside | a new diagnostic with `tuck explain` text; examples unchanged |
| 2b. Locked reads and stores, nothing freed yet | the two race programs give 0 wrong reads on three backends, in all three actor modes |
| 2c. Free replaced actor fields | the race programs again, and flat memory over 3 million messages |

Each step is its own commit. 1a and 1b are one pull request, 2a to 2c a second.

**Speed limits:** `matching_engine`, `slabtrees` and `richards` within 5% of
before on each backend. If `matching_engine` is slower, step 4 is not keeping the
update in place.

## Checks still to make while building

- An extern that lends a view of its argument (`[view: x]`): the view outlives
  the call, so the lend does too.
- An actor part restarted by its supervisor: the resets must take the same lock.
- Values freed at exit while an actor's thread still runs.
- Stackless tasks (`TUCK_CONCURRENCY=stackless`): the copy must live in the frame.

## Not included

Single numbers read across threads stay as they are.

## Questions for the owner

1. **May code outside an actor write its fields?** Today `Log.name = "zz"` in
   `main` is accepted. Suggested: refuse it and point to `send`. No program in
   the repository does it.
2. **May reading a text, list or record from another actor wait briefly?** It
   waits at most for the one statement that is changing the field. Suggested: yes.
