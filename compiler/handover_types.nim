# compiler/handover_types.nim — which types are handed over, never copied
# (`type Conn [handover]:`, spec 4.4d; ruled 2026-12-30)
#
# A value is copied (a record, a list, a number), or reached through a slab's
# reference, or it is the one of its kind: a resource handle, a connection, a
# lease. That last kind is HANDED OVER: bound with `@`, given away as `@h`,
# once, and on every path. A name without `@` only looks.
#
# What is handed over is said where the type is declared, never inferred: a
# resource kind's handle is, a type declared `[handover]` is, and a type that
# holds one of either in a field must say `[handover]` too (TK-TR07), so a
# reader sees it at the declaration. An `object` is a type with members, and
# says it the same way: `object Line [handover]:`. A `?T`, a `Seq[T]` or any type applied to
# one is handed over as well: it holds one.
import std/[tables, sets, sequtils, strutils]
import ast, ast_query, resolution, typecheck_util, diagnostics
from type_layout import typeDeclOf

proc declaresHandover*(t: Type): bool =
  ## Was this type declared `[handover]`?
  t != nil and t.attrs.anyIt(it.name == "handover")

proc handoverNamed(res: Resolution, m: Module, name: string): bool =
  if name in res.handleTypes: return true
  let d = res.typeDeclOf(m, Type(kind: tkNamed, name: name))
  d != nil and (d.kind == dkType and d.typeBody.declaresHandover or
                d.kind == dkObject and d.objAttrs.anyIt(it.name == "handover"))

proc isHandover*(res: Resolution, m: Module, t: Type): bool =
  ## Is a value of `t` handed over rather than copied?
  if t == nil: return false
  case t.kind
  of tkNamed: res.handoverNamed(m, t.name)
  of tkApp: res.isHandover(m, t.base) or t.args.anyIt(res.isHandover(m, it))
  of tkTuple: t.elems.anyIt(res.isHandover(m, it))
  of tkRecord: t.fields.anyIt(res.isHandover(m, it.typ))
  of tkSum: t.variants.anyIt(it.fields.anyIt(res.isHandover(m, it.typ)))
  of tkEffect: res.isHandover(m, t.inner)
  of tkFunc, tkUnion, tkRename: false

proc fieldsOf(t: Type): seq[FieldDef] =
  if t == nil: return
  case t.kind
  of tkRecord: result = t.fields
  of tkSum:
    for v in t.variants: result.add v.fields
  else: discard     # not a gap: only a record or a sum has fields

proc recordFields*(res: Resolution, m: Module, t: Type): seq[FieldDef] =
  ## The fields of a record type, named or written out; none for anything else.
  if t == nil: return
  if t.kind == tkRecord: return t.fields
  if t.kind != tkNamed: return
  let d = res.typeDeclOf(m, t)
  if d != nil and d.kind == dkType and d.typeBody != nil and d.typeBody.kind == tkRecord:
    result = d.typeBody.fields
  elif d != nil and d.kind == dkObject:
    result = d.objFields

proc isAbsentable*(t: Type): bool =
  ## `?T`: a place that may hold nothing, so handing over what it holds can
  ## leave `none` in it.
  t != nil and t.isWrapper and t.base.name == "?"

proc declaredFields(d: Decl): seq[FieldDef] =
  ## The fields a `type` or an `object` declares; none for anything else.
  if d.kind == dkObject: d.objFields
  elif d.kind == dkType and d.typeBody != nil: d.typeBody.fieldsOf
  else: @[]

proc checkActorFields(res: Resolution, m: Module, d: Decl) =
  ## An actor's field that holds a handed-over value is `?T`: `@conn` hands
  ## it over and leaves `none` (ruled 2026-12-30).
  for f in d.actorFields:
    if res.isHandover(m, f.typ) and not f.typ.isAbsentable:
      fail(dcTrTaken, "Field '" & f.name & "' of actor '" & d.name & "' holds a value " &
           "that is handed over, so it is `?T`: handing it over (`@" & f.name &
           "`) leaves `none` there. Write `" & f.name & ": ?" & typeName(f.typ) & "`",
           f.span)

proc checkHandoverDecls*(res: Resolution, m: Module) =
  ## TK-TR07: a type that holds a handed-over value says so.
  for d in m.decls:
    if d != nil and d.kind == dkActor and not d.isImportedCopy: res.checkActorFields(m, d)
    if d == nil or d.isImportedCopy: continue
    let fields = d.declaredFields
    if fields.len == 0 or res.handoverNamed(m, d.name): continue
    let word = if d.kind == dkObject: "object" else: "type"
    for f in fields:
      if res.isHandover(m, f.typ):
        fail(dcTrHandoverUndeclared, word.capitalizeAscii & " '" & d.name & "' holds a value that is " &
             "handed over, never copied, in field '" & f.name & "', so it is handed " &
             "over too. Say so where it is declared: `" & word & " " & d.name & " [handover]:`",
             d.span)
