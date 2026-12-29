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
# The kind's table is one global: a row per object, with the fn that closes it,
# where it was acquired and whether it is finished. A handle is a plain value
# that names a row. What the front end needs for that is made here, before any
# name is resolved:
#
#   FileHandleCells                            # the table, as a `slab` declaration
#                                              # (`slabKind`), so that a field
#                                              # through a handle is checked as one
#                                              # through a slab's reference is.
#                                              # Each backend prints its table for it
#   fn closeFile_closes_file({h: FileHandle}):
#     (FileHandleCells.get {r: h}) closeFile   # the object as it is now
#
# The table calls the second and then frees the row. An error the closing fn
# returns goes to the program's `on unhandled` (typecheck.noteDroppedResult).
import std/[sets, strutils]
import ast, ast_ops, ast_query, modules, resolution

proc heldObject(sp: Span, kind: string): Expr =
  ## The object in row `h`: `<Kind>HandleCells.get {r: h}`.
  Expr(span: sp, kind: exkField, fieldName: "get",
       receiver: Expr(span: sp, kind: exkVar, name: kindSlabName(kind)),
       dotArg: Expr(span: sp, kind: exkStruct, fields: @[
         (name: "r", value: Expr(span: sp, kind: exkVar, name: "h"))]))

proc closerName(closer: Expr, kind: string): string =
  (closer.modulePath & closer.qualName).join("_") & "_closes_" & kind

proc closingFn(e: Expr): Decl =
  ## The fn the table calls for `e`'s closing fn. The object's place in that
  ## fn's payload is named once its signature is known (typecheck.fitCloser).
  let sp = e.acquireCloser.span
  let callee =
    if e.acquireCloser.modulePath.len == 0:
      Expr(span: sp, kind: exkVar, name: e.acquireCloser.qualName)
    else:
      Expr(span: sp, kind: exkQualified, modulePath: e.acquireCloser.modulePath,
           qualName: e.acquireCloser.qualName)
  let call = Expr(span: sp, kind: exkCall, callee: callee,
                  args: @[Expr(span: sp, kind: exkStruct, fields: @[
                    (name: "", value: heldObject(sp, e.acquireKind))])])
  result = Decl(span: sp, kind: dkFn, id: newNodeId(),
    name: closerName(e.acquireCloser, e.acquireKind), closes: e.acquireKind,
    fnParams: @[Param(name: "h", span: sp, typ: Type(span: sp, kind: tkNamed,
                      name: resourceHandleName(e.acquireKind)))],
    fnReturnType: Type(span: sp, kind: tkNamed, name: "void"),
    # The `return` keeps an error of the call's from being this fn's own answer.
    fnBody: Expr(span: sp, kind: exkBlock,
                 stmts: @[call, Expr(span: sp, kind: exkReturn)]))
  fillIdsIn(result.fnBody)

proc tableOf(k: ResourceKindDef): Decl =
  ## The kind's table. Its knobs are settled once every module has had its say
  ## (typecheck_resources).
  Decl(span: k.span, kind: dkSlab, id: newNodeId(), name: kindSlabName(k.name),
       slabElem: deepCopy(k.elem), slabStorage: ssChunked, slabLeaksOk: true,
       slabKind: k.name)

proc makeTables(m: var Module, held: var HashSet[string]) =
  ## One table per kind, in the first module that says what it holds. A second
  ## answer is the merge's to refuse (typecheck_resources, TK-RS02).
  var decls: seq[Decl]
  for d in m.decls:
    decls.add d
    if d == nil or d.kind != dkResources: continue
    for k in d.resKinds:
      if k.elem != nil and not held.containsOrIncl(k.name):
        decls.add tableOf(k)
  if decls.len != m.decls.len:
    m.decls = decls
    declsChanged()

proc makeCloser(e: Expr, made: var HashSet[string], decls: var seq[Decl]) =
  let name = closerName(e.acquireCloser, e.acquireKind)
  if not made.containsOrIncl(name): decls.add closingFn(e)
  e.acquireCloser = Expr(span: e.acquireCloser.span, kind: exkQualified,
                         id: newNodeId(), qualName: name, isFnRef: true)

proc closerMade(e: Expr): bool =
  ## Has this acquire been given its made fn already?
  e.acquireCloser.modulePath.len == 0 and
    e.acquireCloser.qualName.endsWith("_closes_" & e.acquireKind)

proc makeClosers(m: var Module, held: HashSet[string]) =
  ## The closing fns `m`'s acquires need.
  var made: HashSet[string]
  var decls: seq[Decl]
  for body in m.bodies:
    for n in body.nodes:
      if n.kind == exkAcquire and n.acquireKind in held and not n.closerMade:
        makeCloser(n, made, decls)
  if decls.len > 0:
    m.decls.add decls
    declsChanged()

proc makeResourceCells*(prog: var seq[LoadedModule]) =
  ## Every kind's table, and every closing fn as the table calls it.
  var held: HashSet[string]
  for lm in prog.mitems:
    for d in lm.m.decls(dkSlab):
      if d.slabKind != "": held.incl d.slabKind
  for lm in prog.mitems: makeTables(lm.m, held)
  for lm in prog.mitems: makeClosers(lm.m, held)
