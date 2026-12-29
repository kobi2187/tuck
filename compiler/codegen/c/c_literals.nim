# compiler/codegen/c/c_literals.nim
#
# Literals and names: numbers, strings, lists, fills, struct literals (landed
# on the shape a place wants), variables, copies, error codes.
import std/[tables, sets, strutils]
import ../../[ast, ast_query, resolution, codegen_common]
import ./c_ctx, ./c_types, ./c_helpers, ./c_instances

proc cString*(text: string): string =
  ## `text` as a C string literal. Octal, because a hex escape runs on into the
  ## digits after it; `?` escaped, because `??=` is a trigraph.
  result = "\""
  for ch in text:
    case ch
    of '"', '\\', '?': result.add "\\" & ch
    of '\n': result.add "\\n"
    of ' ', '!', '#' .. '>', '@' .. '[', ']' .. '~': result.add ch
    else: result.add "\\" & toOct(ord(ch), 3)
  result.add "\""

proc strLit*(text: string): string = "TK_LIT(" & cString(text) & ")"

proc errCodeText*(name: string): string =
  ## An error's code, folded here as every backend folds it.
  "0x" & toHex(errIdCode(name)) & "u"

proc intLit(text: string): string =
  ## C reads a leading 0 as octal, and gives a decimal past the signed range no
  ## type at all.
  let t = text.replace("_", "")
  if t.len > 1 and t[0] == '0' and t[1] in {'o', 'O'}:
    return "0" & t[2 .. ^1]
  if t.len > 1 and t[0] == '0' and t[1] notin Digits: return t
  let n = t.strip(trailing = false, chars = {'0'})
  if n == "": "0"
  elif n.len > 19 or (n.len == 19 and n > "9223372036854775807"): n & "ULL"
  else: n

proc genCLit*(ctx: var CCodegenCtx, e: Expr): string =
  case e.litKind
  of lkStr: strLit(e.litValue)
  of lkBool: e.litValue
  of lkInt, lkFloat:
    let text = if e.litKind == lkInt: intLit(e.litValue) else: e.litValue.replace("_", "")
    let t = ctx.typeAt(e)
    # An f32 literal must be one already: C would work in double and round once.
    if t != nil and t.kind == tkNamed and t.name in ["f32", "f64"] and
       (e.litKind == lkInt or t.name == "f32"):
      "((" & ctx.cType(t) & ")" & text & ")"
    else: text

# --- the order things are evaluated in ------------------------------------------

proc isConstText(e: Expr): bool = e.kind == exkLit

proc canChange(e: Expr): bool =
  ## Could evaluating `e` do more than give its value: print, stop, write?
  for n in e.nodes:
    if n.kind in {exkCall, exkIfaceCall, exkQualified}: return true
    if n.kind == exkVar and semLayer.hasCall(n): return true
    if n.kind == exkField and semLayer.hasCall(n): return true
  false

proc writesItsArgs(e: Expr): bool =
  for n in e.nodes:
    if n.kind == exkCall and n.refArgs.len > 0: return true
  false

const Combines = {exkLit, exkBinary, exkUnary, exkCast}
  ## Nodes that read nothing themselves: their operands do.

proc readsAnew(e: Expr, by: Expr): bool =
  ## Does `e` read what evaluating `by` may have changed? A local's own name
  ## only if `by` was handed its address; a field or an element, always.
  for n in e.nodes:
    if n.kind == exkVar:
      if by.writesItsArgs or semLayer.isOwnerField(n): return true
    elif n.kind notin Combines: return true
  false

proc overtaken*(es: seq[Expr], i: int): bool =
  ## Would C be free to evaluate a later operand before `es[i]`, and could
  ## that be seen? Either the later one does something, or `es[i]` does and
  ## the later one reads what it left (gcc and ftlc run arguments from the
  ## right, clang and tcc from the left).
  let e = es[i]
  if e == nil or e.isConstText: return false
  let acts = e.canChange
  for j in i + 1 .. es.high:
    let after = es[j]
    if after == nil: continue
    if after.canChange:
      if e.kind != exkVar or after.writesItsArgs: return true
    elif acts and after.readsAnew(e): return true
  false

proc genAs*(ctx: var CCodegenCtx, e: Expr, want: Shape): string

proc genOperands*(ctx: var CCodegenCtx, es: seq[Expr], want: seq[Shape]): seq[string] =
  ## The values of `es`, evaluated left to right as Tuck says. C leaves the
  ## order of arguments and of a literal's fields open, so an operand that a
  ## later one could overtake is given a name first.
  for i, e in es:
    let w = if i < want.len: want[i] else: nil
    var text = if w != nil: ctx.genAs(e, w) else: ctx.genCExpr(e)
    if es.overtaken(i):
      let s = if w != nil: w else: ctx.shapeFor(e)
      if s.kind != skVoid: text = ctx.temp(s, text)
    result.add text

# --- composite literals ----------------------------------------------------------

proc fieldValueOf(fields: seq[FieldInit], name: string): Expr =
  for f in fields:
    if f.name == name: return f.value

proc genFields*(ctx: var CCodegenCtx, s: Shape, fields: seq[FieldInit]): string =
  ## `(T){.a = x, ...}`; a field the literal leaves out is zero.
  var es: seq[Expr]
  var want: seq[Shape]
  var names: seq[string]
  for f in s.fields:
    let v = fieldValueOf(fields, f.name)
    if v == nil: continue
    es.add v; want.add ctx.shapeOf(f.typ); names.add f.c
  if es.len == 0: return s.zero
  var parts: seq[string]
  for i, text in ctx.genOperands(es, want): parts.add "." & names[i] & " = " & text
  "(" & s.c & "){" & parts.join(", ") & "}"

proc literalShape(ctx: var CCodegenCtx, e: Expr): Shape =
  ## The record a struct literal is: the checker's, else its values' types.
  let t = ctx.typeAt(e)
  if t != nil:
    let s = ctx.shapeOf(t)
    if s.kind == skRecord: return s
  var fs: seq[FieldDef]
  for f in e.fields:
    let ft = ctx.typeAt(f.value)
    if ft == nil: cUnsupported("a struct literal with an uninferable field '" & f.name & "'", e)
    fs.add FieldDef(name: f.name, typ: ft)
  ctx.shapeOf(Type(kind: tkRecord, fields: fs))

proc genCStruct*(ctx: var CCodegenCtx, e: Expr): string =
  ctx.genFields(ctx.literalShape(e), e.fields)

proc genItems(ctx: var CCodegenCtx, e: Expr, s: Shape): string =
  let elem = ctx.elemShape(s)
  if s.kind == skArray:
    var want: seq[Shape]
    for _ in e.items: want.add elem
    return "(" & s.c & "){{" & ctx.genOperands(e.items, want).join(", ") & "}}"
  if s.kind == skEdge:
    result = ctx.temp(s, "tk_alloc(sizeof(" & elem.c & "))")
    ctx.line("*(" & elem.c & " *)" & result & " = " & ctx.genAs(e.items[0], elem) & ";")
    return
  if e.items.len == 0: return "(tk_seq){0}"
  let n = $e.items.len
  result = ctx.temp(s, "{tk_alloc(" & n & " * sizeof(" & elem.c & ")), " & n & ", " & n & "}")
  for i, item in e.items:
    let v = ctx.genAs(item, elem)
    ctx.line("((" & elem.c & " *)" & result & ".p)[" & $i & "] = " & v & ";")

proc genCList*(ctx: var CCodegenCtx, e: Expr): string = ctx.genItems(e, ctx.shapeFor(e))

proc genCFill*(ctx: var CCodegenCtx, e: Expr): string =
  ## `[v; N]`: an Array of N copies of a scalar.
  let s = ctx.shapeFor(e)
  let v = ctx.genAs(e.fillValue, ctx.elemShape(s))
  if e.fillValue.kind == exkLit and e.fillValue.litValue in ["0", "false", "0.0"]: return s.zero
  result = ctx.fresh()
  ctx.line(s.c & " " & result & ";")
  let value = ctx.temp(ctx.elemShape(s), v)
  ctx.line("for (int64_t i = 0; i < " & $s.count & "; i++) " & result & ".a[i] = " & value & ";")

proc sameFields(a, b: Shape): bool =
  if a.kind != skRecord or b.kind != skRecord or a.fields.len != b.fields.len: return false
  for f in a.fields:
    var found = false
    for g in b.fields: found = found or f.name == g.name
    if not found: return false
  true

proc genAs*(ctx: var CCodegenCtx, e: Expr, want: Shape): string =
  ## `e` where a `want` belongs. A literal is built as one; a record of the
  ## same fields under another name is carried over field by field.
  if e.kind == exkStruct and want.kind == skRecord: return ctx.genFields(want, e.fields)
  if e.kind == exkList and want.kind in {skSeq, skEdge, skArray}: return ctx.genItems(e, want)
  result = ctx.genCExpr(e)
  if want.kind != skRecord: return
  let t = ctx.typeAt(e)
  if t == nil: return
  let s = ctx.shapeOf(t)
  if s.key == want.key or not sameFields(s, want): return
  let from0 = ctx.temp(s, result)
  var parts: seq[string]
  for f in want.fields: parts.add "." & f.c & " = " & from0 & "." & f.c
  result = "(" & want.c & "){" & parts.join(", ") & "}"

# --- names -------------------------------------------------------------------------

proc selfText*(ctx: CCodegenCtx): string =
  if ctx.owner != "": ctx.owner
  elif "self" in ctx.refs: "(*self)"
  else: "self"

proc inputPayload(ctx: var CCodegenCtx): string =
  ## `input`: the whole incoming payload, as its record.
  let s = ctx.shapeOf(Type(kind: tkRecord, fields: ctx.currentParams))
  var parts: seq[string]
  for f in s.fields: parts.add "." & f.c & " = " & ctx.localText(f.name)
  "(" & s.c & "){" & parts.join(", ") & "}"

proc tagText*(ctx: var CCodegenCtx, s: Shape, tag: string): string =
  ## The C constant for a sum's tag, or "" when it has none of that name.
  if s.kind notin {skEnum, skSum}: return ""
  for v in s.variants:
    if v.name == tag: return v.tag
  ""

proc bareTag*(ctx: var CCodegenCtx, name: string, hint: Type): string =
  ## A bare variant name: the hinted type's, else whichever sum declares it.
  if hint != nil:
    let own = ctx.tagText(ctx.shapeOf(hint), name)
    if own != "": return own
  let d = enumTagDecl(ctx.module, name)
  if d == nil or d.kind != dkType: return ""
  ctx.tagText(ctx.shapeOf(Type(kind: tkNamed, name: d.name)), name)

proc tagValue*(ctx: var CCodegenCtx, s: Shape, tag: string): string =
  ## A variant with no payload, as a value.
  if s.kind == skSum: "(" & s.c & "){.kind = " & tag & "}" else: tag

proc constText*(ctx: var CCodegenCtx, d: Decl, home: ModuleId): string =
  ## A const: its literal in place, or the static the program fills at start.
  if d.constVal.kind == exkLit:
    let want = if d.constType != nil: ctx.canon(d.constType) else: nil
    let text = ctx.genCLit(d.constVal)
    return if want == nil: text else: "((" & ctx.cType(want) & ")" & text & ")"
  result = "constˑ" & cName(d.name)
  if home != ctx.prog.entry: result = $nameOf(home).replace("-", "_") & "ˑ" & result
  if result in ctx.prog.done: return
  ctx.prog.done.incl result
  var code = ""
  var s: Shape
  ctx.inModule(home, initTable[string, Type]()):
    s = if d.constType != nil: ctx.shapeOf(d.constType) else: ctx.shapeFor(d.constVal)
    var value = ""
    code = ctx.capture: value = ctx.genAs(d.constVal, s)
    code.add "  " & result & " = " & value & ";\n"
  ctx.prog.protos.add "static " & s.c & " " & result & ";\n"
  ctx.prog.inits.add "  {\n" & code & "  }\n"

proc globalName(ctx: var CCodegenCtx, e: Expr): string =
  ## A name no local has: a variant, a const, or a fn standing for itself.
  let t = ctx.typeAt(e)
  if t != nil and t.kind == tkFunc:
    let f = if e.name in ctx.providers: FnEntry() else: ctx.lookupFn(e.name)
    if f.d != nil: return ctx.fnRef(f, t)
  let hint = if t != nil and t.kind in {tkNamed, tkSum}: t else: nil
  let tag = ctx.bareTag(e.name, hint)
  if tag != "":
    if hint != nil: return ctx.tagValue(ctx.shapeOf(hint), tag)
    return tag
  let (d, home) = ctx.constDecl(e.name)
  if d != nil: return ctx.constText(d, home)
  ""

proc genCVar*(ctx: var CCodegenCtx, e: Expr): string =
  if ctx.res.hasCall(e): return ctx.genCExpr(ctx.res.call(e))
  if isInputRef(e, ctx.currentParams): return ctx.inputPayload()
  if ctx.res.isOwnerField(e): return ctx.selfText & "." & cName(e.name)
  if e.name notin ctx.locals:
    let global = ctx.globalName(e)
    if global != "": return global
  ctx.localText(e.name)

proc genCQualified*(ctx: var CCodegenCtx, e: Expr): string =
  ## `mod::name` where it is a value: a fn or a const of that module.
  if ctx.res.hasCall(e): return ctx.genCExpr(ctx.res.call(e))
  let home = if e.qualModule != NoModule: e.qualModule else: ctx.module.id
  let f = if e.modulePath.len == 0: ctx.lookupFn(e.qualName) else: ctx.lookupIn(home, e.qualName)
  if f.d != nil: return ctx.fnRef(f, ctx.typeAt(e))
  let d = if home in ctx.prog.modAt: ctx.moduleAt(home).findDecl(dkConst, e.qualName)
          else: nil
  if d != nil: return ctx.constText(d, home)
  cUnsupported("the name '" & e.qualName & "'", e)

proc genCCopy*(ctx: var CCodegenCtx, e: Expr): string =
  ## The tree says where a value is copied; its type says how.
  let v = ctx.genCExpr(e.copied)
  let w = ctx.res.wrapOf(e.copied)
  if w.objName == "": return ctx.copyText(ctx.shapeFor(e.copied), v)
  # Entering an interface's place on the way: what is copied is the interface.
  let iface = resolveWrapNames(ctx.module, w.iface, w.objName).iface
  ctx.copyText(ctx.shapeOf(Type(kind: tkNamed, name: iface)), v)

proc isPlace*(ctx: CCodegenCtx, e: Expr): bool =
  ## Does `e` print as something with an address?
  case e.kind
  of exkVar: not ctx.res.hasCall(e) and (e.name in ctx.locals or ctx.res.isOwnerField(e) or
                                         ctx.isActorSelf(e))
  of exkActorRef: true
  of exkField: not ctx.res.hasCall(e) and e.receiver != nil and ctx.isPlace(e.receiver)
  of exkBracket: ctx.isPlace(e.brReceiver)
  of exkIfacePayload: ctx.isPlace(e.tagSubject)
  of exkSlabCell, exkShareRef, exkBufferRef: true
  else: false

proc addressOf*(ctx: var CCodegenCtx, e: Expr): string =
  ## `&place`; a value that has none is named first.
  let text = ctx.genCExpr(e)
  if ctx.isPlace(e): "&" & text else: "&" & ctx.temp(ctx.shapeFor(e), text)
