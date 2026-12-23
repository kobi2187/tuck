# Safer logic: writing the rules into the types

How to use `transitions:`, `identity:`, state-typed parameters, `takeOut` and `@`
together, and why they are the way they are. The exact rules are in
`LANGUAGE-OVERVIEW.md` §6; this is the guide.

Every example comes from one small program, `examples/49-chat-door.tuck`: people
connect to a chat server, wait, log in and talk. `tests/suites/safer_logic.nim`
makes each mistake shown here in that program and expects the compiler to refuse it.

1. [The problem](#1-the-problem)
2. [Three sentences](#2-three-sentences)
3. [Building it, one step at a time](#3-building-it-one-step-at-a-time)
4. [Moving whole things: `takeOut` and `@`](#4-moving-whole-things-takeout-and-)
5. [Decisions are data](#5-decisions-are-data)
6. [How to design with this](#6-how-to-design-with-this)
7. [Why it is built this way](#7-why-it-is-built-this-way)
8. [What it does not do](#8-what-it-does-not-do)
9. [When the compiler refuses](#9-when-the-compiler-refuses)

---

## 1. The problem

Most security bugs in servers are not exotic. A message is handled before the
login. A user id is read on a connection that has none. One client's login ends up
on another client's connection. A closed session is used again.

The usual code keeps a state beside the data, and every function must remember to
look:

```tuck
type ConnState:
  | Open
  | Authed
  | Closed

type LooseConn:
  state: ConnState
  link: int
  user: int                 # means something only when Authed

fn say({c: LooseConn, text: str}) -> int:
  if c.state != ConnState.Authed:     # forget this line once, anywhere...
    return 0
  return c.user + text.len
```

Each check is easy. Never forgetting one, in every function, for years, is not.
So in Tuck the rule is written once, on the type, and the compiler does the
remembering.

## 2. Three sentences

For a type with `transitions:`:

1. **It only changes the ways you listed.** (`transitions:`)
2. **It stays the same one.** (`identity:`)
3. **Its story is its own.** You can't give one connection's login to another.

You can look at it, print it and pass it around as you like. A type with neither
line is plain data, with none of these rules. You ask for them where they matter.

## 3. Building it, one step at a time

Each step is useful alone. Stop where your program has what it needs.

### Step 1: put the data in the state that has it

```tuck
type Conn:
  | Open({link: int})
  | Authed({link: int, user: int})
  | Closed
```

An `Open` connection has no `user`. There is no field to read by mistake.

### Step 2: list the moves

```tuck
type Conn:
  | Open({link: int})
  | Authed({link: int, user: int})
  | Closed
  transitions:
    Open -> Authed
    Open -> Closed
    Authed -> Closed
```

Whatever is not listed is refused. Nothing leaves `Closed`, so a closed connection
cannot come back. Reading `c.user` is now refused too, unless the connection is
sure to be logged in:

```
[TK-SC01]: `c.user` exists only in Conn.Authed, and here `c` can also be Open or
Closed. Fix: `match c` and use `user` in the Authed arm
```

### Step 3: let functions ask for a state

```tuck
type Conn:
  | Open({link: int})
  | Authed({link: int, user: int})
  | Closed
  transitions:
    Open -> Authed
    Open -> Closed
    Authed -> Closed

fn say({c: Conn.Authed, text: str}) -> int:
  return c.user + text.len          # nothing to check: it is logged in

fn talk({c: Conn}) -> int:
  match c:
    Authed: return {c: c, text: "hi"} say
    _: return 0
```

This is the step that pays most. The check moves out of `say` and to its callers,
and a caller that skips it does not build:

```
[TK-SC02]: `say` takes `c` only as Conn.Authed, and here `c` can also be Open or
Closed. Fix: `match c` and call it in the Authed arm
```

Read the signature and you know what a function needs. A result can say its states
too: `-> Conn.Authed | Conn.Closed`.

### Step 4: name who may make the important move

So far any function may write `{link: 1, user: 1} Conn.Authed`. For a login that
is too easy. Name the function on the edge:

```tuck
type Conn:
  | Open({link: int})
  | Authed({link: int, user: int})
  | Closed
  transitions:
    Open -> Authed: finishLogin
    Open -> Closed
    Authed -> Closed

fn finishLogin({c: Conn.Open, ok: bool}) -> Conn.Authed | Conn.Closed:
  if not ok:
    return Conn.Closed
  return {link: c.link, user: 7} Conn.Authed
```

```
[TK-TR02]: Only `finishLogin` may make a Conn.Authed: the `transitions:` of Conn
name who leads to it.
```

To review the security of the login you now read one function. You may list
several (`finishLogin, resume`), and one may be a `pending:` stub while you design.

### Step 5: say which one it is

```tuck
type Conn:
  identity: link
  | Open({link: int})
  | Authed({link: int, user: int})
  | Closed
  transitions:
    Open -> Authed
    Open -> Closed
    Authed -> Closed

fn login({c: Conn.Open}) -> Conn.Authed:
  return {link: c.link, user: 7} Conn.Authed    # the same link: the same one
```

`{link: 99, user: 7}` there is refused: it would turn this connection into another
one. `identity:` is for the fields that answer *which one is this?*: a socket, an
order number, a session id. Everything else is what happens to it.

The compiler never guesses this. A field called `id` is not an identity until you
say so.

### Step 6: nothing to do

The third sentence needs no line of its own. Once a type has `transitions:`, a value
of it stored in one object stays with that object:

```
self.active[i].conn = self.active[j].conn

[TK-TR03]: This gives the Conn of `self.active[j].conn` to `self.active[i].conn`.
Each Conn keeps its own story.
```

This holds through local copies and helper functions, in other modules too. What
you store must come from the same place, or be newly made.

### Tying two types together

A login is a story of its own, with its own type. Two types meet in one function,
and that is where you compare them:

```tuck
type Login:
  identity: link
  | Asked({link: int, name: str})
  | Accepted({link: int, name: str, user: int})
  | Refused({link: int})
  transitions:
    Asked -> Accepted: checkKey
    Asked -> Refused: checkKey

type Conn:
  identity: link
  | Open({link: int})
  | Authed({link: int, user: int})
  | Closed
  transitions:
    Open -> Authed: finishLogin
    Open -> Closed
    Authed -> Closed

fn checkKey({l: Login.Asked, key: int}) -> Login.Accepted | Login.Refused:
  if key != 42:
    return {link: l.link} Login.Refused
  return {link: l.link, name: l.name, user: 7} Login.Accepted

fn finishLogin({c: Conn.Open, l: Login.Accepted | Login.Refused}) -> Conn.Authed | Conn.Closed:
  match l:
    Accepted:
      if l.link != c.link:          # a verdict for somebody else
        return Conn.Closed
      return {link: c.link, user: l.user} Conn.Authed
    _: return Conn.Closed
```

`finishLogin` cannot be called without a verdict, only `checkKey` gives one, and
only `finishLogin` logs anyone in. The one line the compiler cannot write for you is
the comparison, and there is exactly one place for it.

## 4. Moving whole things: `takeOut` and `@`

A state stays with its object, so how does a *session* get from the waiting list to
the active one? You take it out of the first and put it in the second:

```tuck
import seq

type Conn:
  | Open({link: int})
  | Closed
  transitions:
    Open -> Closed

type Session:
  conn: Conn
  said: int

object Server:
  waiting: Seq[Session?]        # a place may be empty
  active: Seq[Session]

  fn admit({self: Self, i: int}) -> bool:
    let @s = {items: self.waiting, index: i} takeOut
    if not s.ok:
      return false              # nobody there: nothing in our hand
    self.active = {items: self.active, value: @s.value} push
    return true
```

- `takeOut` gives you the element and **leaves `none` in its place**. The list keeps
  its length, so other indexes stay right. That is why the list is `Seq[Session?]`:
  its type says a place may be empty.
- **`@s` is the thing itself; `s` only looks at it.** You see each move where it
  happens.
- **It goes to one place.** A second `@s` is refused.
- **It can't be lost by accident.** Every way through must put it somewhere, or say
  `discard @s`.
- Write `var @s` to change it on the way:
  `s.value.conn = {c: s.value.conn, key: key} login`.

```
[TK-TR06]: You took `s` out and never put it anywhere, so it would be lost.
Fix: store `@s`, or write `discard @s` to let it go
```

You need `@` only after `takeOut`. Things you have just made, and everything a
function returns, are stored as always. A list that never gives its elements away
can stay `Seq[Session]`. To trade two places in a list, use
`{items: xs, a: 0, b: 1} swap`.

To close the gaps later, build the list again from what is there:

```tuck
import seq

fn closeGaps({xs: Seq[int?]}) -> Seq[int?]:
  var old = xs
  var kept: Seq[int?] = []
  for i in 0 ..< old.len:
    let @x = {items: old, index: i} takeOut
    if x.ok:
      kept = {items: kept, value: @x} push
  return kept
```

## 5. Decisions are data

Whether something is *allowed* often depends on several things at once. Put that in
a `decision`, and let it answer with an enum. Then `match` on the answer and do the
work there:

```tuck
type Conn:
  | Open({link: int})
  | Authed({link: int, user: int})
  | Closed
  transitions:
    Open -> Authed
    Open -> Closed
    Authed -> Closed

type Ask:
  | Hello
  | Talk({text: str})

type Entry:
  | Handle
  | Ignore

decision admit({c: Conn, a: Ask}) -> Entry:
  | Closed _     -> Entry.Ignore
  | Open   Talk  -> Entry.Ignore      # not before the login
  | _      _     -> Entry.Handle
```

The table is checked: every case is covered, and no row is dead. It reads as the
policy. A message kind added next year is asked about where it matters.

The two do different work. The table is a **policy** you can read and change. The
types are what **cannot be got around**, even when the policy has a mistake: a wrong
row may ignore too much, but it cannot make `say` accept a connection that is not
logged in.

## 6. How to design with this

Ask these, in this order:

| Question | What you write |
|---|---|
| What stages does it go through? | one variant each |
| What is true, and known, only at that stage? | that variant's fields |
| How does it get from one to the next? | `transitions:` |
| Which of those moves must be earned? | a function's name on that edge |
| Which fields say which one it is? | `identity:` |
| Who needs a certain stage? | `c: Conn.Authed` in that function |
| Do whole things change lists? | `Seq[T?]`, `takeOut`, `@` |
| Is it allowed, given all this? | a `decision` that gives an enum |

Some advice from porting a real server (`stdlib-project/apps/mumble-server`):

- **Make a permission a value.** `KickPermit` goes `Unchecked -> Granted` only
  through `checkKick`, and `kick` takes a `KickPermit.Granted`. Nobody can kick
  without having asked, and the permit names who may be kicked.
- **Keep the type and its named functions in one small module.** The named
  functions must be in it, and it is then all there is to review.
- **Start loose.** Steps 1 to 3 catch most mistakes. Add names and `identity:`
  to what an attacker would aim at.
- **Try to break it.** Write down each attack as an edit to the program, and check
  that it is refused, as `tests/suites/mumble_attacks.nim` does.

Leave it off plain data: a point, a settings record, a message that was read. A
type whose every state may go to every other gains nothing from the list.

## 7. Why it is built this way

**Rules live on the type, not in each function.** A check in a function protects that
function. A rule on the type protects code nobody has written yet.

**A state is a story, so it can't be copied to someone else.** Listing the moves is
not enough. If a logged-in state could be copied, the quickest way past the login
would be to borrow somebody else's. Each move would look legal, and the wrong person
would be in.

**Not Rust's learning curve.** Rust answers this with ownership of *every* value.
Tuck keeps ordinary values: copy, pass and read them freely, with nothing to
annotate. The rules begin where you write `transitions:` or `identity:`, and
concern only storing. In daily code you meet them when you were about to do
something wrong.

**A mark you can see.** The compiler could work out silently when a thing moves.
`@s` is there for the reader: the line where a session changes hands looks different
from a line that reads its id.

**A place stays, empty, after `takeOut`.** Closing the gap would shift every later
index, and an index held elsewhere would then point at another session: the very
mix-up this is meant to prevent.

**You say what the identity is.** A guess would be right most of the time, and wrong
without a word the rest.

**It costs nothing when the program runs.** These are all compile-time checks. The
exceptions are ordinary ones: `takeOut` and `swap` check their index.

**Is this what capabilities do?** Partly. A `KickPermit.Granted` that only
`checkKick` makes is a capability: you hold it, so you may. States add that it has a
life (it can be used up, or refused) and that it belongs to one thing.

## 8. What it does not do

Know these before you rely on it:

- **It trusts the functions you name.** If `checkKey` accepts a wrong key, everyone
  else's code is still correct and the wrong person is in. It makes the part to
  review small; it does not review it.
- **It does not compare two objects for you.** `session` in a `Login` and in a
  `Conn` are two fields. Compare them where they meet.
- **`identity:` does not make numbers unique.** Two things can be made with the same
  `link`.
- **An element written directly is a new thing in that slot.** `xs[i] = v` is not
  checked as a move from what was there, though `v` must still be new or `xs[i]`'s
  own. To have the moves checked, take the element (`var c = xs[i]`), change it and
  put it back.
- **`[unsafe]` and `extern` are doors.** `[unsafe]` makes a state from nothing, for
  data read back from a file and for tests; an `extern`'s signature is believed.
  Search for both when you review.
- **`takeOut` works on lists only**, and only on `Seq[T?]`.

## 9. When the compiler refuses

`tuck explain TK-TR03` says more about any of them.

| Code | It says | Usually you want to |
|---|---|---|
| TK-SC01 | this field isn't there in every state it can be in | `match` first |
| TK-SC02 | this function needs another state | `match`, and call it in that arm |
| TK-SC03 | the body gives a state the signature doesn't | fix the body, or the signature |
| TK-TR01 | this move isn't listed | go through the state between, or list it |
| TK-TR02 | only the named functions may make this | call one of them |
| TK-TR03 | this state belongs to another object | change the object's own and store that; or move the whole object |
| TK-TR04 | this would become another one | carry the identity over (`link: c.link`) |
| TK-TR05 | a wrong `identity:` line | name a field, once, the same type in every state |
| TK-TR06 | taken out, and lost, stored twice, or stored without `@` | store `@s` once, or `discard @s` |

If a refusal looks wrong, ask what would happen if an attacker wrote that line.
Often that is the line. If it is still wrong, it is a bug in the compiler: please
report it.
