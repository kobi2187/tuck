# Resources as connections: design, 2027-01-02

Status: agreed with the owner on 2027-01-02. It replaces the move-only
(`[handover]`) handles of 2026-12-30, for resources.

**Principle: friendly and simple.** There are no ownership or memory rules to
learn. Tuck is hard to get wrong because the runtime and the checker catch the
mistakes, not because the programmer has to master idioms. The model matches
reality: the OS already holds the socket, and the program names it.

## 1. Five rules

1. **A resource lives in its kind's table, and code names it.** A handle is a
   small plain value (a slot and a generation). It is copied like an int:
   stored, passed, sent to an actor. There is no `@` and nothing to give back.
2. **Each task that uses a resource is connected to it,** on first use. For a
   stream, the connection carries that task's own position.
3. **`finish` ends your own connection.** The last connection out closes the
   resource, and its closing fn runs once. A task's connections end when the
   task ends. `main`'s end at the program's end.
4. **Only the kind's own module touches the object's insides.** Everyone else
   uses its fns (`readLine`, `sendAll`, `waitFor`), so `.fd` never leaves the
   library. The checker enforces this.
5. **Each operation on a resource is whole.** A fn of the kind's module that
   works on an entry holds it for the call.

### 1.1 When a task is connected

A server shows why rules 2 and 3 need this section:

```tuck
for true:
  let c = {l: listener} acceptOne     # main acquires the client's socket
  {c: c.value} serveClient            # a task per client
```

If acquiring connected `main` for good, no client socket would close until
`main` ended: the fork-server bug, where the parent forgets its copy. If
acquiring never connected, a singleton acquired in `main` would close as soon
as the last task using it ended. So:

- **A task is connected when it acquires a resource, uses it, or receives it**
  (as a task's parameter, or in an actor's message).
- **Giving a handle to a task or an actor at your last use of it gives them
  your connection.** This is the same last-use analysis that decides moves for
  values. In the loop above, `main` never touches `c` again, so the task holds
  the only connection, and the socket closes when the task is done.
- **Using the handle after giving it keeps you connected.** Both sides share
  it, and it closes when both are done.
- **A singleton is reached by name and never given away,** so the connection
  `main` has from acquiring it lasts to the end.

In one sentence, for the user: **whoever still needs it keeps it open.**

### 1.2 Holders: who is connected (built in)

Whoever is connected to a resource is its **holder**: a task, an actor, or
another resource. `Holder` is a built-in type, the one registration id for
every kind. The runtime makes one for each task, actor and resource entry, and
the user never constructs one. A registration is the pair (entry, holder): a
holder is connected to an entry at most once.

It is built in because only the runtime knows which task is running, and only
the compiler can connect a task at a hand-off (1.1), or see that a resource's
object holds another's handle.

- **A resource can hold another.** A TLS session holds the socket under it, a
  pipeline stage holds its source, a mounted volume holds its disk. The
  compiler registers this from the field's type. **So closing order is
  deterministic:** a resource closes only after every resource holding it
  has. A cycle never closes on its own; the program's end closes it, and
  `OPEN RESOURCES` names it.
- **A kind may keep state per holder, and run a fn when one leaves.** This is
  how a stream keeps each reader's position, and how a database could keep a
  transaction per holder. Inside the kind's module, `h.mine` is the calling
  holder's state:
  ```tuck-rejected
  resources:
    pipe = Pipe [per_holder: Reader, leave: :dropReader]
  ```
  When a holder leaves, `leave` runs for it. When the last one leaves, the
  closing fn runs.
- **A kind may declare one holder at a time** (a raw terminal, a lock file, a
  device that can't be shared). A second holder connecting gets `Busy`, which
  names who has it.
- **Reports name holders:** "held by `serveClient` #12, acquired at line 40".

### 1.3 Sharing is normal

Many real programs use one resource from several tasks:

- a TCP connection with a reader task and a writer task;
- one UDP socket for every client (Mumble's voice);
- a child process with one task writing its stdin and another reading its
  stdout (from one task, that is the classic pipe deadlock);
- one database or log file for every request handler;
- a file read by several workers at their own offsets;
- a listener shared by several accepting tasks;
- a pipeline's branches.

Rules 2 and 5 are what make these safe: each holder has its own position, and
no message or line is ever interleaved.

## 2. One fn cannot botch it for the other parts

| What a careless fn might do | Why it can't hurt others |
|---|---|
| Close the resource under them | `finish` ends only its own connection, and the others stay open |
| Take bytes another part was waiting for | Each task reads at its own position |
| Interleave its writes into another's message | Each operation is whole |
| Corrupt the object's state (`fd`, position) | Only the kind's module can change it |
| Use it after it closed | The generation no longer matches, so the name answers `Closed` (`match h: Open/Closed`, or the library fn's own error), never another object. The fd-reuse bug class stays closed. |
| Leak it | Its task's connections end with the task. The checker reports a path that never finishes where it can see one (TK-RS12), and `OPEN RESOURCES` at exit names anything left, with where it was acquired. |
| `finish` twice | TK-RS13 where the checker sees it. At run time the second one does nothing: that task is no longer connected. |
| A full table | The library closes the object through its own closing fn and returns its error's `Full`. |

## 3. A singleton is a kind with one entry: the kind's name is its handle

```tuck
resources:
  store = Db [single]

fn main() -> int [io, resource: store]:
  acquire {path: "app.db"} openDb, store, :closeDb     # once, at start
  ...

fn addUser({name: str}) -> !void [io, resource: store, error: DbError]:
  return {db: store, sql: "INSERT INTO users(name) VALUES (?)", params: [name]} run
```

- Nothing is threaded through: any fn that says `[resource: store]` reaches it
  by name.
- Before it is acquired, or after its last connection ends, `store` answers
  `Closed`, like any handle.
- **Mocking:** a test acquires a different object into `store`, such as an
  in-memory database. Code that uses `store` can't tell the difference.

## 4. Streams and pipelines

A stream is a resource, and so is every buffer in a pipeline. The same table,
the same closing fns and the same reports apply to them.

```tuck-rejected
fn rip({track: int, name: str}) -> !void [io, resource: pipe, error: RipError]:
  let pcm  = {track: track} cdda                            # a source: 2352-byte sectors
  let wav  = {s: pcm} toWav                                 # a stage
  let mp3  = {s: wav, kbps: 192} mp3Encode [buffer: 8 MB]   # 4608 bytes per frame
  let flac = {s: wav} flacEncode [buffer: 2 MB]             # a second branch off `wav`
  let a = {s: mp3,  path: name + ".mp3"}  saveTo
  let b = {s: flac, path: name + ".flac"} saveTo
  return {all: [a, b]} finished
```

### 4.1 Readers register

- **Starting a stage from a stream registers a reader at that point.** Each
  reader has its own position, so a source or stage can have several branches.
  Each branch sees every byte from where it joined (ruled 2027-01-02: a branch
  is a tee).
- **Each task reads at its own position (rule 2).** Inside one task, fns
  share that position, as sequential code does: a helper that reads the header
  leaves its caller just after it. A stage is a task, so a branch is simply
  another task connected to the same stream.
- **A reader confirms a chunk by asking for the next one.** The runtime does
  this, so there is no call to forget. When a stage ends, its reader is
  removed.
- **Nothing flows until a sink starts.** Building the graph is naming the
  pieces.

### 4.2 The buffer is a deque

- It holds the bytes from the slowest reader's position up to the writer's
  position.
- Bytes every reader has confirmed are dropped from the front.
- **Each stage declares its unit.** `cdda` writes 2352 bytes at a time and
  `mp3Encode` reads 4608. The buffer's floor is the writer's unit, plus the
  largest reader's unit, minus one. Below that, the writer and a reader would
  wait on each other forever.
- **The buffer grows from the floor up to the stage's cap** (`[buffer: N]`,
  ruled 2027-01-02: per stage). A cap below the floor is a compile error that
  names both stages' units. Where units are known only at run time, the same
  check runs when the stage starts.

### 4.3 When branches drift apart

When the cap is reached because one branch is far behind another:

- **If the source can be read again** (a file, a CD, a `mem` stream: its
  provider offers `readAt`), the buffer drops the middle. It keeps a window
  around each reader and evicts the span between them, and the slow branch
  fetches that span again when it gets there. Nobody waits.
- **Otherwise** (a socket, a live process), the fast branch waits for the slow
  one (ruled 2027-01-02: the slowest sets the pace). Memory stays bounded and
  nothing is lost.
- **Later:** a stage with no `[io]` effect is pure, so the runtime could in
  principle recompute its output instead of waiting. This needs a map from
  output offsets to input offsets (compressed frames make that hard), so it
  stays out of the first version.

### 4.4 Ending and failing

- **A source that ends:** each stage drains what it has, then ends its output.
  The sink's closing fn flushes its file complete.
- **A stage that fails:** its output pipe is finished with the error. Each
  sink downstream reports it. Upstream stops, because nobody is reading.
- **In both cases,** every entry's closing fn runs once and the table ends up
  empty. Anything left would be named by `OPEN RESOURCES`.
- **A branch that goes nowhere** (no sink) is reported by the checker, as a
  handle that is never finished is (TK-RS12).

### 4.5 One set of stream algorithms

```tuck
group Stream:
  fn pull({s: Self, max: int}) -> !Seq[u8] [io, error: StreamError]
  fn put({s: Self, data: Seq[u8]}) -> !void [io, error: StreamError]
  # optional: a source that can be read again
  fn readAt({s: Self, at: u64, max: int}) -> !Seq[u8] [io, error: StreamError]
```

- `readLine`, `readExactly`, `readAll`, `writeAll` and `copyTo` are written
  once, over any stream.
- The providers are a socket, a child's pipes, a file, a `mem` stream, and a
  pipe between stages.
- A test builds the same pipeline with `mem` as its source.

### 4.6 What the programmer never does

They never size a buffer by hand below what the stages need, never free one,
never lock one, and never confirm a chunk. What they may do: set a stage's cap,
and `finish` a stream early to abandon a branch.

## 5. The library kinds

| Kind | Object | Closing fn | Notes |
|---|---|---|---|
| `tcp` | a connected socket | close | `dial`, `acceptOne` |
| `listener` | a listening port | close | `serve` |
| `child` | pid and pipes | close stdin, wait if not yet reaped, close the rest | `waitFor` answers and records the status, and the handle stays usable (to read the last of stderr); `signalTo` after the end answers false |
| `db` | an sqlite connection | `sqlite3_close` | statements stay inside one call |
| `mem` | bytes and a position | nothing | a stream, and the mock |

- Each kind has no cap by default. An app that wants a budget writes
  `tcp [cap: 64]`.
- The raw fd stays inside its module. The library offers everything callers
  need (a read with a deadline, `sendAll`), so nobody reaches for `.fd`.

## 6. What changes in the compiler

- **Resource handles stop being `[handover]`.** `@h` on a handle is refused
  with a plain fix: "a handle is a name, write `h`". `[handover]` stays, only
  for types a programmer marks (`takeOut` values).
- **Connections (rules 2 and 3).** Each table entry keeps the tasks connected
  to it. `finish` ends the caller's connection, the closing fn runs when the
  last one ends, and a task's end ends its connections.
- **Rule 4.** Reading or writing `h.field` outside the module that declares
  the kind is refused, with a fix naming that module.
- **Rule 5.** A call of a fn of the kind's module, on an entry, holds the
  entry's lock for the call.
- **`[single]`.** The kind's name is a value of its handle type. It has a cap
  of 1, and any fn that declares the kind can reach it.

## 7. Order of work

**Who is responsible for what (ruled 2027-01-02).**

- **Safe and hard to get wrong is the language's and the compiler's job.**
  Connections, holders, close order, whole operations, the checks: none of it
  is left to a library's discipline or to the user's care.
- **Reaching the outside world is the stdlib's important functionality:**
  files, TCP and UDP sockets, listeners, child processes, stdio and devices.
  It comes first.
- **Ergonomics come later,** built on top as ordinary Tuck: helpers,
  abstractions, formats, specific algorithms.

1. Handles as plain names. `Holder`. Connections: connect on acquire, use or
   receipt; hand-off at last use; `finish` ends yours; last out closes; a
   task's end ends its connections. On all four backends.
2. Resources holding resources, with the close order that follows. State per
   holder and `leave`. One holder at a time.
3. Rule 4 (only the kind's module touches the object), rule 5 (whole
   operations), `[single]`.
4. The basic connections on this model: `file`, `tcp`, `udp`, `listener`,
   `child`, stdio, with the `Stream` group and the `mem` kind.
5. Pipelines (the deque, unit floors, caps per stage, refetch).
6. The Mumble server, then `sqlite`, then helpers on top.

## 8. Rulings of 2027-01-02

- A resource is fetched from its table by name, not threaded through fns; a
  fn may make a mock one.
- The user writes no Rust-like idioms. Tuck is friendly and simple, with no
  hard-to-figure memory rules, and hard to get wrong.
- A branch off a stream is a tee: every branch sees every byte from where it
  joined.
- A slow branch sets the pace. When the source can be read again, the middle
  is dropped and fetched again instead.
- A buffer's cap is set per stage.
- A reader registers when it connects and confirms each chunk by asking for
  the next one. The buffer drops from the front what no branch still needs.
- One fn cannot botch a resource for the other parts that use it.
- Whoever still needs it keeps it open (1.1). The registration id is a
  built-in type, `Holder` (1.2).
- Deterministic closing order: a resource closes after every resource that
  holds it.
- Safety is the language's and compiler's responsibility. Reaching the
  outside world is the stdlib's important functionality. Ergonomics come
  later, on top.
