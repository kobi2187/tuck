# compiler/codegen/c/c_bodies.nim
#
# What every C fn's body starts from and ends in: a plain fn's (c_fns) and a
# stage's (c_stages).
import std/[sets, strutils, tables]
import ../../[ast, codegen_common]
import ./c_ctx, ./c_types

proc startBody*(ctx: var CCodegenCtx, j: Job) =
  ## A clean slate for one body.
  ctx.enter(j.fn.home)
  ctx.subst = j.subst
  ctx.providers = j.providers
  ctx.buf = ""
  ctx.indent = 1
  ctx.scopes = @[Scope()]
  ctx.forgetAll()
  ctx.refs.clear()
  ctx.matchNarrowed.clear()
  ctx.currentParams = @[]
  ctx.owner = j.fn.owner
  ctx.frameRet = ""
  ctx.frameJumps.clear()
  ctx.retType = nil
  ctx.retAbsent = false

proc setReturn*(ctx: var CCodegenCtx, t: Type) =
  let c = ctx.canon(t)
  ctx.retType = if c.isVoid: nil else: c
  ctx.retAbsent = absentCapable(t)

proc writeBody*(ctx: var CCodegenCtx, signature: string) =
  ctx.prog.bodies.add "static " & signature & " {\n" & ctx.buf & "}\n\n"
