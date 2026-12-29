# compiler/codegen/nim/nim_decl.nim
#
# Declaration codegen for the Nim backend: genDecl's dispatch, one arm per
# DeclKind, and nothing else. Each arm delegates to a module beside it —
# nim_fns, nim_types, nim_actors, nim_registry, nim_hardware, nim_resources,
# nim_externs. Those reach back into the dispatch (a record's member fns, a
# mixin's members) through nim_ctx's genDecl hook, installed at the bottom of
# this file. Fn bodies go down into genExpr (nim_expr.nim), never back up.

import ../../[ast, codegen_common, concurrency]
import ./nim_ctx, ./nim_expr
import ./nim_actors, ./nim_externs, ./nim_fns, ./nim_hardware, ./nim_registry, ./nim_resources, ./nim_types
export nim_ctx, nim_expr, nim_fns, nim_types, nim_actors, nim_registry, nim_hardware, nim_resources, nim_externs

proc nimDeclDispatch(ctx: var CodegenCtx, d: Decl): string =
  ## One top-level declaration. Every DeclKind is named, so a new one fails
  ## to compile here until it is decided (CLAUDE.md).
  if d == nil: return ""
  if d.kind in {dkType, dkObject, dkInterface, dkActor, dkRegister} and d.origin != NoModule:
    return ""  # defined in its own module; the Nim import brings it in
  case d.kind
  of dkFn:
    # A fn that can pause keeps its ordinary form for native callers and
    # gains a frame form for frames (stackless, #216).
    ctx.genFnDecl(d) & (if d.isFrameDecl: "\n" & ctx.genFrameDecl(d) else: "")
  of dkType: (if d.hoistedTo != "": "" else: ctx.genTypeDecl(d))
  of dkObject: ctx.genObjectDecl(d)
  of dkActor: ctx.genActor(d)
  of dkTask: ctx.genTaskDecl(d)
  of dkExpr: ctx.genExpr(d.expr)
  # explicit static block: the backend evaluates the initializer at compile
  # time (pure computation — the checker already enforced purity)
  of dkConst:
    # Exported like a fn, so an importer can name it (R11, A33).
    "const " & d.name & (if isExportedDecl(ctx.module, d): "*" else: "") &
      " = static:\n  " & ctx.genExpr(d.constVal)
  of dkRegister: genRegister(d)
  of dkBuffer: genBuffer(d)
  of dkBind: genBind(d)
  of dkDevice, dkSystem, dkFulfils: ""   # the system layer is checked, never emitted
  of dkRegistry: ctx.genRegistry(d)
  of dkPool: genPoolDecl(d)
  of dkSlab: genSlabDecl(d)
  of dkArena: ctx.genArenaDecl(d)
  of dkStaticAssert: "static: assert(" & ctx.genExpr(d.assertExpr) & ")"
  of dkErrors: ctx.genErrHandler(d)
  of dkResources: genResourceHandles(d)
  of dkMixin, dkExtern, dkPending: ctx.genMixinBlock(d)
  of dkFnSig: genFnSigType(d)
  of dkInterface: ctx.genInterfaceType(d)
  of dkImport: ""     # emitNim adds the Nim import line
  of dkGroup: ""      # a compile-time bound (spec §5.5), resolved away
  of dkSatisfies: ""  # folded into the object's own list before checking
  of dkWhen: ""       # resolved away by modules.resolveWhenBlocks
  of dkPublic: ""     # a list of names, not a declaration
  of dkSelect: ""     # an actor's arms are emitted with the actor

nimDeclGen = nimDeclDispatch
