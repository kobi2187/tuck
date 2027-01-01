# compiler/drop_plan.nim
#
# HOW A VALUE IS DROPPED, decided once for every backend (#427).
#
# A drop frees what a value owns (rule D). What that is depends only on the
# type: a `str` has its bytes, a Seq its block and maybe its elements, a record
# the fields that own, a sum the live variant's. Each backend used to work this
# out by itself: Odin's emitter for the payload sums and records of its own
# module (`_drop`), C's from its Shape table, D's per-sum `tuckFree`, and the
# rest went to a runtime walk, which on Odin reads type information at every
# level of every drop. Now the decision is made here, read off `layoutOf`, and
# a backend only prints it.
#
# A plan is one level deep: what to do with this value, and the types of the
# parts to drop next. A backend recurses by asking again for a part's type (or
# by calling the procedure it printed for a declared type), so a recursive type
# costs nothing to plan.
import ast, resolution, type_layout

type
  DropStep* = enum
    dsNothing    ## owns nothing: there is no code to print
    dsText       ## a `str`: its bytes
    dsBlock      ## a Seq whose elements own nothing: the block alone
    dsEach       ## a Seq whose elements own: each element, then the block
    dsBox        ## a recursive sum's edge: the value it holds, then the box
    dsArray      ## an Array whose elements own: each element, in place
    dsCarrier    ## `T?`, `T!`: its value (none and an error hold a zero value)
    dsFields     ## a record, an object, a tuple: each field that owns
    dsVariants   ## a payload sum: the live variant's fields that own
    dsOpen       ## a type nothing here sees through (a type parameter, an
                 ## interface): the runtime's walk, which does nothing for a
                 ## value that owns nothing

  VariantDrop* = object
    variant*: VariantDef
    fields*: seq[FieldDef]        ## only the fields that own

  DropPlan* = object
    step*: DropStep
    elem*: Type                   ## dsEach, dsBox, dsArray, dsCarrier
    fields*: seq[FieldDef]        ## dsFields: only the fields that own
    variants*: seq[VariantDrop]   ## dsVariants: only the variants that own
    decl*: Decl                   ## a declared record or sum: a backend may
                                  ## print one procedure for it and call that

proc owningFields(res: Resolution, m: Module, fields: seq[FieldDef]): seq[FieldDef] =
  for f in fields:
    if res.owning(m, f.typ): result.add f

proc dropPlan*(res: Resolution, m: Module, t: Type): DropPlan =
  ## What dropping a value of `t` means, one level down.
  if not res.owning(m, t): return DropPlan(step: dsNothing)
  let l = res.layoutOf(m, t)
  result.decl = l.decl
  case l.kind
  of lyStr: result.step = dsText
  of lySeq:
    result.elem = l.elem
    result.step = if res.owning(m, l.elem): dsEach else: dsBlock
  of lyEdge: result.step = dsBox; result.elem = l.elem
  of lyArray: result.step = dsArray; result.elem = l.elem
  of lyCarrier: result.step = dsCarrier; result.elem = l.elem
  of lyRecord:
    result.step = dsFields
    result.fields = res.owningFields(m, l.fields)
  of lySum:
    result.step = dsVariants
    for v in l.variants:
      let own = res.owningFields(m, v.fields)
      if own.len > 0: result.variants.add VariantDrop(variant: v, fields: own)
  of lyIface, lyOpen: result.step = dsOpen
  of lyVoid, lyInt, lyFloat, lyBool, lyRaw, lyRef, lyFn, lyEnum:
    result.step = dsNothing     # `owning` said no already; here for the case
