# compiler/parser_decl_kinds.nim
#
# Per-DeclKind parsers dispatched by parser.nim's parseDecl, plus the
# smaller building blocks shared across them (param lists, effect lists,
# signature tails, generics, attrs). None of these recurse back into
# parseDecl itself — the ones that do (object/actor bodies, arena/errors/
# mixin/when blocks parsing NESTED declarations) stay in parser.nim
# alongside the dispatch, since a satellite parseDecl already imports can
# never import parseDecl back.
import ast, strutils, sequtils
import ast_query
import ../lexer
import parser_base
import parser_expr
import parser_stringify
import parser_type
import diagnostics
import system_syntax
import extern_bufs

type
  ExternBinding* = object
    ## Where an extern block's signatures are actually implemented.
    header: string   # a C header to include
    lib: string      # a bare library name, decorated per backend
    impls: seq[tuple[backend, module: string]]

# `(params)` — a fn/task/decision/sig parameter list. Each param is either
# brace-destructured (`{a: T, b: U}`, one entry per field) or bare
# (`name: Type`), with a bare `self` (no `: Type`) special-cased to `Self`.
# The same list shape was open-coded at four call sites (parseSigBlock,
# parseTaskDecl, parseFnDecl, parseDecisionDecl); this is that shape, once.
proc parseBraceParams*(p: var Parser, pSp: Span, params: var seq[Param]) =
  ## Parses one `{a: T, b: U}` destructured group, appending each field as
  ## its own Param sharing the group's span. Assumes the opening `{`.
  discard p.advance()
  while p.current().kind != tkRBrace and p.current().kind != tkEOF:
    let nameSp = p.getSpan()
    let paramName = p.expectName("Expected parameter name").value
    p.failIfHostKeyword(paramName, nameSp)
    discard p.expect(tkColon)
    let paramType = p.parseSignatureType()
    params.add(Param(name: paramName, typ: paramType, span: pSp))
    if p.current().kind == tkComma:
      discard p.advance()
  discard p.expect(tkRBrace)

proc parseBareParam*(p: var Parser, pSp: Span): Param =
  ## Parses one `name: Type` param. A bare `self` (no `: Type` follows) is
  ## the implicit-Self special case: it types itself as `Self`.
  let nameSp = p.getSpan()
  let paramName = p.expectName("Expected parameter name").value
  p.failIfHostKeyword(paramName, nameSp)
  if paramName == "self" and p.current().kind != tkColon:
    return Param(name: paramName, typ: Type(span: pSp, kind: tkNamed, name: "Self"), span: pSp)
  discard p.expect(tkColon)
  Param(name: paramName, typ: p.parseSignatureType(), span: pSp)

proc parseDeclAttrs*(p: var Parser, attrs: var seq[TypeAttr]) =
  ## [packed, align: 2, ...] — attribute bracket on a declaration (appends,
  ## since some callers pre-seed attrs)
  ## `invariant` is refused here: it is a block inside the type body.
  if p.current().kind != tkLBracket: return
  discard p.advance()
  while p.current().kind != tkRBracket and p.current().kind != tkEOF:
    let attrSp = p.getSpan()
    let attrName = p.expectAttrName("Expected attribute name").value
    if attrName == "invariant":
      p.reportError("invariant is a block inside the type body, not an attribute: `invariant:` then one indented predicate per line", attrSp.line, attrSp.col)
    var val = ""
    if p.current().kind == tkColon:
      discard p.advance()
      val = p.parseExpr().toString()
    attrs.add(TypeAttr(name: attrName, value: val, span: attrSp))
    if p.current().kind == tkComma:
      discard p.advance()
  discard p.expect(tkRBracket)

proc parseInvariantBlock*(p: var Parser, members: var seq[Decl]) =
  ## invariant: block — one predicate per line, stored as dkExpr members
  ## (spec 4.7; the only form — inline/attr invariants are parse errors)
  let fSp = p.getSpan()
  discard p.advance() # eat "invariant"
  discard p.expect(tkColon)
  if p.current().kind == tkNewline:
    discard p.advance()
    while p.current().kind == tkNewline:
      discard p.advance()
    discard p.expect(tkIndent)
    while p.current().kind != tkDedent and p.current().kind != tkEOF:
      if p.current().kind == tkNewline:
        discard p.advance()
        continue
      let eSp = p.getSpan()
      members.add(Decl(span: eSp, kind: dkExpr, expr: p.parseExpr()))
      if p.current().kind == tkNewline:
        discard p.advance()
    discard p.expect(tkDedent)
  else:
    p.reportError("invariant is a block: `invariant:` then one indented predicate per line", fSp.line, fSp.col)
  if p.current().kind == tkNewline:
    discard p.advance()

proc parsePendingHole*(p: var Parser): Decl =
  ## `...` on a body line of its own — an unwritten body, in a position that
  ## is not a fn (an actor body, an errors handler). One token now, so no
  ## tkDotDot + tkDot rebuild.
  let sp = p.getSpan()
  discard p.advance()
  if p.current().kind == tkNewline: discard p.advance()
  Decl(span: sp, kind: dkExpr, expr: Expr(span: sp, kind: exkTripleDot))

proc isPendingHole*(p: Parser): bool =
  ## Does the current line begin with `...` — an unwritten body standing in a
  ## member position?
  p.current().kind == tkTripleDot

proc isSatisfiesLine*(p: Parser): bool =
  ## Gated on an Ident following, so a FIELD named `satisfies: bool` still
  ## parses as a field.
  p.current().kind == tkIdent and p.current().value == "satisfies" and
    p.peek(1).kind == tkIdent

proc parseSatisfiesLine*(p: var Parser, hasFields: bool): Decl =
  ## `satisfies I` (spec §5.2) — a body line beside the `+` composition lines.
  ## Collected as a dkExpr member because parseObjectBody is shared with
  ## dkActor and has no out-param; the dkObject arm sifts it into the
  ## `satisfies` field, exactly as `+ X` is sifted by isCompositionEntry.
  ##
  ## CONTRACTS COME FIRST: a `satisfies` line must precede the object's
  ## fields, so what the object PROMISES is visible before its data. Reading a
  ## body top-down then answers "what is this for" before "what does it hold",
  ## and the promise cannot hide below a long field list.
  let sSp = p.getSpan()
  if hasFields:
    p.reportError("`satisfies` must come before the object's fields — " &
                  "state the contract first, then the data", sSp.line, sSp.col)
  discard p.advance()
  let iname = p.expect(tkIdent,
                       "Expected interface name after 'satisfies'").value
  # `satisfies Machine {noise -> machineNoise}` — this object implements the
  # contract's `noise` as its own `machineNoise`, so two contracts that both
  # require a `noise` can be satisfied by one object.
  let renames = if p.current().kind == tkLBrace:
                  p.parseRenameList("`satisfies " & iname & "`")
                else: @[]
  if p.current().kind == tkNewline: discard p.advance()
  Decl(span: sSp, kind: dkExpr, name: iname, renames: renames,
       expr: Expr(span: sSp, kind: exkVar, name: satisfiesMark))

proc parseObjectField*(p: var Parser): FieldDef =
  ## `name: Type`, or `name: Type = value` — one field. The initialiser is
  ## KEPT: it was parsed and thrown away, so an actor's `level: int = 80`
  ## started at 0 on every backend while `tuck ch` said OK (#87). Whether a
  ## field may have one is the checker's call (TK-TY30).
  let fSp = p.getSpan()
  let fName = p.expectName("Expected field or member name in object").value
  p.failIfHostKeyword(fName, fSp, "field")
  discard p.expect(tkColon)
  let fType = p.parseType()
  var init: Expr = nil
  if p.current().kind == tkAssign:
    discard p.advance()
    init = p.parseExpr()
  if p.current().kind == tkNewline: discard p.advance()
  FieldDef(name: fName, typ: fType, attrs: @[], span: fSp, default: init)

proc parseDecisionBody*(p: var Parser): Expr =
  ## A decision table's rows. Each `| pat pat ... -> body` becomes a
  ## subject-less one-arm `match` whose pattern is a tuple of the columns —
  ## the shape lowering_decisions reads back.
  let sp = p.getSpan()
  discard p.expect(tkNewline)
  discard p.expect(tkIndent)
  var stmts: seq[Expr]
  while p.current().kind != tkDedent and p.current().kind != tkEOF:
    if p.current().kind == tkNewline:
      discard p.advance()
      continue
    discard p.expect(tkPipe)
    var rowPats: seq[Pattern]
    while p.current().kind != tkArrow and p.current().kind != tkEOF:
      rowPats.add(p.parsePattern())
    discard p.expect(tkArrow)
    let bodyExpr = p.parseExpr()
    let rowArm = MatchArm(pattern: Pattern(span: sp, kind: pkTuple, elems: rowPats), body: bodyExpr, span: sp)
    let rowExpr = Expr(span: sp, kind: exkMatch, subject: nil, arms: @[rowArm])
    stmts.add(rowExpr)
    if p.current().kind == tkNewline:
      discard p.advance()
  discard p.expect(tkDedent)
  return Expr(span: sp, kind: exkBlock, stmts: stmts)

proc parseErrorTypes*(p: var Parser, errTypes: var seq[string]) =
  ## `[error: E]` or `[error: E | F]` — the enums this fn may raise.
  discard p.expect(tkColon)
  errTypes.add(p.expectName("Expected error enum name after 'error:'").value)
  while p.current().kind == tkPipe:
    discard p.advance()
    errTypes.add(p.expectName("Expected error enum name after '|'").value)

proc parseSigName*(p: var Parser, what: string): string =
  ## The declared name, possibly a module-qualified sketch stub
  ## (`fn http::get(...)`).
  ##
  ## `expectName`: a fn name is read bare at every call site, so an
  ## attribute word is refused here with TK-PA08 (ruled 2026-09-27, R4). It
  ## used to be accepted — `fn error(...)` in a `pending:` block, for the log
  ## level's verb (FRICTIONS #5b) — but no call to such a fn could be
  ## written: `{msg: m} error` cannot parse the attribute word as a callee.
  result = p.expectName(
                    "Expected function name in " & what & " declaration").value
  if p.current().kind != tkColonColon: return
  discard p.advance()
  result.add("::" & p.expect(tkIdent, "Expected identifier after '::'").value)

proc parseReturnType*(p: var Parser): Type =
  ## `-> T`, absent on a fn that returns nothing.
  if p.current().kind != tkArrow: return nil
  discard p.advance()
  p.parseSignatureType()

proc parseOptionalBody*(p: var Parser): Expr =
  ## `: body`, absent on a body-less signature.
  if p.current().kind != tkColon: return nil
  discard p.advance()
  p.parseBlock()

proc parseBraceFields*(p: var Parser): seq[FieldDef] =
  ## `{name: Type, ...}` — a variant's payload fields.
  discard p.expect(tkLBrace)
  while p.current().kind notin {tkRBrace, tkEOF}:
    let fSp = p.getSpan()
    let fName = p.expectName("Expected variant field name").value
    p.failIfHostKeyword(fName, fSp, "field")
    discard p.expect(tkColon)
    result.add(FieldDef(name: fName, typ: p.parseType(), attrs: @[], span: fSp))
    if p.current().kind == tkComma: discard p.advance()
  discard p.expect(tkRBrace)

proc parseGenericParams*(p: var Parser): seq[string] =
  ## `type Box[T]` — generic params are Uppercase idents; attrs are lowercase,
  ## which is what tells `Box[T]` apart from `u16 [saturating]`.
  if not (p.current().kind == tkLBracket and p.peek(1).kind == tkIdent and
          p.peek(1).value.len > 0 and p.peek(1).value[0] in {'A'..'Z'}): return
  discard p.advance()
  while p.current().kind notin {tkRBracket, tkEOF}:
    result.add(p.expect(tkIdent, "Expected generic parameter name").value)
    if p.current().kind == tkComma: discard p.advance()
  discard p.expect(tkRBracket)

proc parseAliasBody*(p: var Parser, sp: Span, name: string,
                    generics: seq[string], attrs: seq[TypeAttr]): Decl =
  ## `type X = <type>`. Attributes may sit on EITHER side of the `=`:
  ##   type X [packed] = u16      (collected before the `=`)
  ##   type X = u16 [saturating]  (collected by parseType, after it)
  ## Keep both — assigning here used to CLOBBER the trailing ones, which is
  ## why `[saturating]` was silently dropped.
  discard p.advance()
  let aliasType = p.parseNamedBody()
  if p.current().kind == tkNewline: discard p.advance()
  for a in attrs: aliasType.attrs.add(a)
  Decl(span: sp, kind: dkType, name: name, generics: generics,
       typeBody: aliasType)

proc parseTransition*(p: var Parser): Transition =
  ## `From -> To`, or `From -> To: f, g`: one edge of a sum type's transition
  ## table, and the fns that may take it.
  let tSp = p.getSpan()
  let fromState = p.expect(tkIdent, "Expected transition source state").value
  discard p.expect(tkArrow)
  let toState = p.expect(tkIdent, "Expected transition target state").value
  var by: seq[string]
  if p.current().kind == tkColon:
    discard p.advance()
    by.add p.expectName("Expected the name of a fn that takes this transition").value
    while p.current().kind == tkComma:
      discard p.advance()
      by.add p.expectName("Expected a fn's name after ','").value
  if p.current().kind == tkNewline: discard p.advance()
  Transition(`from`: fromState, to: toState, by: by, span: tSp)

proc isIdentityLine*(p: Parser): bool =
  ## `identity: link, session` in a type's body.
  p.current().kind == tkIdent and p.current().value == "identity" and
    p.peek(1).kind == tkColon

proc parseIdentityLine(p: var Parser, identity: var seq[string]) =
  ## The fields that say which one a thing is. The checker finds them.
  if identity.len > 0:
    p.reportError("a type has one `identity:` line: name every field on it, " &
                  "`identity: link, session`")
  discard p.advance()          # `identity`
  discard p.expect(tkColon)
  identity.add p.expectName("Expected the name of a field after `identity:`").value
  while p.current().kind == tkComma:
    discard p.advance()
    identity.add p.expectName("Expected a field's name after ','").value
  if p.current().kind != tkNewline:
    p.reportError("`identity:` lists the names of fields, `identity: link, " &
                  "session`, and nothing else")
  discard p.advance()

proc parseTypeField*(p: var Parser): FieldDef =
  ## `name: Type`, or `name: Type = value` — one field of a record or actor
  ## body. The initialiser is KEPT (#87, as in parseObjectField); only an
  ## actor field may have one, which the checker enforces (TK-TY30).
  let fSp = p.getSpan()
  let fName = p.expectName("Expected field or variant in type").value
  p.failIfHostKeyword(fName, fSp, "field")
  discard p.expect(tkColon)
  let fType = p.parseType()
  var init: Expr = nil
  if p.current().kind == tkAssign:
    discard p.advance()
    init = p.parseExpr()
  if p.current().kind == tkNewline: discard p.advance()
  FieldDef(name: fName, typ: fType, attrs: @[], span: fSp, default: init)

proc parseSelectSource*(p: var Parser): string =
  ## A bare message name, or a dotted event source like `timer.1s` /
  ## `timeout.5s` / `resp.ok` (timers and readiness — parsed now, given
  ## meaning in a later phase). Consumed up to the arrow.
  result = p.expect(tkIdent, "Expected a select source").value
  while p.current().kind in {tkDot, tkIdent, tkIntLit} and
        p.current().kind != tkArrow:
    result.add(p.advance().value)

proc parseSelectBinding*(p: var Parser, armSp: Span): seq[Param] =
  ## `-> {name: Type, ...}` typed binding — the arm IS the message decl.
  ## `shutdown` (reserved) and empty-payload arms use `-> {}`.
  if p.current().kind != tkLBrace: return
  discard p.advance()
  while p.current().kind notin {tkRBrace, tkEOF}:
    let bn = p.expect(tkIdent, "Expected binding name").value
    var bt: Type = nil
    if p.current().kind == tkColon:
      discard p.advance()
      bt = p.parseType()
    result.add(Param(name: bn, typ: bt, span: armSp))
    if p.current().kind == tkComma: discard p.advance()
  discard p.expect(tkRBrace)

proc parseQualifiedName*(p: var Parser): string =
  ## `name` or `Type.member` — a fn may be declared as a member.
  result = p.expectName("Expected function or event name").value
  while p.current().kind == tkDot:
    discard p.advance()
    result.add("." & p.expectName(
                       "Expected qualified name component").value)

proc parseBracketedNames*(p: var Parser, what: string): (seq[string], seq[seq[Type]]) =
  ## `[A, B, C]` — a comma-separated name list in brackets, each optionally
  ## followed by `: Bound (+ Bound)*` (spec §5.5) — `[T: Sortable + Hashable]`,
  ## `[C: Indexable[E], E]`. Returns the bare names and, parallel to them, each
  ## one's required groups as TYPES (empty seq = unconstrained), so a generic
  ## group keeps its arguments.
  ##
  ## Each bound goes through parseType, which is what makes `Indexable[E]`
  ## work without a second type grammar here. parseType also folds `A + B`
  ## into one tkUnion, so the `+`-joined form arrives as a single member list
  ## and is flattened back out — the bounds are separate requirements, not a
  ## composed type.
  if p.current().kind != tkLBracket: return
  discard p.advance()
  while p.current().kind notin {tkRBracket, tkEOF}:
    result[0].add(p.expect(tkIdent, "Expected " & what).value)
    var bounds: seq[Type]
    if p.current().kind == tkColon:
      discard p.advance()
      let t = p.parseType()
      if t != nil and t.kind == tkUnion:
        for m in t.members:
          if m != nil: bounds.add(m)
      elif t != nil:
        bounds.add(t)
    result[1].add(bounds)
    if p.current().kind == tkComma: discard p.advance()
  discard p.expect(tkRBracket)

proc parseSigGenerics*(p: var Parser): (seq[string], seq[seq[Type]]) =
  ## `fn toStr[T](...)` — Uppercase-first idents, like fn declarations, each
  ## optionally bounded: `fn splice[A: Self, B: Self](...)` in an interface.
  if not (p.current().kind == tkLBracket and p.peek(1).kind == tkIdent and
          p.peek(1).value.len > 0 and p.peek(1).value[0] in {'A' .. 'Z'}): return
  p.parseBracketedNames("type parameter")

proc parseBitSpec*(p: var Parser): string =
  ## `bit 0` or `bits 3..7` — the layout a register field occupies, kept as
  ## the field's type NAME so codegen can lower it per backend.
  var bitType = ""
  if p.current().kind == tkIdent: bitType = p.advance().value
  var bitVal = ""
  if p.current().kind == tkIntLit:
    bitVal = p.advance().value
    if p.current().kind == tkDotDot:
      bitVal.add("..")
      discard p.advance()
      if p.current().kind == tkIntLit:
        bitVal.add(p.advance().value)
  bitType & " " & bitVal

proc parseAccessAttrs*(p: var Parser): seq[TypeAttr] =
  ## Optional `[read, write]` on a register field.
  if p.current().kind != tkLBracket: return
  discard p.advance()
  while p.current().kind notin {tkRBracket, tkEOF}:
    let sp = p.getSpan()
    let name = p.expect(tkIdent, "Expected access attribute").value
    result.add(TypeAttr(name: name, value: "", span: sp))
    if p.current().kind == tkComma: discard p.advance()
  discard p.expect(tkRBracket)

# errors [policy: strict|continue|exit]: on unhandled(...) (spec 4.9)
const ErrorPolicies = ["strict", "continue", "exit"]

proc parseErrorPolicy*(p: var Parser): string =
  ## `[policy: strict|continue|exit]`. `continue` is a keyword since the loops
  ## ruling, so it is accepted here as a policy name too.
  discard p.expect(tkLBracket)
  let key = p.expect(tkIdent, "Expected 'policy' in errors declaration").value
  if key != "policy":
    p.reportError("errors declaration takes [policy: strict|continue|exit], " &
                  "got '" & key & "'")
  discard p.expect(tkColon)
  result = if p.current().kind == tkContinue: p.advance().value
           else: p.expect(tkIdent, "Expected policy name").value
  if result notin ErrorPolicies:
    p.reportError("Unknown error policy '" & result &
                  "' — use strict, continue or exit")
  discard p.expect(tkRBracket)

proc parseImplList*(p: var Parser): seq[tuple[backend, module: string]] =
  ## `impl: nim "std/strutils", odin "core:strings"` — which module in the
  ## BACKEND's own language implements these sigs. The backend tag is a bare
  ## ident; the path stays a string because it is foreign (Nim and Odin spell
  ## module paths differently, and Odin's use ':' internally).
  discard p.expect(tkColon)
  while p.current().kind == tkIdent:
    let backend = p.advance().value
    let module = p.expect(tkStrLit, "Expected a module path string after '" &
                          backend & "' in impl:").value
    result.add((backend: backend, module: module))
    # another backend pair follows only if a comma leads to one
    if not (p.current().kind == tkComma and p.peek(1).kind == tkIdent and
            p.peek(2).kind == tkStrLit): break
    discard p.advance()

proc parseExprDecl*(p: var Parser, sp: Span): Decl =
  ## A top-level statement: `let`, `var`, or a bare expression.
  Decl(span: sp, kind: dkExpr, expr: p.parseExpr())

proc parsePoolCount*(p: var Parser, name: string, elem: Type,
                     text: var string): int =
  ## The `[count: N]` attribute a pool needs. It is the POOL's knob, not part
  ## of the element type, so it is read here and stripped below.
  ##
  ## A literal is settled here. A NAME is handed on as text: resolving a const
  ## needs the whole module and the parser has one declaration. The checker
  ## finishes the job (typecheck.checkPoolCount), which is also where the
  ## "needs a slot count" message now lives — at parse time a deferred count
  ## and a missing one look identical.
  for a in elem.attrs:
    if a.name != "count": continue
    try: return parseInt(a.value.replace("_", ""))
    except ValueError:
      text = a.value
      return 0
  p.reportError("pool '" & name & "' needs a slot count: `pool " & name &
    " = <ElementType> [count: N]`. A pool without a count has no static " &
    "footprint, which is the point of a pool.")

proc withoutAttr*(t: Type, name: string): Type =
  ## The same type with one attribute removed.
  result = t
  var kept: seq[TypeAttr]
  for a in t.attrs:
    if a.name != name: kept.add(a)
  result.attrs = kept

proc parseImportedModule(p: var Parser, sp: Span): Decl =
  ## One module's name, and the names it is asked to give up:
  ## `iter {find -> iterFind}`, Tuck's one rename spelling, for a name that
  ## would collide (import_renames.nim).
  let modName = p.expectName("Expected module name after 'import'").value
  result = Decl(span: sp, kind: dkImport, name: modName)
  if p.current().kind == tkLBrace:
    result.importRenames = p.parseRenameList("an import")

proc parseImportLine*(p: var Parser): seq[Decl] =
  ## `import console env fs {readFile -> slurp} net` — the modules up to the
  ## end of the line, with nothing between them, as in a `public:` list. Each
  ## is a declaration of its own, exactly as if it had a line of its own, so
  ## no later stage knows how they were written. The loader resolves them.
  var sp = p.getSpan()
  discard p.advance()
  while true:
    result.add(p.parseImportedModule(sp))
    if p.current().kind in {tkNewline, tkDedent, tkEOF}: break
    if p.current().kind == tkComma:
      p.reportError("modules in an import have a space between them, and no " &
                    "comma: `import seq str`")
    sp = p.getSpan()

proc siftSatisfies*(members: seq[Decl], sats: var seq[string],
                    renames: var seq[(string, string, string)]): seq[Decl] =
  ## Sift the `satisfies I` lines out of the member list into their own
  ## fields — the interfaces, and each line's `{old -> new}` renames as
  ## (interface, contract member, implementing member) — so no later pass
  ## has to know they were ever members.
  for m in members:
    if m != nil and m.kind == dkExpr and m.expr != nil and
       m.expr.kind == exkVar and m.expr.name == satisfiesMark:
      sats.add(m.name)
      for (old, renamed) in m.renames: renames.add((m.name, old, renamed))
    else:
      result.add(m)

proc parseStaticAssertDecl*(p: var Parser, sp: Span): Decl =
  ## `static_assert <expr>` — checked by the typechecker, asserted at compile
  ## time where the backend can.
  discard p.advance()
  Decl(span: sp, kind: dkStaticAssert, assertExpr: p.parseExpr())

proc parseCompositionDecl*(p: var Parser, sp: Span): Decl =
  ## `+ Name` — compose a mixin or record into the enclosing declaration.
  ## `+ Name {old -> new}` renames what it brings in: a mixin's fns or a
  ## record's fields (applied by rewrite.composeMixins and
  ## lowering.mergeComposed / ast_query.composedFields).
  discard p.advance()
  let name = p.expect(tkIdent, "Expected composition name after '+'").value
  let target = Expr(span: sp, kind: exkVar, name: name)
  let renames = if p.current().kind == tkLBrace:
                  p.parseRenameList("`+ " & name & "`")
                else: @[]
  Decl(span: sp, kind: dkExpr, renames: renames,
       expr: Expr(span: sp, kind: exkUnary, unaryOp: uoComposition,
                  operand: target))

proc constNamedBy(stated: Type, e: Expr): Expr =
  ## `const p: P = {x: 3}` states what the literal is, so the literal becomes
  ## the construction `{x: 3} P`; `Seq[P]` / `Array[N, P]` do it per element.
  ## Anything else is left to the checker, which holds the value to `stated`.
  if stated == nil or e == nil: return e
  if stated.kind == tkNamed and e.kind == exkStruct:
    return Expr(span: e.span, kind: exkCall,
                callee: Expr(span: e.span, kind: exkVar, name: stated.name),
                args: @[e])
  if stated.kind == tkApp and e.kind == exkList and stated.args.len > 0:
    result = e
    let el = stated.args[^1]
    for i in 0 ..< result.items.len:
      result.items[i] = constNamedBy(el, result.items[i])
    return
  e

proc parseConstDecl*(p: var Parser, sp: Span): Decl =
  ## `const name = <compile-time data>` — a declaration, not a statement.
  discard p.advance()
  let name = p.expect(tkIdent, "Expected constant name after 'const'").value
  var stated: Type
  if p.current().kind == tkColon:
    discard p.advance()
    stated = p.parseType()
  discard p.expect(tkAssign)
  let val = p.parseExpr()
  Decl(span: sp, kind: dkConst, name: name, constType: stated,
       constVal: constNamedBy(stated, val))

proc parseSatisfyTargets*(p: var Parser,
                          renames: var seq[(string, string, string)]): seq[string] =
  ## The contracts after the `:` — one name, or several separated by commas,
  ## each optionally followed by its `{old -> new}` renames.
  ##
  ## No brackets: `satisfies Dog: Speaker, Mover`. The `:` already separates
  ## subject from contracts, so a bracket would only add noise — and `[...]`
  ## after a type name means ATTRIBUTES everywhere else in the grammar
  ## (parser_type's bracketHoldsAttrs), which this is not.
  template target(msg: string) =
    ## One contract name and its renames, if any.
    let iname = p.expect(tkIdent, msg).value
    result.add(iname)
    if p.current().kind == tkLBrace:
      for (old, renamed) in p.parseRenameList("`satisfies ... " & iname & "`"):
        renames.add((iname, old, renamed))
  target("Expected an interface name")
  while p.current().kind == tkComma:
    discard p.advance()
    target("Expected an interface name after ','")

const TopLevelKeywords = "fn, type, object, actor, task, interface, group, " &
  "mixin, fnsig, registry, decision, pending, distinct, const, import, " &
  "extern, errors, resources, register, buffer, bind, pool, slab, arena, satisfies, " &
  "static_assert, when, and `on Registry.Event` for a registry handler"
  ## Everything parseDecl accepts to OPEN a declaration — the tokenized
  ## keywords plus the contextual ones recognised in parser.nim's
  ## contextualDecl.

const ContextualOpeners = ["extern", "errors", "resources", "register",
                           "pool", "slab", "arena", "satisfies", "bind",
                           "buffer", "device", "system", "fulfils"]
  ## Declaration openers the lexer does not tokenize — recognised by NAME in
  ## parser.nim's contextualDecl. Kept beside opensDeclaration below (which
  ## contextualDecl calls first): a new one added to contextualDecl must be
  ## added here too, or the top-level check rejects it before contextualDecl
  ## ever runs.

proc opensDeclaration*(p: Parser): bool =
  ## Does this word open a declaration? Only the contextual openers can, since
  ## every other declaration starts with a real token.
  p.current().value in ContextualOpeners

proc failNotADeclaration*(p: var Parser) =
  ## A word that opens no declaration. THE FIRST WORD DECIDES — a module's top
  ## level is declarations only, so there is nothing else this could become and
  ## no reason to read ahead to find out.
  ##
  ## The parser used to fall through to an EXPRESSION statement here and die
  ## further along at whatever punctuation came next: `typ Light:` reported
  ## "Expected an expression here, found `:`", blaming column 10 for a typo in
  ## column 1. Three fuzz findings were that one mistake (`ty=e Light:`,
  ## `typfn ight:`, `ac:`), each pointing at the wrong place.
  p.reportError("'" & p.current().value & "' does not start a declaration. " &
                "A module's top level holds declarations only, opened by one " &
                "of: " & TopLevelKeywords & ".", dc = dcPaNotADeclaration)

proc applyExternBinding*(d: Decl, binding: ExternBinding) =
  ## A C struct carries the header so the backend declares the foreign type
  ## instead of defining its own copy. A C function pointer needs the C
  ## calling convention, not Nim's default closure (a two-word proc+env pair
  ## C cannot receive). Everything else is a bound function.
  if d.kind == dkType:
    d.typeExternHeader = binding.header
  elif d.kind == dkFnSig:
    d.sigIsCCallback = true
  else:
    d.isExtern = true
    d.externHeader = binding.header
    d.externLib = binding.lib
    d.externImpl = binding.impls

proc parseOneParam*(p: var Parser, params: var seq[Param]) =
  ## Parses one param, brace-destructured or bare, appending to `params`.
  let pSp = p.getSpan()
  if p.current().kind == tkLBrace:
    parseBraceParams(p, pSp, params)
  else:
    params.add(parseBareParam(p, pSp))

proc parseDistinctDecl*(p: var Parser, sp: Span): Decl =
  ## `distinct Name = T [attrs]` — a type declaration whose body carries a
  ## `distinct` attribute, so the checker treats it as a new type rather than
  ## an alias.
  discard p.advance()
  let name = p.expectTypeName("distinct type").value
  discard p.expect(tkAssign)
  let aliasType = p.parseNamedBody()
  var attrs = aliasType.attrs  # parseType may have consumed [suffix: ms]
  attrs.add(TypeAttr(name: "distinct", value: "", span: sp))
  p.parseDeclAttrs(attrs)
  aliasType.attrs = attrs
  if p.current().kind == tkNewline: discard p.advance()
  Decl(span: sp, kind: dkType, name: name, generics: @[], typeBody: aliasType)

proc parseBindingAttr(p: var Parser, tail: var SignatureTail, name: string): bool =
  ## The valued attributes that name something rather than mark an effect:
  ## `emit:`, `resource:`, `keeps:`, `view:`, `writes:`. False when `name`
  ## is not one.
  case name
  of "emit":
    discard p.expect(tkColon)
    tail.emit = p.expect(tkStrLit, "Expected proc name string after 'emit:'").value
  of "resource":
    discard p.expect(tkColon)
    tail.resources.add(p.expectName(
      "Expected a resource kind name after 'resource:'").value)
  of "keeps":
    discard p.expect(tkColon)
    tail.keeps.add(p.expectName(
      "Expected the parameter an extern keeps after 'keeps:'").value)
  of "view":
    discard p.expect(tkColon)
    tail.view = p.expectName(
      "Expected the parameter an extern's result is a view into after 'view:'").value
  of "writes":
    discard p.expect(tkColon)
    tail.writes.add(p.expectName(
      "Expected the parameter an extern changes in place after 'writes:'").value)
  of "gives", "length":
    # `[gives: dst, length: result]`: a guarded C fn's bytes (extern_bufs)
    discard p.expect(tkColon)
    let v = p.expectName("Expected a parameter, or `result`, after '" & name & ":'").value
    if name == "gives": tail.gives = v else: tail.length = v
  of "fulfils":
    # `[fulfils: radio]` or `[fulfils: Quad.radio]`: the system instance this
    # fn belongs to (docs/design/SYSTEM-DECLARATIONS.md).
    discard p.expect(tkColon)
    var target = p.expectName("Expected the system instance after 'fulfils:'").value
    if p.current().kind == tkDot:
      discard p.advance()
      target.add "." & p.expectName("Expected the instance after the system's name").value
    tail.fulfils = target
  else: return false
  true

proc parseCountOrKind(p: var Parser, tail: var SignatureTail, name: string,
                      sp: Span): bool =
  ## `recursion: N` and `io: kind` — an effect marker with an argument.
  if name == "recursion":
    discard p.expect(tkColon)
    let n = p.expect(tkIntLit, "Expected a call count after 'recursion:'")
    try: tail.depth = parseInt(n.value)
    except ValueError: p.reportError("recursion: needs a whole number", sp.line, sp.col)
    return true
  if name == "io" and p.current().kind == tkColon:
    discard p.advance()
    let kindTok = p.expectName("Expected an io kind after 'io:'")
    var marker: EffectMarker
    if ioKindMarker(kindTok.value, marker): tail.effects.add(marker)
    else: tail.badIo = kindTok.value
    return true
  false

proc parseEffectList*(p: var Parser, tail: var SignatureTail, strict = true) =
  ## `[io, may_block]` — the effect markers, with the valued attributes that
  ## share the bracket folded in: `error:` names the enums a fn may raise,
  ## `emit:` the exact runtime/C proc name to emit, `resource:` the registry
  ## kind an acquire site hands out (§7.4), `io: kind` and `recursion: N`.
  ##
  ## The valued ones are special-cased rather than being EffectMarkers
  ## because EffectMarker is a plain enum with nowhere to put a name.
  ##
  ## `strict` reports an unknown marker. A SIGNATURE block passes false: its
  ## brackets also carry binding attributes the effect vocabulary does not
  ## know, and rejecting those here would break every extern declaration.
  if p.current().kind != tkLBracket: return
  discard p.advance()
  while p.current().kind notin {tkRBracket, tkEOF}:
    let effSp = p.getSpan()
    let effName = p.expectAttrName("Expected effect marker").value
    if effName == "error":
      p.parseErrorTypes(tail.errTypes)
    elif effName == "urgent":
      # A word of this bracket only, NOT reserved: `urgent` stays usable as a
      # field or a parameter (the todo app has one). The checker allows it on
      # an actor's `on` handler alone.
      tail.urgent = true
    elif p.parseBindingAttr(tail, effName) or
         p.parseCountOrKind(tail, effName, effSp):
      discard
    else:
      var marker: EffectMarker
      if effectMarkerFromName(effName, marker): tail.effects.add(marker)
      elif strict:
        p.reportError("Unknown effect marker: " & effName, effSp.line, effSp.col)
    if p.current().kind == tkComma: discard p.advance()
  discard p.expect(tkRBracket)

proc parseEventDelivery(p: var Parser, v: var VariantDef, what: string) =
  ## `[stream]`, `[signal]`, `[latest]`, optionally `overflow: POLICY` — how a
  ## registry event travels from an interrupt to its handlers (owner ruling
  ## 2026-11-22). The words are checked here; whether they fit together
  ## (overflow only on a stream, no payload on a signal) is the checker's,
  ## TK-RG08/09.
  if what != " in registry":
    p.reportError("a bracket after a variant is a registry event's delivery " &
                  "(`[stream]`, `[signal]`, `[latest]`); a sum type's " &
                  "variants take none")
  discard p.advance()                      # `[`
  while p.current().kind != tkRBracket:
    let w = p.expect(tkIdent, "Expected `stream`, `signal`, `latest` or " &
                     "`overflow: POLICY`").value
    case w
    of "stream": v.delivery = edStream
    of "signal": v.delivery = edSignal
    of "latest": v.delivery = edLatest
    of "overflow":
      discard p.expect(tkColon)
      v.overflow = p.expect(tkIdent, "Expected an overflow policy: " &
                            "`drop_newest` or `drop_oldest`").value
    else:
      p.reportError("`" & w & "` is not an event delivery: write `stream`, " &
                    "`signal` or `latest`, optionally with `overflow: " &
                    "drop_newest` or `overflow: drop_oldest`")
    if p.current().kind == tkComma: discard p.advance()
  discard p.expect(tkRBracket)

proc parseVariant*(p: var Parser, what: string): VariantDef =
  ## `| Name {field: Type}` — one variant of a sum type, or one event of a
  ## registry. Identical grammar either way; `what` only names the context in
  ## the diagnostic. The parens around the payload are optional.
  discard p.expect(tkPipe)
  let vSp = p.getSpan()
  let vName = p.expectName("Expected variant name" & what).value
  let hasParens = p.current().kind == tkLParen
  if hasParens: discard p.advance()
  var vFields: seq[FieldDef]
  if p.current().kind == tkLBrace: vFields = p.parseBraceFields()
  if hasParens: discard p.expect(tkRParen)
  result = VariantDef(name: vName, fields: vFields, span: vSp)
  if p.current().kind == tkLBracket: p.parseEventDelivery(result, what)
  if p.current().kind == tkNewline: discard p.advance()

proc parseFnSigDecl*(p: var Parser, sp: Span): Decl =
  ## fnsig NAME[T, ...] = {params} -> ret — a named function-signature type
  ## (spec D#10c). params read exactly like a fn's ({a: int, b: int}); ret
  ## accepts anything a fn returns (a {struct}, a bare type, void, or !T/?T).
  ## NAME then usable as a type, `Mapper[int, str]` once instantiated.
  discard p.advance()  # eat `fnsig`
  let name = p.expectTypeName("fnsig").value
  let generics = p.parseGenericParams()
  discard p.expect(tkAssign)
  # params: a brace record `{a: T, b: U}` (or `{}` for none) — reuse parseType,
  # which yields a tkRecord, then lift its fields to named Params.
  let paramsType = p.parseType()
  var params: seq[Param]
  if paramsType.kind == tkRecord:
    for f in paramsType.fields:
      params.add(Param(name: f.name, typ: f.typ, span: f.span))
  else:
    p.reportError("fnsig params must be a `{name: type, ...}` record")
  discard p.expect(tkArrow)
  let ret = p.parseType()
  # `[io]`, `[pure]`...: the slot's effect contract, read as a fn's is.
  var tail: SignatureTail
  harvestEffects(ret, tail)
  p.parseEffectList(tail)
  if p.current().kind == tkNewline:
    discard p.advance()
  return Decl(span: sp, kind: dkFnSig, name: name, sigGenerics: generics,
              sigParams: params, sigReturn: ret, sigEffects: tail.effects)

proc parseTransitionsBlock*(p: var Parser, transitions: var seq[Transition]) =
  ## A sum type's `transitions:` block: one `From -> To` edge per line.
  discard p.advance()          # `transitions`
  discard p.expect(tkColon)
  discard p.expect(tkNewline)
  p.indentedBlock:
    transitions.add(p.parseTransition())

proc parseSelectArm*(p: var Parser): SelectArm =
  ## `| source -> {binding}: body` — one arm of an `on select`.
  let armSp = p.getSpan()
  discard p.expect(tkPipe)
  let source = p.parseSelectSource()
  discard p.expect(tkArrow)
  let binding = p.parseSelectBinding(armSp)
  discard p.expect(tkColon)
  # A BLOCK or a single expression — same rule as a match arm, and the same
  # rule the expression form of `on select` uses.
  let body = if p.current().kind == tkNewline: p.parseBlock()
             else: p.parseExpr()
  if p.current().kind == tkNewline: discard p.advance()
  SelectArm(source: source, binding: binding, body: body, span: armSp)

proc parseRegisterField*(p: var Parser): FieldDef =
  ## `name: bits 3..7 [read]` — one field of a memory-mapped register.
  let fSp = p.getSpan()
  let fName = p.expect(tkIdent, "Expected register field name").value
  discard p.expect(tkColon)
  let bitSpec = p.parseBitSpec()
  let attrs = p.parseAccessAttrs()
  if p.current().kind == tkNewline: discard p.advance()
  FieldDef(name: fName, typ: Type(span: fSp, kind: tkNamed, name: bitSpec),
           attrs: attrs, span: fSp)

proc parseExternAttr*(p: var Parser, binding: var ExternBinding) =
  ## One `[c, header: "x.h", lib: "z", impl: ...]` entry. "c" is the target
  ## marker and stores nothing.
  let key = p.expect(tkIdent,
    "Expected 'c', 'header', 'lib' or 'impl' in extern attributes").value
  if key == "header":
    discard p.expect(tkColon)
    binding.header = p.expect(tkStrLit, "Expected header path string").value
  elif key == "lib":
    # bare library name — each backend decorates it natively ("z" -> Nim
    # `-lz`, Odin `system:z`). Not a linker flag, so it stays portable.
    discard p.expect(tkColon)
    binding.lib = p.expect(tkStrLit,
                           "Expected library name string after 'lib:'").value
  elif key == "impl":
    binding.impls = p.parseImplList()

proc parsePoolDecl*(p: var Parser, sp: Span): Decl =
  ## spec 7.2: `pool Name = ElemType [count: N]` — N slots of an arbitrary
  ## element type. Reuses the `X = <type> [attrs]` shape; the name denotes the
  ## POOL, not a value of the element type.
  discard p.advance() # eat "pool"
  let name = p.expectTypeName("pool").value
  if p.current().kind != tkAssign:
    p.reportError("A pool declares its element type: " &
      "`pool " & name & " = <ElementType> [count: N]`")
  discard p.advance() # eat "="
  let elem = p.parseType()
  var countText = ""
  let count = p.parsePoolCount(name, elem, countText)
  if p.current().kind == tkNewline: discard p.advance()
  Decl(span: sp, kind: dkPool, name: name,
       poolElem: elem.withoutAttr("count"), poolCount: count,
       poolCountText: countText)

proc parseSlabDecl*(p: var Parser, sp: Span): Decl =
  ## `slab Name = ElemType [attrs]` (slab proposal, section 3): cells of one
  ## type, handed out as references. The `X = <type> [attrs]` shape a pool
  ## uses; the attributes are the SLAB's knobs, read here and stripped from
  ## the element type:
  ##   count: N              a fixed array of N cells (a literal or a const)
  ##   storage: contiguous   one growable array instead of chunks
  ##   leaks: ok             no report of cells never freed
  discard p.advance() # eat "slab"
  let name = p.expectTypeName("slab").value
  if p.current().kind != tkAssign:
    p.reportError("A slab declares its element type: `slab " & name &
                  " = <ElementType>`")
  discard p.advance() # eat "="
  let elem = p.parseType()
  result = Decl(span: sp, kind: dkSlab, name: name, slabStorage: ssChunked)
  var kept: seq[TypeAttr]
  for a in elem.attrs:
    case a.name
    of "count":
      result.slabStorage = ssFixed
      try: result.slabCount = parseInt(a.value.replace("_", ""))
      except ValueError: result.slabCountText = a.value
    of "storage":
      if a.value == "contiguous": result.slabStorage = ssContiguous
      elif a.value != "chunked":
        p.reportError("slab '" & name & "': storage is `chunked` (the " &
                      "default) or `contiguous`, got '" & a.value & "'")
    of "leaks":
      if a.value == "ok": result.slabLeaksOk = true
      else: p.reportError("slab '" & name & "': the one leaks setting is " &
                          "`leaks: ok`, got '" & a.value & "'")
    else: kept.add a
  var bare = elem
  bare.attrs = kept
  result.slabElem = bare
  if p.current().kind == tkNewline: discard p.advance()

proc parseArenaDecl*(p: var Parser, sp: Span): Decl =
  ## `arena Name [size: N]` (slab proposal §9, ruled Q5): a LIFETIME, not a
  ## block — one slab per element type its `new`s name, all reset together,
  ## used wherever the program needs it. `[size: N]` is a byte budget.
  discard p.advance() # eat "arena"
  let name = p.expectTypeName("arena").value
  var attrs: seq[TypeAttr]
  p.parseDeclAttrs(attrs)
  if p.current().kind == tkColon:
    p.reportError("An arena is a declaration, not a block (ruled " &
      "2026-09-29): `arena " & name & " [size: N]`, then `" & name &
      ".new {value: v}` and `" & name & ".reset` wherever they are needed",
      dc = dcPaArenaBlock)
  result = Decl(span: sp, kind: dkArena, name: name, arenaSize: -1)
  for a in attrs:
    if a.name != "size":
      p.reportError("arena '" & name & "': its one attribute is `size: N`, " &
                    "a byte budget; got '" & a.name & "'", a.span.line,
                    a.span.col)
    try: result.arenaSize = parseInt(a.value.replace("_", ""))
    except ValueError: result.arenaSizeText = a.value
  if p.current().kind == tkNewline: discard p.advance()

proc resourcePolicyFromName*(name: string, dest: var ResourcePolicy): bool =
  ## The three §7.4 policies, by their source spelling. A bool-returning
  ## lookup rather than a `parse` that raises, so the caller decides what an
  ## unrecognised word means — the parser names the legal set, the checker
  ## would only repeat it.
  case name
  of "strict": dest = rpStrict; true
  of "lazy":   dest = rpLazy;   true
  of "exit":   dest = rpExit;   true
  else: false

proc parseResourceAttrs(p: var Parser, attrs: var seq[TypeAttr]) =
  ## `[cap: 10_000, on_full: error, policy: strict]` — a resource kind's knobs.
  ##
  ## Its own reader rather than `parseDeclAttrs`, which takes each value with
  ## `parseExpr`. These values are a CLOSED VOCABULARY — a count or one word
  ## from a named set — and several of those words (`error`, `exit`) are
  ## reserved attribute names that no expression may contain, so
  ## `[on_full: error]` died at "Expected an expression here". A word from a
  ## closed set is what `expectVocabWord` reads, and it is also the more
  ## honest grammar: nothing here is ever computed.
  ##
  ## `none` needs the same exemption for the same reason, one level further
  ## down: it lexes as tkNone, a keyword rather than an attribute name, so it
  ## is reserved even in the member positions tkAttr is allowed in. In a
  ## closed vocabulary it is just the word `none`, and `[on_finish: none]` is
  ## a value the documentation lists.
  if p.current().kind != tkLBracket: return
  discard p.advance()
  while p.current().kind notin {tkRBracket, tkEOF}:
    let sp = p.getSpan()
    let name = p.expectAttrName("Expected a resource attribute name").value
    var val = ""
    if p.current().kind == tkColon:
      discard p.advance()
      val = if p.current().kind in {tkIntLit, tkNone}: p.advance().value
            else: p.expectVocabWord("Expected a value after '" & name & ":'").value
      # `states: a::DbState` — a type two imports declare, named through its
      # module (M18). Kept as the one string `a::DbState`; type_identity
      # reads it as a type reference.
      while p.current().kind == tkColonColon:
        discard p.advance()
        val.add "::" & p.expectVocabWord("Expected a name after '::'").value
    attrs.add(TypeAttr(name: name, value: val, span: sp))
    if p.current().kind == tkComma: discard p.advance()
  discard p.expect(tkRBracket)

proc parseResourceCount(p: var Parser, kind, attr, raw: string,
                        text: var string): int =
  ## `cap: 10_000` / `sweep_batch: 100` — a literal here, or a const NAME
  ## handed on as text for the checker to resolve. Both knobs are counts and
  ## both are optional, so one proc reads both and the attribute name is only
  ## there to make the message say which.
  try: parseInt(raw.replace("_", ""))
  except ValueError:
    text = raw
    0

proc resourceOnFullFromName*(name: string, dest: var ResourceOnFull): bool =
  ## The on-full behaviour a `resources:` knob value names (`absent`,
  ## `error`); false for any other word.
  case name
  of "absent": dest = rofAbsent; true
  of "error":  dest = rofError;  true
  else: false

proc applyResourceAttrs(p: var Parser, k: var ResourceKindDef,
                        attrs: seq[TypeAttr]) =
  ## Each knob, by name. Split from parseResourceKind so the three jobs that
  ## proc used to do in one — read the bracket, check the combination, read the
  ## protocol — are three readable procs rather than one long arm.
  for a in attrs:
    case a.name
    of "cap":
      k.given.incl(rkCap); k.knobSpan[rkCap] = a.span
      k.cap = p.parseResourceCount(k.name, "cap", a.value, k.capText)
    of "sweep_batch":
      k.given.incl(rkSweepBatch); k.knobSpan[rkSweepBatch] = a.span
      k.sweepBatch = p.parseResourceCount(k.name, "sweep_batch", a.value,
                                          k.sweepText)
    of "on_full":
      k.given.incl(rkOnFull); k.knobSpan[rkOnFull] = a.span
      if not resourceOnFullFromName(a.value, k.onFull):
        p.reportError("resource kind '" & k.name & "': on_full must be " &
                      "absent or error, got '" & a.value & "'",
                      a.span.line, a.span.col)
    of "on_finish":
      p.reportError("resource kind '" & k.name & "': there is no on_finish — " &
                    "the closing fn does all the closing takes (`acquire f, " &
                    k.name & ", :closeIt`), so flush or shut down in it",
                    a.span.line, a.span.col)
    of "states":
      k.given.incl(rkStates); k.knobSpan[rkStates] = a.span
      # The library's type, named not restated. Checked in
      # typecheck_resources, which is where the program's types are visible —
      # the parser has one module and a protocol may live in another.
      k.statesType = a.value
      k.statesSpan = a.span
    of "policy":
      k.given.incl(rkPolicy); k.knobSpan[rkPolicy] = a.span
      if not resourcePolicyFromName(a.value, k.policy):
        p.reportError("resource kind '" & k.name & "': policy must be " &
                      "strict, lazy or exit, got '" & a.value & "'",
                      a.span.line, a.span.col)
    else:
      p.reportError("resource kind '" & k.name & "': unknown attribute '" &
                    a.name & "'. A kind takes cap, policy, on_full, " &
                    "sweep_batch and states.",
                    a.span.line, a.span.col)
proc parseHeldType(p: var Parser): Type =
  ## The type after `file =`, up to the knobs: a name, `mod::Name` or
  ## `Name[T]`. The knobs' bracket is not a type's attribute list: it holds
  ## words (`[on_full: error]`) that one refuses.
  let knobs = p.current().kind == tkIdent and p.peek().kind == tkLBracket and
              p.peek(3).kind == tkColon
  if knobs: Type(span: p.getSpan(), kind: tkNamed, name: p.advance().value)
  elif p.current().kind == tkIdent and p.peek().kind == tkColonColon and
       p.peek(2).kind == tkIdent:
    let sp = p.getSpan()
    let home = p.advance().value
    discard p.advance()
    Type(span: sp, kind: tkNamed, name: home & "::" & p.advance().value)
  else: p.parseType()

proc parseResourceKind(p: var Parser, dflt: ResourcePolicy): ResourceKindDef =
  ## One line of a `resources:` block: a kind name and its optional knobs.
  ## The knobs ride in the ordinary `[a: 1, b: c]` attribute bracket every
  ## other declaration already uses, so there is no second attribute grammar
  ## to learn or to keep in step.
  let sp = p.getSpan()
  result = ResourceKindDef(name: p.expectName("Expected a resource kind name").value,
                           policy: dflt, span: sp)
  if p.current().kind == tkAssign:      # `file = File`: what the table holds
    discard p.advance()
    result.elem = p.parseHeldType()
  var attrs: seq[TypeAttr]
  p.parseResourceAttrs(attrs)
  p.applyResourceAttrs(result, attrs)
  if p.current().kind == tkNewline: discard p.advance()

proc parseResourcesDecl*(p: var Parser, sp: Span): Decl =
  ## spec §7.4: `resources:` — the OS-handle kinds this module registers.
  ##
  ## `resources [policy: lazy]:` sets the block's default; a kind may override
  ## it. Per-kind rather than one global policy (which is what §7.4's
  ## errors-decl symmetry suggests on a quick read) because a program that
  ## wants files closed deterministically and sockets swept lazily is the
  ## ordinary case, not an exotic one — and the block default keeps the
  ## uniform case a single word. See docs/resources.md §0.1.
  discard p.advance()  # eat `resources`
  var blockAttrs: seq[TypeAttr]
  p.parseResourceAttrs(blockAttrs)
  var dflt = rpStrict   # §7.4: the embedded/debug default
  for a in blockAttrs:
    if a.name == "policy":
      if not resourcePolicyFromName(a.value, dflt):
        p.reportError("resources: policy must be strict, lazy or exit, got '" &
                      a.value & "'", a.span.line, a.span.col)
    else:
      p.reportError("resources: the block takes only `[policy: ...]`, the " &
                    "default for the kinds below. '" & a.name & "' is a " &
                    "per-kind attribute.", a.span.line, a.span.col)
  discard p.expect(tkColon)
  discard p.expect(tkNewline)
  while p.current().kind == tkNewline: discard p.advance()
  var kinds: seq[ResourceKindDef]
  p.indentedBlock:
    kinds.add(p.parseResourceKind(dflt))
  Decl(span: sp, kind: dkResources, name: "resources", resKinds: kinds)

proc parseSatisfiesDecl*(p: var Parser, sp: Span): Decl =
  ## `satisfies Obj: Iface` / `satisfies Obj: A, B, C` at TOP LEVEL (spec §5.2).
  ##
  ## A CALLING module attaches an object it did not declare to a contract it
  ## did not declare — so a library's type can be used through your interface
  ## without editing the library.
  ##
  ## KEYWORD FIRST, like every other declaration. The form used to be
  ## `Obj satisfies Iface`, which put the deciding word SECOND and made this
  ## the one top-level construct needing a two-token lookahead — parseDecl had
  ## to send every stray ident through parseIdentDecl to find out. The `:`
  ## separates subject from contract, so the list form needs no brackets.
  discard p.advance()                  # `satisfies`
  let objName = p.expect(tkIdent,
                         "Expected an object name after 'satisfies'").value
  discard p.expect(tkColon,
                   "Expected ':' after the object name — write " &
                   "`satisfies " & objName & ": Iface`")
  var renames: seq[(string, string, string)]
  let targets = p.parseSatisfyTargets(renames)
  if p.current().kind == tkNewline: discard p.advance()
  Decl(span: sp, kind: dkSatisfies, name: objName, satisfyTargets: targets,
       satisfyRenames: renames)

proc failIfOnOutsideActor(p: var Parser) =
  ## `on` at a module's top level. Only a REGISTRY handler lives here, and it
  ## names its registry: `on Registry.Event({payload}):`. A message handler
  ## or an `on select:` belongs to the actor (or task) that delivers to it —
  ## out here `on put(...)` parsed as an ordinary fn named `put` that nothing
  ## ever called, and was accepted silently.
  let next = p.peek(1)
  if next.kind == tkIdent and p.peek(2).kind == tkDot: return
  let what = if next.kind == tkSelect: "`on select:`"
             else: "`on " & next.value & "(...)`"
  p.reportError(what & " is outside an actor. A message handler and an " &
                "`on select:` belong inside the `actor` (or, for `on " &
                "select:`, the `task`) that delivers to them; at the top " &
                "level `on` only handles a registry event, as " &
                "`on Registry.Event({payload}):`.",
                dc = dcPaOnOutsideActor)

proc failIfNotTopLevelStart*(p: var Parser) =
  ## Can this token open a top-level declaration at all? Two ways it cannot,
  ## both reported HERE rather than deeper, where the parser would only be able
  ## to describe the symptom it tripped over.
  if p.current().kind == tkIndent:
    # Nothing above to nest inside — the declaration this line belongs to is
    # missing, or misspelled so no block was ever opened.
    p.reportError("This line is indented, but nothing is open above it.",
                  dc = dcPaStrayIndent)
  if p.current().kind == tkIdent and not p.opensDeclaration():
    p.failNotADeclaration()
  if p.current().kind == tkOn: p.failIfOnOutsideActor()

proc parseParamListBody*(p: var Parser): seq[Param] =
  ## Parses the comma-separated params between `(` and `)`, not including
  ## the parens themselves.
  if p.current().kind == tkRParen: return
  while true:
    parseOneParam(p, result)
    if p.current().kind != tkComma: break
    discard p.advance()

proc parseSignatureTail*(p: var Parser, retType: Type,
                        strict = true): SignatureTail =
  ## The effects and error enums, harvested from the return type and then
  ## from the attribute bracket.
  harvestEffects(retType, result)
  p.parseEffectList(result, strict)
  if result.badIo != "":
    let sp = p.getSpan()
    p.reportError("'" & result.badIo & "' is not an io kind. The kinds are " &
                  "net, fs, clock, console, sys: [io: net]", sp.line, sp.col)

proc parseRegistryDecl*(p: var Parser, sp: Span): Decl =
  ## registry Name: | Variant {fields} — global event registry (spec 10)
  ## Each variant is one event; its fields are the event's payload.
  discard p.advance()
  let name = p.expectTypeName("registry").value
  discard p.expect(tkColon)
  discard p.expect(tkNewline)
  var variants: seq[VariantDef]
  p.indentedBlock:
    variants.add(p.parseVariant(" in registry"))
  Decl(span: sp, kind: dkRegistry, name: name, variants: variants)

proc parseTypeBodyLine*(p: var Parser, variants: var seq[VariantDef],
                       transitions: var seq[Transition],
                       fields: var seq[FieldDef], members: var seq[Decl],
                       identity: var seq[string]) =
  ## One line of a type body: the unwritten-body marker, a variant, the
  ## transitions block, the identity line, an invariant, or a field.
  ##
  ## `...` is accepted here for the same reason `object`, `actor` and `mixin`
  ## accept it — they share parseObjectBodyLine, and `type` is the one
  ## body-taking declaration with a parser of its own, so it was the one that
  ## answered "Expected field or variant in type" to a sketch. Three of four
  ## taking it and one refusing is an accident of where the code lives, not a
  ## rule about types.
  ##
  ## The result is a type with no fields, which is what an empty `object`
  ## already emits and what all three backends already handle.
  ##
  ## CONSUMED, not kept as a member: a type's members are its invariant
  ## predicates, so storing the marker there made `type Handle: ...` report
  ## "invariant on 'Handle' must be a bool, got <pending>". For a type the
  ## marker's entire meaning is "no fields", and that is expressed by the
  ## absence of fields rather than by a node.
  if p.isPendingHole():
    discard p.parsePendingHole()
  elif p.current().kind == tkPipe:
    variants.add(p.parseVariant(""))
  elif p.current().kind == tkIdent and p.current().value == "transitions":
    p.parseTransitionsBlock(transitions)
  elif p.isIdentityLine():
    p.parseIdentityLine(identity)
  elif p.current().kind == tkAttr and p.current().value == "invariant":
    p.parseInvariantBlock(members)
  else:
    fields.add(p.parseTypeField())

proc parseSelectDecl*(p: var Parser, sp: Span): Decl =
  ## `on select:` — wait on multiple event sources (spec §9.3). A direct
  ## dkSelect node, NOT an exkMatch reuse: each arm's source is a message
  ## handler name, `-> {binding}` binds the payload, `: body` runs.
  discard p.advance() # eat "on"
  discard p.advance() # eat "select"
  discard p.expect(tkColon)
  discard p.expect(tkNewline)
  var arms: seq[SelectArm]
  p.indentedBlock:
    arms.add(p.parseSelectArm())
  Decl(span: sp, kind: dkSelect, selectArms: arms)

proc parseRegisterDecl*(p: var Parser, sp: Span): Decl =
  ## register Name at 0xADDR: bit fields — type-safe MMIO (spec 8.1)
  ## Each indented line is one named bit field of the register.
  discard p.advance() # eat "register"
  let name = p.expect(tkIdent, "Expected register name").value
  discard p.expect(tkIdent) # eat "at"
  let address = p.expect(tkIntLit, "Expected address literal").value
  discard p.expect(tkColon)
  discard p.expect(tkNewline)
  var fields: seq[FieldDef]
  p.indentedBlock:
    fields.add(p.parseRegisterField())
  Decl(span: sp, kind: dkRegister, name: name, regAddress: address,
       regFields: fields)

proc parseBufferDecl*(p: var Parser, sp: Span): Decl =
  ## `buffer NAME: Array[N, T] [at 0xADDR]` (owner ruling 2026-11-23).
  discard p.advance()                  # `buffer`
  let name = p.expect(tkIdent, "Expected the buffer's name").value
  discard p.expect(tkColon)
  let t = parseTypeHook(p)
  result = Decl(span: sp, kind: dkBuffer, name: name, bufType: t)
  if t != nil and t.kind == tkApp and t.base != nil and t.base.kind == tkNamed and
     t.base.name == "Array" and t.args.len == 2 and t.args[0].kind == tkNamed:
    result.bufCount = try: parseInt(t.args[0].name) except ValueError: 0
    result.bufElem = t.args[1]
  else:
    p.reportError("a buffer is `Array[N, T]`: a fixed number of u8, u16 or u32")
  if p.current().kind == tkIdent and p.current().value == "at":
    discard p.advance()
    result.bufAt = p.expect(tkIntLit, "Expected the buffer's address, e.g. 0x2000F000").value
  if p.current().kind == tkNewline: discard p.advance()

proc parseBindAttrs(p: var Parser, d: Decl) =
  ## `[priority: N, queue: N]`, both optional, in either order.
  if p.current().kind != tkLBracket: return
  discard p.advance()
  while p.current().kind notin {tkRBracket, tkEOF}:
    let key = p.advance().value     # `priority` lexes as an attribute word
    discard p.expect(tkColon)
    let n = parseInt(p.expect(tkIntLit, "Expected a number").value)
    case key
    of "priority": d.bindPriority = n
    of "queue": d.bindQueue = n
    else:
      p.reportError("`" & key & "` is not a bind setting: write " &
                    "`[priority: N, queue: N]`")
    if p.current().kind == tkComma: discard p.advance()
  discard p.expect(tkRBracket)

proc parseBindDecl*(p: var Parser, sp: Span): Decl =
  ## `bind LINE -> module.fn [as Name] [priority: N, queue: N]`
  discard p.advance()                  # `bind`
  let line = p.expect(tkIdent, "Expected the interrupt line's name").value
  discard p.expect(tkArrow)
  var first = p.expect(tkIdent, "Expected the `[irq]` fn: `module.fn` or `fn`").value
  var module = ""
  if p.current().kind in {tkDot, tkColonColon}:
    discard p.advance()
    module = first
    first = p.expect(tkIdent, "Expected the fn's name after `" & module & ".`").value
  result = Decl(span: sp, kind: dkBind, name: "bind " & line, bindLine: line,
                bindModule: module, bindFn: first, bindPriority: -1,
                bindQueue: -1)
  if p.current().kind == tkIdent and p.current().value == "as":
    discard p.advance()
    result.bindAs = p.expect(tkIdent, "Expected the channel name after `as`").value
  p.parseBindAttrs(result)
  if p.current().kind == tkNewline: discard p.advance()

proc parseExternBinding*(p: var Parser): ExternBinding =
  ## The optional `[c, header: "x.h", lib: "z", ...]` bracket after `extern`:
  ## how the block's fns bind. No bracket means runtime-implemented.
  if p.current().kind != tkLBracket: return
  discard p.advance()
  while p.current().kind notin {tkRBracket, tkEOF}:
    p.parseExternAttr(result)
    if p.current().kind == tkComma: discard p.advance()
  discard p.expect(tkRBracket)

proc parseParamList*(p: var Parser): seq[Param] =
  ## Parses a full `(params)` list, as used by fn/task/decision/sig decls.
  discard p.expect(tkLParen)
  result = parseParamListBody(p)
  discard p.expect(tkRParen)

proc parseTypeDecl*(p: var Parser, sp: Span): Decl =
  ## `type Name[T] [attrs]` — either an alias after `=`, or an indented body
  ## whose lines decide whether it is a SUM (any `| variant`) or a RECORD.
  discard p.advance()
  let name = p.expectTypeName("type").value
  let generics = p.parseGenericParams()
  var attrs: seq[TypeAttr]
  p.parseDeclAttrs(attrs)
  if p.current().kind == tkAssign:
    return p.parseAliasBody(sp, name, generics, attrs)
  discard p.expect(tkColon)
  discard p.expect(tkNewline)
  while p.current().kind == tkNewline: discard p.advance()
  var variants: seq[VariantDef]
  var transitions: seq[Transition]
  var fields: seq[FieldDef]
  var members: seq[Decl]
  var identity: seq[string]
  p.indentedBlock:
    p.parseTypeBodyLine(variants, transitions, fields, members, identity)
  let bodyType =
    if variants.len > 0:
      Type(span: sp, kind: tkSum, variants: variants,
           transitions: transitions, attrs: attrs)
    else:
      Type(span: sp, kind: tkRecord, fields: fields, attrs: attrs)
  bodyType.identity = identity
  Decl(span: sp, kind: dkType, name: name, generics: generics,
       typeBody: bodyType, typeMembers: members)

proc parseSigFn*(p: var Parser, what: string): Decl =
  ## One body-less `fn` signature.
  let spDecl = p.getSpan()
  discard p.expect(tkFn)
  let name = p.parseSigName(what)
  let (generics, bounds) = p.parseSigGenerics()
  let params = parseParamList(p)
  let retType = p.parseReturnType()
  let sig = p.parseSignatureTail(retType, strict = false)
  # `[keeps: x]` and `[view: x]` name a parameter: a misspelt one would
  # silently say nothing, so it is refused.
  for named in sig.keeps & sig.writes & @[sig.view]:
    if named.len > 0 and not params.anyIt(it.name == named):
      p.reportError("'" & named & "' names no parameter of " & name,
                    spDecl.line, spDecl.col)
  if p.current().kind == tkNewline: discard p.advance()
  Decl(span: spDecl, kind: dkFn, name: name, fnParams: params,
       fnGenerics: generics, fnGenericBounds: bounds,
       fnReturnType: retType, fnEffects: sig.effects, fnDepth: sig.depth,
       fnBody: nil, fnErrorTypes: sig.errTypes, externEmit: sig.emit,
       fnResourceKinds: sig.resources, externKeeps: sig.keeps,
       externView: sig.view, externWrites: sig.writes,
       externGives: sig.gives, externLength: sig.length)

proc parseTaskDecl*(p: var Parser, sp: Span): Decl =
  ## task name({params}) -> ret [effects]: body (spec 9.2)
  ## A task runs to completion as its own coroutine; the signature tail is the
  ## same `parseSignatureTail` a fn uses, and an `emit:` there is refused.
  discard p.advance()
  let name = p.expect(tkIdent, "Expected task name").value
  let params = parseParamList(p)
  var retType: Type
  if p.current().kind == tkArrow:
    discard p.advance()
    retType = p.parseSignatureType()
  # A task has a BODY, so `[emit: "..."]` — which names the runtime or C
  # symbol an EXTERN binds to — means nothing here. Harvested only so it can
  # be refused: dropping it silently is the swallow that hid the whole
  # emit-after-return-type bug in the first place.
  #
  # The bracket itself is `parseSignatureTail`, the same one `fn` uses. It was
  # a hand-rolled second copy until 2026-09-12, and the copy had never learned
  # `[error: E]` — so a task that raised had no way to name what it raises,
  # which is exactly what TK-TY24 now requires.
  let emitSp = p.getSpan()
  let sig = p.parseSignatureTail(retType)
  if sig.emit != "":
    p.reportError("[emit: \"" & sig.emit & "\"] names the runtime symbol an " &
                  "extern binds to; a task has a body of its own",
                  emitSp.line, emitSp.col)
  discard p.expect(tkColon)
  let body = p.parseBlock()
  return Decl(span: sp, kind: dkTask, name: name, fnParams: params,
              fnReturnType: retType, fnEffects: sig.effects,
              fnErrorTypes: sig.errTypes, fnResourceKinds: sig.resources,
              fnBody: body)

proc parseFnDecl*(p: var Parser, sp: Span): Decl =
  ## fn name[T]({params}) -> ret [effects]: body — also `on select` arms and event handlers
  ## `on name(...)` handlers parse here too; `on select:` is handed to
  ## parseSelectDecl. A body-less fn is a signature (extern, pending).
  if p.current().kind == tkOn and p.peek(1).kind == tkSelect:
    return p.parseSelectDecl(sp)
  let fromOn = p.current().kind == tkOn
  discard p.advance()
  # `fn inline name(...)` — codegen-attribute keyword slot after fn
  var isInline = false
  if p.current().kind == tkIdent and p.current().value == "inline" and
     p.peek(1).kind == tkIdent:
    isInline = true
    discard p.advance()
  # `fn memo name(...)` / `fn memo(256) name(...)` — cache results by argument.
  # `memo(` followed by a number is the size; `memo({...})` stays a fn NAMED memo.
  var isMemo = false
  var memoSize = 0
  if p.current().kind == tkIdent and p.current().value == "memo" and
     (p.peek(1).kind == tkIdent or
      (p.peek(1).kind == tkLParen and p.peek(2).kind == tkIntLit)):
    isMemo = true
    discard p.advance()
    if p.current().kind == tkLParen:
      discard p.advance()
      memoSize = parseInt(p.expect(tkIntLit, "Expected the cache size").value)
      discard p.expect(tkRParen)
  let name = p.parseQualifiedName()
  let (generics, genericBounds) = p.parseBracketedNames("generic parameter name")
  let params = parseParamList(p)
  let retType = p.parseReturnType()
  let sig = p.parseSignatureTail(retType)
  let body = p.parseOptionalBody()
  result = Decl(span: sp, kind: dkFn, name: name, fnGenerics: generics,
       fnGenericBounds: genericBounds,
       fnParams: params, fnReturnType: retType, fnEffects: sig.effects,
       fnBody: body, fnErrorTypes: sig.errTypes, isInline: isInline,
       fnDepth: sig.depth, isMemo: isMemo, memoSize: memoSize,
       fnResourceKinds: sig.resources, isOnHandler: fromOn,
       isUrgent: sig.urgent, fnFulfils: sig.fulfils)
  # `fn f(...) -> T:` whose whole body is `...` IS a pending signature that
  # happens to be written inline, so it becomes one rather than growing a
  # second, quieter way to mean the same thing.
  if body.isUnwrittenBody(): markUnimplemented(result)

proc parseDecisionDecl*(p: var Parser, sp: Span): Decl =
  ## decision name(inputs) -> ret: pattern-row table (spec 6.1)
  ## Parsed as a fn flagged `isDecision`, whose body is the rows.
  discard p.advance()
  let name = p.expect(tkIdent, "Expected decision name").value
  let params = parseParamList(p)
  discard p.expect(tkArrow)
  let retType = p.parseSignatureType()
  discard p.expect(tkColon)
  let body = p.parseDecisionBody()
  return Decl(span: sp, kind: dkFn, name: name, fnParams: params, fnReturnType: retType, fnEffects: @[], fnBody: body, isDecision: true)

proc parseSigMember*(p: var Parser, what: string): Decl =
  ## One member of a signature block.
  ##
  ## `type Name = {...}` inside an extern block declares the C struct this
  ## library's functions take. Declaring it HERE (rather than outside) is what
  ## marks it foreign — the backends must then declare the C type instead of
  ## defining a layout-compatible duplicate, which the C compiler rejects.
  ## `fnsig Name = {...} -> T` is a C function pointer the library calls back
  ## through.
  if p.current().kind == tkType:
    result = p.parseTypeDecl(p.getSpan())
  elif p.current().kind == tkFnsig:
    result = p.parseFnSigDecl(p.getSpan())
  else:
    return p.parseSigFn(what)
  if p.current().kind == tkNewline: discard p.advance()

proc parseSigBlock*(p: var Parser, what: string): seq[Decl] =
  ## Body-less signature block: `: NEWLINE INDENT (fn name(params) -> ret [fx])* DEDENT`
  ## Shared by pending: (typed holes) and extern: (runtime / C implemented).
  discard p.expect(tkColon)
  discard p.expect(tkNewline)
  while p.current().kind == tkNewline:
    discard p.advance()
  var decls: seq[Decl]
  p.indentedBlock:
    decls.add(p.parseSigMember(what))
  decls

proc parseExternDecl*(p: var Parser, sp: Span): Decl =
  ## extern: / extern [c, header: "x.h"]: — sigs implemented by tuck_rt or C
  ## The binding bracket applies to every member of the block.
  discard p.advance() # extern
  let binding = p.parseExternBinding()
  let decls = p.parseSigBlock("extern")
  for d in decls:
    applyExternBinding(d, binding)
    let wrong = guardBuffers(d)   # `Buf [reads]` / `Buf [writes]` (extern_bufs)
    if wrong != "": p.reportError(wrong, d.span.line, d.span.col, dc = dcPaGuardedBuf)
  Decl(span: sp, kind: dkExtern, name: "extern", mixinMembers: decls)

proc parsePendingDecl*(p: var Parser, sp: Span): Decl =
  ## `pending:` — a block of typed holes: signatures with no bodies yet, each
  ## marked pending so it stubs out and shows in the pending report.
  discard p.advance()
  let decls = p.parseSigBlock("pending")
  for d in decls: d.isPending = true
  Decl(span: sp, kind: dkPending, name: "pending", mixinMembers: decls)

proc parseInterfaceDecl*(p: var Parser, sp: Span): Decl =
  ## A contract (spec §5.2): the body IS the requirement list, so it is exactly
  ## the body-less sig block `extern` and `pending` already use. Kept apart
  ## from a mixin because the two mean opposite things — a mixin's members are
  ## code to compose INTO an object, an interface's are requirements to check
  ## AGAINST one.
  discard p.advance()
  let name = p.expectTypeName("interface").value
  Decl(span: sp, kind: dkInterface, name: name,
       ifaceMembers: p.parseSigBlock("interface"))

proc parseGroupDecl*(p: var Parser, sp: Span): Decl =
  ## `group NAME:` (spec §5.5) — same body grammar as `interface`, a
  ## body-less sig block. What differs is entirely on the CHECKING side: an
  ## interface is attached to an object and dispatched at runtime; a group
  ## bounds a generic type parameter and is resolved, then discarded, at
  ## compile time. Sharing dkInterface's arm with a flag was considered and
  ## rejected the same way dkInterface itself rejected sharing dkMixin's —
  ## the two are checked by different code at different times, and a flag
  ## just relocates the "which kind is this" question rather than answering it.
  ##
  ## `group NAME[E]:` declares the group's own type parameters, which a use
  ## site supplies (`[C: Indexable[int]]`). They are NOT bounded themselves —
  ## a bound on a group's own parameter would be a second constraint system
  ## to check, and nothing needs one yet.
  discard p.advance()
  let name = p.expectTypeName("group").value
  let (generics, _) = p.parseBracketedNames("group type parameter")
  Decl(span: sp, kind: dkGroup, name: name, groupGenerics: generics,
       groupMembers: p.parseSigBlock("group"))

proc parsePublicDecl*(p: var Parser, sp: Span): Decl =
  ## `public:` — the module's export list. Bare NAMES, whitespace-separated,
  ## across as many lines as it takes:
  ##
  ##     public:
  ##       get put hasKey
  ##       StrMap
  ##
  ## No parameters, no arity, no return type. Tuck has no overloading
  ## (ROADMAP 2026-08-24), so a name IS the signature — an export list that
  ## repeated the signature would be a second copy to keep in step with the
  ## declaration, and the first thing to go stale.
  ##
  ## One list covers every kind of name a module can export — fns, types,
  ## objects, groups, fnsigs — because an importer resolves all of them the
  ## same way: by name.
  discard p.advance()  # eat 'public'
  discard p.expect(tkColon)
  discard p.expect(tkNewline)
  var names: seq[string]
  var insts: seq[Expr]
  p.indentedBlock:
    while p.current().kind notin {tkNewline, tkEOF}:
      let nSp = p.getSpan()
      let base = p.expect(tkIdent,
                          "Expected an exported name in the `public:` block").value
      # `Box[T]` — a GENERIC actor, exported as a template. The parameter is
      # written so the entry says what it is: `Box` alone would read as an
      # ordinary name, and an importer has to know it must instantiate. The
      # instantiation itself happens at the CALL SITE in the importing module,
      # not here — an exporting module need not use its own actor at all.
      #
      # The exported NAME is the base: what crosses the module boundary is the
      # template, and `Box_int` is a name the importer's own expansion makes.
      if p.current().kind == tkLBracket:
        discard p.advance()
        var args: seq[Expr]
        while p.current().kind notin {tkRBracket, tkEOF}:
          args.add(p.parseExpr())
          if p.current().kind == tkComma: discard p.advance()
        discard p.expect(tkRBracket)
        insts.add(Expr(span: nSp, kind: exkBracket,
                       brReceiver: Expr(span: nSp, kind: exkVar, name: base),
                       brArgs: args))
      names.add(base)
    if p.current().kind == tkNewline: discard p.advance()
  Decl(span: sp, kind: dkPublic, name: "", publicNames: names,
       publicInsts: insts)


# --- the system layer (docs/design/SYSTEM-DECLARATIONS.md) ---------------------

proc layerBlockLines(p: var Parser): (seq[string], int) =
  ## The source lines of a `device` or `system` block, from its header to its
  ## last indented line, with the cursor moved past it. The layer keeps a
  ## small line-oriented grammar of its own (system_syntax), so its lines are
  ## handed over as written, as a decision table's rows are read by row.
  let first = p.current().line
  var last = first
  while p.current().kind notin {tkNewline, tkEOF}:
    last = max(last, p.current().line)
    discard p.advance()
  while p.current().kind == tkNewline: discard p.advance()
  if p.current().kind == tkIndent:
    var depth = 0
    while p.current().kind != tkEOF:
      let t = p.advance()
      if t.kind == tkIndent: inc depth
      elif t.kind == tkDedent:
        dec depth
        if depth == 0: break
      elif t.kind != tkNewline: last = max(last, t.line)
  let src = p.source.splitLines
  (src[first - 1 .. min(last, src.len) - 1], first)

proc layerError(p: Parser, e: ref ValueError) =
  ## system_syntax reports `LINE: what`.
  let parts = e.msg.split(": ", 1)
  let ln = try: parseInt(parts[0]) except ValueError: -1
  p.reportError(if parts.len == 2: parts[1] else: e.msg, ln, 1)

proc parseDeviceDecl*(p: var Parser, sp: Span): Decl =
  ## `device NAME:` — a part's contract.
  let (lines, first) = p.layerBlockLines
  try:
    let dev = parseDeviceBlock(lines, first)
    result = Decl(span: sp, kind: dkDevice, name: dev.name, device: dev)
  except ValueError as e: p.layerError(e)

proc parseSystemDecl*(p: var Parser, sp: Span): Decl =
  ## `system NAME [strict]:` — the parts wired together.
  let (lines, first) = p.layerBlockLines
  try:
    let sys = parseSystemBlock(lines, first)
    result = Decl(span: sp, kind: dkSystem, name: sys.name, system: sys)
  except ValueError as e: p.layerError(e)

proc parseFulfilsDecl*(p: var Parser, sp: Span): Decl =
  ## `fulfils System.instance` (or `fulfils instance`): this module implements it.
  discard p.advance()                  # `fulfils`
  var target = p.expect(tkIdent, "Expected the system instance this module fulfils").value
  if p.current().kind == tkDot:
    discard p.advance()
    target.add "." & p.expect(tkIdent, "Expected the instance after the system's name").value
  result = Decl(span: sp, kind: dkFulfils, name: "fulfils " & target, fulfilsTarget: target)
  if p.current().kind == tkNewline: discard p.advance()

