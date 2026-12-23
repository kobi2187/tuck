# compiler/typecheck_identity.nim — which one a thing is (spec 4.4c)
#
#   type Conn:
#     identity: link
#     | Open({link: int})
#     | Authed({link: int, user: str})
#     | Closed
#
# The fields on an `identity:` line are set once and never change for the life
# of the object (ruled 2026-12-23). The type says so itself: nothing is guessed
# from a field's name or from its being in every state.
#
#   A WRITE (`failIfIdentity`). Such a field is not assigned, in a state or in
#   a plain record. A record's is not changed by `m = m with {id: 4}` either;
#   copying one, whole or with another identity, is free.
#
#   A MOVE (`failIfAnother`). From a state that has the field to one that has
#   it, the value is carried over from that same place. `typecheck_flow` asks
#   for every state a place can be in, with what `state_trace` marks as not
#   being the same. A state without the field ends the thing: what follows is
#   a new one, and a field that first appears later is set there.
#
# It says nothing of two things made with one identity, and ties no thing to
# another: `session` in a Login and in a Conn are two fields of one name.
import tables, sequtils, strutils
import ast, diagnostics, resolution, state_trace
import typecheck_util, typecheck_state

proc identityOf*(tc: TypeChecker, sum: string): Identity =
  ## The identity fields each variant of `sum` has; empty when it names none.
  let t = tc.typeDecls.getOrDefault(sum)
  if t == nil or t.identity.len == 0: return
  for v in t.variants:
    result[v.name] = t.identity.filterIt(it in v.fields.mapIt(it.name))

# --- the line itself -------------------------------------------------------

proc typesOf(t: Type, field: string): seq[string] =
  ## The types `field` has in the record or in the variants that have it.
  let fields = if t.kind == tkRecord: t.fields
               elif t.kind == tkSum: t.variants.mapIt(it.fields).concat
               else: @[]
  fields.filterIt(it.name == field).mapIt(typeName(it.typ)).deduplicate

proc checkIdentityLine*(d: Decl) =
  ## Every name on `d`'s `identity:` line is one field of the type.
  if d.typeBody == nil: return
  for i, name in d.typeBody.identity:
    let types = d.typeBody.typesOf(name)
    if types.len == 0:
      fail(dcTrBadIdentity, "`identity: " & name & "`: " & d.name & " has no " &
           "field `" & name & "`", d.span)
    if types.len > 1:
      fail(dcTrBadIdentity, "`identity: " & name & "`: `" & name & "` is " &
           types.mapIt("`" & it & "`").join(" in one state of " & d.name &
           " and ") & " in another, so it can't be the same one in both", d.span)
    if name in d.typeBody.identity[0 ..< i]:
      fail(dcTrBadIdentity, "`identity:` names `" & name & "` twice", d.span)

# --- a write ---------------------------------------------------------------

proc shape(tc: TypeChecker, t: Type): Type =
  ## The record or sum `t` is, or nil.
  if t == nil: return nil
  let typ = unwrapUninit(t)
  if typ.kind == tkNamed: tc.typeDecls.getOrDefault(typ.name) else: typ

proc nameOf(tc: TypeChecker, t: Type): string =
  ## What to call a thing of the type `t`: a variable's is its record's shape,
  ## or a copy of that when it was built without a field.
  let typ = unwrapUninit(t)
  if typ.kind == tkNamed: return typ.name
  for name, body in tc.typeDecls:
    if body == typ: return name
  for name, body in tc.typeDecls:
    if body != nil and body.kind == tkRecord and body.identity == typ.identity and
       body.fields.mapIt(it.name) == typ.fields.mapIt(it.name): return name
  "one"

proc startsOver(tc: TypeChecker, t: Type, field: string): string =
  ## How a new thing gets where this one is, said after "Fix: ".
  let ends = if t == nil or t.kind != tkSum: @[]
             else: t.variants.filterIt(field notin it.fields.mapIt(it.name)).mapIt(it.name)
  if ends.len > 0 and t.transitions.len > 0:
    "to start another, let this one end first (" & ends.orList & ")"
  else: "to have another, make one under a new name"

proc failIfIdentity*(tc: TypeChecker, recvT: Type, field: string, sp: Span) =
  ## A field `field` of a `recvT` is written.
  let t = tc.shape(recvT)
  if t == nil or field notin t.identity: return
  fail(dcTrIdentity, "`" & field & "` says which " & tc.nameOf(recvT) &
       " this is, so it never changes. Fix: " & tc.startsOver(t, field), sp)

proc checkIdentityWrite*(tc: TypeChecker, target: Expr, filling = false) =
  ## A write to `target` changes no identity, however deep. `filling`: it gives
  ## the field its first value.
  var t = target
  while t != nil and t.kind in {exkField, exkBracket}:
    if t.kind == exkBracket: t = t.brReceiver
    else:
      if not (filling and t == target):
        tc.failIfIdentity(semLayer.typeFor(t.receiver), t.fieldName, target.span)
      t = t.receiver

proc checkIdentityWith*(tc: TypeChecker, target: Expr, targetT: Type, value: Expr) =
  ## `m = m with {id: 4}` is a write of `m.id`.
  if value == nil or value.kind != exkCombinator or value.comb != ckWith: return
  if placePath(target) == "" or placePath(value.combRecv) != placePath(target): return
  for f in value.combArg.fields: tc.failIfIdentity(targetT, f.name, value.span)

# --- a move ----------------------------------------------------------------

proc carried*(ids: Identity, frm, to, field: string): bool =
  ## Is `field` still that of the place, after a move from `frm` to `to` (as
  ## `state_trace` marks it)?
  field in ids.getOrDefault(frm) and field in ids.getOrDefault(to.bare) and
    not to.isOther(field)

proc failIfAnother*(tc: TypeChecker, ids: Identity, sum, frm, to, place: string,
                    sp: Span) =
  ## The thing at `place`, in `frm`, becomes `to`: it is still the same one.
  for f in ids.getOrDefault(frm):
    if f notin ids.getOrDefault(to.bare) or not to.isOther(f): continue
    fail(dcTrIdentity, "`" & place & "` would become another " & sum & ": its `" &
         f & "` says which one it is, and what it gets here does not carry `" &
         place & "." & f & "` over. Fix: write `" & f & ": " & place & "." & f &
         "` where the new value is made (in a fn, the " & f & " of its param); " &
         tc.startsOver(tc.typeDecls[sum], f), sp)
