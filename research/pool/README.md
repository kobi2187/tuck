# The M:N pool spike (#222)

Before building `--actors:pool`, this spike measures how actors should share
N worker threads, and checks the state machine that keeps one actor on one
worker at a time. It is not wired into the compiler.

| file | what |
|---|---|
| `pool_spike.nim` | five schedulers, each chosen at compile time, plus the benchmarks and the checks |
| `build.sh` | builds one binary per mode (`OUT=dir ./build.sh [extra nim flags]`) |

Run a binary with no argument for every benchmark, or with `pp`, `thr`,
`fan16`, `fan256`, `mesh`, `fair` or `stress`, and optionally a worker count.

## The five modes

| mode | what |
|---|---|
| `single` | every actor on main's thread, one ready FIFO, no atomics (today's `--actors:single`) |
| `thread` | one OS thread per actor: spin with an adaptive budget, then park on a condvar (today's `--actors:thread`) |
| `poolA` | N workers, ONE shared run queue |
| `poolB` | N workers, a queue per worker, an inject queue for main, stealing |
| `poolBL` | `poolB` plus a LIFO slot: the actor a turn readies runs next on the same worker, and the slot is not stolen |

## Results (2026-12-31, 4-core cloud VM, clang, `-d:release`, 4 workers; medians of 5)

| workload | single | thread | poolA | poolB | **poolBL** |
|---|---|---|---|---|---|
| PP: ping-pong, 40k round trips | 0.4 ms | 67.5 ms | 73.3 ms | 58.9 ms | **5.8 ms** |
| THR: ring of 6, 60k hops | 0.6 ms | 794.7 ms | 53.4 ms | 45.9 ms | **4.4 ms** |
| fan-out, 16 actors x 2,000 messages of CPU work | 19.4 ms | 154.6 ms | 6.2 ms | 5.9 ms | **6.7 ms** |
| fan-out, 256 actors x 125 | 19.3 ms | 253.1 ms | 6.3 ms | 6.2 ms | **5.9 ms** |
| mesh: 64 actors, 256 tokens in flight, 200k hops, no work | 1.1 ms | 21.1 ms | 11.2 ms | 3.5 ms | **3.5 ms** |
| mesh, with work per hop | 123.7 ms | 57.2 ms | 41.0 ms | 36.6 ms | **38.7 ms** |

The spike's `thread` mode is faithful to the real runtime: Savina's threadring
built by `tuck b --release --actors:thread` takes 809 ms against the spike's
795 ms.

### What the numbers say

* **`poolBL` beats `thread` on every row**: 12x on ping-pong, 180x on the
  ring, 23-43x on fan-out, and 1.5-6x on the mesh.
* **The LIFO slot is the whole latency result.** Without it, a chain of
  single messages crosses a core at every hop (`poolB`: 59 ms ping-pong); with
  it, the actor a turn just woke runs next on the same warm core (5.8 ms).
  On the parallel rows it costs nothing.
* **One shared queue (`poolA`) loses** wherever many actors are readied at
  once (mesh without work: 11.2 ms against 3.5 ms), because every ready goes
  through one lock.
* **`single` stays best when there is nothing to run in parallel**: a chain of
  one message in flight, or messages with no work. Pool does not replace it;
  it replaces `thread`.
* **With work to share, pool uses the cores**: 3.2x `single` on the mesh with
  work, 3.3x on fan-out, on 4 cores with main also running.

## Choice: `poolBL`

Per-worker queues, an inject queue for sends from outside the pool, stealing,
and a LIFO slot. Two rules keep it fair. The `fair` run below found both:

1. **An actor that used its whole turn goes to the back of the SHARED queue**,
   not its worker's own. On its own queue a backlog came round again before
   the inject queue was ever read, so one busy actor held back everything main
   sent: 100 light actors finished at 31 ms, with the backlog, instead of
   0.3 ms.
2. **The LIFO slot runs at most 3 times in a row, and every 61st take reads the
   inject queue first.** These are Tokio's numbers. Two actors handing one
   message back and forth would otherwise keep their worker forever.

`fair` on one worker (100 light actors behind a 10,000-message backlog), last
light actor done at: `single` 0.28 ms, `poolA` 0.50 ms, `poolB` 0.32 ms,
`poolBL` 0.47 ms. The backlog itself finishes at about 31 ms in every mode.

## The state machine, and S2 (the races)

One atomic word per actor: `IDLE`, `QUEUED` or `RUNNING`.

* **send**: put the mail, full fence, and if `IDLE`, CAS `IDLE -> QUEUED` and
  push. Two racing senders queue it once: only one CAS wins.
* **turn start**: `QUEUED -> RUNNING`. Only the worker that popped it holds
  `QUEUED`, so the actor never runs on two workers.
* **turn end**: mail left means `QUEUED`, to the back of the shared queue.
  Otherwise `IDLE`, a full fence, and **look again**: if mail came, CAS
  `IDLE -> QUEUED` and push.

A send that reads `RUNNING` does nothing and relies on that second look, so
there is no "notified" bit. A CAS after an ABA (`IDLE`, run elsewhere, `IDLE`
again) can queue an actor with an empty mailbox. That is a turn that handles
nothing: harmless.

**Checked:**

* **Stress.** `stress` runs 200 rounds of 32 actors x 50 messages, the mail
  checked for order (each actor sees 1, 2, 3, ...) and for loss (a lost
  wakeup hangs the run). It passes in every mode.
* **The window, widened.** `-d:DelayNs=2000` adds 2 µs between the last look
  at the mailbox and the `IDLE` store. A send landing there reads `RUNNING`.
  All three pools pass with it.
* **The control.** `-d:noRecheck` removes the second look. With the delay,
  stress HANGS on all three runs (exit 124), so the test does catch the bug.
  With the delay in the wrong place, after the `IDLE` store, the control
  passed by luck: the window has to be the one between the look and the store.
* **ThreadSanitizer** (gcc; clang's runtime is not installed here) is clean on
  every workload. Before that, it found one data race: the queue's unlocked
  "is it empty?" peek was a plain read beside locked writes. It is now an
  atomic relaxed load, as the real runtime's must be.

## S3: the threadvar audit

What a turn may touch, in all four runtimes, and what pool needs of it.
Batch staging is left out, because pool does not combine with `batch` in the
first cut.

| state | Nim | Odin | D | C | under pool |
|---|---|---|---|---|---|
| frame ready list | `slHead`/`slTail` | per thread | `TuckPerSide` | `my.first/last` | per WORKER: a frame a turn readies runs on that worker |
| frame freelists | `tuckSlFreeList` | per thread | per thread | `tk_alloc` | per worker. A frame freed on another worker joins that worker's list; cross-thread frees were made safe in #20 |
| helper stacks | `slIdleWorkers` | per thread | per thread | `my.idle_workers` | per worker. Only pinned actors use them |
| reactor, fd waits, timers | `globalEventLoop`, `fdWaits` | `@(thread_local)` | `gLoop` | `my.epfd`, `fd_waits` | per worker. A pinned actor's waits are on its home worker |
| turn counter | `tuckCalls` | per thread | per thread | `my.calls` | per worker |
| driver depth | `tuckSlDriving` | `tuckSlDriving` | `tuckSlDriving` | – | per worker |
| the actor being served | `gMySlot`, `gHandling`, `gFrameActor` | per thread | per thread | `on_main` | per ACTOR: set at every turn's start, cleared at its end |
| line and log buffers | `readBuffer`, `tuckLogPending` | `tuckLogPending` | – | `said`, `printed` | per worker. A pure handler finishes its line within its turn |
| arenas | – | `tArenaHeld` | – | – | per worker, a cache in front of a shared depot |
| actor slots, stop, signals, offload pipe | shared | shared | `__gshared` | shared | shared, as today |
| library side, `tuckActorThread` | per thread | `onActor`, `ownSide` | – | `ours`, `looked` | n/a: pool refuses `--lib` |

**The result:** nothing in the table breaks when a PURE actor moves between
turns. A pure handler cannot pause, so it leaves nothing open on any worker
once its turn ends. The pool only has to set the per-actor row at each turn's
start. The C runtime already keeps its per-thread state in one struct, `my`,
which is the shape the other three need for a worker.

## Walked through, not run: pinned actors, `waitUntil`, exit

* **A pinned (impure) actor, its handler waiting on a socket, sends arriving
  from three workers.** Its slot names a home worker. A send that queues it
  pushes to the home worker's own queue, which any thread can push to, and
  wakes THAT worker. While its handler is paused, the actor stays `RUNNING`,
  so one message at a time still holds. Sends meanwhile only add mail and
  rely on the end-of-turn look. The paused frame waits in the home worker's
  reactor, and the worker runs other actors meanwhile.
  **This changes the design.** A worker cannot sleep on one shared condvar,
  because it would not hear its reactor. Each worker sleeps in its OWN
  reactor (`epoll_wait`, as thread mode's `napInReactor` does), with a bell
  fd to ring. "Wake one worker" is a write to one sleeping worker's bell, and
  a pinned actor's wake rings its home worker's.
* **`waitUntil` from main, with a predicate reading two actors (#221).** It
  registers on the actor's slot as today, and queues the actor so that a turn
  looks at it. The predicate runs on whichever worker drains that actor, at
  the end of a turn. The watchers of #221 "wake" the slot that holds the
  predicate by queueing it. Reads of another actor's fields are the same
  unlocked reads thread mode already makes, so nothing changes.
* **Exit while a pure actor is mid-turn on another worker.** One atomic
  `busy` counts actors that are `QUEUED` or `RUNNING` and frames that are
  ready or waiting. It is incremented before a push and decremented after a
  turn ends `IDLE`, as the C runtime's `busy` already is. Main waits for zero,
  then looks at every mailbox once: a send main made itself is in before it
  looks.
