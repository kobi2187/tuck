# compiler/resource_cells.nim
#
# A RESOURCE KIND'S TABLE HOLDS OBJECTS (spec §7.4, ruled 2026-12-29):
#
#   resources:
#     file = File [cap: 100]
#   let h = acquire f, file, :closeFile
#   h.unsaved = "..."                  # the one object, whoever holds `h`
#   finish h.value, file               # closeFile runs on it, once
#
# What that takes is made here, as ordinary Tuck, before any name is resolved,
# so checking, ownership and every backend treat it as what it is:
#
#   slab FileHandleCells = File [count: 100]   # the objects. Its reference
#                                              # type is FileHandle
#   fn closeFile_closes_file({h: FileHandle}):
#     (FileHandleCells.get {r: h}) closeFile   # the object as it is now
#     FileHandleCells.free {r: h}
#
# The runtime's table (one per kind) keeps the rest: who is open, since when,
# acquired where, and which of those fns closes it. An error the closing fn
# returns goes to the program's `on unhandled` (typecheck.noteDroppedResult).
import std/[sets, strutils]
import ast, ast_ops, ast_query, modules, resolution

proc handleRef(sp: Span, slab, op: string): Expr =
  ## `<slab>.<op> {r: h}`.
  Expr(span: sp, kind: exkField, fieldName: op,
       receiver: Expr(span: sp, kind: exkVar, name: slab),
       dotArg: Expr(span: sp, kind: exkStruct, fields: @[
         (name: "r", value: Expr(span: sp, kind: exkVar, name: "h"))]))

proc closerName(closer: Expr, kind: string): string =
  (closer.modulePath & closer.qualName).join("_") & "_closes_" & kind

proc closingFn(e: Expr): Decl =
  ## The fn the table calls for `e`'s closing fn. The object's place in that
  ## fn's payload is named once its signature is known (typecheck.fitCloser).
  let sp = e.acquireCloser.span
  let slab = kindSlabName(e.acquireKind)
  let callee =
    if e.acquireCloser.modulePath.len == 0:
      Expr(span: sp, kind: exkVar, name: e.acquireCloser.qualName)
    else:
      Expr(span: sp, kind: exkQualified, modulePath: e.acquireCloser.modulePath,
           qualName: e.acquireCloser.qualName)
  let call = Expr(span: sp, kind: exkCall, callee: callee,
                  args: @[Expr(span: sp, kind: exkStruct, fields: @[
                    (name: "", value: handleRef(sp, slab, "get"))])])
  result = Decl(span: sp, kind: dkFn, id: newNodeId(),
    name: closerName(e.acquireCloser, e.acquireKind), closes: e.acquireKind,
    fnParams: @[Param(name: "h", span: sp, typ: Type(span: sp, kind: tkNamed,
                      name: resourceHandleName(e.acquireKind)))],
    fnReturnType: Type(span: sp, kind: tkNamed, name: "void"),
    fnBody: Expr(span: sp, kind: exkBlock,
                 stmts: @[call, handleRef(sp, slab, "free")]))
  fillIdsIn(result.fnBody)

proc slabOf(k: ResourceKindDef): Decl =
  ## The kind's objects. Its cap is settled with the kind's other knobs, once
  ## every module has had its say (typecheck_resources).
  Decl(span: k.span, kind: dkSlab, id: newNodeId(), name: kindSlabName(k.name),
       slabElem: deepCopy(k.elem), slabStorage: ssChunked, slabLeaksOk: true,
       slabKind: k.name)

proc makeSlabs(m: var Module, held: var HashSet[string]) =
  ## One slab per kind, in the first module that says what it holds. A second
  ## answer is the merge's to refuse (typecheck_resources, TK-RS02).
  var decls: seq[Decl]
  for d in m.decls:
    decls.add d
    if d == nil or d.kind != dkResources: continue
    for k in d.resKinds:
      if k.elem != nil and not held.containsOrIncl(k.name):
        decls.add slabOf(k)
  if decls.len != m.decls.len:
    m.decls = decls
    declsChanged()

proc makeCloser(e: Expr, made: var HashSet[string], decls: var seq[Decl]) =
  let name = closerName(e.acquireCloser, e.acquireKind)
  if not made.containsOrIncl(name): decls.add closingFn(e)
  e.acquireCloser = Expr(span: e.acquireCloser.span, kind: exkQualified,
                         id: newNodeId(), qualName: name, isFnRef: true)

proc cellsRef(e: Expr, kind: string): Expr =
  Expr(span: e.span, kind: exkVar, id: newNodeId(), name: kindSlabName(kind))

proc pointAtCells(m: var Module, held: HashSet[string]) =
  ## Each acquire and finish of `m`, told its kind's slab, and the closing
  ## fns they need.
  var made: HashSet[string]
  var decls: seq[Decl]
  for body in m.bodies:
    for n in body.nodes:
      case n.kind
      of exkAcquire:
        if n.acquireKind in held and n.acquireSlab == nil:
          n.acquireSlab = cellsRef(n, n.acquireKind)
          makeCloser(n, made, decls)
      of exkFinish:
        if n.finishKind in held and n.finishSlab == nil:
          n.finishSlab = cellsRef(n, n.finishKind)
      else: discard
  if decls.len > 0:
    m.decls.add decls
    declsChanged()

proc makeResourceCells*(prog: var seq[LoadedModule]) =
  ## Every kind's slab, and every closing fn as the table calls it.
  var held: HashSet[string]
  for lm in prog.mitems:
    for d in lm.m.decls(dkSlab):
      if d.slabKind != "": held.incl d.slabKind
  for lm in prog.mitems: makeSlabs(lm.m, held)
  for lm in prog.mitems: pointAtCells(lm.m, held)
