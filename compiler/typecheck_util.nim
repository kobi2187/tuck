# compiler/typecheck_util.nim
#
# Stateless type-checker helpers: pure functions over Type that need no
# TypeChecker context. Factored out so the checker's synthesis, flow, and
# validation modules can all share them without threading state.
import ast, ast_ops, semantics, tables, strutils, sets, sequtils
import diagnostics
export diagnostics   # every fail() caller needs the codes


proc typeParamNamed*(sp: Span, g: string): Type =
  ## The same abstraction, but carrying WHICH parameter it is —
  ## `<typeparam:K>`. Every `T` in a body used to collapse to one nameless
  ## sentinel, so `fn mk[K, V]({k: K, v: V}) -> Pair[K, V]` could not
  ## construct its own return type: the checker saw two indistinguishable
  ## abstractions and reported "cannot infer generic parameter 'K'".
  ## Everything that treated a type param as unknown still does — the name
  ## is read only where a binding needs to know which one it was.
  Type(span: sp, kind: tkNamed, name: NamedTypeParamPrefix & g & ">")

proc pendingType*(sp: Span): Type =
  ## Declared, not implemented (spec §5.4). Deliberately permissive: the whole
  ## point of the walking skeleton is that the program compiles and runs.
  Type(span: sp, kind: tkNamed, name: PendingName)

proc afterErrorType*(sp: Span): Type =
  ## Returned after fail() has already reported. Nothing should check it; it
  ## exists only because the code path needs a Type to return.
  Type(span: sp, kind: tkNamed, name: AfterErrorName)

proc branchOutcomeType*(sp: Span): Type =
  ## `on select:` as a task's own tail expression: every arm returns
  ## explicitly, so nothing ever reads the construct's own synthesized
  ## value — there is no real type to report. It is a deliberate answer, not
  ## a gap the checker failed to work out.
  Type(span: sp, kind: tkNamed, name: BranchOutcomeName)

proc typeParamName*(t: Type): string =
  ## Which type parameter a `<typeparam:K>` stands for, or "" for the
  ## nameless form.
  if t == nil or t.kind != tkNamed: return ""
  if not t.name.startsWith(NamedTypeParamPrefix): return ""
  t.name[NamedTypeParamPrefix.len .. ^2]

proc isPending*(t: Type): bool =
  ## Is `t` the `<pending>` sentinel — the type of a `pending` hole, which
  ## accepts anything until it is filled in?
  t != nil and t.kind == tkNamed and t.name == PendingName

proc isFlexible*(t: Type): bool =
  ## True only for types that are intentionally abstract or exist solely as
  ## control-flow bookkeeping. Missing types are represented by nil during
  ## local inference and are never stamped onto the typed AST.
  t == nil or (t.kind == tkNamed and
               (t.name in [TypeParamName, PendingName, EmptyRecName,
                           AfterErrorName, BranchOutcomeName] or
                t.name.startsWith(NamedTypeParamPrefix)))

const NumericNames* = ["int", "i8", "i16", "i32", "i64",
                       "u8", "u16", "u32", "u64", "usize",
                       "f32", "f64"].toHashSet

proc isNumeric*(t: Type): bool =
  ## Is `t` one of the builtin numeric types (any width, signed, unsigned or
  ## float)?
  t != nil and t.kind == tkNamed and t.name in NumericNames

type NarrowSite* = tuple[module: string, line, col: int, src, dst: string,
                         checked: bool, value: string]
  ## One `x ~T` cast the author wrote (issue #14 sibling, #16 step 4): where, the
  ## two types, and whether the compiler could confirm the value fits (a folded
  ## constant) or the author is accepting the risk.

var narrowSites*: seq[NarrowSite]
  ## Every narrowing cast the checker saw, for `--report-narrowing`. Module-level
  ## for the same reason `warnings` is: it is recorded from deep in the checker
  ## and drained once by the driver, which alone knows the file.

proc takeNarrowSites*(): seq[NarrowSite] =
  ## Hand over what has accumulated (deduplicated: a module checked twice by
  ## the iface-generics re-check records each site once) and reset.
  for s in narrowSites:
    if s notin result: result.add s
  narrowSites = @[]

type NumInfo* = tuple[isFloat: bool, bits: int, signed: bool]

var wordIs32* = false
  ## Set by the driver for a board: its `int` and `usize` have 32 bits.

proc numInfo(name: string, word32: bool): NumInfo =
  ## The shape of a builtin numeric type. `int` and `usize` are the target's
  ## word (ruled 2026-08-25): 32 bits or 64.
  case name
  of "i8": (false, 8, true)
  of "i16": (false, 16, true)
  of "i32": (false, 32, true)
  of "i64": (false, 64, true)
  of "int": (false, if word32: 32 else: 64, true)
  of "u8": (false, 8, false)
  of "u16": (false, 16, false)
  of "u32": (false, 32, false)
  of "u64": (false, 64, false)
  of "usize": (false, if word32: 32 else: 64, false)
  of "f32": (true, 32, true)
  else: (true, 64, true)

proc numericCanon*(name: string): string =
  ## Where the word has 64 bits `int` is i64 on every backend (ruled
  ## 2026-08-25), so the pair needs no cast. On a 32-bit target they are two
  ## types, and the source says where one becomes the other (#322).
  if name == "int" and not wordIs32: "i64" else: name

proc lossless(src, dst: string, word32: bool): bool =
  let s = numInfo(src, word32)
  let d = numInfo(dst, word32)
  if s.isFloat: return d.isFloat and d.bits >= s.bits
  if d.isFloat: return s.bits <= (if d.bits == 32: 16 else: 32)
  if s.signed == d.signed: d.bits >= s.bits
  elif d.signed: d.bits > s.bits
  else: false

proc losslessConversion*(src, dst: string): bool =
  ## Can `dst`, on this target, hold every value of `src` unchanged? If so
  ## `^` may be written. A sign crossing is never lossless: `-5` into `u32`
  ## gains bits and still changes.
  lossless(src, dst, wordIs32)

proc canLose*(src, dst: string): bool =
  ## May `~` be written: does the conversion lose on a 64-bit target or on a
  ## 32-bit one? So code that says `~int` for a board builds for a host as well,
  ## where nothing is lost (#322).
  not (lossless(src, dst, false) and lossless(src, dst, true))

proc castSpelling*(src, dst: string): string =
  ## How `src` becomes `dst`, right on every target where it can be.
  (if canLose(src, dst): "~" else: "^") & dst

type NumRange* = object
  ## The integers a builtin integer type holds, as far as an `int` can say:
  ## `u64` ends at the largest one.
  lo*, hi*: int
  bits: int
  signed: bool

proc numericRange*(name: string): NumRange =
  let n = numInfo(name, wordIs32)
  result = NumRange(lo: low(int), hi: high(int), bits: n.bits, signed: n.signed)
  if n.bits < 64:
    let top = 1 shl (n.bits - (if n.signed: 1 else: 0))
    result.hi = top - 1
    result.lo = if n.signed: -top else: 0
  elif not n.signed: result.lo = 0

proc lowBits*(r: NumRange, v: int): int =
  ## `v` as the type's low bits read it.
  if r.bits >= 64: return v
  result = v and ((1 shl r.bits) - 1)
  if r.signed and result > r.hi: result -= 1 shl r.bits

proc unsigned64*(r: NumRange): bool = r.bits == 64 and not r.signed

proc holds*(r: NumRange, f: float): bool =
  ## Is `f`, its fraction dropped, one of them?
  (f > r.lo.float - 1 or f == r.lo.float) and f < r.hi.float + 1

proc fitsIn*(name: string, v: int): bool =
  ## Does the integer `v` fit the integer type `name`? A float target takes
  ## any integer the checker can fold.
  let n = numInfo(name, wordIs32)
  if n.isFloat: return true
  if n.signed:
    if n.bits >= 64: return true
    let lim = 1 shl (n.bits - 1)
    v >= -lim and v < lim
  else:
    if v < 0: return false
    n.bits >= 64 or v < (1 shl n.bits)

proc fail*(msg: string, span: Span) =
  ## Raises a `SemanticError` at `span`. The uncoded form; `fail(dc, ...)`
  ## tags the message with its diagnostic code.
  ##
  ## The position travels on the error, not in the message: the driver
  ## prefixes `file:line:col:` to every diagnostic. This used to append
  ## " at line L:C" as well, so every checker error named its position twice
  ## (`m.tuck:8:11: ... at line 8:11`) while the effect checker's named it
  ## once.
  let err = newException(SemanticError, msg)
  err.line = span.line
  err.col = span.col
  raise err

proc fail*(dc: DiagCode, msg: string, span: Span) =
  ## The same rejection, carrying a lookup code (`TK-TY01: expects int but got
  ## str`). The uncoded overload above still works, so codes are adopted site
  ## by site rather than in one sweep — see diagnostics.nim.
  fail(withCode(dc, msg), span)

proc isWrapper*(t: Type): bool =
  ## Is `t` a result wrapper — `!T`, `?T` or `!?T`? They parse as tkApp with
  ## a tkNamed base of "!", "?" or "!?" and exactly one argument.
  t != nil and t.kind == tkApp and t.base != nil and t.base.kind == tkNamed and
    t.base.name in ["!", "?", "!?"] and t.args.len == 1

proc isBangQuestion*(t: Type): bool =
  ## `!?T` / `?!T` — the ONE wrapper carrying two independent questions: did
  ## it fail, and is it there. Everywhere else the two collapse: a `!T` that
  ## is not ok errored, a `?T` that is not ok is absent. Here `not ok` means
  ## either, which is why this is the only type where a presence guard can
  ## swallow an error.
  t != nil and t.kind == tkApp and t.base != nil and t.base.kind == tkNamed and
    t.base.name == "!?" and t.args.len == 1

proc unwrapEffect*(t: Type): Type =
  ## `t` with every `!`/`?`/`!?` wrapper peeled off — the payload type.
  if isWrapper(t):
    return unwrapEffect(t.args[0])
  t

proc isUninit*(t: Type): bool =
  ## `<uninit>[T]` — a declared field the construction did not supply. Shares
  ## tkApp's shape with the wrappers above but is deliberately NOT one of them:
  ## `!`/`?` are written by the author in a signature, this is inferred by the
  ## checker and never spelled in source. Adding it to isWrapper would make every
  ## wrapper site tell the user to guard something they never declared.
  t != nil and t.kind == tkApp and t.base != nil and t.base.kind == tkNamed and
    t.base.name == UninitName and t.args.len == 1

proc unwrapUninit*(t: Type): Type =
  ## The field's real type, marker removed. Used wherever the QUESTION is
  ## "what shape is this?" rather than "may I read it?" — record compatibility,
  ## and the boundary where a type is stamped for codegen.
  if isUninit(t): t.args[0] else: t

proc stripUninit*(t: Type): Type =
  ## A record with every field's marker removed — the shape it will have once
  ## the holes are filled. For comparisons that ask "is this the right TYPE?"
  ## rather than "may I read this?".
  if t == nil or t.kind != tkRecord: return unwrapUninit(t)
  var fs: seq[FieldDef]
  for f in t.fields:
    fs.add(FieldDef(name: f.name, typ: stripUninit(f.typ), span: f.span))
  Type(span: t.span, kind: tkRecord, fields: fs, identity: t.identity)

proc anyUninit*(t: Type): bool =
  ## Does this record carry a hole, at any depth? Recursive, so an Outer whose
  ## Inner has one still answers yes and keeps its structural type instead of
  ## collapsing back to the nominal declaration.
  if t == nil or t.kind != tkRecord: return false
  for f in t.fields:
    if isUninit(f.typ) or anyUninit(f.typ): return true
  false

proc markUninit*(t: Type, sp: Span): Type =
  ## Wrap a field's type as unsupplied. Idempotent: marking twice is the same
  ## as marking once, which keeps re-entrant construction paths honest.
  if isUninit(t): t
  else: Type(span: sp, kind: tkApp, args: @[t],
             base: Type(span: sp, kind: tkNamed, name: UninitName))

proc typeNames(ts: seq[Type]): string

proc orList*(names: seq[string]): string =
  ## `A`, `A or B`, `A, B or C`.
  if names.len < 2: names.join("") else: names[0 .. ^2].join(", ") & " or " & names[^1]

proc typeName*(t: Type): string

proc signatureType*(t: Type): string =
  ## A param's or result's type as its signature writes it, states and all.
  result = typeName(t)
  if t == nil or t.kind != tkNamed or t.states.len == 0: return
  var parts: seq[string]
  for s in t.states: parts.add result & "." & s
  result = parts.join(" | ")

proc typeName*(t: Type): string =
  ## A type as a diagnostic spells it — in source syntax where there is one:
  ## `(A, B)` for a tuple, `(A) -> R` for a fn type. A sum or union prints
  ## only as its kind (its variants would bury the message), an effect-typed
  ## value as `T [io]`, a rename as its underlying type.
  if t == nil: return "void"
  case t.kind
  of tkNamed: t.name
  of tkRecord:
    var parts: seq[string]
    for f in t.fields: parts.add(f.name & ": " & typeName(f.typ))
    "{" & parts.join(", ") & "}"
  of tkApp:
    if t.base != nil and t.base.kind == tkNamed and t.base.name in ["!", "?", "!?"]:
      t.base.name & typeName(t.args[0])
    elif isUninit(t):
      # reads as a state of the field, not a container of it
      typeName(t.args[0]) & " " & UninitName
    else:
      var parts: seq[string]
      for a in t.args: parts.add(typeName(a))
      typeName(t.base) & "[" & parts.join(", ") & "]"
  of tkSum: "sum type"
  of tkUnion: "union type"
  of tkTuple: "(" & typeNames(t.elems) & ")"
  of tkFunc:
    "(" & typeNames(t.params) & ") -> " & typeName(t.result) &
      (if t.funcEffects.len == 0: ""
       else: " [" & t.funcEffects.mapIt(effectName(it)).join(", ") & "]")
  of tkEffect:
    var effs: seq[string]
    for e in t.effects: effs.add(effectName(e))
    typeName(t.inner) & " [" & effs.join(", ") & "]"
  of tkRename: typeName(t.underlying)

proc typeNames(ts: seq[Type]): string =
  ## Several types, comma-separated, as typeName spells each.
  var parts: seq[string]
  for t in ts: parts.add(typeName(t))
  parts.join(", ")

