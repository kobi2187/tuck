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
# reader sees it at the declaration. A `?T`, a `Seq[T]` or any type applied to
# one is handed over as well: it holds one.
import std/[tables, sets, sequtils]
import ast, ast_query, resolution, typecheck_util, diagnostics
from type_layout import typeDeclOf

proc declaresHandover*(t: Type): bool =
  ## Was this type declared `[handover]`?
  t != nil and t.attrs.anyIt(it.name == "handover")

proc handoverNamed(res: Resolution, m: Module, name: string): bool =
  if name in res.handleTypes: return true
  let d = res.typeDeclOf(m, Type(kind: tkNamed, name: name))
  d != nil and d.kind == dkType and d.typeBody.declaresHandover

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

proc checkHandoverDecls*(res: Resolution, m: Module) =
  ## TK-TR08: a type that holds a handed-over value says so.
  for d in m.decls:
    if d == nil or d.kind != dkType or d.typeBody == nil or d.isImportedCopy: continue
    if d.typeBody.declaresHandover: continue
    for f in d.typeBody.fieldsOf:
      if res.isHandover(m, f.typ):
        fail(dcTrHandoverUndeclared, "Type '" & d.name & "' holds a value that is " &
             "handed over, never copied, in field '" & f.name & "', so it is handed " &
             "over too. Say so where it is declared: `type " & d.name & " [handover]:`",
             d.span)
