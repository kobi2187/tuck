## Positive and negative cases for the bidirectional type checker.
##
## Mechanically converted from tests/typecheck_tests.nim: each expectOk /
## expectError became an ok_check / bad_check on a real .tuck file driven
## through `tuck ch`. The old file linked the compiler as a Nim library, so
## running these 153 cases cost a full rebuild of the compiler first.
##
## Cases that shared a `const somePrelude` have it inlined — a file on disk
## cannot reference a const in another test.

import ../harness

proc run*(t: var T) =
  ## Registers the bidirectional type checker's positive and negative cases.

  t.src """
fn f({a: int}) -> int:
  return a

fn main() -> void:
  let x = {a: "oops"} f
  return
"""
  t.badCheck "wrong field type in call", "field\\ 'a'"

  t.src """
fn send({email: str, name: str}) -> int:
  return 1

fn main() -> void:
  let x = {email: "a@b.c"} send
  return
"""
  t.badCheck "missing required field", "missing\\ required\\ field\\ 'name"

  t.src """
fn main() -> void:
  let cfg = {port: 80}
  cfg ..port {8080}
  return
"""
  t.badCheck "mutation of let binding", "declared\\ with\\ 'let'"

  t.src """
fn f({a: int}) -> int:
  return "nope"
"""
  t.badCheck "return type mismatch", "return\\ value"

  t.src """
fn f({a: int}) -> int:
  return a

fn g({p: {a: int}}) -> int:
  return p.bogus
"""
  t.badCheck "unknown field on known record", "no\\ field\\ 'bogus'"

  t.src """
fn addOne(x: int) -> int:
  return x + 1

fn main() -> void:
  let y = "hello" addOne
  return
"""
  t.badCheck "scalar arg type mismatch", "expects\\ int"

  t.src """
fn f({a: int, b: str}) -> int:
  return a + b
"""
  t.badCheck "arithmetic type clash", "arithmetic"

  t.src """
type Light:
  | Red
  | Green
  transitions:
    Red -> Grean
"""
  t.badCheck "transition endpoint typo", "not\\ a\\ variant"

  t.src """
type Session [sealed]:
  | Disconnected
  | Connecting({host: str})
  | Zombie
  transitions:
    Disconnected -> Connecting
    Connecting -> Disconnected
"""
  t.badCheck "sealed variant unreachable", "unreachable\\ from\\ initial"

  t.src """
type Session [sealed]:
  | Disconnected
  | Connecting({host: str})
  | Connected({keepalive: int})
  transitions:
    Disconnected -> Connecting
    Connecting -> Connected
    Connecting -> Disconnected
    Connected -> Disconnected
"""
  t.okCheck "valid sealed transition graph"

  t.src """
decision route({urgency: int, encrypted: bool}) -> int:
  | high  _     -> 1
  | high  true  -> 2
  | _     _     -> 3
"""
  t.badCheck "decision row unreachable", "unreachable"

  t.src """
decision route({urgency: int, encrypted: bool}) -> int:
  | high  true  -> 1
  | low   false -> 2
"""
  t.badCheck "decision missing catch-all", "catch\\-all"

  t.src """
decision route({urgency: int, encrypted: bool}) -> int:
  | high  true  -> 1
  | high  false -> 2
  | _     _     -> 3
"""
  t.okCheck "valid decision table"

  t.src """
type Priority:
  | High
  | Low

decision route({urgency: Priority, encrypted: bool}) -> int:
  | High  true  -> 1
  | High  false -> 2
  | Low   _     -> 3
"""
  t.okCheck "enum-domain table complete without catch-all"

  t.src """
type Priority:
  | High
  | Low

decision route({urgency: Priority, encrypted: bool}) -> int:
  | High  true  -> 1
  | Low   _     -> 3
"""
  t.badCheck "enum-domain table gap found exactly", "has\\ a\\ gap"

  t.src """
type Priority:
  | High
  | Low

decision route({urgency: Priority, encrypted: bool}) -> int:
  | Hgih  true  -> 1
  | _     _     -> 2
"""
  t.badCheck "enum-domain symbol typo", "not\\ a\\ value\\ of"

  t.src """
type Priority:
  | High
  | Low

decision route({urgency: Priority, encrypted: bool}) -> int:
  | High  _     -> 1
  | Low   _     -> 2
  | High  true  -> 3
"""
  t.badCheck "enum-domain unreachable row proven", "unreachable"

  t.src """
fn mightFail({n: int}) -> !{value: int}:
  return {value: n}
"""
  t.badCheck "fallible fn must be [io]", "must\\ be\\ marked\\ \\[io\\]"

  t.src """
fn mightFail({n: int}) -> !{value: int} [io]:
  return {value: n}

fn use({n: int}) -> int [io]:
  return {n} mightFail + 1
"""
  t.badCheck "unhandled !T in arithmetic", "unhandled"

  t.src """
fn mightFail({n: int}) -> !{amount: int} [io]:
  return {amount: n}

fn use({n: int}) -> int [io]:
  let r = {n} mightFail
  return r.amount
"""
  t.badCheck "unhandled !T payload access", "unhandled"

  t.src """
fn mightFail({n: int}) -> !{amount: int} [io]:
  return {amount: n}

fn use({n: int}) -> int [io]:
  let r = {n} mightFail
  if r.ok:
    return r.value.amount
  return 0
"""
  t.okCheck "result introspection (.ok/.value) is the handling"

  t.src """
fn mightFail({n: int}) -> !{amount: int} [io]:
  return {amount: n}

fn use({n: int}) -> int [io]:
  let r = {n} mightFail
  if r.ok:
    let x = 1
  return r.value.amount
"""
  t.badCheck ".value outside the ok guard", "guard\\ it\\ first"

  t.src """
fn use({n: int}) -> int:
  err 5
"""
  t.badCheck "err outside a fallible fn", "must\\ declare\\ a\\ !T\\ return\\ type"

  t.src """
fn mightFail({n: int}) -> !{value: int} [io]:
  return {value: n}

fn use({n: int}) -> int [io]:
  let r = {n} mightFail or {value: 0}
  return r.value
"""
  t.badCheck "'or' cannot unwrap results", "unhandled"

  t.src """
fn mightFail({n: int}) -> !{value: int} [io]:
  return {value: n}

fn use({n: int}) -> int [io]:
  {n} mightFail
  return 0
"""
  t.badCheck "discarded !T result", "discarded"

  t.src """
fn mightFail({n: int}) -> !{value: int} [io]:
  return {value: n}

fn use({n: int}) -> int [io]:
  {n} mightFail
  {n} mightFail
  return 0
"""
  t.badCheck "strict lists ALL unhandled sites", "2\\ unhandled"

  t.src """
errors [policy: continue]:
  on unhandled({code: u32, site: str}):
    ...

fn mightFail({n: int}) -> !{value: int} [io]:
  return {value: n}

fn use({n: int}) -> int [io]:
  {n} mightFail
  return 0
"""
  t.okCheck "continue policy legalizes statement drops"

  t.src """
errors [policy: continue]

fn f({n: int}) -> int:
  return n
"""
  t.badCheck "continue policy needs a handler", "needs\\ an\\ 'on\\ unhandled"

  t.src """
errors [policy: continue]:
  on unhandled({code: u32, site: str}):
    ...

fn mightFail({n: int}) -> !{value: int} [io]:
  return {value: n}

fn use({n: int}) -> int [io]:
  return {n} mightFail + 1
"""
  t.badCheck "continue does not legalize value positions", "unhandled"

  t.src """
errors [policy: continue]:
  on unhandled({code: u32, site: str}):
    ...

type ParseError:
  | Empty

fn missing({path: str}) -> bool:
  return path == ""

fn parseTitle({raw: str}) -> !str [io, error: ParseError]:
  if raw == "":
    err Empty
  return raw
"""
  t.okCheck "a guard clause raising err is not a dropped result"
  # The guard exits on one path and falls through on the other, so nothing is
  # dropped. Reported as a drop under a continue policy, codegen wrapped a
  # branch that only returns in `(let tuckDrop1 = ...)` — not an expression,
  # so the emitted Nim died on `invalid indentation`. ok_check alone would not
  # catch a return of that bug: the spurious shortcut still CHECKS clean.
  t.omits "a guard clause emits no drop-site wrapper", "tuckDrop1"

  # `!?T` carries TWO questions — did it fail, and was it absent — over one
  # tri-state carrier. `if r.ok:` is true only for tsOk, so it answers both at
  # once and the error question silently closes with it. That is the swallow:
  # the `err` path is reachable and nothing in the program ever looks at it.
  t.src """
type E:
  | Boom

fn both({n: int}) -> !?int [io, error: E]:
  if n > 0:
    return n
  return err E.Boom

fn main() -> int [io]:
  let r = {n: -1} both
  if r.ok:
    return r.value
  return 0
"""
  t.badCheck "!? guarded by r.ok leaves the error unanswered",
             "answered\\ absence"

  # The same guard over a plain `!T` answers the ONE question it has, so
  # spec 4.9 is untouched: this must keep checking clean.
  t.src """
type E:
  | Boom

fn mayFail({n: int}) -> !int [io, error: E]:
  if n > 0:
    return n
  return err E.Boom

fn main() -> int [io]:
  let r = {n: -1} mayFail
  if r.ok:
    return r.value
  return 0
"""
  t.okCheck "!T guarded by r.ok is handled"

  # And a `?T` has no error question at all.
  t.src """
fn maybe({n: int}) -> ?int:
  if n > 0:
    return n
  return

fn main() -> int:
  let r = {n: -1} maybe
  if r.ok:
    return r.value
  return 0
"""
  t.okCheck "?T guarded by r.ok is handled"

  # Reading the error IS answering it.
  t.src """
type E:
  | Boom

fn both({n: int}) -> !?int [io, error: E]:
  if n > 0:
    return n
  return err E.Boom

fn main() -> int [io]:
  let r = {n: -1} both
  match r.err:
    Boom: return 1
"""
  t.okCheck "!? answered by matching on r.err"

  # Under `continue` the site routes to the global handler instead of being a
  # compile error. The binding already NAMES its value, so the check reads it
  # in place: wrapping it the way a dropped expression is wrapped emitted
  # `let tuckDrop1 = var tuck_r = ...`, which is not valid Nim.
  t.src """
type E:
  | Boom

errors [policy: continue]:
  on unhandled({code: u32, site: str}):
    ...

fn both({n: int}) -> !?int [io, error: E]:
  if n > 0:
    return n
  return err E.Boom

fn main() -> int [io]:
  let r = {n: -1} both
  if r.ok:
    return r.value
  return 0
"""
  t.okCheck "continue policy legalizes the !? error drop"
  t.omits "a routed binding needs no temp", "tuckDrop"
  # `status == tsErr`, not `not ok`: absence was answered by the guard and
  # must not reach the handler.
  t.emits "a routed binding tests for the ERROR only", "status\\ ==\\ tsErr"
  t.emitsOdin "Odin routes the bound error too", "status\\ ==\\ \\.Err"
  t.runs "a swallowed !? error reaches the handler and carries on", 0

  t.src """
type FsError:
  | NotFound
  | AccessDenied

fn missing({path: str}) -> bool:
  return path == ""

fn readIt({path: str}) -> !{content: str} [io, error: FsError]:
  if {path} missing:
    return err FsError.NotFound
  err AccessDenied
"""
  t.okCheck "err raise: qualified and shorthand variants"

  t.src """
type FsError:
  | NotFound
  | AccessDenied

fn readIt({path: str}) -> !{content: str} [io, error: FsError]:
  err DiskFull
"""
  t.badCheck "err raise: unknown variant", "not\\ a\\ variant"

  t.src """
type FsError:
  | NotFound
  | AccessDenied
type NetError:
  | Timeout
  | Refused

fn readIt({path: str}) -> !{content: str} [io, error: FsError]:
  err NetError.Timeout
"""
  t.badCheck "err raise: enum not in the declared list", "declares\\ \\[error:\\ FsError\\]"

  t.src """
type FsError:
  | NotFound
  | AccessDenied
type NetError:
  | Timeout
  | Refused

fn slow({url: str}) -> bool:
  return url == ""

fn fetchIt({url: str}) -> !{content: str} [io, error: FsError | NetError]:
  if {url} slow:
    return err Timeout
  err FsError.NotFound
"""
  t.okCheck "err raise: multiple error enums"

  t.src """
type FsError:
  | NotFound
  | Timeout
type NetError:
  | Timeout
  | Refused

fn fetchIt({url: str}) -> !{content: str} [io, error: FsError | NetError]:
  err Timeout
"""
  t.badCheck "err raise: variant ambiguous across listed enums", "ambiguous"

  # `err r.err` re-raises a code the callee produced. Since 2026-09-12 the
  # re-raiser must still declare what it can return (TK-TY24) — a caller
  # matching on ITS errors needs a list to be checked against, and a code
  # passing through is still a code coming out.
  t.src """
type CalcError:
  | Overflow

fn mightFail({n: int}) -> !{amount: int} [io, error: CalcError]:
  return {amount: n}

fn use({n: int}) -> !{total: int} [io, error: CalcError]:
  let r = {n} mightFail
  if r.ok:
    return {total: r.value.amount}
  err r.err
"""
  t.okCheck "re-raise an existing code (err r.err)"

  t.src """
fn mightBeAbsent({n: int}) -> ?{amount: int}:
  return {amount: n}

fn use({n: int}) -> int:
  let r = {n} mightBeAbsent
  if r.ok:
    return r.value.amount
  return 0
"""
  t.okCheck "option introspection on ?T"

  t.src """
fn mightBeAbsent({n: int}) -> {amount: int}?:
  return {amount: n}

fn both({n: int}) -> {amount: int}?! [io]:
  return {amount: n}
"""
  t.okCheck "postfix wrapper types: int? and combos"

  t.src """
distinct Milliseconds = u32 [trapping]
distinct Microseconds = u32 [trapping]

fn ms(value: u32) -> Milliseconds:
  value Milliseconds

fn us(value: u32) -> Microseconds:
  value Microseconds

fn delay({ms: Milliseconds}) -> {done: bool}:
  {done: true}

fn main() -> void:
  let r = {ms: 5.us} delay
  return
"""
  t.badCheck "unit mismatch rejected", "field\\ 'ms'"

  t.src """
distinct Milliseconds = u32 [trapping]
distinct Microseconds = u32 [trapping]

fn ms(value: u32) -> Milliseconds:
  value Milliseconds

fn us(value: u32) -> Microseconds:
  value Microseconds

fn delay({ms: Milliseconds}) -> {done: bool}:
  {done: true}

fn main() -> void:
  let r = {ms: 5} delay
  return
"""
  t.badCheck "bare int where unit expected", "field\\ 'ms'"

  t.src """
distinct Milliseconds = u32 [trapping]
distinct Microseconds = u32 [trapping]

fn ms(value: u32) -> Milliseconds:
  value Milliseconds

fn us(value: u32) -> Microseconds:
  value Microseconds

fn delay({ms: Milliseconds}) -> {done: bool}:
  {done: true}

fn main() -> void:
  let r = {ms: 5.ms} delay
  return
"""
  t.okCheck "matching unit accepted"

  t.src """
distinct Milliseconds = u32 [trapping]
distinct Microseconds = u32 [trapping]

fn ms(value: u32) -> Milliseconds:
  value Milliseconds

fn us(value: u32) -> Microseconds:
  value Microseconds

fn delay({ms: Milliseconds}) -> {done: bool}:
  {done: true}

fn f({a: Milliseconds, b: Microseconds}) -> {v: Milliseconds}:
  {v: a + b}
"""
  t.badCheck "arithmetic between different units", "arithmetic"

  t.src """
distinct Milliseconds = u32 [trapping]
distinct Microseconds = u32 [trapping]

fn ms(value: u32) -> Milliseconds:
  value Milliseconds

fn us(value: u32) -> Microseconds:
  value Microseconds

fn delay({ms: Milliseconds}) -> {done: bool}:
  {done: true}

fn f({a: Milliseconds, b: Milliseconds}) -> {v: Milliseconds}:
  {v: a + b}
"""
  t.okCheck "same-unit arithmetic"

  t.src """
fn double({n: int}) -> {v: int}:
  {v: n + n}
"""
  t.okCheck "implicit tail return"

  t.src """
fn f({n: int}) -> {v: int}:
  {v: "nope"}
"""
  t.badCheck "implicit tail wrong type", "flows"

  t.src """
fn f({flag: bool}) -> {v: int}:
  if flag:
    {v: 1}
  else:
    {v: "s"}
"""
  t.badCheck "if branches disagree on type", "different\\ types"

  t.src """
fn f({flag: bool}) -> {v: int}:
  if flag:
    return {v: 1}
  else:
    return {v: 2}
"""
  t.okCheck "if branches agree"

  t.src """
type Session [sealed]:
  | Disconnected
  | Connected({keepalive: int})
  transitions:
    Disconnected -> Connected
    Connected -> Disconnected

fn main() -> void:
  let s = Session.Connected {keepalive: 60}
  return
"""
  t.badCheck "sealed non-initial construction rejected", "cannot\\ be\\ constructed\\ directly"

  t.src """
type Session [sealed]:
  | Disconnected
  | Connected({keepalive: int})
  transitions:
    Disconnected -> Connected
    Connected -> Disconnected

fn main() -> void:
  let s = Session.Disconnected
  return
"""
  t.okCheck "sealed initial construction allowed"

  t.src """
type Session [sealed]:
  | Disconnected
  | Connected({keepalive: int})
  transitions:
    Disconnected -> Connected
    Connected -> Disconnected

fn main() -> void:
  let s = Session.Connected [unsafe] {keepalive: 60}
  return
"""
  t.okCheck "sealed non-initial with unsafe escape"

  t.src """
type State:
  | Idle
  | Busy({job: int})

fn main() -> void:
  let s = State.Busy {job: 1}
  return
"""
  t.okCheck "unsealed type constructs any variant"

  t.src """
fn writeLog({msg: str}) -> void [io]:
  return

fn doWork({msg: str}) -> void:
  {msg} writeLog
"""
  t.badCheck "pure fn calling io fn", "requires\\ effect\\ \\[io\\]"

  t.src """
fn writeLog({msg: str}) -> void [io]:
  return

fn doWork({msg: str}) -> void [io]:
  {msg} writeLog
"""
  t.okCheck "io propagation declared"

  t.src """
pending:
  fn fetchFeed({url: str}) -> {feed: int}

fn main() -> void:
  let x = {url: 42} fetchFeed
  return
"""
  t.badCheck "pending sig strictly checked at call site", "field\\ 'url'"

  t.src """
fn fetchFeed({url: str}) -> int:
  return 1

pending:
  fn fetchFeed({url: str}) -> int
"""
  t.badCheck "implemented fn still in pending block", "remove\\ it\\ from\\ the\\ pending\\ block"

  t.src """
pending:
  fn fetchFeed({url: str}) -> {feed: int}

fn main() -> void:
  let x = {url: "https://x"} fetchFeed
  let y = x.feed
  return
"""
  t.okCheck "correct call to pending fn"

  t.src """
fn send({email: str}) -> int:
  return 1

fn main() -> void:
  let x = {id: 5, email: "a@b.c", name: "Bo"} send
  return
"""
  t.okCheck "subset matching: extra fields ignored"

  t.src """
fn main() -> void:
  let feed = {url: "https://x"} fetch parse
  return
"""
  t.badCheck "unknown callee is rejected", "not a declared callable"

  t.src """
fn main() -> void:
  var cfg = {port: 80}
  cfg ..port {8080}
  return
"""
  t.okCheck "var mutation allowed"

  t.src """
type Server:
  port: int

fn describe({port: int}) -> str:
  return "server"

fn main() -> void:
  let server = {port: 80} Server
  let d = server.describe
  return
"""
  t.okCheck "'.' calls a fn when the name is not a field"

  t.src """
type Server:
  port: int

fn withPort({self: Server, value: int}) -> Server:
  return {port: value} Server

fn main() -> void:
  var server = {port: 0} Server
  server ..withPort {80}
  return
"""
  t.okCheck "'..' reassigns from a mutator fn: arg1 is the receiver, returns its type"

  t.src """
type Server:
  port: int

fn withPort({count: int, value: int}) -> Server:
  return {port: value} Server

fn main() -> void:
  var server = {port: 0} Server
  server ..withPort {80}
  return
"""
  t.badCheck "'..' on a fn whose first param is not the receiver type", "first\\ parameter"

  # An OBJECT MEMBER with no explicit self, called via `.fn {payload}`: the
  # receiver fills self IMPLICITLY (added later by lowering, not something
  # this signature carries), and every declared param — here just `step` —
  # is matched from the payload by name. Confused with the mutator case
  # above once: `crank`'s one declared param got checked against the
  # receiver's type instead of self's ("expects int but got Deck"), because
  # the two conventions share one proc (synthMethodCall) and only differ in
  # whether the receiver fills params[0] or params[0] is genuinely absent.
  t.src """
object Deck:
  volume: int

  fn crank({step: int}) -> int:
    return self.volume + step

fn main() -> int:
  var d = {volume: 5} Deck
  return d.crank {step: 1}
"""
  t.okCheck "a member fn with no explicit self is called via .fn {payload}"
  t.runs "the receiver fills self, the payload fills the rest: 5 + 1", 6
  # `crank` only reads its object, so it takes `self` by value and the
  # call passes the receiver by value (ruled 2026-09-28; a member that
  # changes its object takes `^T` and is passed `&d` — tested below).
  t.emitsOdin "a reading member takes the receiver by value",
              r"tuckˑobjectˑDeckˑcrank\(tuckˑvˑd, 1\)"

  # A member that CHANGES its object takes it by reference in every backend
  # and is passed `&d` on Odin; one that only reads takes it by value. And a
  # member with no `->` is `-> void` through `.fn {args}` too: `d.turn {…}`
  # was "called with arguments here but is not declared" (found 2026-09-28).
  t.src """
object Deck:
  volume: int

  fn crank({step: int}) -> int:
    return self.volume + step
  fn turn({step: int}):
    self.volume = self.volume + step

fn main() -> int:
  var d = {volume: 5} Deck
  d.turn {step: 2}
  return d.crank {step: 1}
"""
  t.emits "Nim: a changing member takes `self: var T`",
          r"tuckˑobjectˑDeckˑturn\*\(self: var tuckˑobjectˑDeck"
  t.emits "...a reading member takes `self: T`",
          r"tuckˑobjectˑDeckˑcrank\*\(self: tuckˑobjectˑDeck,"
  t.emitsOdin "Odin: a changing member takes `^T` and is passed by address",
              r"tuckˑobjectˑDeckˑturn\(&tuckˑvˑd, 2\)"
  t.hostRuns "5 + 2 + 1, on every backend", 8

  t.src """
type Server:
  port: int

fn scaled({self: Server, factor: int}) -> int:
  return factor

fn main() -> void:
  let server = {port: 80} Server
  let n = server.scaled {factor: 2}
  return
"""
  t.okCheck "'.fn {args}': receiver is the first param, braced args fill the rest"

  t.src """
type Server:
  port: int

fn scaled({self: Server, factor: int}) -> int:
  return factor

fn main() -> void:
  let server = {port: 80} Server
  let n = server.scaled {}
  return
"""
  t.badCheck "'.fn {args}': missing param not covered by the braced args", "missing\\ required\\ field\\ 'factor"

  t.src """
type Server:
  port: int

fn main() -> void:
  let server = {port: 80} Server
  let n = server.port {8080}
  return
"""
  t.badCheck "'.field {args}': fields take no arguments", "'port'\\ is\\ a\\ field"

  t.src """
fn double({value: int}) -> int:
  return value * 2

fn main() -> void:
  let n = {8080} double
  return
"""
  t.okCheck "bare value braces: {8080} is {value: 8080}"

  t.src """
type Server:
  port: int

fn describe({self: Server}) -> str:
  return "server"

fn main() -> void:
  var server = {port: 0} Server
  server ..describe {}
  return
"""
  t.badCheck "'..' fn call whose return type does not match the var", "cannot\\ assign\\ str\\ to\\ Server"

  t.src """
type Server:
  port: int

fn main() -> void:
  let server = {port: 0} Server
  let x = server.mystery
  return
"""
  t.badCheck "'.' on a name that is neither a field nor a fn", "no\\ field\\ 'mystery'"

  t.src """
type Server:
  port: int
  host: str

fn main() -> void:
  var server = {port: 0, host: "a"} Server
  server ..port {host: 80}
  return
"""
  t.badCheck "field set rejects a named-field payload", "takes\\ one\\ bare\\ value"

  t.src """
type Server:
  host: str

fn main() -> void:
  var server = {host: "a"} Server
  let name = "b"
  server ..host {name}
  return
"""
  t.okCheck "field set accepts a bare var payload (ident shorthand)"

  t.src """
type Server:
  port: int

fn port({value: int}) -> int:
  return value

fn main() -> void:
  return
"""
  t.badCheck "fn name colliding with a declared field name must rename", "rename"

  t.src """
fn port({value: int}) -> int:
  return value

fn main() -> void:
  let cfg = {port: 80}
  let x = cfg.port
  return
"""
  t.badCheck "'.' ambiguous on an anonymous struct: field and fn share the name", "rename"

  t.src """
fn playTrack({id: int, name: str}) -> void:
  return

fn main() -> void:
  let ext = {trackId: 42, title: "x"}
  let normalized = ext alias(trackId -> id, title -> name)
  normalized playTrack
  return
"""
  t.okCheck "alias restructures: renamed fields satisfy the consumer"

  t.src """
fn playTrack({id: int, name: str}) -> void:
  return

fn main() -> void:
  let ext = {trackId: 42, title: "x"}
  let normalized = ext alias(trackId -> id)
  normalized playTrack
  return
"""
  t.badCheck "alias result is typed: consumer catches a missing field", "missing\\ required\\ field\\ 'name"

  t.src """
fn main() -> void:
  let ext = {trackId: 42}
  let normalized = ext alias(wrong -> id)
  return
"""
  t.badCheck "alias source field must exist on the receiver", "does\\ not\\ exist"

  t.src """
fnsig BinOp = {a: int, b: int} -> int

type Ctx = {a: int, b: int, op: BinOp}

fn add({a: int, b: int}) -> int:
  return a + b

fn consume({a: int, b: int}) -> int:
  return a + b

fn main() -> void:
  let x = {a: 5, b: 10} Ctx
  let y = x bake {op: :add}
  let z = y bake {b: 2}
  let r = {a: z.a, b: z.b} consume
  return
"""
  t.okCheck "bake fills a declared fn slot and overrides values; result is typed"

  # bake FIXES a declared slot; it never widens the record. The slot for a
  # function is a `fnsig` field left unset at construction until a bake fills
  # it — `examples/03-functions-bake.tuck` baked an `op` its context struct
  # never declared, and the checker allowed it (2026-09-06 ruling).
  t.src """
fn main() -> void:
  let x = {a: 5, b: 10}
  let y = x bake {op: 3}
  return
"""
  t.badCheck "bake cannot add a field the receiver has not got", "TK-TY21"
  t.badCheck "...and it points at merge, which is the one that widens",
             "use `merge`"

  t.src """
fn main() -> void:
  let x = {a: 5, b: 10}
  let y = x bake {a: "nope"}
  let r = y.a + 1
  return
"""
  t.badCheck "bake value override must keep the field's type", "bake\\ override\\ 'a'\\ expects\\ int\\ but\\ got\\ str"

  t.src """
type Episode:
  title: str

fn header({episode: Episode, n: int}) -> str:
  return input.episode.title

fn main() -> void:
  return
"""
  t.okCheck "input: the whole incoming payload, typed"

  t.src """
fn f({a: int}) -> int:
  return input.missing

fn main() -> void:
  return
"""
  t.badCheck "input: unknown field is caught", "no\\ field\\ 'missing'"

  t.src """
type Episode:
  title: str

type Prefs:
  volume: int

fn describe({title: str, volume: int}) -> str:
  return title

fn play({episode: Episode, prefs: Prefs}) -> void:
  let ctx = {episode, prefs} merge
  let d = ctx describe
  return

fn main() -> void:
  return
"""
  t.okCheck "merge flattens member structs; consumer sees the union"

  t.src """
type A:
  x: int

type B:
  x: str

fn f({a: A, b: B}) -> void:
  let ctx = {a, b} merge
  return

fn main() -> void:
  return
"""
  t.badCheck "merge: field name collision between members", "duplicate merge field"

  t.src """
fn f({a: int}) -> void:
  let ctx = {a} merge
  return

fn main() -> void:
  return
"""
  t.badCheck "merge member must be a struct", "must\\ be\\ a\\ struct"

  t.src """
fn f({a: int}) -> int:
  return a

let x = {a: 1} f
"""
  t.badCheck "top-level statements are not allowed", "top\\-level\\ statements"

  # A misspelled opening keyword used to fall through to an EXPRESSION statement
  # and die at the colon — `typ Light:` blamed column 10 for a typo in column 1.
  # Found by the fuzzer twice. The message names the valid openers rather than
  # guessing which was meant.
  t.src """
typ Light:
  a: int
"""
  t.badCheck "a misspelled top-level keyword names the valid ones", "does\\ not\\ start\\ a\\ declaration"

  # The first word alone decides — no second word needed to reach the same error.
  t.src """
ac:
  t: int
"""
  t.badCheck "a bare misspelled keyword is rejected on the first word", "does\\ not\\ start\\ a\\ declaration"

  # ...and an arena's operations are ordinary statements wherever they sit.
  # (An arena used to be a BLOCK of statements, parsed through parseDecl,
  # which is why the misspelled-keyword check lives in parseModule; since the
  # 2026-09-29 ruling it is a declaration, and the block form is TK-PA18.)
  t.src """
arena ScratchSpace [size: 2048]

fn main() -> void:
  ScratchSpace.reset
  return
"""
  t.okCheck "an arena's reset is an ordinary statement"

  # `satisfies` is a top-level declaration opener like any other, so it must not
  # be caught by the misspelled-keyword check above. (It used to be spelled
  # `Obj satisfies Iface`, deciding on the SECOND word — the one construct that
  # needed a two-token lookahead, and the reason that check has to be careful.)
  t.src """
object Dog:
  n: int
  fn noise({self: Dog}) -> int:
    return n

interface Animal:
  fn noise({self: Self}) -> int

satisfies Dog: Animal

fn main() -> void:
  return
"""
  t.okCheck "satisfies still parses at top level"

  t.src """
let x = 5
"""
  t.badCheck "top-level let is not allowed either", "top\\-level\\ statements"

  t.src """
const maxRetries = 3
const defaults = {port: 80, host: "local"}

fn f({n: int}) -> int:
  return n + maxRetries

fn main() -> void:
  let p = defaults.port + maxRetries
  return
"""
  t.okCheck "const: compile-time data, usable from fns"

  t.src """
distinct Milliseconds = u32 [trapping]

fn ms(value: u32) -> Milliseconds:
  value Milliseconds

fn plus({a: int, b: int}) -> int:
  return a + b

const timeout = 5.ms
const sum = {a: 2, b: 3} plus
"""
  t.okCheck "const evaluates pure computation at compile time"

  t.src """
fn readPort() -> int [io]:
  return 80

const p = {} readPort
"""
  t.badCheck "const initializer must be pure (no io)", "pure"

  t.src """
type Server:
  port: int

const s = {port: 80} Server
"""
  t.okCheck "a const may hold a named record construction (#126)"

  t.src """
const K = {1} mystery
"""
  t.badCheck "const rejects an unknown callee", "unknown"

  t.src """
fn double({n: int}) -> int:
  return n * 2

const K = {2} double
"""
  t.okCheck "const accepts a declared pure fn"

  t.src """
type Door:
  | Closed
  | Open
  | Locked

  transitions:
    Closed -> Open
    Open   -> Closed
    Closed -> Locked
    Locked -> Closed


fn main() -> void:
  var d = Door.Closed
  d = Door.Open
  return
"""
  t.okCheck "transition: legal reassignment"

  t.src """
type Door:
  | Closed
  | Open
  | Locked

  transitions:
    Closed -> Open
    Open   -> Closed
    Closed -> Locked
    Locked -> Closed


fn main() -> void:
  var d = Door.Open
  d = Door.Locked
  return
"""
  t.badCheck "transition: illegal edge on reassignment", "Open\\ \\->\\ Locked"

  t.src """
type Door:
  | Closed
  | Open
  | Locked

  transitions:
    Closed -> Open
    Open   -> Closed
    Closed -> Locked
    Locked -> Closed


fn main() -> void:
  var d = Door.Closed
  d = Door.Closed
  return
"""
  t.okCheck "transition: same-variant reassignment allowed"

  t.src """
type Door:
  | Closed
  | Open
  | Locked

  transitions:
    Closed -> Open
    Open   -> Closed
    Closed -> Locked
    Locked -> Closed


fn main() -> void:
  var d = Door.Closed
  if true:
    d = Door.Open
  d = Door.Closed
  return
"""
  t.okCheck "transition: branch merge, next hop legal from both"

  t.src """
type Door:
  | Closed
  | Open
  | Locked

  transitions:
    Closed -> Open
    Open   -> Closed
    Closed -> Locked
    Locked -> Closed


fn main() -> void:
  var d = Door.Closed
  if true:
    d = Door.Open
  d = Door.Locked
  return
"""
  t.badCheck "transition: branch merge, edge missing from one member", "Open\\ \\->\\ Locked"

  t.src """
type Door:
  | Closed
  | Open
  | Locked

  transitions:
    Closed -> Open
    Open   -> Closed
    Closed -> Locked
    Locked -> Closed


fn slam({d: Door}) -> void:
  var x = d
  x = Door.Locked
  return
"""
  t.badCheck "transition: param starts at the full set", "\\->\\ Locked"

  t.src """
type Door:
  | Closed
  | Open
  | Locked

  transitions:
    Closed -> Open
    Open   -> Closed
    Closed -> Locked
    Locked -> Closed


fn slam({d: Door}) -> void:
  var x = d
  match x:
    Closed: x = Door.Locked
    Open: x = Door.Closed
    Locked: x = Door.Closed
  return
"""
  t.okCheck "transition: match narrowing unlocks the edge"

  t.src """
type Door:
  | Closed
  | Open
  | Locked

  transitions:
    Closed -> Open
    Open   -> Closed
    Closed -> Locked
    Locked -> Closed

fn slam({d: Door}) -> void:
  var x = d
  match x:
    Open: x = Door.Locked
    Closed: x = Door.Open
    Locked: x = Door.Closed
  return
"""
  t.badCheck "transition: match narrowing LOCKS the other edges too",
             "Open\\ ->\\ Locked"
  # Regression guard for a real near-miss: bindArmPattern's "is this
  # pattern a real variant" check used to compare the match SUBJECT's own
  # synthesized type directly against tkSum — correct for an inline sum
  # field, but a NAMED type's subject synthesizes as `tkNamed "Door"`, not
  # tkSum, so this exact arm never narrowed x to {Open} at all; x kept
  # entering the arm with the full, unnarrowed variant set, and this
  # illegal Open -> Locked transition passed clean. Only caught by testing
  # the NEGATIVE direction — the existing "unlocks the edge" test above
  # stays green either way, since every arm here happens to reassign to a
  # transition some OTHER variant in the full set also permits.

  # Variant state is per BINDING. An inner `var s` is a different variable
  # whose state must not merge into the outer one when its scope ends —
  # keyed by name alone it did, widening the outer to {Idle|Running} and
  # rejecting a Running -> Done edge that is declared and legal.
  t.src """
type Phase [sealed]:
  | Idle
  | Running
  | Done
  transitions:
    Idle -> Running
    Running -> Done

fn main({b: bool}) -> int:
  var s = Phase.Idle
  s = Phase.Running
  if b:
    var s = Phase.Idle
  s = Phase.Done
  return 0
"""
  t.okCheck "an inner binding's variant state does not leak to the outer one"

  t.src """
type Door:
  | Closed
  | Open
  | Locked

  transitions:
    Closed -> Open
    Open   -> Closed
    Closed -> Locked
    Locked -> Closed


fn cycle({d: Door}) -> int:
  var x = d
  var n = 0
  match x:
    Closed:
      x = Door.Open
      n = 1
    Open:
      x = Door.Closed
      n = 2
    Locked: n = 3
  return n
"""
  t.okCheck "match arms take indented multi-statement blocks"

  t.src """
type Door:
  | Closed
  | Open
  | Locked

  transitions:
    Closed -> Open
    Open   -> Closed
    Closed -> Locked
    Locked -> Closed


fn fresh() -> Door:
  return Door.Closed

fn main() -> void:
  var d = {} fresh
  d = Door.Locked
  return
"""
  t.okCheck "transition: fn returning a construction narrows the caller"

  t.src """
type ParseError:
  | Empty
  | TooLong

fn parseTitle({raw: str}) -> !str [io, error: ParseError]:
  if raw == "":
    err Empty
  return raw


fn use({raw: str}) -> int [io]:
  let r = {raw} parseTitle
  if r.ok:
    return 0
  match r.err:
    Empty: return 1
    TooLong: return 2
"""
  t.okCheck "match r.err validates arms against the declared enum"

  t.src """
type ParseError:
  | Empty
  | TooLong

fn parseTitle({raw: str}) -> !str [io, error: ParseError]:
  if raw == "":
    err Empty
  return raw


fn use({raw: str}) -> int [io]:
  let r = {raw} parseTitle
  if r.ok:
    return 0
  match r.err:
    Emtpy: return 1
    TooLong: return 2
"""
  t.badCheck "match r.err catches a variant typo", "not\\ a\\ variant\\ of\\ ParseError"

  t.src """
type Server:
  port: int

fn main() -> void:
  let s = {port: 80} Server
  return
"""
  t.okCheck "declarations-only module is fine"

  t.src """
fn isEven(n: int) -> bool:
  return n isOdd

fn isOdd(n: int) -> bool:
  return n isEven
"""
  t.okCheck "mutual recursion via pre-collected sigs"

  t.src """
fn setPort({port: u8}) -> int:
  return 1

fn main() -> void:
  let x = {port: 80} setPort
  return
"""
  t.okCheck "numeric widening int literal to u8"

  t.src """
pending:
  fn http::get({url: str}) -> !{body: str} [io]

fn go({url: str}) -> !{body: str} [io]:
  return {url} http::get
"""
  t.okCheck "qualified pending call, matching payload"

  t.src """
fn go({url: str}) -> !{body: str} [io]:
  return {url} http::get

pending:
  fn http::get({url: str}) -> !{body: str} [io]
"""
  t.okCheck "qualified call site before its pending decl (order-free)"

  t.src """
pending:
  fn http::get({url: str}) -> !{body: str} [io]

fn go() -> !{body: str} [io]:
  return {url: 42} http::get
"""
  t.badCheck "qualified call: wrong field type", "expects"

  t.src """
pending:
  fn http::get({url: str}) -> !{body: str} [io]

fn go() -> void:
  let x = {url: "a"} http::post
"""
  t.badCheck "known module, missing function", "has\\ no\\ function"

  t.src """
fn go() -> void:
  {volume: 3} audio::play
"""
  t.badCheck "unknown module prefix is rejected", "not a declared function"

  t.src """
fn identity[T]({x: T}) -> T:
  return x

fn f() -> int:
  let y = {x: 5} identity
  return y + 1
"""
  t.okCheck "generic fn call infers and flows return type"

  t.src """
fn identity[T]({x: T}) -> T:
  return x

fn g() -> int:
  return {x: "s"} identity
"""
  t.badCheck "generic return type mismatch at call site", "int"

  t.src """
fn pair[T]({a: T, b: T}) -> T:
  return a

fn main() -> void:
  let x = {a: 1, b: "s"} pair
  return
"""
  t.badCheck "generic binding conflict", "'T'"

  t.src """
extern:
  fn head[T]({xs: Seq[T]}) -> T

fn firstOf[T]({xs: Seq[T]}) -> T:
  return {xs} head

fn f({nums: Seq[int]}) -> int:
  let n = {xs: nums} firstOf
  return n + 1
"""
  t.okCheck "generic param inside container type"

  t.src """
type Box[T] = {value: T}

fn get({b: Box[int]}) -> int:
  return b.value
"""
  t.okCheck "generic type alias in signature"

  t.src """
type Box[T] = {value: T}

fn get({b: Box[int]}) -> str:
  return b.value
"""
  t.badCheck "generic type alias field mismatch", "str"

  t.src """
type Box[T] = {value: T}

fn f() -> int:
  let b = {value: 5} Box
  return b.value
"""
  t.okCheck "generic record construction infers instantiation"

  t.src """
type Box[T] = {value: T}

fn f() -> int:
  let b = {} Box
  return 1
"""
  t.badCheck "generic construction with uninferrable param", "cannot\\ infer"

  t.src """
fn main() -> int:
  var n = 0
  loop:
    n += 1
    if n == 3:
      break
  for n > 0:
    n -= 1
    if n == 1:
      continue
  return n
"""
  t.okCheck "loop with break, for-cond with continue"

  t.src """
fn main() -> int:
  var acc = 0
  for i in 0 .. 3:
    acc += i
  for i in 0 ..< 3:
    acc += i
  let xs = [10, 20, 30]
  for idx, item in xs:
    acc += idx
  return acc
"""
  t.okCheck "ranges and indexed for"

  t.src """
fn inline bump({x: int}) -> int:
  return x + 1

fn main() -> int:
  return bump {x: 41}
"""
  t.okCheck "fn inline parses and typechecks"

  t.src """
fn main() -> int:
  break
  return 0
"""
  t.badCheck "break outside loop", "break\\ outside"

  t.src """
fn main() -> int:
  continue
  return 0
"""
  t.badCheck "continue outside loop", "continue\\ outside"

  t.src """
fn main() -> int:
  for 5:
    return 1
  return 0
"""
  t.badCheck "non-bool loop condition", "must\\ be\\ bool"

  t.src """
type Box:
  n: int

fn main() -> int:
  let b = Box[128]
  return 0
"""
  t.okCheck "single-arg type application is not indexing"

  t.src """
type Array:
  n: int

fn main() -> int:
  let b = Array[128, 8]
  return 0
"""
  t.okCheck "multi-arg type application in expression position"

  t.src """
import seq

fn main() -> int:
  var xs = [10, 20, 30]
  return xs[1, 2]
"""
  t.badCheck "multi-arg bracket on a value is not an index", "index"

  t.src """
fn readIt({n: int}) -> !{v: int} [io]:
  return {v: n}

fn main() -> int [io]:
  let r = {n: 5} readIt
  if not r.ok:
    return 0
  return r.value.v
"""
  t.okCheck "early-return guard narrows the rest of the fn"

  t.src """
fn readIt({n: int}) -> !{v: int} [io]:
  return {v: n}

fn main() -> int [io]:
  let r = {n: 5} readIt
  if not r.ok:
    let x = 1
  return r.value.v
"""
  t.badCheck "a guard that falls through does NOT narrow", "guard\\ it\\ first"

  t.src """
fn readIt({n: int}) -> !{v: int} [io]:
  return {v: n}

fn main() -> int [io]:
  let r = {n: 5} readIt
  return r.value.v
"""
  t.badCheck "no guard at all is still an error", "guard\\ it\\ first"

  # Narrowing is keyed by BINDING, not by name. An inner `r` is a different
  # result that nothing has guarded, so it must not inherit the outer's
  # narrowing just for sharing a spelling.
  t.src """
fn readIt({n: int}) -> !{v: int} [io]:
  return {v: n}

fn main({b: bool}) -> int [io]:
  let r = {n: 5} readIt
  if not r.ok:
    return 0
  if b:
    let r = {n: 9} readIt
    return r.value.v
  return r.value.v
"""
  t.badCheck "an inner binding does not inherit the outer's narrowing",
             "guard\\ it\\ first"

  # The guard discipline is the point here, not what is behind it: `acquire`
  # answers `?<Pool>Handle` since 2026-09-13, and a handle is OPAQUE — it
  # names the cell and carries the tenancy, and has no fields to read. So the
  # narrowing is exercised by RELEASING the handle, which is the operation a
  # handle is for.
  t.src """
type Slot:
  id: int

pool Slots = Slot [count: 2]

fn main() -> int:
  let s = Slots.acquire
  if not s.ok:
    return 0
  Slots.release {s.value}
  return 1
"""
  t.okCheck "early-return guard works for ?T from a pool"

  # And the handle really is opaque: there is nothing on it to read.
  t.src """
type Slot:
  id: int

pool Slots = Slot [count: 2]

fn main() -> int:
  let s = Slots.acquire
  if not s.ok:
    return 0
  return s.value.id
"""
  t.badCheck "a pool handle has no readable fields", "no field 'id'"

  t.src """
fn main() -> int:
  let p = {flag: true}
  if not p.flag:
    return 0
  return 1
"""
  t.okCheck "unary `not` binds looser than field access"

  t.src """
type Conn:
  id: int

pool Conns = Conn [count: 16]

fn main() -> int:
  return 0
"""
  t.okCheck "pool declares an element type and a count"

  t.src """
pool Bufs = Array[64, u8] [count: 8]

fn main() -> int:
  return 0
"""
  t.okCheck "pool of a primitive array"

  t.src """
pool Bufs = Array[64, u8] [count: 4]

fn main() -> int:
  let b = Bufs.acquire
  if not b.ok:
    return 1
  Bufs.release {b.value}
  return 0
"""
  t.okCheck "acquire yields an optional handled with .ok"

  t.src """
pool Bufs = Array[64, u8] [count: 4]

fn use({n: int}) -> int:
  let b = Bufs.acquire
  return b.n
"""
  t.badCheck "acquire result is an unhandled optional", "unhandled"

  t.src """
fn main() -> int:
  let a = 5 or 3
  return 0
"""
  t.badCheck "'or' rejects non-bool operands", "expects\\ bool"

  t.src """
fn main() -> int:
  let a = "x" and "y"
  return 0
"""
  t.badCheck "'and' rejects non-bool operands", "expects\\ bool"

  t.src """
fn main() -> int:
  let x = 1
  let a = x > 0 or x < 10
  return 0
"""
  t.okCheck "'or' on bools is fine"

  # `xor` was ruled a boolean operator beside `and`/`or` (spec 3.3, §7.2) and
  # every backend emitted boXor, but the lexer had no keyword for it: `a xor
  # b` parsed `xor` as a bare name. Found 2026-09-27.
  t.src """
fn main() -> int:
  let a = 5 xor 3
  return 0
"""
  t.badCheck "'xor' rejects non-bool operands", "expects\\ bool"

  t.src """
fn flip({a: bool, b: bool}) -> bool:
  return a xor b

fn main() -> int:
  var n = 0
  if {a: true, b: false} flip:
    n = n + 1
  if {a: false, b: true} flip:
    n = n + 2
  if {a: true, b: true} flip:
    n = n + 4
  if {a: false, b: false} flip:
    n = n + 8
  if 1 < 2 xor 3 < 2:
    n = n + 16
  return n
"""
  t.okCheck "'xor' on bools is fine, below the comparisons"
  t.hostRuns "...and is exclusive-or on every backend", 19

  t.src """
fn find({n: int}) -> ?{value: int} [io]:
  return {value: n}

fn main() -> int [io]:
  let a = {n: 1} find
  let b = {n: 2} find
  if a and b:
    return 1
  return 0
"""
  # Ruled 2026-09-27: a `T?` is not a boolean. This read as "is present"
  # until then; presence is now tested with `.ok`.
  t.badCheck "a T? operand of `and` is refused", "unhandled"

  t.src """
fn find({n: int}) -> ?{value: int} [io]:
  return {value: n}

fn main() -> int [io]:
  let a = {n: 1} find
  let b = {n: 2} find
  if a.ok:
    if b.ok:
      return a.value.value + b.value.value
  return 0
"""
  t.okCheck "...presence is tested with `.ok`, one guard to a condition"

  # Ruled 2026-10-22: a condition testing `.ok` is that test alone. Mixed
  # into `and`/`or` it looked like a guard and narrowed nothing.
  for cond in ["a.ok and b.ok", "not a.ok or n > 0", "n > 0 and a.ok",
               "not (a.ok and b.ok)"]:
    t.src "fn find({n: int}) -> ?{value: int}:\n  return {value: n}\n\n" &
          "fn f({n: int}) -> int:\n  let a = {n: 1} find\n  let b = {n: 2} find\n" &
          "  if " & cond & ":\n    return 1\n  return 0\n\n" &
          "fn main() -> int:\n  return {n: 1} f\n"
    t.badCheck "a `.ok` guard stands alone in its condition: `" & cond & "`", "TK-TY46"
  t.src """
fn find({n: int}) -> ?{value: int}:
  return {value: n}

fn main() -> int:
  var r = {n: 1} find
  var k = 0
  for r.ok and k < 3:
    k = k + 1
  return k
"""
  t.badCheck "...a conditional `for` the same", "TK-TY46"

  t.src """
type Door:
  | Closed
  | Open
  | Locked

  transitions:
    Closed -> Open
    Open   -> Closed
    Closed -> Locked
    Locked -> Closed


fn label({d: Door}) -> int:
  var n = 0
  match d:
    Closed: n = 1
    Open: n = 2
  return n
"""
  t.badCheck "match missing a variant is rejected", "Locked"

  t.src """
type Door:
  | Closed
  | Open
  | Locked

  transitions:
    Closed -> Open
    Open   -> Closed
    Closed -> Locked
    Locked -> Closed


fn label({d: Door}) -> int:
  var n = 0
  match d:
    Closed: n = 1
    Open: n = 2
    Locked: n = 3
  return n
"""
  t.okCheck "match covering all variants is exhaustive"

  t.src """
type Door:
  | Closed
  | Open
  | Locked

  transitions:
    Closed -> Open
    Open   -> Closed
    Closed -> Locked
    Locked -> Closed


fn label({d: Door}) -> int:
  var n = 0
  match d:
    Closed: n = 1
    _: n = 0
  return n
"""
  t.okCheck "a catch-all _ makes a match exhaustive"

  t.src """
fnsig Adder = {a: int, b: int} -> {sum: int}

type Calc = {op: Adder}
"""
  t.okCheck "fnsig declares a named signature usable as a field type"

  t.src """
fnsig Predicate = {x: int} -> bool

type Filter = {test: Predicate}
"""
  t.okCheck "fnsig with a bare return type"

  t.src """
fnsig Adder = {a: int, b: int} -> {sum: int}

type Calc = {op: Adder}

fn use({c: Calc}) -> int:
  let r = {a: 1} c.op
  return r.sum
"""
  t.badCheck "a call through a fnsig slot checks arity", "Adder"

  # Generic fnsig (TODO.md §2): `fnsig Mapper[T, U]` used to be a parse
  # error, which blocked every higher-order generic API. A slot typed
  # `Mapper[int, str]` must validate calls through it against int/str, not
  # silently accept anything under gradual typing's bare-T/U workaround.
  t.src """
fnsig Mapper[T, U] = {value: T} -> U

type Box = {mapFn: Mapper[int, str]}

fn use({b: Box}) -> str:
  return {value: 1} b.mapFn
"""
  t.okCheck "generic fnsig parses and checks a correctly-typed call through it"

  t.src """
fnsig Mapper[T, U] = {value: T} -> U

type Box = {mapFn: Mapper[int, str]}

fn use({b: Box}) -> str:
  return {value: "wrong type"} b.mapFn
"""
  t.badCheck "generic fnsig rejects a call whose arg type doesn't match T", "Type Error"

  t.src """
fnsig Mapper[T, U] = {value: T} -> U

type Box = {mapFn: Mapper[int, str]}
"""
  t.emits "generic fnsig emits a real Nim generic proc-type alias",
          r"tuckˑfnsigˑMapper\*\[T, U\] = proc\(value: T\): U \{\.closure\.\}"
  t.emits "generic fnsig field instantiates concrete type args",
          r"tuckˑfnsigˑMapper\[int, string\]"

  t.src """
fnsig Mapper[T, U] = {value: T} -> U

type Box = {mapFn: Mapper[int, str]}

fn double({value: int}) -> str:
  return "doubled"

fn use({b: Box}) -> str:
  return {value: 5} b.mapFn

fn main() -> int:
  let b = {mapFn: double} Box
  let r = {b} use
  if r == "doubled":
    return 7
  return 0
"""
  t.runs "generic fnsig instantiation runs end to end through the Nim backend", 7

  t.src """
fn playTrack({id: int, name: str, ok: bool}) -> void:
  ...

fn main() -> void:
  let ext = {trackId: 42, title: "Slow Jam", active: true}
  ext playTrack
  return
"""
  t.okCheck "auto-match by type when names differ"

  t.src """
fn playTrack({id: int, length: int}) -> void:
  ...

fn main() -> void:
  let ext = {trackId: 42, durationMs: 215000}
  ext playTrack
  return
"""
  t.badCheck "ambiguous same-typed fields need an alias", "missing\\ required\\ field"

  t.src """
fn f({a: int, b: int}) -> void:
  ...

fn main() -> void:
  let r = {b: 2, a: 1}
  r f
  return
"""
  t.okCheck "name match wins over a same-typed rival field"

  t.src """
fn f({count: int, label: str}) -> void:
  ...

fn main() -> void:
  let r = {count: 7, title: "x"}
  r f
  return
"""
  t.okCheck "name matches first, then type fills the rest"

  t.src """
fn f({count: int, label: str}) -> void:
  ...

fn main() -> void:
  let r = {count: 7, other: 9}
  r f
  return
"""
  t.badCheck "no candidate of the required type", "missing\\ required\\ field\\ 'label"

  t.src """
fn f({id: int, name: str}) -> void:
  ...

fn main() -> void:
  {userId: 3, handle: "kobi"} f
  return
"""
  t.okCheck "auto-match on a struct literal argument"

  t.src """
fn f({n: int, x: f64}) -> void:
  ...

fn main() -> void:
  let r = {alpha: 1, beta: 2.5}
  r f
  return
"""
  t.okCheck "strict equality distinguishes int from f64"

  t.src """
fn f({n: int, m: int}) -> void:
  ...

fn main() -> void:
  let r = {alpha: 1, beta: 2}
  r f
  return
"""
  t.badCheck "same-typed numerics are still ambiguous", "missing\\ required\\ field"

  t.src """
distinct Milliseconds = u32 [trapping]

fn delay({ms: Milliseconds}) -> void:
  ...

fn main() -> void:
  let r = {timeout: 5}
  r delay
  return
"""
  t.badCheck "a distinct type does not auto-match its base", "missing\\ required\\ field\\ 'ms"

  t.src """
distinct Milliseconds = u32 [trapping]

fn ms(value: u32) -> Milliseconds:
  value Milliseconds

fn delay({ms: Milliseconds, label: str}) -> void:
  ...

fn main() -> void:
  let r = {timeout: 5.ms, name: "boot"}
  r delay
  return
"""
  t.okCheck "a distinct type auto-matches its own type"

  t.src """
fn playTrack({id: int, name: str, length: int}) -> void:
  ...

fn main() -> void:
  let ext = {trackId: 42, title: "Slow Jam", durationMs: 215000}
  let norm = ext alias(trackId -> id, title -> name, durationMs -> length)
  norm playTrack
  return
"""
  t.okCheck "explicit alias still works alongside auto-matching"

  # --- discard: an explicit, checked no-op / value-drop ---------------------
  # Was previously an unresolved bare identifier riding synthBareVariant's
  # silent Unknown fallback — parsed and typechecked as a sketch placeholder,
  # then failed at the TARGET compiler with "undeclared name: discard" on
  # Odin/D (Nim's own real `discard` keyword masked the gap by coincidence).
  t.src """
fn main() -> int:
  discard
  return 7
"""
  t.runs "bare discard is a real no-op, not a sketch placeholder", 7

  t.src """
import fs

fn main() -> int:
  {path: "/tmp/tuck-typecheck-discard.txt"} fs::readFile
  return 3
"""
  t.badCheck "dropping a fallible result without discard is still rejected",
             "unhandled error result"

  t.src """
import fs

fn main() -> int:
  {path: "/tmp/tuck-typecheck-discard.txt"} fs::readFile discard
  return 3
"""
  t.okCheck "<expr> discard is the sanctioned way to drop it, postfix"

  # A ':' with nothing inside — no statement, no discard — is a parse error
  # (TK-PA09), not silently accepted as an empty body.
  t.src "fn main() -> void:\n\nfn other() -> int:\n  return 0\n"
  t.badCheck "an empty block is rejected, not silently accepted", "TK-PA09"

  # --- sizeof/alignof: Odin's real builtin is size_of/align_of ------------
  # `sizeof(T)`/`alignof(T)` (parser_expr.ParenBuiltins) is also valid Nim
  # syntax, so that backend's emission was right by coincidence; Odin's own
  # builtin is spelled size_of/align_of, unfixed until this. Confirmed
  # broken by direct run before the fix: emitted `sizeof(int)` failed with
  # "Undeclared name: sizeof" building the Odin output directly.
  t.src """
fn main() -> int:
  return sizeof(int)
"""
  t.emitsOdin "Odin spells it size_of, not sizeof", r"size_of\(int\)"
  t.src """
fn main() -> int:
  return alignof(int)
"""
  t.emitsOdin "...and align_of, not alignof", r"align_of\(int\)"

  # synthVar's lookup chain (local -> nullary call -> bare variant) used to
  # end in a silent unknownType, not an error: a genuinely undefined bare
  # name passed tuck ch with exit 0. Tightened now that assertNoUnknownTypes
  # confirms nothing legitimate still reaches that fallback (TODO.md).
  t.src """
fn main() -> int:
  return totallyUndefinedName
"""
  t.badCheck "a genuinely undefined bare name is rejected, not <unknown>",
             "totallyUndefinedName"

  # A CALL in statement position whose value nothing receives (TK-TY18).
  # `5 double` on its own line computes an int and throws it away; binding,
  # returning, or an explicit `discard` all say what was meant.
  t.src """
fn double({n: int}) -> int:
  return n + n

fn main() -> int:
  5 double
  return 0
"""
  t.badCheck "a dropped call value is rejected", "TK-TY18"

  t.src """
fn double({n: int}) -> int:
  return n + n

fn main() -> int:
  let a = 5 double
  5 double discard
  return a
"""
  t.okCheck "binding it or discarding it are both accepted"

  # A void fn is the ordinary statement case and is untouched.
  t.src """
import console

fn shout({msg: str}) -> void [io]:
  {text: msg} printLine

fn main() -> void [io]:
  {msg: "hi"} shout
"""
  t.okCheck "a void call in statement position is unaffected"

  # A bare TASK call is a fire-and-forget spawn (spec 9.2) -- binding it is
  # what awaits -- so dropping its value is the point, not an oversight.
  t.src """
task work({n: int}) -> {r: int} [io]:
  return {r: n}

fn main() -> void [io]:
  {n: 1} work
  return
"""
  t.okCheck "a bare task call is a spawn, not a dropped value"

  # An empty list has no element type unless something supplies one. It used
  # to typecheck and emit an untyped `@[]` the backend could not name
  # ("cannot infer the type of the sequence"). Found 2026-09-06.
  t.src """
import seq
fn main() -> int:
  var acc = []
  return 0
"""
  t.badCheck "an untyped empty list is rejected", "TK-TY20"
  t.badCheck "...naming how to give it one", "seed it with its first element"

  # ...but the expected type supplies one where there is a declared Seq[T].
  t.src """
import seq
fn take({xs: Seq[int]}) -> int:
  return 0

fn main() -> int:
  return {xs: []} take
"""
  t.okCheck "an empty list takes its element type from a Seq[T] parameter"

  # An `Array[N, T]` destination is exactly N wide, so the literal's length is
  # checked against it rather than padded or truncated. Nothing pinned this
  # until the proc deciding it (determineListBase) was split, at which point
  # the suite would have stayed green either way.
  t.src """
fn take({xs: Array[3, int]}) -> int:
  return 0

fn main() -> int:
  return {xs: [1, 2]} take
"""
  t.badCheck "a short list into Array[N, T] is rejected",
             "has\\ 2\\ element\\(s\\)\\ but\\ Array\\[3,\\ _\\]"

  t.src """
fn take({xs: Array[3, int]}) -> int:
  return 0

fn main() -> int:
  return {xs: [1, 2, 3]} take
"""
  t.okCheck "...and one of exactly N is accepted"

  # A reserved word as a variable name names the WORD that collided, instead
  # of "Expected variable name" pointing at a good-looking name.
  t.src """
fn main() -> int:
  var pending = 1
  return pending
"""
  t.badCheck "a reserved word as a variable name says which word", "reserved word"

  # --- a fn that raises must NAME what it raises (TK-TY24) ----------------
  #
  # Ruled 2026-09-12. The `[error: E]` list is what BOTH sides are validated
  # against, and without it the consumer's `match r.err` was checked against
  # nothing: an arm naming a variant that exists nowhere was accepted and
  # emitted `of Wibble:` straight into the host compiler, which answered
  # "undeclared identifier". Requiring the bracket at the raise site closes
  # it at the root — a producer that can raise always says what it can raise.
  t.src """
type FsError:
  | NotFound

fn load({path: str}) -> !int [io]:
  return err FsError.NotFound

fn main() -> int:
  return 0
"""
  t.badCheck "a fn that raises without an error list is refused", "TK-TY24"

  # Re-raising counts: the caller still needs to know what can come out.
  t.src """
type FsError:
  | NotFound

fn load({path: str}) -> !int [io, error: FsError]:
  return err FsError.NotFound

fn wrap({path: str}) -> !int [io]:
  let r = {path: path} load
  if r.ok:
    return r.value
  return err r.err

fn main() -> int:
  return 0
"""
  t.badCheck "re-raising without an error list is refused too", "TK-TY24"

  # The point of the rule: with the list present, the CONSUMER is checked.
  t.src """
type FsError:
  | NotFound

fn load({path: str}) -> !int [io, error: FsError]:
  return err FsError.NotFound

fn use({path: str}) -> int [io]:
  let r = {path: path} load
  if r.ok:
    return r.value
  match r.err:
    Wibble: return 1
    _: return 2

fn main() -> int:
  return 0
"""
  t.badCheck "a match arm naming no variant is refused", "not a variant"

  # A TASK can declare the list too. It could not until 2026-09-12: its
  # bracket was a hand-rolled copy of parseSignatureTail that had never
  # learned `error:`, so a task that raised had no way to comply with the
  # rule above. `examples/14-task.tuck` is exactly that shape.
  t.src """
type HttpError:
  | Unreachable

task fetch({url: str}) -> !int [io, error: HttpError]:
  err HttpError.Unreachable

fn main() -> int:
  return 0
"""
  t.okCheck "a task may declare its error list"

  t.src """
type HttpError:
  | Unreachable

task fetch({url: str}) -> !int [io, error: HttpError]:
  err HttpError.Nope

fn main() -> int:
  return 0
"""
  t.badCheck "...and a task's raise is validated against it", "not a variant"

  # --- TK-TY25: a result bound and never read ------------------------------
  #
  # Ruled 2026-09-13. Dropping a result in statement position was already an
  # error; KEEPING it and ignoring it was not, which is the same omission with
  # a name attached. It is the shape that forgets to check whether a pool
  # handed out a slot — on the exhaustion path nobody tests.
  const finder = """
fn find({n: int}) -> ?int:
  if n > 0:
    return n
  return
"""
  t.src finder & """
fn main() -> int:
  let r = {n: 1} find
  return 0
"""
  t.badCheck "a result bound and never read is refused", "TK-TY25"

  # Four things answer it, and each must be enough on its own.
  t.src finder & """
fn main() -> int:
  let r = {n: 1} find
  if r.ok:
    return r.value
  return 0
"""
  t.okCheck "...guarding it answers"

  t.src finder & """
fn main() -> ?int:
  let r = {n: 1} find
  return r
"""
  t.okCheck "...returning it answers"

  t.src finder & """
fn use({v: ?int}) -> int:
  return 0

fn main() -> int:
  let r = {n: 1} find
  return {v: r} use
"""
  t.okCheck "...passing it on answers"

  t.src finder & """
fn main() -> int:
  {n: 1} find discard
  return 0
"""
  t.okCheck "...and `discard` says plainly that it is dropped"

  # A parameter is exempt: that value is the CALLER's choice to pass, and a
  # callee that hands it straight through never reads it either.
  t.src finder & """
fn use({v: ?int}) -> int:
  return 0

fn main() -> int:
  return 0
"""
  t.okCheck "a ?T parameter the callee never reads is not an error"

  # A construction's field values are checked against the DECLARED field
  # types (TK-TY26). Nothing checked this: `{n: "oops"} Holder` against
  # `n: int` typed clean, emitted `tuck_type_Holder(n: "oops")`, and the BACKEND's
  # compiler reported it — against generated code the author never wrote.
  # Calls had the check all along (checkArgField); constructions did not.
  t.src """
type Holder:
  n: int

fn main() -> int:
  let h = {n: "oops"} Holder
  return 0
"""
  t.badCheck "a construction field must fit its declared type", "TK-TY26"
  t.badCheck "...naming both types", "expects\\ int\\ but\\ got\\ str"

  # An object, not just a record type — same path, and the one the stdlib uses.
  t.src """
object Holder:
  n: int

fn main() -> int:
  let h = {n: "oops"} Holder
  return 0
"""
  t.badCheck "...on an object too", "TK-TY26"

  # Issue #13: storing into a `fnsig` slot IS a construction field, which is
  # why the fnRefVerdict machinery that would have refused it was never
  # reached. Calling THROUGH a slot was checked; the store was not.
  t.src """
fnsig Slot = {x: int} -> bool

type Holder:
  f: Slot

fn other({a: str}) -> str:
  return a

fn main() -> int:
  let h = {f: :other} Holder
  return 0
"""
  t.badCheck "a mismatched fn-ref cannot be stored in a fnsig slot", "TK-TY26"

  # ...and the matching one still stores.
  t.src """
fnsig Slot = {x: int} -> bool

type Holder:
  f: Slot

fn good({x: int}) -> bool:
  return x > 0

fn main() -> int:
  let h = {f: :good} Holder
  return 0
"""
  t.okCheck "...and a matching fn-ref still stores"

  # A MISSING field is a hole, reported by TK-TY16, not by this check —
  # the new rule looks only at fields actually supplied.
  t.src """
type Holder:
  n: int
  m: int

fn main() -> int:
  let h = {n: 1} Holder
  return h.m
"""
  t.badCheck "a missing field is still a hole, not a type error", "TK-TY16"

  # A size is a whole number the compiler KNOWS — a literal, a const naming
  # one, or a type parameter of the enclosing declaration (#58, #59).
  #
  # `Array[N, T]` used to carry its size as TEXT and act on it only when the
  # text was all digits, so a named size was unchecked in both directions: a
  # typo reached the host, and the length check below silently stopped
  # running.
  t.src """
type R:
  xs: Array[Nonexistent, int]

fn main() -> int:
  return 0
"""
  t.badCheck "an unknown Array size is refused here, not by the backend",
             "a\\ size\\ must\\ be\\ a\\ whole\\ number"

  t.src """
const N = 4

type R:
  xs: Array[N, int]

fn main() -> int:
  let r = {xs: [1, 2]} R
  return 0
"""
  t.badCheck "...and a const size still checks the literal's length",
             "has\\ 2\\ element\\(s\\)\\ but\\ Array\\[N,\\ _\\]\\ needs\\ exactly\\ 4"

  t.src """
const N = 2

type R:
  xs: Array[N, int]

fn main() -> int:
  let r = {xs: [1, 2]} R
  return 0
"""
  t.okCheck "...and a matching length passes"

  # A type PARAMETER has no number yet and must stay unevaluated.
  t.src """
type Buf[N]:
  xs: Array[N, int]

fn main() -> int:
  return 0
"""
  t.okCheck "a generic Array size is not a number and is left alone"

  # The attribute positions take the same grammar, and derive through consts.
  t.src """
const Cap = 4
const Fan = Cap * 2

actor Sink [queue: Fan]:
  n: int = 0

  on go():
    n = 1

fn main() -> int:
  return 0
"""
  t.okCheck "an actor's queue takes a derived const"
  t.emits "...and codegen emits the NUMBER, not the name", "Mailbox\\[[^,]*,\\ 8\\]"

  t.src """
actor Sink [queue: Nope]:
  n: int = 0

  on go():
    n = 1

fn main() -> int:
  return 0
"""
  t.badCheck "an unresolvable queue size says what is wanted",
             "a\\ literal,\\ or\\ a\\ `const`\\ naming\\ one"

  # #62: a const may be computed by a fn that declares no effects: it cannot
  # touch the world, so running it at build time is safe. The evaluator knows
  # let/var, if, return, comparisons and calls (recursion included), over
  # integers; the const becomes its number before any backend sees it.
  t.src """
fn pow2({n: int}) -> int:
  if n == 0:
    return 1
  let half = {n: n - 1} pow2
  return half * 2

fn slots({users: int}) -> int:
  let raw = users * 3
  if raw > 20:
    return 20
  return raw

const Cap = {users: 4} slots
const Big = {n: 5} pow2

actor Sink [queue: Cap]:
  k: int = 0

  on put({v: int}):
    k = v

fn main() -> int:
  let a: Array[Big, int] = [0; 32]
  return Cap + Big + a[3]
"""
  t.okCheck "a const may call an effect-free fn, and size a queue and an Array"
  t.emits "...and codegen emits the NUMBER", "Mailbox\\[[^,]*,\\ 12\\]"
  t.hostRuns "...and is that number on every backend", 44

  t.src """
import console

fn noisy({n: int}) -> int [io: console]:
  {text: "x"} printLine
  return n

const Cap = {n: 4} noisy

fn main() -> int:
  return Cap
"""
  t.badCheck "...but not a fn that declares an effect", "must be pure"

  t.src """
fn spin({n: int}) -> int:
  return {n: n + 1} spin

const Cap = {n: 1} spin

actor Sink [queue: Cap]:
  k: int = 0

  on put({v: int}):
    k = v

fn main() -> int:
  return 0
"""
  t.badCheck "...and a recursion that never ends is refused, not hung on", "TK-AC01"

  t.src """
fn grow({n: int}) -> int:
  if n == 0:
    return 1
  let r = {n: n - 1} grow
  return r * 1000

const Cap = {n: 10} grow

actor Sink [queue: Cap]:
  k: int = 0

  on put({v: int}):
    k = v

fn main() -> int:
  return 0
"""
  t.badCheck "...and an overflow is refused, as it would trap at run time", "TK-AC01"

  # The remaining two size positions check in the PARSER, which has one
  # declaration and no module — so they hand the spelling on and the checker
  # settles it. All five now take one grammar.
  t.src """
const Base = 2
const Slots = Base * 3

type Cell:
  n: int

pool Cells = Cell [count: Slots]

fn main() -> int:
  return 0
"""
  t.okCheck "a pool's count takes a derived const"
  t.emits "...and the pool is emitted with the NUMBER", "ObjectPool\\[[^,]*,\\ 6\\]"

  t.src """
type Cell:
  n: int

pool Cells = Cell [count: Nope]

fn main() -> int:
  return 0
"""
  t.badCheck "an unresolvable pool count says what is wanted",
             "a\\ literal,\\ or\\ a\\ `const`\\ naming\\ one"

  t.src """
const Budget = 16

resources [policy: lazy]:
  k [cap: Budget]

fn main() -> int:
  return 0
"""
  t.okCheck "a resource kind's cap takes a const"

  t.src """
resources [policy: lazy]:
  k [cap: Nope]

fn main() -> int:
  return 0
"""
  t.badCheck "an unresolvable cap says what is wanted",
             "a\\ literal,\\ or\\ a\\ `const`\\ naming\\ one"

  # A pool with no count is still refused, and a zero one too — deferring the
  # value must not lose the check that the number is usable.
  t.src """
type Cell:
  n: int

pool Cells = Cell [count: 0]

fn main() -> int:
  return 0
"""
  t.badCheck "a pool count of zero is still refused", "at\\ least\\ 1"

  t.finish()
