# compiler/codegen/odin/odin_decl.nim
#
# Declaration codegen for the Odin backend: genOdinDecl's dispatch, one arm
# per DeclKind, and nothing else. Each arm delegates to a module beside it —
# odin_fns, odin_types, odin_actors, odin_registry, odin_hardware,
# odin_resources, odin_externs. Those reach back into the dispatch through
# odin_ctx's genOdinDecl hook, installed at the bottom of this file.

import std/[strutils]
import ../../[ast, ast_query, concurrency]
import ./odin_ctx, ./odin_expr
import ./odin_actors, ./odin_externs, ./odin_fns, ./odin_hardware, ./odin_registry, ./odin_resources, ./odin_types
export odin_ctx, odin_expr, odin_fns, odin_types, odin_actors, odin_registry, odin_hardware, odin_resources, odin_externs

proc odinDeclDispatch(ctx: var OdinCodegenCtx, d: Decl): string =
  ## One top-level declaration. Every DeclKind is named, so a new one fails
  ## to compile here until it is decided (CLAUDE.md).
  if d == nil: return ""
  if d.kind in {dkType, dkObject, dkInterface, dkActor, dkRegister} and d.origin != NoModule:
    return ""  # defined in its own module; that module's Odin file has it
  let ind = "  ".repeat(ctx.indent)
  case d.kind
  of dkFn:
    # A fn that can pause keeps its ordinary form and gains a frame form.
    ctx.genOdinFnDecl(d) & (if d.isFrameDecl: "\n" & ctx.genOdinFrameDecl(d) else: "")
  of dkType: (if d.hoistedTo != "": "" else: ctx.genOdinTypeDecl(d))
  of dkObject: ctx.genObjectDecl(d, ind)
  of dkActor: ctx.genActor(d)
  of dkTask: ctx.genTaskDecl(d, ind)
  of dkConst: ctx.genOdinConst(d, ind)
  of dkExpr: ctx.genOdinExpr(d.expr)
  of dkRegister: ctx.genRegister(d, ind)
  of dkBuffer: ctx.genOdinBuffer(d, ind)
  of dkBind: genOdinBind(d)
  of dkDevice, dkSystem, dkFulfils: ""   # the system layer is checked, never emitted
  of dkRegistry: ctx.genRegistry(d)
  of dkStaticAssert: ctx.collectStaticAssert(d)
  of dkErrors: ctx.genErrHandler(d, ind)
  of dkResources: genOdinResourceHandles(d, ind)
  of dkMixin, dkExtern, dkPending: ctx.genMixinBlock(d)
  of dkPool: ctx.genOdinPool(d, ind)
  of dkSlab: ctx.genOdinSlab(d, ind)
  of dkArena: ctx.genOdinArena(d, ind)
  of dkFnSig: ctx.genOdinFnSig(d, ind)
  of dkInterface: ctx.genOdinInterface(d, ind)
  of dkImport: ""     # same project, same namespace: no import line
  of dkGroup: ""      # a compile-time bound (spec §5.5), resolved away
  of dkSatisfies: ""  # folded into the object's own list before checking
  of dkWhen: ""       # resolved away by modules.resolveWhenBlocks
  of dkPublic: ""     # a list of names, not a declaration
  of dkSelect: ""     # an actor's arms are emitted with the actor

odinDeclGen = odinDeclDispatch
