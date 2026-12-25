# compiler/lowering_recursive.nim
#
# GIVE EVERY RECURSIVE EDGE A HANDLE, so an author can write the obvious thing.
#
#     type Expr:
#       | Num({value: int})
#       | Add({left: Expr, right: Expr})
#
# has no finite size — a field IS its value, so every Expr holds two more. That
# is what TK-TY17 rejects, and its advice is to write `Seq[Expr]` by hand. This
# pass writes it for you: a field whose type is the sum being declared becomes
# `Seq[T]`, a construction wraps its value, and a read unwraps it.
#
# WHY A HANDLE AND NOT A POINTER. Tuck is value-semantic; a pointer would make
# two names view one node and reintroduce exactly the aliasing this language
# exists to prevent. A Seq is a handle whose ASSIGNMENT COPIES — verified on
# all three backends, and repaired on two of them (see lowering_seqcopy) — so
# the tree stays a value all the way down.
#
# WHY HERE AND NOT BEFORE THE CHECKER. The checker should see what the AUTHOR
# wrote: `e.left` is an `Expr`, and typing it that way is what makes the arm
# bodies check. Boxing before the checker would type it `Seq[Expr]` and put
# the `[0]` in the author's hands, which is the thing being removed. So the
# checker keeps the author's view (markRecursiveSums tells checkRecursiveTypes
# to permit it) and the representation changes here, with full type
# information, exactly as `..` and `xs[i]` are resolved elsewhere.
#
# WHAT THIS IS NOT: an arena. Each edge is its own one-element handle, so a
# tree is a tree and a subtree cannot be SHARED between two parents — copying
# is copying. An arena-and-index representation would allow sharing and make a
# subtree swap O(1); it is a strictly bigger change (a synthesized storage
# wrapper, generated merge/shift helpers, and a rewritten `match`), and it can
# replace this one behind the same author-facing surface, which is the reason
# the boxing lives in a pass rather than in the emitters.
import ast, ast_query, tables, sets
import resolution

proc edgeOf(t: Type): Type =
  ## The handle a recursive edge to a `t` becomes, spanned where `t` was
  ## written: a Seq of one under a name of its own (`EdgeName`), so that C and
  ## Odin can print it as the pointer it is.
  Type(span: t.span, kind: tkApp, args: @[t],
       base: Type(span: t.span, kind: tkNamed, name: EdgeName))

proc recursiveSumNames(m: Module): HashSet[string] =
  ## The sums markRecursiveSums flagged. Keyed by NAME because a field's type
  ## names its target rather than pointing at the declaration.
  for d in m.decls:
    if d != nil and d.kind == dkType and d.name.len > 0 and
       d.typeBody != nil and d.typeBody.kind == tkSum and d.typeBody.recursive:
      result.incl(d.name)

type
  Edge = tuple[variant, field: string]
  Edges = Table[string, Table[Edge, string]]
    ## owning sum -> its boxed fields -> the element type's name. Per VARIANT:
    ## `Num({v0: int})` beside `Neg({v0: Expr})` is one edge and one plain
    ## field, and keyed by field name alone both were boxed (#243).

proc boxEdgeDecls(m: Module, names: HashSet[string]): Edges =
  ## Rewrite each recursive edge's DECLARATION to `Seq[T]`, and report the
  ## rewritten fields per owning type.
  ##
  ## The ELEMENT type, not the owner's. They differ the moment recursion is
  ## mutual: `Expr.Block {body: Stmt}` is an edge of Expr whose element is a
  ## Stmt. Stamping the owner there produced `[dynamic]tuck_Expr{tuck_w}` for
  ## a Stmt value — which only Odin reported, because Nim and D infer a list
  ## literal's element type and Odin makes you name it.
  ##
  ## A direct `tkNamed` only. A field already written `Seq[T]` needs nothing,
  ## and one holding `Array[N, T]` is a genuine sizing error TK-TY17 still
  ## reports: N inline copies is not a handle.
  for d in m.decls:
    if d == nil or d.kind != dkType or d.name notin names: continue
    if d.typeBody == nil or d.typeBody.kind != tkSum: continue
    var boxed = initTable[Edge, string]()
    for v in d.typeBody.variants.mitems:
      for f in v.fields.mitems:
        if f.typ != nil and f.typ.kind == tkNamed and f.typ.name in names:
          boxed[(v.name, f.name)] = f.typ.name
          f.typ = edgeOf(f.typ)
    if boxed.len > 0: result[d.name] = boxed

proc edgeElem(res: Resolution, e: Expr, edges: Edges): string =
  ## The ELEMENT type name this field access reads an edge of, or "". A field
  ## name several variants declare is the one the checker typed: `e.v0` in the
  ## `Num:` arm is an `int` and no edge.
  if e == nil or e.kind != exkField or e.receiver == nil: return ""
  let t = res.typeFor(e.receiver)
  if t == nil or t.kind != tkNamed or not edges.hasKey(t.name): return ""
  let read = res.typeFor(e)
  for edge, elem in edges[t.name]:
    if edge.field == e.fieldName and
       (read == nil or read.kind == tkNamed and read.name == elem): return elem
  ""

proc wrapValue(res: Resolution, value: Expr, elemT: Type): Expr =
  ## `x` -> `[x]`. The list node is STAMPED: the Odin backend spells a list
  ## literal with its element type (`[dynamic]T{...}`) and reports "Missing
  ## type in compound literal" without one, and a node this pass invents has
  ## no type unless it is given one.
  result = Expr(span: value.span, kind: exkList, items: @[value])
  res.setType(result, edgeOf(elemT))

proc unwrapRead(res: Resolution, e: Expr, elemT: Type) =
  ## `e.edge` -> `e.edge[0]`: the language's own element read, a bracket,
  ## resolved as every bracket is, to `tuckAt(e.edge, 0)`. The node becomes
  ## the bracket in place, keeping its id (its type, and every fact recorded
  ## against it), so no parent slot is rewritten; every backend prints a
  ## bracket through its resolved call, so no emitter arm is new. Ownership
  ## reads the bracket (rule U: an element is read where it sits), not the
  ## runtime call behind it.
  ##
  ## The call's first argument is a FRESH copy of the access. Passing `e`
  ## itself would make the emitter find this same resolved call while emitting
  ## its own argument, and recur forever.
  let inner = Expr(span: e.span, kind: exkField,
                   receiver: e.receiver, fieldName: e.fieldName)
  res.setType(inner, edgeOf(elemT))
  let zero = Expr(span: e.span, kind: exkLit, litKind: lkInt, litValue: "0")
  res.setType(zero, Type(span: e.span, kind: tkNamed, name: "int"))
  let call = Expr(span: e.span, kind: exkCall, args: @[inner, zero],
                  callee: Expr(span: e.span, kind: exkVar, name: "tuckAt"))
  res.setType(call, elemT)
  let id = e.id
  e[] = Expr(span: e.span, kind: exkBracket, brReceiver: inner,
             brArgs: @[zero])[]
  e.id = id
  res.setCall(e, call)

proc payloadOf(e: Expr): Expr =
  ## The `{...}` of a `Type.Variant {payload}` construction, whichever way it
  ## was written: postfix on the variant (an exkField carrying dotArg), or
  ## payload-first (an exkCall whose callee is that field access).
  if e == nil: return nil
  if e.kind == exkField and e.dotArg != nil and e.dotArg.kind == exkStruct:
    return e.dotArg
  if e.kind == exkCall and e.callee != nil and e.callee.kind == exkField and
     e.args.len == 1 and e.args[0].kind == exkStruct:
    return e.args[0]
  nil

proc variantOf(e: Expr): tuple[owner, variant: string] =
  ## The `(Owner, Variant)` a construction names — `Expr.Add {…}` either way
  ## round — or `("", "")` when `e` is not a `Type.Variant` construction.
  let f = if e.kind == exkCall: e.callee else: e
  if f == nil or f.kind != exkField or f.receiver == nil or
     f.receiver.kind != exkVar: return ("", "")
  (f.receiver.name, f.fieldName)

proc rewriteExpr(res: Resolution, e: Expr, edges: Edges) =
  ## Rewrites `e` and everything under it, children first: each recursive
  ## edge value in a construction is wrapped into its handle, and each read of
  ## an edge field is unwrapped (`tuckAt(x.left, 0)`).
  if e == nil: return
  for c in e.children: rewriteExpr(res, c, edges)

  # A construction's edge values are wrapped AFTER the walk above, so a read
  # sitting inside one has already been unwrapped and is wrapped as it stands.
  let payload = payloadOf(e)
  if payload != nil:
    let (owner, variant) = variantOf(e)
    if edges.hasKey(owner):
      for i in 0 ..< payload.fields.len:
        let edge: Edge = (variant, payload.fields[i].name)
        if edge notin edges[owner]: continue
        let elemT = Type(span: e.span, kind: tkNamed, name: edges[owner][edge])
        payload.fields[i].value = wrapValue(res, payload.fields[i].value, elemT)

  let elem = edgeElem(res, e, edges)
  if elem != "" and not res.hasCall(e):
    unwrapRead(res, e, Type(span: e.span, kind: tkNamed, name: elem))

proc boxRecursiveEdges*(res: Resolution, m: Module) =
  ## Runs inside lowerModule, on the backend's own copy of the tree.
  let names = recursiveSumNames(m)
  if names.len == 0: return
  let edges = boxEdgeDecls(m, names)
  if edges.len == 0: return
  for e in m.bodies: rewriteExpr(res, e, edges)
