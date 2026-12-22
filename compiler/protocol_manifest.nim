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
import algorithm, sequtils, sets, strutils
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

proc line(kind, what, rest: string): string =
  alignLeft(kind, 8) & what & "  " & rest

# --- the type's own part ---------------------------------------------------

proc fieldList(fs: seq[FieldDef]): string =
  var parts: seq[string]
  for f in fs: parts.add f.name & ": " & typeName(f.typ)
  "{" & parts.join(", ") & "}"

proc typeLines(module: string, d: Decl, into: var seq[string]) =
  ## The states of a stateful sum, with what each carries, and its edges.
  let name = module & "." & writtenName(d)
  for v in d.typeBody.variants:
    into.add line("state", name & "." & v.name, fieldList(v.fields))
  for tr in d.typeBody.transitions:
    let by = if tr.by.len > 0: ": " & sorted(tr.by).join(", ") else: ""
    into.add line("edge", name, tr.`from` & " -> " & tr.to & by)

proc holdsLines(name: string, fields: seq[FieldDef], holders: HashSet[string],
                into: var seq[string]) =
  ## The fields a state is kept in.
  for f in fields:
    if f.typ.mentions(holders): into.add line("holds", name & "." & f.name, typeName(f.typ))

proc fieldsOf(d: Decl): seq[FieldDef] =
  ## The fields of a record type, an object or an actor; none for anything else.
  case d.kind
  of dkObject: d.objFields
  of dkActor: d.actorFields
  of dkType:
    if d.typeBody != nil and d.typeBody.kind == tkRecord: d.typeBody.fields else: @[]
  else: @[]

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

proc unsafeLines(name: string, d: Decl, sums: HashSet[string], into: var seq[string]) =
  ## Each `Conn.Authed [unsafe]` the declaration writes: a state built outside
  ## the rules.
  for e in d.ownExprs:
    if e == nil: continue
    for n in e.nodes:
      if n.kind != exkField or not n.ctorUnsafe: continue
      let t = semLayer.typeFor(n)
      if t.mentions(sums):
        into.add line("unsafe", name, typeName(t) & "." & n.fieldName)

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

proc tableLines(m: Module, name: string, d: Decl, into: var seq[string]) =
  ## Every combination of inputs with the answer it gets, so a pair that only the
  ## catch-all answers is there to be seen. A table with an open column has no
  ## such list: its rows are given as written, in order.
  let arms = d.tableRows
  let (domains, allEnum, count) = columnDomains(m, d)
  if not allEnum or count > MaxPackedCombos:
    for i, a in arms:
      into.add line("row", name, "#" & align($(i + 1), 3, '0') & " " &
                    a.columns.join(" ") & " -> " & arms.answer(i))
    return
  for combo in 0 ..< count:
    let vals = comboValues(domains, combo)
    for i, a in arms:
      let cols = a.columns
      if not rowMatches(cols, vals): continue
      let kind = if cols.allIt(it == "_"): "default" else: "row"
      into.add line(kind, name, vals.join(" ") & " -> " & arms.answer(i))
      break

# --- the walk --------------------------------------------------------------

proc declLines(m: Module, owner: string, d: Decl, st: Stateful, into: var seq[string]) =
  ## `d`'s own lines, then those of the declarations in it.
  let nameless = d.kind in {dkPending, dkWhen, dkExtern}
  let name = if nameless: owner else: owner & "." & writtenName(d)
  if d.kind == dkType and writtenName(d) in st.sums: typeLines(owner, d, into)
  elif d.kind in {dkFn, dkTask}:
    let sig = signature(d, st.holders)
    if sig != "": into.add line("fn", name, sig)
    if d.isDecision: tableLines(m, name, d, into)
  holdsLines(name, d.fieldsOf, st.holders, into)
  unsafeLines(name, d, st.sums, into)
  for c in d.childDecls:
    if c != nil: declLines(m, name, c, st, into)

proc protocolManifestOf*(prog: seq[LoadedModule]): string =
  ## The manifest text: a header line, then the lines, sorted.
  var lines: seq[string]
  for lm in prog:
    let st = statefulIn(lm.m)
    for d in lm.m.decls:
      if d != nil and d.origin == NoModule: declLines(lm.m, lm.name, d, st, lines)
  lines.sort()
  result = "# tuck protocol manifest: states, edges, tables, and who takes which state\n"
  for l in lines: result.add l & "\n"
