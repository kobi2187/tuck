# compiler/codegen/d/d_decl.nim
#
# Declaration codegen for the D backend: genDDecl's dispatch, one arm per
# DeclKind, and nothing else. Each arm delegates to a module beside it —
# d_fns, d_types, d_actors, d_registry, d_hardware, d_resources, d_externs.
# No declaration emits another declaration through the dispatch here, so
# unlike the Nim and Odin backends this one needs no genDDecl hook.

import std/[strutils]
import ../../[ast, concurrency, codegen_common]
import ./d_ctx, ./d_expr
import ./d_actors, ./d_externs, ./d_fns, ./d_hardware, ./d_registry, ./d_resources, ./d_types
export d_ctx, d_expr, d_fns, d_types, d_actors, d_registry, d_hardware, d_resources, d_externs

proc genDDecl*(ctx: var DCodegenCtx, d: Decl): string =
  ## The D backend's declaration dispatch: one arm per DeclKind, no `else`, so
  ## a new kind fails to compile here until this backend handles it. Imported
  ## type decls print nothing — their own module emits them.
  if d == nil: return ""
  # Imported type decls are injected for checking only; the origin module
  # emits them (mirrors the Nim and Odin backends).
  if d.kind in {dkType, dkObject, dkInterface, dkActor, dkRegister} and d.origin != NoModule:
    return ""
  case d.kind
  of dkType: (if d.hoistedTo != "": "" else: ctx.genDTypeDecl(d))
  of dkObject: ctx.genDObjectDecl(d)
  of dkRegistry: ctx.genDRegistry(d)
  of dkPool:
    # spec 7.2: one module-level instance of a fixed-count pool.
    # `Pool.acquire` reaches the runtime's generic proc — see the
    # RtByPointer list, which routes it as rt.acquire(&Pool).
    "__gshared rt.ObjectPool!(" & ctx.dType(d.poolElem) & ", " &
      $d.poolCount & ") " & d.name & ";\n"
  of dkSlab:
    # A slab: one module-level instance of the storage its attributes
    # chose, zero but for its written name (for the stale-reference message).
    let elem = ctx.dType(d.slabElem)
    if d.slabKind != "": return genDResourceTable(d, elem)
    let store = case d.slabStorage
                of ssChunked: "rt.SlabChunked!(" & elem & ")"
                of ssFixed: "rt.SlabFixed!(" & elem & ", " & $d.slabCount & ")"
                of ssContiguous: "rt.SlabSeq!(" & elem & ")"
    "__gshared " & store & " " & d.name & " = " & store & "(" &
      escape(slabLabel(d)) & ");\n"
  of dkArena:
    # An arena (slab proposal §9): its budget, and its reset — every slab
    # the checker made for it, then the budget, emptied.
    var reset = "void " & arenaResetProc(d.name) & "()\n{\n"
    for s in slabsOfArena(ctx.module, d):
      reset.add "    rt.tuckSlabReset(" & s.name & ");\n"
    reset.add "    " & d.name & ".used = 0;\n}\n"
    "__gshared rt.ArenaBudget " & d.name & " = rt.ArenaBudget(" &
      $d.arenaSize & ", 0);\n" & reset
  of dkFn:
    if d.isExtern: ""                  # bare extern fn: emitted via the block
    elif d.isPending: ctx.genDPendingStub(d)
    # A fn that can pause keeps its ordinary form and gains a frame form.
    else: ctx.genDFnDecl(d) & (if d.isFrameDecl: "\n" & ctx.genDFrameDecl(d) else: "")
  of dkMixin: ctx.genDMixinBlock(d)
  of dkExtern: ctx.genDExternBlock(d)
  of dkPending: ctx.genDPendingBlock(d)
  of dkActor: ctx.genDActor(d)
  of dkTask: ctx.genDTaskDecl(d)
  of dkExpr: ""   # top-level statements are collected by emitBody
  of dkConst: ctx.genDConst(d)
  of dkRegister: ctx.genDRegister(d)
  of dkBuffer: ctx.genDBuffer(d)
  of dkBind: genDBind(d)
  of dkDevice, dkSystem, dkFulfils: ""   # the system layer is checked, never emitted
  of dkStaticAssert:
    # D checks this at COMPILE time, natively — the identical construct.
    # (The Odin backend collects these into a runtime `assert` in its entry
    # point, because Odin's #assert does not reach here; Nim has
    # `static: assert`. D needs no such workaround.)
    "static assert(" & ctx.genDExpr(d.assertExpr) & ");\n"
  of dkErrors: ctx.genDErrHandler(d)
  of dkResources: genDResourceHandles(d)
  of dkImport, dkPublic: ""
  of dkSelect: dUnsupported("top-level on select (arrives with the Fiber runtime)")
  of dkFnSig: ctx.genDFnSig(d)
  of dkSatisfies: ""  # folded into the object's own list before checking
  of dkInterface: ctx.genDInterface(d)
  of dkGroup: ""  # a compile-time bound only (spec §5.5) — fully resolved
                  # and discarded before codegen ever runs, nothing to emit
  of dkWhen: ""   # resolved away by modules.resolveWhenBlocks before codegen
