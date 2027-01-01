# compiler/codegen/nim/nim_literals.nim
#
# Leaves and plain values: literals, variables, `module::fn` names, struct
# and list literals, `fill`, interface wrapping, `copy` and `discard`.

import std/[strutils, tables]
import ../../[ast, resolution, codegen_common, name_prefix]
import ./nim_type, ./nim_ctx

proc genQualified*(ctx: CodegenCtx, e: Expr): string =
  ## `module::fn`: a real imported module rides Nim's own namespacing, and a
  ## sketch-pending qualified name maps to its mangled stub (`mod_fn`).
  ## A bare `:name` fn reference is cast to the module's C callback signature
  ## when it has one, so it can be handed to C.
  let modName = if e.modulePath.len > 0: e.modulePath[0] else: ""
  if modName == "":
    # `:name` — a bare fn reference. Feeding one to a C function pointer needs
    # the C calling convention; a cast is enough, so ordinary Tuck fns stay
    # ordinary Nim procs instead of every fn carrying a {.cdecl.} it rarely
    # needs. Non-capturing is guaranteed: Tuck fns are top-level.
    let cb = cCallbackSig(ctx.module, ctx.realModules)
    if cb != "": return "cast[" & cb & "](" & e.qualName & ")"
    return e.qualName
  elif e.qualModule in ctx.realModules: moduleAlias(e.qualModule) & "." & e.qualName
  else: modName & "_" & e.qualName

proc genInterfaceWrap*(inner, ifaceName, objName: string): string =
  ## A concrete object entering an interface slot is COPIED into the variant
  ## (spec §5.3): `Animal(tag: Animal_is_Dog, DogVal: d)`. The backend
  ## generates the right copy for managed fields, and the value owns its data
  ## — so it can be returned, stored in a field, or collected with no lifetime
  ## question. Mutation through it hits the copy, which is the same rule
  ## records and actor messages already follow.
  ##
  ## Takes the inner value ALREADY emitted: it is not always a bare name —
  ## `[{n: 1} A, {n: 2} B]` reaching a Seq[Rule] wraps two construction
  ## calls, and emitting `e.name` for those produced an empty field and an
  ## unwrapped element that Nim then typed as seq[tuck_A].
  ifaceName & "(tag: " & ifaceName & "_is_" & objName & ", " &
    objName & "Val: " & inner & ")"

const NimLitSuffix = {
  "u8": "'u8", "u16": "'u16", "u32": "'u32", "u64": "'u64",
  "i8": "'i8", "i16": "'i16", "i32": "'i32", "i64": "'i64",
}.toTable
  ## Nim's literal suffixes, for a literal whose width the checker settled but
  ## whose spelling would otherwise default to `int`. `int` itself is absent
  ## on purpose: it is Nim's default and suffixing every ordinary number would
  ## churn every golden for nothing.

proc genLit*(ctx: CodegenCtx, e: Expr): string =
  ## A literal in Nim syntax. A number carries the width the checker settled
  ## on (`'u8`...), and a decimal integer past `int64` is a `'u64` literal.
  case e.litKind
  of lkStr: "\"" & escapeStringLit(e.litValue) & "\""
  of lkInt:
    # An integer literal past the signed range is a u64 literal and has to say
    # so. Nim reads a bare one as `int` and refuses it — "number out of range:
    # '14695981039346656037'" — which is FNV-1a's offset basis, so every hash
    # constant in the stdlib lands here. Same shape as the D backend's `L`
    # suffix: a literal in an INFERRED position must carry its own width.
    const i64Max = "9223372036854775807"
    let digits = e.litValue.allCharsInSet({'0'..'9'})
    # Compare by LENGTH first: lexicographic order only agrees with numeric
    # order for equal-length digit strings, and "10000000000000000000" (20
    # digits) sorts BELOW i64Max (19) by first character.
    let tooBig = digits and (e.litValue.len > i64Max.len or
                             (e.litValue.len == i64Max.len and
                              e.litValue > i64Max))
    if tooBig: return e.litValue & "'u64"
    # Otherwise take the width the CHECKER settled on. A literal has no width
    # of its own — the place it is going does — so `fn f() -> u64: return 3`
    # must emit a uint64 literal or Nim reports "got 'int64' ... but expected
    # 'uint64'". synthLit reads the same expected-type channel to decide it.
    let t = ctx.res.typeFor(e)
    if t != nil and t.kind == tkNamed and t.name in NimLitSuffix:
      return e.litValue & NimLitSuffix[t.name]
    e.litValue
  of lkFloat:
    # A float literal Nim reads as `float` (64-bit) whatever it meets, so
    # `x * 10.0` with `x: f32` was computed and kept in f64 on Nim alone
    # (audit Y7). The width the checker settled on is spelled, as for ints.
    let t = ctx.res.typeFor(e)
    if t != nil and t.kind == tkNamed and t.name == "f32" and
       e.litValue.allCharsInSet({'0'..'9', '.', 'e', 'E', '-', '+'}):
      return e.litValue & "'f32"
    e.litValue
  else: e.litValue

proc genInputPayload(ctx: CodegenCtx): string =
  ## `input` — the whole incoming payload, rebuilt as a tuple.
  var parts: seq[string]
  for p in ctx.currentParams: parts.add(p.name & ": " & nimParamName(p.name))
  "(" & parts.join(", ") & ")"

proc genVar*(ctx: var CodegenCtx, e: Expr): string =
  ## A bare name: a checker-stamped call, a payload, a field, or a plain
  ## variable.
  if ctx.res.hasCall(e): ctx.genExpr(ctx.res.call(e))
  elif isInputRef(e, ctx.currentParams): ctx.genInputPayload()
  elif ctx.res.isOwnerField(e): "self." & e.name
  else: nimRtCallee(nimParamName(e.name))

proc genStruct*(ctx: var CodegenCtx, e: Expr): string =
  ## A payload/record literal as a Nim named tuple: `(a: 1, b: x)`.
  var parts: seq[string]
  for f in e.fields: parts.add(f.name & ": " & ctx.genExpr(f.value))
  "(" & parts.join(", ") & ")"

proc genFill*(ctx: var CodegenCtx, e: Expr): string =
  ## `[v; N]` (R8): a zero fill is `default(array[N, T])`, the zeroed
  ## storage; any other value goes through `tuckFill`.
  let n = ctx.genExpr(e.fillCount)
  let t = genType(fillElemType(ctx.res, e))
  if isZeroFill(e): "default(array[" & n & ", " & t & "])"
  else: "tuckFill[" & n & ", " & t & "](" & t & "(" & ctx.genExpr(e.fillValue) & "))"

proc genList*(ctx: var CodegenCtx, e: Expr): string =
  ## `@[a, b]` for a `Seq[T]` (Nim's dynamic seq), bare `[a, b]` for an
  ## `Array[N, T]` (Nim's fixed `array[N, T]`, which Nim itself infers as a
  ## STATIC array from a bracket literal with no `@`) — the checker already
  ## says which one this literal IS (synthList), so ask it rather than
  ## guessing. Getting this wrong is the bug that shipped once: a Seq-shaped
  ## `@[1, 2, 3, 4]` landed in a field declared `array[4, int]` and Nim
  ## rejected it outright.
  var items: seq[string]
  for it in e.items: items.add(ctx.genExpr(it))
  let t = ctx.res.typeFor(e)
  let isArray = t != nil and t.kind == tkApp and t.base != nil and
                t.base.kind == tkNamed and t.base.name == "Array"
  if isArray: "[" & items.join(", ") & "]"
  else: "@[" & items.join(", ") & "]"

proc genCopy*(ctx: var CodegenCtx, e: Expr): string =
  ## A value that shares nothing with its source (rule S; rule G chose which
  ## kind): Nim's own assignment, under `--mm:none`, copies a seq, a string and
  ## what they hold, and a string literal gets heap bytes of its own.
  "tuckCopy(" & ctx.genExpr(e.copied) & ")"

proc genDiscard*(ctx: var CodegenCtx, e: Expr): string =
  ## Nim's own `discard` is the identical construct, spelling and all —
  ## except over a task call, which SPAWNS: the spawn is a void statement
  ## that already drops the result nobody awaits, and Nim rejects `discard`
  ## of a void ("has no type", A97).
  let v = e.discardVal
  if v == nil: "discard"
  elif ctx.taskOf(v) != nil: ctx.genExpr(v)
  else: "discard " & ctx.genExpr(v)
