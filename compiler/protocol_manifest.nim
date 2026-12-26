# compiler/protocol_manifest.nim
#
# THE PROTOCOL MANIFEST (state contracts, step 6): what a program's state
# machines allow, one sorted line each, for the whole program.
#
#     state   wire.Conn.Authed  {link: int, user: str}
#     edge    wire.Conn  Authing -> Authed: finishAuth
#     holds   server.Session.c  Conn
#     fn      server.sendText  ({c: Conn.Authed})
#     row     server.route  Authed Text -> Act.Say
#     default server.route  Fresh Text -> Act.Drop
#     unsafe  server.restore  Conn.Authed
#
# The checker refuses what the declarations forbid. It cannot know whether the
# declarations are what the author meant: a handler widened from `Conn.Authed`
# to `Conn`, a new edge, a pair that quietly falls to the catch-all row. Each of
# those is one changed line here, and `tuck protocol FILE --check:PATH` fails CI
# on it, as the effect manifest does for effects.
#
# Lines carry no position and no timestamp, so moving code is not a change.
import algorithm, json, sequtils, sets, strutils
import ast, ast_ops, ast_query, modules, resolution
import decision_table, parser_stringify, typecheck_util

type Stateful = object
  ## The types the manifest is about, by the name a module uses.
  sums: HashSet[string]      ## sums that declare `transitions:`
  holders: HashSet[string]   ## and every type with one somewhere inside

proc mentions(t: Type, names: HashSet[string]): bool =
  ## Does `t`, or a type written inside it, name one of `names`?
  if t == nil: return false
  if t.kind == tkNamed and t.name in names: return true
  for c in t.children:
    if c.mentions(names): return true

proc holdsOne(d: Decl, names: HashSet[string]): bool =
  ## Does a value of the type `d` declares carry one of `names`?
  if d.kind notin {dkType, dkObject, dkActor}: return false
  for t in d.ownTypes:
    if t.mentions(names): return true

proc statefulIn(m: Module): Stateful =
  ## Read off the module's own declarations and its copies of imported ones.
  for d in m.decls(dkType):
    if d.typeBody != nil and d.typeBody.kind == tkSum and
       d.typeBody.transitions.len > 0:
      result.sums.incl writtenName(d)
  result.holders = result.sums
  var grew = result.holders.len > 0
  while grew:
    grew = false
    for d in m.decls:
      if d != nil and d.holdsOne(result.holders) and
         not result.holders.containsOrIncl(writtenName(d)):
        grew = true

type ProtocolRow* = object
  ## One line of the manifest, and where what it states is written.
  kind*, name*, rest*: string
  parts*: seq[(string, JsonNode)]   ## `rest` taken apart, for the JSON
  path*: string
  line*: int

proc `$`(r: ProtocolRow): string =
  alignLeft(r.kind, 8) & r.name & "  " & r.rest

proc row(d: Decl, kind, name, rest: string,
         parts: openArray[(string, JsonNode)] = []): ProtocolRow =
  ## A row at `d`'s line, unless the caller knows a closer one.
  ProtocolRow(kind: kind, name: name, rest: rest, parts: @parts, line: d.span.line)

# --- the type's own part ---------------------------------------------------

proc fieldList(fs: seq[FieldDef]): string =
  var parts: seq[string]
  for f in fs: parts.add f.name & ": " & typeName(f.typ)
  "{" & parts.join(", ") & "}"

proc typeLines(module: string, d: Decl, into: var seq[ProtocolRow]) =
  ## The states of a stateful sum, with what each carries, and its edges.
  let name = module & "." & writtenName(d)
  for v in d.typeBody.variants:
    into.add d.row("state", name & "." & v.name, fieldList(v.fields),
                   {"type": %name, "state": %v.name})
    if v.span.line > 0: into[^1].line = v.span.line
  for tr in d.typeBody.transitions:
    let by = sorted(tr.by)
    into.add d.row("edge", name, tr.`from` & " -> " & tr.to &
                   (if by.len > 0: ": " & by.join(", ") else: ""),
                   {"from": %tr.`from`, "to": %tr.to, "by": %by})

proc fieldsOf(d: Decl): seq[FieldDef] =
  ## The fields of a record type, an object or an actor; none for anything else.
  case d.kind
  of dkObject: d.objFields
  of dkActor: d.actorFields
  of dkType:
    if d.typeBody != nil and d.typeBody.kind == tkRecord: d.typeBody.fields else: @[]
  else: @[]

proc holdsLines(name: string, d: Decl, holders: HashSet[string],
                into: var seq[ProtocolRow]) =
  ## The fields a state is kept in.
  for f in d.fieldsOf:
    if f.typ.mentions(holders):
      into.add d.row("holds", name & "." & f.name, typeName(f.typ))

# --- the fns ---------------------------------------------------------------

proc signature(d: Decl, names: HashSet[string]): string =
  ## The parameters and result that carry a state, as the signature writes them;
  ## "" when none does.
  var parts: seq[string]
  for p in d.fnParams:
    if p.typ.mentions(names): parts.add p.name & ": " & signatureType(p.typ)
  let gives = d.fnReturnType.mentions(names)
  if parts.len == 0 and not gives: return ""
  result = "({" & parts.join(", ") & "})"
  if gives: result.add " -> " & signatureType(d.fnReturnType)

proc unsafeLines(name: string, d: Decl, sums: HashSet[string],
                 into: var seq[ProtocolRow]) =
  ## Each `Conn.Authed [unsafe]` the declaration writes: a state built outside
  ## the rules.
  for e in d.ownExprs:
    if e == nil: continue
    for n in e.nodes:
      if n.kind != exkField or not n.ctorUnsafe: continue
      let t = semLayer.typeFor(n)
      if t.mentions(sums):
        into.add d.row("unsafe", name, typeName(t) & "." & n.fieldName)
        into[^1].line = n.span.line

# --- the tables ------------------------------------------------------------

proc answer(rows: seq[MatchArm], i: int): string =
  ## What a row answers with. An `if` or a `match` has no one-line form, so it
  ## is named by its row.
  let body = rows[i].body
  if body.kind in {exkMatch, exkIf, exkBlock}: "(row " & $(i + 1) & "'s own rule)"
  else: body.toString

proc tableRows(d: Decl): seq[MatchArm] =
  for s in d.fnBody.stmts:
    if s.kind == exkMatch: result.add s.arms

proc columns(arm: MatchArm): seq[string] =
  let p = arm.pattern
  if p != nil and p.kind == pkTuple:
    for c in p.elems: result.add genPatternStr(c)
  else: result.add genPatternStr(p)

proc tableRow(d: Decl, kind, name, key: string, inputs: seq[string],
              arms: seq[MatchArm], i: int): ProtocolRow =
  ## `inputs` answered by row `i`, at that row's own line.
  let gives = arms.answer(i)
  result = d.row(kind, name, key & inputs.join(" ") & " -> " & gives,
                 {"inputs": %inputs, "answer": %gives, "row": %(i + 1)})
  if arms[i].body != nil: result.line = arms[i].body.span.line

proc tableLines(m: Module, name: string, d: Decl, into: var seq[ProtocolRow]) =
  ## Every combination of inputs with the answer it gets, so a pair that only the
  ## catch-all answers is there to be seen. A table with an open column has no
  ## such list: its rows are given as written, in order.
  let arms = d.tableRows
  let (domains, allEnum, count) = columnDomains(m, d)
  if not allEnum or count > MaxPackedCombos:
    for i, a in arms:
      into.add d.tableRow("row", name, "#" & align($(i + 1), 3, '0') & " ",
                          a.columns, arms, i)
    return
  for combo in 0 ..< count:
    let vals = comboValues(domains, combo)
    for i, a in arms:
      let cols = a.columns
      if not rowMatches(cols, vals): continue
      let kind = if cols.allIt(it == "_"): "default" else: "row"
      into.add d.tableRow(kind, name, "", vals, arms, i)
      break

# --- the walk --------------------------------------------------------------

proc declLines(m: Module, owner: string, d: Decl, st: Stateful,
               into: var seq[ProtocolRow]) =
  ## `d`'s own lines, then those of the declarations in it.
  let nameless = d.kind in {dkPending, dkWhen, dkExtern}
  let name = if nameless: owner else: owner & "." & writtenName(d)
  if d.kind == dkType and writtenName(d) in st.sums: typeLines(owner, d, into)
  elif d.kind in {dkFn, dkTask}:
    let sig = signature(d, st.holders)
    if sig != "": into.add d.row("fn", name, sig)
    if d.isDecision: tableLines(m, name, d, into)
  holdsLines(name, d, st.holders, into)
  unsafeLines(name, d, st.sums, into)
  for c in d.childDecls:
    if c != nil: declLines(m, name, c, st, into)

proc protocolRows*(prog: seq[LoadedModule]): seq[ProtocolRow] =
  ## Every line of the program, in source order.
  for lm in prog:
    let st = statefulIn(lm.m)
    let first = result.len
    for d in lm.m.decls:
      if d != nil and d.origin == NoModule: declLines(lm.m, lm.name, d, st, result)
    for i in first ..< result.len: result[i].path = lm.path

proc protocolManifestOf*(prog: seq[LoadedModule]): string =
  ## The manifest text: a header line, then the lines, sorted.
  var lines: seq[string]
  for r in protocolRows(prog): lines.add $r
  lines.sort()
  result = "# tuck protocol manifest: states, edges, tables, and who takes which state\n"
  for l in lines: result.add l & "\n"
