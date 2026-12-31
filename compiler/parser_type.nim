# compiler/parser_type.nim
#
# Type-expression parsing: parseType and its helpers (paren/brace/primary type
# forms, type-use attribute brackets, effect harvesting). Sits above the
# expression layer in the parser DAG — it calls parseExpr for attribute values
# (e.g. [align: 2]) but nothing calls back into it except the declaration layer.
import ast
import ../lexer
import std/strutils
import parser_base
import parser_expr        # attribute values are ordinary expressions
import parser_stringify   # attr value → string (toString)

proc parseType*(p: var Parser): Type   # internal recursion (paren/primary/self)

proc parseTypeUseAttrs(p: var Parser): seq[TypeAttr] =
  ## The inside of a type-use attribute bracket — `u16 [big_endian]`,
  ## `-> T [io]`, `!T [error: A | B]` — up to and including the `]` (the caller
  ## ate the `[`). `error:` yields one attr per listed enum.
  while p.current().kind != tkRBracket and p.current().kind != tkEOF:
    let attrSp = p.getSpan()
    let attrName = p.expectAttrName("Expected attribute name").value
    if attrName == "error":
      # [error: FsError | NetError] — one attr per listed enum
      discard p.expect(tkColon)
      result.add(TypeAttr(name: "error",
        value: p.expectName("Expected error enum name").value, span: attrSp))
      while p.current().kind == tkPipe:
        discard p.advance()
        result.add(TypeAttr(name: "error",
          value: p.expectName("Expected error enum name after '|'").value, span: attrSp))
      if p.current().kind == tkComma:
        discard p.advance()
      continue
    var val = ""
    if p.current().kind == tkColon:
      discard p.advance()
      val = p.parseExpr().toString()
    result.add(TypeAttr(name: attrName, value: val, span: attrSp))
    if p.current().kind == tkComma:
      discard p.advance()
  discard p.expect(tkRBracket)

proc parseParenType(p: var Parser, sp: Span): Type =
  ## (T, U) -> R fn types, (T) grouping, (A, B) tuples
  ## A `-> R` after the parens makes a fn type; one element alone is just
  ## grouping; several make a tuple.
  discard p.advance()
  var types: seq[Type]
  while p.current().kind != tkRParen and p.current().kind != tkEOF:
    types.add(p.parseType())
    if p.current().kind == tkComma:
      discard p.advance()
  discard p.expect(tkRParen)
  if p.current().kind == tkArrow:
    discard p.advance()
    let retType = p.parseType()
    return Type(span: sp, kind: tkFunc, params: types, result: retType)
  elif types.len == 1:
    return types[0]
  else:
    return Type(span: sp, kind: tkTuple, elems: types)

proc atEnumBody(p: Parser): bool =
  ## `{A, B}` or `{A = 10, B = 20}` (explicit values, for C enums), told from a
  ## record by the token after the first name.
  p.current().kind == tkLBrace and p.peek(1).kind == tkIdent and
    p.peek(2).kind in {tkComma, tkRBrace, tkAssign}

proc parseEnumBody(p: var Parser): Type =
  ## `{A, B}`: the payload-free sum a `type` or `distinct` gives a name to.
  let sp = p.getSpan()
  discard p.advance()
  var variants: seq[VariantDef]
  while p.current().kind != tkRBrace and p.current().kind != tkEOF:
    let vSp = p.getSpan()
    let name = p.expect(tkIdent, "Expected tag name in enum").value
    # `= N` pins the tag's numeric value. Required for C enums, whose
    # values are rarely 0,1,2 — a mis-numbered tag is silently the wrong
    # constant at the ABI boundary.
    var val = ""
    if p.current().kind == tkAssign:
      discard p.advance()
      if p.current().kind == tkMinus:
        discard p.advance()
        val = "-"
      val.add(p.expect(tkIntLit, "Expected integer after '=' in enum").value)
    variants.add(VariantDef(name: name, fields: @[], value: val, span: vSp))
    if p.current().kind == tkComma:
      discard p.advance()
  discard p.expect(tkRBrace)
  Type(span: sp, kind: tkSum, variants: variants, transitions: @[], attrs: @[])

proc refuseUnnamedEnum(p: var Parser) =
  ## `state: {Red, Green}`: an enum is a type of its own, so it has a name
  ## (ruled 2026-12-25, #300).
  let (line, col) = (p.current().line, p.current().column)
  var tags: seq[string]
  for v in p.parseEnumBody().variants:
    tags.add(if v.value == "": v.name else: v.name & " = " & v.value)
  let body = "{" & tags.join(", ") & "}"
  p.reportError("`" & body & "` is an enum with no name. An enum is a type of " &
                "its own. Fix: declare it, `type Name = " & body & "`, and " &
                "write `Name` here.", line, col, dc = dcPaUnnamedEnum)

proc parseBraceType(p: var Parser, sp: Span): Type =
  ## `{a: T, b: U}`, a record written in place.
  if p.atEnumBody(): p.refuseUnnamedEnum()
  discard p.advance()
  var fields: seq[FieldDef]
  while p.current().kind != tkRBrace and p.current().kind != tkEOF:
    let fSp = p.getSpan()
    let name = p.expectName("Expected field name in record definition").value
    p.failIfHostKeyword(name, fSp, "field")
    discard p.expect(tkColon)
    let typ = p.parseType()
    fields.add(FieldDef(name: name, typ: typ, attrs: @[], span: fSp))
    if p.current().kind == tkComma:
      discard p.advance()
  discard p.expect(tkRBrace)
  Type(span: sp, kind: tkRecord, fields: fields, attrs: @[])

# --- `Name`, `Name[args]`, `Name [attrs]` ----------------------------------
#
# One bracket after a type name is either ATTRIBUTES or TYPE ARGUMENTS, and
# the reserved words settle it: an attribute name belongs to the language, so
# it can never be a user's type parameter. `Box[error]` is therefore an
# attribute bracket — and rejected, which is correct.

proc bracketHoldsAttrs(p: Parser): bool =
  ## `[sealed]` — a reserved name. `[count: 4]` — valued, and a type argument
  ## is never followed by a colon. Anything else is a type argument.
  let first = p.peek(1)
  first.kind == tkAttr or (first.kind == tkIdent and p.peek(2).kind == tkColon)

proc meantAsTypeArg(p: Parser, nameTok: Token): bool =
  ## Did the user plainly mean `Box[error]` as a type argument? Only when the
  ## bracket is TIGHT against a Capitalized name: a spaced bracket is the
  ## ordinary attribute position (`-> !Temperature [io]`, `u16 [saturating]`).
  let brk = p.tokens[p.cursor - 1]
  brk.line == nameTok.line and
    brk.column == nameTok.column + nameTok.value.len and
    p.peek(1).kind == tkRBracket and
    nameTok.value.len > 0 and nameTok.value[0] in {'A'..'Z'}

proc rejectReservedTypeArg(p: var Parser, nameTok: Token, attr: string) =
  ## Reports `Box[error]`-style misuse: a reserved attribute word written
  ## where a type argument was plainly meant.
  p.reportError("`" & nameTok.value & "[" & attr & "]` — '" & attr &
    "' is a reserved attribute name and cannot be a type argument. Rename " &
    "it to something Capitalized and unreserved, e.g. `" & nameTok.value &
    "[Err]`.")

proc parseTypeArgs(p: var Parser, sp: Span, base: Type): Type =
  ## `Name[A, B]`. A SECOND bracket after the arguments is attributes —
  ## `Array[64, u8] [count: 8]`: args say what the type IS, attrs how it behaves.
  var args: seq[Type]
  while p.current().kind != tkRBracket and p.current().kind != tkEOF:
    args.add(p.parseType())
    if p.current().kind == tkComma:
      discard p.advance()
  discard p.expect(tkRBracket)
  result = Type(span: sp, kind: tkApp, base: base, args: args)
  if p.current().kind == tkLBracket:
    discard p.advance()
    result.attrs = p.parseTypeUseAttrs()

proc parseNamedType(p: var Parser, sp: Span): Type =
  ## `Name`, `mod::Name` (#36 — the type-position twin of `mod::fn`), then
  ## optional type arguments or attributes.
  var nameTok = p.advance()
  if nameTok.value == "float":
    p.reportError("There is no type `float`: write `f64` (what it meant) or " &
                  "`f32`. A float's width is a precision and a cost, so it " &
                  "is always written.", dc = dcPaFloatType)
  var qualifier: seq[string]
  while p.current().kind == tkColonColon and p.peek().kind == tkIdent:
    qualifier.add nameTok.value
    discard p.advance()          # `::`
    nameTok = p.advance()
  var base = Type(span: sp, kind: tkNamed, name: nameTok.value,
                  qualifier: qualifier)
  if p.current().kind != tkLBracket: return base
  let attrs = p.bracketHoldsAttrs()
  let first = p.peek(1)
  discard p.advance()  # eat "["
  if not attrs: return p.parseTypeArgs(sp, base)
  if first.kind == tkAttr and p.meantAsTypeArg(nameTok):
    p.rejectReservedTypeArg(nameTok, first.value)
  base.attrs = p.parseTypeUseAttrs()
  base

proc parsePrimaryType(p: var Parser): Type =
  ## One type without postfix operators: a `!`/`?`/`!?` wrapper, a paren or
  ## brace type, `fn`, a literal (array sizes, attribute values), or a name
  ## with its brackets.
  let sp = p.getSpan()
  let curr = p.current()
  if curr.kind in {tkBang, tkQuestion, tkBangQuestion}:
    # !T / ?T / !?T — result wrappers (spec 4.8), stored as tkApp on "!"/"?"/"!?"
    let marker = case curr.kind
      of tkBang: "!"
      of tkQuestion: "?"
      else: "!?"
    discard p.advance()
    let inner = p.parseType()
    let wrapBase = Type(span: sp, kind: tkNamed, name: marker)
    return Type(span: sp, kind: tkApp, base: wrapBase, args: @[inner])

  elif curr.kind == tkLParen:
    return p.parseParenType(sp)

  elif curr.kind == tkLBrace:
    return p.parseBraceType(sp)

  elif curr.kind == tkFn:
    discard p.advance()
    return Type(span: sp, kind: tkNamed, name: "fn")

  elif curr.kind in {tkIntLit, tkFloatLit, tkStrLit}:
    let val = p.advance().value
    return Type(span: sp, kind: tkNamed, name: val)

  elif curr.kind == tkIdent:
    return p.parseNamedType(sp)

  else:
    p.reportError("Unexpected token in type expression: " & $curr.kind)

proc effectMarkerFromName*(name: string, marker: var EffectMarker): bool =
  ## Maps an effect-marker identifier (`io`, `no_alloc`, ...) to its
  ## EffectMarker, or returns false for anything else. The `[...]` effect
  ## bracket has multiple callers (here, and parseSigBlock/parseTaskDecl/
  ## parseFnDecl in parser_decl_kinds.nim) and each wraps this same
  ## name->marker mapping in its own handling of `error:`/`emit:` sub-clauses
  ## and its own reaction to an unrecognized name (silently ignore vs. report
  ## an error) — those reactions differ enough between callers that forcing
  ## them into one loop would need a mode flag, so only the mapping itself is
  ## shared. Lives here, not in parser_decl_kinds.nim, because that module
  ## already imports this one for parseType — the reverse import would cycle.
  case name
  of "io": marker = emIo
  of "no_alloc": marker = emNoAlloc
  of "irq_safe": marker = emIrqSafe
  of "unsafe": marker = emUnsafe
  of "may_block": marker = emMayBlock
  of "no_recursion": marker = emNoRecursion
  of "priority": marker = emPriority
  of "pure": marker = emPure
  of "irq": marker = emIrq
  else: return false
  return true

# Effect markers written after a return type (`-> T [io]`) parse as attrs on T —
# or on the payload inside a !/? wrapper. Harvest them off wherever they landed.
type
  SignatureTail* = object
    ## What follows a signature's return type: its effect markers, the error
    ## enums it may raise, the C/runtime proc name an extern binds to, the
    ## registry kinds it acquires (§7.4), and what an extern does with what
    ## it is given: the arguments it KEEPS (`[keeps: value]`) and the one its
    ## result is a VIEW into (`[view: items]`). Effects, error
    ## enums and resource kinds can arrive from the return type itself (`!T`
    ## harvests) or from the `[...]` bracket.
    effects*: seq[EffectMarker]
    errTypes*: seq[string]
    emit*: string
    resources*: seq[string]
    keeps*: seq[string]
    view*: string
    writes*: seq[string]  # `[writes: items]`: the arguments it changes in place
    badIo*: string   # `[io: <name>]` naming no kind; the parser reports it
    depth*: int   # [recursion: N] — recursion allowed to N nested calls; 0 = unset
    urgent*: bool # `on reset() [urgent]:` — a message that jumps the queue
    fulfils*: string # `[fulfils: radio]`: the system instance a fn belongs to
    gives*: string   # `[gives: dst]`: a guarded C fn's written `Buf` (extern_bufs)
    length*: string  # `[length: result]`: where that `Buf`'s length comes from

proc takeAttr*(tail: var SignatureTail, name, value: string): bool =
  ## Folds one signature attribute that is not an effect marker into
  ## `tail`; false when `name` is not one of them.
  case name
  of "urgent": tail.urgent = value == ""   # `on reset() [urgent]:` (§9.1)
  of "error": tail.errTypes.add(value)   # [error: FsError | NetError]
  of "emit": tail.emit = value
  of "resource": tail.resources.add(value)  # [resource: udp] §7.4
  of "keeps": tail.keeps.add(value)
  of "view": tail.view = value
  of "fulfils": tail.fulfils = value
  of "writes": tail.writes.add(value)
  of "gives": tail.gives = value
  of "length": tail.length = value
  of "recursion":
    try: tail.depth = parseInt(value)
    except ValueError: return false
  else: return false
  true

proc harvestEffects*(t: Type, tail: var SignatureTail) =
  ## `emit` is harvested here for the same reason `error` is: a bracket
  ## written after the RETURN TYPE is parsed as attributes ON that type, so
  ## parseEffectList never sees it. `[error: E]` was already lifted out; the
  ## `[emit: "..."]` beside it was silently kept as a type attribute and
  ## dropped, so an extern declaring the runtime symbol it binds to was
  ## ignored — `fn len[T]({...}) -> int [emit: "rtSeqLen"]` emitted a call to
  ## `len`, not `rtSeqLen`. (The same swallow TK-PA12 notes for unknown
  ## markers; this is the half of it that was load-bearing.)
  if t == nil: return
  var kept: seq[TypeAttr]
  for a in t.attrs:
    var marker: EffectMarker
    if a.name == "io" and a.value != "":
      if ioKindMarker(a.value, marker): tail.effects.add(marker)
      else: tail.badIo = a.value
    elif effectMarkerFromName(a.name, marker): tail.effects.add(marker)
    elif not tail.takeAttr(a.name, a.value): kept.add(a)
  t.attrs = kept
  if t.kind == tkApp and t.base != nil and t.base.kind == tkNamed and
     t.base.name in ["!", "?", "!?"]:
    for arg in t.args:
      harvestEffects(arg, tail)

proc parseWholeType(p: var Parser): Type =
  ## A full type: a primary type followed by any postfix forms — `* N`
  ## repetition, `{a -> b}` field renames, `+` unions, and postfix `?`/`!`
  ## wrappers.
  let sp = p.getSpan()
  var res = p.parsePrimaryType()
  while true:
    let curr = p.current()
    if curr.kind == tkStar:
      discard p.advance()
      let countSp = p.getSpan()
      let countVal = p.expect(tkIntLit, "Expected type multiplication count").value
      let starBase = Type(span: sp, kind: tkNamed, name: "*")
      let countType = Type(span: countSp, kind: tkNamed, name: countVal)
      res = Type(span: sp, kind: tkApp, base: starBase, args: @[res, countType])
    elif curr.kind == tkLBrace and p.peek(1).kind in {tkIdent, tkAttr} and
         p.peek(2).kind == tkArrow:
      let renames = p.parseRenameList("a type's field renames")
      res = Type(span: sp, kind: tkRename, underlying: res, renames: renames)
    elif curr.kind == tkPlus:
      discard p.advance()
      let rightWithSuffix = p.parseType()
      if res.kind == tkUnion:
        res.members.add(rightWithSuffix)
      else:
        res = Type(span: sp, kind: tkUnion, members: @[res, rightWithSuffix])
    elif curr.kind in {tkQuestion, tkBang, tkBangQuestion}:
      # postfix wrappers: int? (option), int! (fallible), int?! (both) —
      # equivalent to the prefix forms ?T / !T / !?T
      discard p.advance()
      let wname = case curr.kind
                  of tkQuestion: "?"
                  of tkBang: "!"
                  else: "!?"
      res = Type(span: sp, kind: tkApp,
                 base: Type(span: sp, kind: tkNamed, name: wname), args: @[res])
    else:
      break
  return res


const StateElsewhere = "A state is written on a whole param or result of a " &
  "fn, as `c: Conn.Authed`; not on a field or a variable, and not inside " &
  "`?`, `!`, `Seq[..]` or another type"

proc parseType*(p: var Parser): Type =
  ## A type anywhere but on a fn's whole param or result, so with no state.
  result = p.parseWholeType()
  if result.kind == tkNamed and p.current().kind == tkDot and
     p.peek(1).kind == tkIdent:
    p.reportError(StateElsewhere)

proc parseNamedBody*(p: var Parser): Type =
  ## What `type X =` and `distinct X =` name: any type, or an enum's `{A, B}`,
  ## which is written nowhere else.
  if p.atEnumBody(): p.parseEnumBody() else: p.parseType()

proc parseState(p: var Parser, typ: Type) =
  ## `.Authed` after `Conn`: one more state of `typ`.
  let sp = p.getSpan()
  discard p.expect(tkDot, "Expected `." & "` and a state: each state in a " &
                   "signature names its type, as `" & typ.name & ".A | " &
                   typ.name & ".B`")
  let state = p.expect(tkIdent, "Expected the name of a state of " & typ.name).value
  if state in typ.states:
    p.reportError("`" & typ.name & "." & state & "` is written twice", sp.line, sp.col)
  typ.states.add state

proc parseSignatureType*(p: var Parser): Type =
  ## The type of a param or a result: any type, or states of one (spec 4.4b):
  ## `Conn.Authed`, `Conn.Connected | Conn.Authed`.
  result = p.parseWholeType()
  if p.current().kind != tkDot: return
  if result.kind != tkNamed or result.attrs.len > 0:
    p.reportError(StateElsewhere)
  p.parseState(result)
  while p.current().kind == tkPipe:
    discard p.advance()
    let sp = p.getSpan()
    let next = p.parsePrimaryType()
    if next.kind != tkNamed or next.name != result.name or
       next.qualifier != result.qualifier:
      p.reportError("Every state here is one of " & result.name & "'s: write `" &
                    result.name & ".A | " & result.name & ".B`", sp.line, sp.col)
    p.parseState(result)
  # `-> Conn.Authed [io]`: what a result's own brackets hold.
  if p.current().kind == tkLBracket and p.bracketHoldsAttrs():
    discard p.advance()
    result.attrs = p.parseTypeUseAttrs()

# Make `parseType` reachable from the expression layer, which sits BELOW this
# module in the parser DAG and cannot import it. `let x: T = v` is the only
# crossing; see parser_base.parseTypeHook.
parseTypeHook = parseType
parseCastTypeHook = parsePrimaryType
