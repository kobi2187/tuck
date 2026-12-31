# compiler/target_rules.nim — what the target cannot do, judged after checking
# (`tuck ch --board:NAME`, `--target:linux-kmod`), at the line that asks for it.
# Without this the host compiler said it, or a linker, about generated code.
#
#   TK-TG01  a runtime fn, a ping or a timer that needs what the
#            target lacks (`run_target.RuntimeNeeds`)
#   TK-KN01  floating point: the kernel does not save FPU state on entry,
#            so the module is compiled without SSE or x87 at all
#   TK-KN02  `buffer` or a `register` at a fixed address: physical addresses
#            mean nothing in a kernel's virtual address space (ioremap /
#            MmMapIoSpace, the DMA API)
#   TK-KN03  `bind`: a kernel driver's interrupt is requested from the
#            kernel (request_irq, IoConnectInterruptEx), not a vector table
#
# The program's own modules are judged whole. The standard library is not: a
# build takes only the fns a program reaches, so a library fn is judged where
# the program calls it, by what it leads to.
import std/[strutils, sequtils, os, tables, sets]
import ast, ast_ops, ast_query, resolution, diagnostics, typecheck_util, semantics, run_target
from extern_bufs import isGuarded
from frames import callOf, isActorWait
from modules import inLibrary
from name_prefix import writtenSpelling

type
  Judge = object
    res: Resolution
    file: string                       ## the module judged now
    m: Module
    needs: Table[NodeId, string]       ## a library fn -> the runtime fn it leads to

proc refuse(code: DiagCode, msg: string, sp: Span) =
  var err = newException(SemanticError, withCode(code, msg))
  err.line = sp.line
  err.col = sp.col
  raise err

proc reached(j: Judge, n: Expr): Decl =
  ## The fn a node calls, or names as a value.
  let c = callOf(j.res, n)
  if c != nil: calleeDecl(j.res, j.m, c) else: j.res.declFor(n)

const Guarded = "a guarded buffer"
  ## What `leadsTo` names for a C fn taking a `BufRead` or a `BufWrite`
  ## (extern_bufs): its pages are mapped around it, which a board and a kernel
  ## cannot do, and no weaker form of the guarantee is given.

proc leadsTo(j: var Judge, d: Decl): string =
  ## The runtime fn the target lacks that running `d` would reach, or "".
  if d == nil or d.kind != dkFn: return ""
  if d.isGuarded: return (if target.lacks(fcPages): Guarded else: "")
  let rt = d.runtimeName
  if rt != "": return (if rt.isMissing: rt else: "")
  if d.fnBody == nil or not d.id.isSet: return ""
  if d.id in j.needs: return j.needs[d.id]
  j.needs[d.id] = ""                   # a fn that calls itself adds nothing
  for n in d.fnBody.nodes:
    result = j.leadsTo(j.reached(n))
    if result != "": break
  j.needs[d.id] = result

proc lacking(what: string, need: Facility, sp: Span) =
  refuse(dcTgLacks, what & " needs " & $need & ", which a program " &
         target.name & " does not have", sp)

proc judgeNode(j: var Judge, n: Expr) =
  let callee = j.reached(n)
  let rt = if callee != nil: j.leadsTo(callee) else: ""
  if rt == Guarded:
    lacking("'" & callee.name.writtenSpelling & "' " & (if callee.isGuarded: "takes" else: "leads to") &
            " " & Guarded & ", which", fcPages, n.span)
  elif rt != "":
    let name = callee.name.writtenSpelling
    lacking("'" & name & "'" & (if name == rt: "" else: " calls '" & rt & "', which"), RuntimeNeeds[rt], n.span)
  if isActorWait(n) and n.fieldName != "waitUntil" and target.lacks(fcClock):
    lacking("a ping (`.alive`, `.pingUs`)", fcClock, n.span)
  if n.kind == exkSelect:
    for arm in n.selArms:
      let need = if arm.source == "read": fcNetwork else: fcClock
      if target.lacks(need): lacking("`on select` on `" & arm.source & "`", need, n.span)

proc isFloat(t: Type): bool =
  t != nil and typeName(t).split({'[', ']', ',', ' ', '?', '!', '{', '}', ':'}).anyIt(
    it in ["f32", "f64"])

proc checkFloats(j: Judge, d: Decl) =
  if not target.lacks(fcFloats): return
  for body in d.ownExprs:
    if body == nil: continue
    for n in body.nodes:
      if (n.kind == exkLit and n.litKind == lkFloat) or isFloat(j.res.typeFor(n)):
        refuse(dcKnFloat, "floating point " & target.name & " (" & j.file &
          "): the kernel does not save FPU state, so the module is built " &
          "without it. Fix: integers, or fixed point (a scaled int)", n.span)
  for t in d.ownTypes:
    if isFloat(t):
      refuse(dcKnFloat, "a floating-point type " & target.name & " (" & j.file &
        "): `" & typeName(t) & "`. Fix: integers, or fixed point", d.span)

proc checkAddress(j: Judge, d: Decl, what, why, fix: string) =
  if target.lacks(fcFixedAddresses):
    refuse(dcKnAddress, "`" & what & "` " & target.name & " (" & j.file & "): " & why &
           " Fix: " & fix, d.span)

proc judgeDecl(j: var Judge, d: Decl) =
  ## A declaration that is itself more than the target offers.
  case d.kind
  of dkBuffer:
    j.checkAddress(d, "buffer", "its address is physical, and a kernel runs in virtual memory.",
      "allocate DMA memory through the kernel (dma_alloc_coherent, " &
      "AllocateCommonBuffer) behind an extern")
  of dkRegister:
    if d.regAddress != "":
      j.checkAddress(d, "register " & d.name & " at " & d.regAddress, "a physical address.",
        "map the device first (ioremap, MmMapIoSpace) and reach it behind an extern")
  of dkBind:
    if target.lacks(fcVectorTable):
      refuse(dcKnBind, "`bind " & d.bindLine & "` " & target.name & " (" & j.file &
        "): a kernel driver has no vector table. Fix: " &
        "request the interrupt from the kernel (request_irq, " &
        "IoConnectInterruptEx) behind an extern", d.span)
  of dkType, dkObject, dkRegistry, dkPool, dkSlab, dkArena, dkFn, dkMixin, dkExtern,
     dkPending, dkActor, dkTask, dkExpr, dkConst, dkDevice, dkSystem, dkFulfils,
     dkStaticAssert, dkErrors, dkResources, dkImport, dkSelect, dkFnSig, dkSatisfies, dkInterface,
     dkGroup, dkPublic, dkWhen: discard

proc checkTarget*(res: Resolution, mods: seq[tuple[path: string, m: Module]]) =
  ## Raises the first refusal; returns when the program fits the target.
  if target.kind == tgComputer: return
  var j = Judge(res: res)
  for (path, m) in mods:
    if path.inLibrary: continue
    j.file = path.extractFilename
    j.m = m
    for d in m.allDecls:
      if d == nil: continue
      j.judgeDecl(d)
      j.checkFloats(d)
      for body in d.ownExprs:
        if body == nil: continue
        for n in body.nodes: j.judgeNode(n)
