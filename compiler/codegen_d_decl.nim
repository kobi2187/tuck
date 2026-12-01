# compiler/codegen_d_decl.nim
#
# Declaration codegen for the D backend: genDDecl's dispatch (one arm per
# DeclKind) and everything it calls -- fn/object/actor/registry/register/
# mixin/err-handler. Calls INTO codegen_d.nim's genDExpr for
# fn bodies (one-way: genDExpr never calls back into anything here).
import ast, strutils, sets, tables, sequtils
import concurrency, codegen_d_stages   # stackless frames (#216)
import resolution
import ast_query
import codegen_common
import name_prefix
import codegen_d_ctx
from mangle import mangleName, nkFn
from board_build import bufferSymbol
import ./codegen_d
from ownership_elab import owning

proc dVisibility*(ctx: DCodegenCtx, d: Decl): string =
  ## The `public:` block reaching the emitted artifact (spec 2.3c). D defaults
  ## to public at module scope, so a name the module does not export is marked
  ## `private` — invisible outside the emitted D module, not merely to the
  ## Tuck checker. "" for an exported name, and for every module with no
  ## public block, which exports everything.
  if isExportedDecl(ctx.module, d): "" else: "private "

proc dCallConv*(ctx: var DCodegenCtx, d: Decl): string =
  ## `extern (C)` when this fn is used as a C CALLBACK — a D function
  ## pointer and a C one are different types, so a plain fn's address cannot
  ## be handed to C.
  ##
  ## Matched by SHAPE against the C callback signatures the module declares,
  ## which is what the Odin backend does for the same reason.
  ## ponytail: shape match, not reference tracking. A same-shape fn that
  ## never crosses the boundary gets extern(C) harmlessly; tighten if that
  ## ever matters.
  for mem in ctx.module.externMembers():
    if mem.kind != dkFnSig or not mem.sigIsCCallback or
       mem.sigParams.len != d.fnParams.len: continue
    var same = true
    for i, sp in mem.sigParams:
      if ctx.dType(sp.typ) != ctx.dType(d.fnParams[i].typ): same = false
    if same: return "extern (C) "
  ""

proc dTrailingReturn*(body: Expr, retStr: string, indent: int): string =
  ## D rejects a value-returning function that can fall off the end, so a
  ## body the checker left open (a `...` pending hole, or a tail the checker
  ## already proved exhaustive by other means) gets a zero-value return.
  ## `typeof(return)` names the type without repeating it, so this works for
  ## a carrier, a record or a scalar alike. Odin needs the same thing and
  ## spells it `return {}` (codegen_odin ensureTrailingReturn).
  if retStr == "void": return ""
  if body != nil and body.kind == exkBlock and body.stmts.len > 0 and
     body.stmts[^1].kind in {exkReturn, exkRaise}: return ""
  "    ".repeat(indent) & "return typeof(return).init;\n"

proc dBitConsts*(bf: BitFieldInfo): string =
  ## The shift, and for a range the width and mask. D's `enum` is a real
  ## compile-time constant, so these fold away entirely.
  result = "enum " & bf.prefix & "_SHIFT = " & bf.loBit & ";\n"
  if bf.isRange:
    result.add("enum " & bf.prefix & "_WIDTH = " & bf.hiBit & " - " &
               bf.loBit & " + 1;\n")
    # Full word shifted right, so a 32-bit field does not shift by 32.
    result.add("enum uint " & bf.prefix & "_MASK = 0xffffffffu >> (32 - " &
               bf.prefix & "_WIDTH);\n")

proc dBitGetter*(bf: BitFieldInfo, regName: string): string =
  ## A range reads as a masked uint; a single bit reads as a bool. Every access
  ## to the register is volatile (core.volatile).
  let load = "volatileLoad(" & regName & ")"
  let body = if bf.isRange:
               "return (" & load & " >> " & bf.prefix & "_SHIFT) & " &
                 bf.prefix & "_MASK;"
             else:
               "return (" & load & " & (1u << " & bf.prefix &
                 "_SHIFT)) != 0;"
  let retT = if bf.isRange: "uint" else: "bool"
  retT & " " & bf.prefix & "_get() {\n    " & body & "\n}\n"

proc dBitSetter*(bf: BitFieldInfo, regName: string): string =
  ## A range clears its mask before OR-ing the shifted value in; a single bit
  ## sets or clears one mask.
  let load = "volatileLoad(" & regName & ")"
  let store = "volatileStore(" & regName & ", "
  if bf.isRange:
    return "void " & bf.prefix & "_set(uint value) {\n" &
           "    uint shifted = (value & " & bf.prefix & "_MASK) << " &
             bf.prefix & "_SHIFT;\n" &
           "    " & store & "(" & load & " & ~(" & bf.prefix &
             "_MASK << " & bf.prefix & "_SHIFT)) | shifted);\n}\n"
  "void " & bf.prefix & "_set(bool value) {\n" &
    "    if (value) " & store & load & " | (1u << " & bf.prefix & "_SHIFT));\n" &
    "    else " & store & load & " & ~(1u << " & bf.prefix & "_SHIFT));\n}\n"

proc implVarDecls(ctx: var DCodegenCtx, d: Decl, sats: seq[Decl]): string =
  ## Satisfiers whose members live in a module this one cannot import: one
  ## function reference per contract member, filled in at start-up (tuckRegister)
  ## and called through by this module's dispatch.
  for v in implVars(ctx.res, ctx.module, d, sats):
    let selfT = ctx.importedTypeQualifierD(v.sat.name)
    var params: seq[string]
    for i, p in v.mem.fnParams:
      let ty = if isSelfType(p.typ): (if i == 0 and v.selfByRef: "ref " else: "") & selfT
               else: ctx.dType(p.typ)
      params.add(ty & " " & p.name)
    let ret = if v.mem.fnReturnType == nil: "void"
              elif isSelfType(v.mem.fnReturnType): selfT
              else: ctx.dType(v.mem.fnReturnType)
    result.add("__gshared " & ret & " function(" & params.join(", ") & ") " &
               v.name & ";\n")

proc genDInterface*(ctx: var DCodegenCtx, d: Decl): string =
  ## An interface is a COPYING TAGGED VARIANT over every type that satisfies
  ## it (spec 5.3) — not a vtable, not a pointer to a base. This is not OOP:
  ## the concrete value is copied in, tag and all, so it owns its data and
  ## there is no lifetime question.
  ##
  ## The satisfier set is closed and resolved WHOLE-PROGRAM, which is why
  ## satisfiersOf takes realModules: a type in another module can satisfy an
  ## interface it never heard of (retroactive `satisfies`).
  ##
  ## Shape follows the ODIN backend's — a struct with the tag and one field
  ## per satisfier — because D, like Odin, has no case-object. Verified
  ## against both reference backends before writing this: a wrap copies, a
  ## later wrap sees the newer value, and dispatch picks the arm for the
  ## stored tag (scratchpad/iface-playground/FINDINGS.md).
  let sats = ctx.satisfiersOfD(d.name)
  if sats.len == 0:
    return "// interface " & d.name & ": no satisfying types\n"
  var tags: seq[string]
  for st in sats: tags.add(d.name & "_is_" & st.name)
  result = "enum " & d.name & "Tag { " & tags.join(", ") & " }\n\n"
  result.add("struct " & d.name & " {\n")
  result.add("    " & d.name & "Tag tag;\n")
  for st in sats:
    result.add("    " & ctx.importedTypeQualifierD(st.name) & " " & st.name &
               "Val;\n")
  result.add("}\n")
  result.add(ctx.implVarDecls(d, sats))

proc genDErrHandler*(ctx: var DCodegenCtx, d: Decl): string =
  ## The `errors [policy: ...]` block's `on unhandled({code, site})` handler
  ## (spec 4.9) — an ordinary function the drop sites call.
  ##
  ## Most of this feature is STATIC: `strict` is a compile error listing
  ## every unhandled site, so a strict program reaches codegen with no drop
  ## sites at all, and the SHORTCUTS report is the checker's. What is left
  ## here is the handler itself and the call to it.
  let handler = d.errHandler
  if handler == nil: return ""   # strict: no handler, and no drop sites
  # The application's only (ruling 2026-11-22); a module constructor
  # registers it so a partial library's sites (`rt.tuckRouteUnhandled`) reach it.
  if not isPolicyEntry(ctx.res, ctx.module): return ""
  ctx.definedVars.incl("code")
  ctx.definedVars.incl("site")
  ctx.indent = 1
  var body = ctx.genDStmtOrBlock(handler.fnBody).strip()
  ctx.indent = 0
  ctx.definedVars.clear()
  # rt logger FIRST, then the user's body — the same order Nim and Odin use
  # (codegen_decl.genErrHandler, codegen_odin_decl.genErrHandler). D used to
  # emit the logger only when the body was empty, so a D program with a
  # handler of its own reported nothing: an error the other two backends
  # printed was invisible here.
  if body == "" or body == ";":
    body = "rt.tuckReportUnhandled(code, site);"
  else:
    body = "rt.tuckReportUnhandled(code, site);\n    " & body
  # One shared name: the handler is emitted here but CALLED from every drop
  # site (genDDroppedResult), and the two must agree.
  "void " & UnhandledHandlerName & "(ushort code, string site) {\n    " &
    body & "\n}\n" &
    "shared static this() { rt.tuckUnhandledHook = &" & UnhandledHandlerName &
    "; }\n"

proc dRegistryEventStruct*(ctx: var DCodegenCtx, d: Decl): string =
  ## The event enum and the flat struct carrying every variant's fields,
  ## deduped by name.
  var variants: seq[string]
  var fields: seq[string]
  var seen = initHashSet[string]()
  for v in d.variants:
    variants.add(v.name)
    for f in v.fields:
      if f.name in seen: continue
      seen.incl(f.name)
      fields.add("    " & ctx.dType(f.typ) & " " & f.name & ";")
  let fieldsBody = if fields.len > 0: fields.join("\n") & "\n" else: ""
  "enum " & d.name & "Kind { " & variants.join(", ") & " }\n\n" &
    "struct " & d.name & " {\n    " & d.name & "Kind " & TagField & ";\n" &
    fieldsBody & "}\n"

proc dRegistryHandlerCalls*(ctx: DCodegenCtx, d: Decl,
                           v: VariantDef): string =
  ## Every declared handler for this event, called with the event's fields.
  ## The checker requires at least one — an event nothing listens to is a
  ## signal that silently goes nowhere (spec Part 10).
  var calls: seq[string]
  for decl in registryHandlers(ctx.module, d, v):
    var argNames: seq[string]
    for f in v.fields: argNames.add(f.name)
    calls.add("    " & handlerProcName(decl) & "(" &
              argNames.join(", ") & ");")
  if hasForeignHandlers(ctx.res, ctx.module, d, v):
    var argNames: seq[string]
    for f in v.fields: argNames.add(f.name)
    calls.add("    foreach (h; " & handlerListName(d.name, v.name) & ") h(" &
              argNames.join(", ") & ");")
  if calls.len > 0: calls.join("\n") & "\n" else: ""

proc dActorFieldLines*(ctx: var DCodegenCtx, d: Decl): seq[string] =
  ## The actor state struct's field declarations, one D line each, in source
  ## order. Field types go through `dFieldType` so inline records and sums hoist
  ## under a name derived from the actor.
  for f in d.actorFields:
    result.add("    " & ctx.dFieldType(d.name, f) & " " & f.name & ";")

proc genDMsgEnvelope*(ctx: var DCodegenCtx, d: Decl,
                     handlers: seq[ActorMsgHandler],
                     variants: seq[string]): string =
  ## The message enum and the envelope struct. Handler params ride in the
  ## envelope, deduped by name.
  var msgFields: seq[string]
  var seen = initHashSet[string]()
  for h in handlers:
    for p in h.params:
      if p.name in seen: continue
      seen.incl(p.name)
      msgFields.add("    " & ctx.dType(p.typ) & " " & p.name & ";")
  "enum " & d.name & "MsgKind { " & variants.join(", ") & " }\n\n" &
    "struct " & d.name & "Msg {\n" &
    "    " & d.name & "MsgKind " & TagField & ";\n" &
    (if msgFields.len > 0: msgFields.join("\n") & "\n" else: "") & "}\n\n"

proc genDDrain*(d: Decl): string =
  ## The actor's coroutine body, as a DrainProc: drain what is waiting and
  ## report whether any work happened. The runtime parks the coroutine when
  ## it returns false and tuckNotifySend wakes it after a send.
  ##
  ## Shape differs from the Odin backend deliberately: there the drain loops
  ## forever and yields itself, here the runtime owns the loop, so this
  ## returns a bool. Same behaviour, one less place to get the yield wrong.
  let singleton = actorSingletonName(d.name)
  # `[urgent]` (spec §9.1): the urgent mailbox first, and again after EACH
  # ordinary message — the Nim backend's genActorDrain.
  proc takeUrgent(at: string): string =
    if not actorHasUrgent(d): return ""
    at & "foreach (ref u; " & singleton & "." & UrgentMailbox & ") {\n" &
      at & "    handleMsg_" & d.name & "(" & singleton & ", u);\n" &
      at & "    rt.tuckCheckWaiters();\n" &
      at & "    did = true;\n" & at & "}\n"
  "__gshared void* " & actorSlotName(d.name) & ";\n\n" &
    "bool drain_" & d.name & "() {\n" &
    "    bool did = false;\n" & takeUrgent("    ") &
    # The mailbox swaps its two buffers once and then hands each message over
    # in place, so this loop holds no lock and copies nothing — the same
    # shape genActorDrain emits for Nim.
    "    foreach (ref msg; " & singleton & ".mailbox) {\n" &
    "        handleMsg_" & d.name & "(" & singleton & ", msg);\n" &
    # After EACH message: a registered predicate is about the exact moment a
    # condition becomes true, and one that went true and false again inside a
    # batch would be missed by a once-per-pass check.
    "        rt.tuckCheckWaiters();\n" &
    "        did = true;\n" & takeUrgent("        ") &
    "    }\n    return did;\n}\n\n"

proc dExternTodo*(mem: Decl): string =
  ## Why this extern cannot emit a binding yet, or "" when it can. A TODO
  ## comment is visible in the output, and the D compiler names the missing
  ## symbol only if a call site actually references it — loud where it
  ## matters, without blocking every program that merely imports the module.
  ##
  ## THREE KINDS OF EXTERN, and they are not interchangeable:
  ##   1. runtime  — no header, no impl: implemented by tuck_rt (forwarder)
  ##   2. C FFI    — `header:` names a real C header: a native binding
  ##   3. shim     — `impl: <backend> "module"`: a BACKEND-LANGUAGE module
  ## Only the third is still unhandled here, and only when it names no `d`
  ## module — there is nothing for this backend to point at.
  if mem.externImpl.len > 0:
    var hasD = false
    for (backend, _) in mem.externImpl:
      if backend == "d": hasD = true
    if not hasD:
      return "// D backend TODO: extern " & mem.name &
             " needs an `impl: d \"...\"` module\n"
  ""

proc metalCBinding(ctx: var DCodegenCtx, mem: Decl, cName, retStr: string): string =
  ## On a board (32-bit ARM) a C `long` is 32 bits and D's `long` 64, which
  ## Tuck's `int` maps to: passing one straight through shifts every argument
  ## after it (examples/25-pools' dmaFill read its count from the wrong
  ## register). So the C symbol is declared with C's own width under a
  ## private name, and a wrapper with the Tuck signature converts. Nim's and
  ## Odin's `int` are pointer-sized, so they need nothing.
  var cParams, params, args: seq[string]
  for prm in mem.fnParams:
    let t = ctx.dType(prm.typ)
    params.add t & " " & prm.name
    if t == "long":
      cParams.add "int " & prm.name
      args.add "cast(int) " & prm.name
    else:
      cParams.add t & " " & prm.name
      args.add prm.name
  let cRet = if retStr == "long": "int" else: retStr
  let inner = "tuckCˑ" & mem.name
  let call = inner & "(" & args.join(", ") & ")"
  "extern (C) pragma(mangle, \"" & cName & "\") " & cRet & " " & inner & "(" &
    cParams.join(", ") & ");\n" &
    retStr & " " & mem.name & "(" & params.join(", ") & ") { " &
    (if retStr == "void": call & "; }" else: "return " & call & "; }") & "\n"

proc genDCBinding*(ctx: var DCodegenCtx, mem: Decl): string =
  ## A real C symbol (spec: `extern [c, header: "zlib.h"]`). D declares the
  ## prototype with the C calling convention and the linker resolves it —
  ## the identical construct to Nim's {.importc, header.} and Odin's
  ## `foreign` block, and simpler than either: D needs no header include,
  ## because the declaration IS the binding.
  ##
  ## `[emit: "c_fn"]` names the C symbol when it differs from the Tuck name;
  ## `pragma(mangle)` is what keeps the D-side name while linking against
  ## the C one.
  var params: seq[string]
  for prm in mem.fnParams:
    params.add(ctx.dType(prm.typ) & " " & prm.name)
  let retStr = ctx.dType(mem.fnReturnType)
  # The library this symbol lives in, collected for a top-level pragma(lib).
  # A vendored `.c` is compiled to an object by the driver (as the Nim
  # backend takes it via {.compile.}), so link the object.
  if mem.externLib != "":
    ctx.cLibs.incl(if mem.externLib.endsWith(".c"):
                     mem.externLib[0 ..< mem.externLib.len - 2] & ".o"
                   else: mem.externLib)
  let cName = if mem.externEmit != "": mem.externEmit else: mem.name
  let mangle = if cName != mem.name:
                 " pragma(mangle, \"" & cName & "\")"
               else: ""
  if metalBuild and ("long" in params.mapIt(it.split(" ")[0]) or retStr == "long"):
    return ctx.metalCBinding(mem, cName, retStr)
  "extern (C)" & mangle & " " & retStr & " " & mem.name & "(" &
    params.join(", ") & ");\n"

proc externShapeArg*(ctx: var DCodegenCtx, ret: Type, retStr: string): string =
  ## A record-returning extern hands the runtime the shape to FILL, as a
  ## template argument: the struct was hoisted by this module, so the
  ## runtime cannot name it (see tuck_rt.d's tuckRec). "" when the return
  ## carries no record and the runtime's own type suffices.
  if ret != nil and ret.kind == tkRecord:
    return "!(" & retStr & ")"
  let payload = bangInner(ret)
  if payload != nil and payload.kind == tkRecord:
    return "!(rt.TuckResult!(" & ctx.dType(payload) & "))"
  ""

proc genDImplFwd*(ctx: var DCodegenCtx, mem: Decl, module: string): string =
  ## `impl: d "..."` — the bodies live in a named D module rather than the
  ## runtime. Mirrors genImplForwarders (codegen_odin.nim): a local
  ## forwarder into the aliased module, so call sites read exactly like
  ## Nim's/Odin's own bare-name reach. `tuck.nim`'s D build step adds the
  ## module's directory as an extra dmd `-I`, since a D `import` is a bare
  ## module name, not a path — there is nothing to rebase or copy here.
  let alias = dImplAlias(module)
  ctx.implMods[alias] = module
  let retStr = ctx.dType(mem.fnReturnType)
  var args: seq[string]
  for p in mem.fnParams: args.add(p.name)
  let call = alias & "." & mem.name & "(" & args.join(", ") & ")"
  let body = if retStr == "void": call else: "return " & call
  retStr & " " & mem.name & "(" & ctx.genDParams(mem.fnParams) & ") {\n" &
    "    " & body & ";\n" & "}\n"

proc genDCType*(ctx: var DCodegenCtx, mem: Decl): string =
  ## A C type declared inside an `extern [c, header: ...]` block.
  ##
  ## A FIELDLESS one is an opaque handle — `typedef struct Foo Foo;` with no
  ## definition — so its size is unknown and it can only be held as a
  ## pointer. D spells that as an incomplete struct plus an alias to a
  ## pointer at it, the same shape Nim's {.incompleteStruct.} + `ptr` gives.
  ##
  ## A struct WITH fields is declared field-for-field with the C calling
  ## convention, so it passes by value with the C ABI.
  if mem.typeBody == nil: return ""
  # A C ENUM: `type Op = {OP_ADD = 10, ...}`. D's enum with explicit values
  # is the identical construct, and extern(C) fixes its underlying type to
  # the C one.
  if mem.typeBody.kind == tkSum:
    var tags: seq[string]
    for v in mem.typeBody.variants:
      tags.add(if v.value != "": v.name & " = " & v.value else: v.name)
    return "extern (C) enum " & mem.name & " { " & tags.join(", ") & " }\n"
  if mem.typeBody.kind != tkRecord: return ""
  if mem.typeBody.fields.len == 0:
    return "struct " & mem.name & "Obj;\n" &
           "alias " & mem.name & " = " & mem.name & "Obj*;\n"
  var res = "extern (C) struct " & mem.name & " {\n"
  for f in mem.typeBody.fields:
    res.add("    " & ctx.dType(f.typ) & " " & f.name & ";\n")
  res.add("}\n")
  res

proc genDPayloadSum*(ctx: var DCodegenCtx, d: Decl, body: Type): string =
  ## A PAYLOAD-carrying sum: a discriminant plus one struct per variant,
  ## overlapped in a union.
  ##
  ## This is D's parallel of NIM's case-object, not of Odin's: Odin has a
  ## native tagged union that carries its own tag and has no `.kind` field
  ## (codegen_odin.nim's `X :: union {...}`), so the three backends do NOT
  ## share a representation here and a fix for one is not a fix for another.
  var res = "enum " & d.name & "Kind { "
  var tags: seq[string]
  for v in body.variants: tags.add(v.name)
  res.add(tags.join(", ") & " }\n\n")
  for v in body.variants:
    if v.fields.len == 0: continue
    res.add("struct " & d.name & "_" & v.name & " {\n")
    for f in v.fields:
      res.add("    " & ctx.dType(f.typ) & " " & f.name & ";\n")
    res.add("}\n\n")
  res.add("struct " & d.name & " {\n")
  res.add("    " & d.name & "Kind kind;\n")
  res.add("    union {\n")
  for v in body.variants:
    if v.fields.len == 0: continue
    res.add("        " & d.name & "_" & v.name & " " &
            sumPayloadField(v.name) & ";\n")
  res.add("    }\n")
  # A struct's DEFAULT opEquals compares a union bitwise, which is right by
  # accident when every variant is plain data and silently WRONG as soon as
  # one is not: two structurally identical trees compared unequal because
  # their `T[]` edges are different pointers. It compiled and gave the wrong
  # answer, which is worse than the Nim backend's refusal to compile the same
  # program at all. Same tag, then the ACTIVE payload only — the inactive
  # union arms hold whatever was last written there.
  # A deep copy or a drop (rule G) walks the LIVE variant only: the inactive
  # arms hold whatever was last written there, which a field walk would
  # follow.
  res.add("    void tuckFree() {\n")
  res.add("        final switch (kind) {\n")
  for v in body.variants:
    let tag = "case " & d.name & "Kind." & v.name & ": "
    if v.fields.len == 0:
      res.add("        " & tag & "break;\n")
    else:
      let f = sumPayloadField(v.name)
      res.add("        " & tag & "rt.tuckDrop(" & f & "); break;\n")
  res.add("        }\n    }\n")
  res.add("    " & d.name & " tuckDup() {\n")
  res.add("        " & d.name & " r = this;\n")
  res.add("        final switch (kind) {\n")
  for v in body.variants:
    let tag = "case " & d.name & "Kind." & v.name & ": "
    if v.fields.len == 0:
      res.add("        " & tag & "break;\n")
    else:
      let f = sumPayloadField(v.name)
      res.add("        " & tag & "r." & f & " = rt.tuckCopy(" & f & "); break;\n")
  res.add("        }\n        return r;\n    }\n")
  res.add("    bool opEquals(const " & d.name & " o) const {\n")
  res.add("        if (kind != o.kind) return false;\n")
  res.add("        final switch (kind) {\n")
  for v in body.variants:
    let tag = "case " & d.name & "Kind." & v.name & ": "
    if v.fields.len == 0:
      res.add("        " & tag & "return true;\n")
    else:
      let f = sumPayloadField(v.name)
      res.add("        " & tag & "return " & f & " == o." & f & ";\n")
  res.add("        }\n    }\n}\n")
  res

proc genDValidate*(ctx: var DCodegenCtx, d: Decl): string =
  ## spec 4.7: an invariant-carrying type validates at every PRODUCTION
  ## site. Emitted behind `version(tuckNoInvariants)` — opt-OUT, so the
  ## checks stay on in a release build by default.
  ##
  ## The Nim backend hardcodes `when not defined(release)`, which makes the
  ## checks impossible to keep in the build where a violated invariant means
  ## corrupt data. ROADMAP's 2026-08-25 ruling 5 reverses that; this backend
  ## is written to the ruling rather than inheriting the bug.
  ##
  ## The predicate's bare names are the type's fields; the checker recorded
  ## them (Resolution.ownerFields), so they print as `self.<name>`.
  var checks: seq[string]
  for member in d.typeMembers:
    if member != nil and member.kind == dkExpr:
      let cond = ctx.genDExpr(member.expr)
      # An explicit test + abort, NOT `assert`: dmd's -release strips
      # asserts, which would silently undo the ruling this guard exists to
      # implement (verified — an assert-based version passed in release).
      checks.add("        if (!(" & cond & "))\n" &
                 "            rt.tuckInvariantFailed(" &
                 invariantCondLit(member.expr) & ", " &
                 invariantTypeLit(d.name) & ");")
  if checks.len == 0: return ""
  "\nvoid validate_" & d.name & "(" & d.name & " self)\n{\n" &
    "    version (tuckNoInvariants) {} else\n    {\n" &
    checks.join("\n") & "\n    }\n}\n\n" &
    d.name & " __validated_" & d.name & "(" & d.name & " v)\n{\n" &
    "    validate_" & d.name & "(v);\n    return v;\n}\n"

proc genDPendingStub*(ctx: var DCodegenCtx, mem: Decl): string =
  ## A pending fn runs as a stub: log to stderr (the Nim backend's stream —
  ## the Odin one prints to stdout, a divergence recorded in the ledger),
  ## return the zero value. Each argument rides a template param exactly like
  ## the Nim backend's generic stub, one per declared parameter.
  if mem.kind != dkFn: return ""
  let retStr = ctx.dType(mem.fnReturnType)
  var gens, ps: seq[string]
  for i in 0 ..< mem.fnParams.len:
    gens.add "T" & $i
    ps.add "T" & $i & " p" & $i
  let params = if ps.len > 0: "(" & gens.join(", ") & ")(" & ps.join(", ") & ")"
               else: "()"
  result = retStr & " " & mem.name & params & " {\n" &
           "    stderr.writeln(\"TUCK PENDING: " & mem.writtenName &
           " invoked (not implemented)\");\n"
  if retStr != "void":
    result.add("    return typeof(return).init;\n")
  result.add("}\n")

proc genDFnSig*(ctx: var DCodegenCtx, d: Decl): string =
  ## `fnsig NAME = {params} -> ret` — a named callback shape, filled by a
  ## `:fnRef` and called through.
  ##
  ## D's `function` pointer is the identical construct, and it is the RIGHT
  ## one rather than `delegate`: Tuck has no captured environment (a "closure"
  ## is a baked record whose body reads the record's own fields), so a bare
  ## pointer loses nothing and is what a C callback needs anyway. Nim has to
  ## reach for {.cdecl.} on the C path for exactly this reason.
  # A GENERIC fnsig emits NOTHING — every USE spells the substituted
  # signature inline instead (see ast_query.fnSigInstance). An alias cannot
  # carry the parameter: `alias Pred = bool function(T value)` reached dmd as
  # "undefined identifier `T`". Same answer as the Odin backend, for the same
  # reason: a fn type is structural here, so there is no nominal identity to
  # lose by erasing the name.
  if d.sigGenerics.len > 0: return ""
  var params: seq[string]
  for prm in d.sigParams:
    params.add(ctx.dType(prm.typ) & " " & prm.name)
  let retStr =
    if d.sigReturn != nil and not (d.sigReturn.kind == tkNamed and
                                   d.sigReturn.name == "void"):
      ctx.dType(d.sigReturn)
    else: "void"
  let conv = if d.sigIsCCallback: "extern (C) " else: ""
  "alias " & d.name & " = " & conv & retStr & " function(" &
    params.join(", ") & ");\n"

proc genDFrameDecl(ctx: var DCodegenCtx, d: Decl): string =
  ## Under --concurrency:stackless (#216): the frame form of a task or of a
  ## fn that can pause, with the return shape set as for its ordinary body.
  let payload = bangInner(d.fnReturnType)
  ctx.retWrapped = payload != nil
  ctx.retAbsentCapable = absentCapable(d.fnReturnType)
  ctx.retInnerT = payload
  ctx.retInnerD =
    if payload == nil: ""
    else:
      let inner = ctx.dType(payload)
      if inner == "void": "rt.TuckUnit" else: inner
  ctx.currentParams = paramFields(d)
  result = ctx.genDFrameForm(d)
  ctx.currentParams = @[]
  ctx.retWrapped = false
  ctx.retAbsentCapable = false

proc genDTaskDecl*(ctx: var DCodegenCtx, d: Decl): string =
  ## `task name(...)` — an ordinary D function. What makes it a task is the
  ## CALL SITE: calling it schedules a coroutine, and binding its result
  ## awaits completion (spec §9.2). The body needs no marking of its own.
  if d.isFrameDecl: return ctx.genDFrameDecl(d)
  let retStr = ctx.dType(d.fnReturnType)
  # A task's return type is fallible exactly as a fn's can be, and a bare
  # `return` inside one has to produce the carrier — `return;` in a function
  # returning TuckResult is "`return` expression expected". genDFnDecl set
  # these three and genDTaskDecl did not, so every early return in a
  # `task ... -> !void` emitted D that would not compile.
  let payload = bangInner(d.fnReturnType)
  ctx.retWrapped = payload != nil
  ctx.retAbsentCapable = absentCapable(d.fnReturnType)
  ctx.retInnerT = payload
  ctx.retInnerD =
    if payload == nil: ""
    else:
      let inner = ctx.dType(payload)
      if inner == "void": "rt.TuckUnit" else: inner
  result = retStr & " " & d.name & "(" & ctx.genDParams(d.fnParams) & ") {\n"
  ctx.indent = 1
  ctx.definedVars.clear()
  ctx.currentParams = paramFields(d)
  for p in d.fnParams:
    ctx.definedVars.incl(p.name)
  result.add(ctx.genDStmtOrBlock(d.fnBody))
  result.add(dTrailingReturn(d.fnBody, retStr, 1))
  ctx.indent = 0
  ctx.currentParams = @[]
  ctx.retWrapped = false
  ctx.retAbsentCapable = false
  ctx.retInnerT = nil
  ctx.retInnerD = ""
  result.add("}\n")

proc genDRegister*(ctx: var DCodegenCtx, d: Decl): string =
  ## A memory-mapped register (spec 8): named masks plus accessors reading
  ## and writing through a typed pointer at the MMIO address.
  ##
  ## Same lowering as the Odin backend, for the same reason — neither has
  ## a macro to hand the layout to; Nim's dropped its own in 2026-09. The DECODING is
  ## shared (ast_query.decodeBitField); only the spelling is here.
  ##
  ## Every access is volatile: the pointer is shared with hardware, and D has
  ## no volatile qualifier — core.volatile's volatileLoad/Store are the
  ## supported spelling (imported by dImports when the accessors use them).
  var consts: seq[string]
  var accessors: seq[string]
  for f in d.regFields:
    let bf = decodeBitField(d.name, f)
    consts.add(dBitConsts(bf))
    if bf.canRead: accessors.add(dBitGetter(bf, d.name))
    if bf.canWrite: accessors.add(dBitSetter(bf, d.name))
  "__gshared uint* " & d.name & " = cast(uint*)(" & d.regAddress & ");\n" &
    consts.join("") & accessors.join("")

proc genDBuffer(ctx: var DCodegenCtx, d: Decl): string =
  ## `buffer NAME: Array[N, T] [at ADDR]`. On a board an `at` buffer is the
  ## memory AT that address: declared external, and the link defines its
  ## symbol there (board_build.atBufferLinkArgs), as Nim's cast makes it.
  let ty = ctx.dType(d.bufElem) & "[" & $d.bufCount & "]"
  if metalBuild and d.bufAt != "":
    let sym = bufferSymbol(d.name)
    return "extern (C) extern __gshared " & ty & " " & sym & ";\nalias " & d.name &
           " = " & sym & ";\n"
  "__gshared " & ty & " " & d.name & ";\n"

proc genDBind(d: Decl): string =
  ## `bind LINE -> fn`: on a board the line's vector entry (a weak
  ## `tuck_irq_<LINE>` the board build generates) calls the bound `[irq]` fn
  ## through this strong one. A hosted build has no interrupts.
  if not metalBuild: return ""
  "extern (C) void tuck_irq_" & d.bindLine & "() {\n    " &
    mangleName(d.bindFn, nkFn) & "();\n}\n\n"

proc eventStoreD(d: Decl, v: VariantDef, what: string): string =
  "tuck" & what & "ˑ" & d.name & "ˑ" & v.name

proc metalQueuedRaiseD(ctx: var DCodegenCtx, d: Decl, v: VariantDef, q: int,
                       stores: var string): string =
  ## A `[stream]`/`[signal]`/`[latest]` event on a board (twin of Nim's
  ## genQueuedRaise): the raise only POSTS, under `critical:`, and readies the
  ## registry's delivery frame; the handlers run there.
  var fields, params, inits: seq[string]
  for f in v.fields:
    fields.add "    " & ctx.dType(f.typ) & " " & f.name & ";"
    params.add ctx.dType(f.typ) & " " & f.name
    inits.add f.name & ": " & f.name
  let evT = "TuckEvˑ" & d.name & "ˑ" & v.name
  stores.add "struct " & evT & " {\n" & fields.join("\n") & (if fields.len > 0: "\n" else: "") & "}\n"
  let elem = if v.fields.len == 0: "bool" else: evT
  let item = if v.fields.len == 0: "true" else: evT & "(" & inits.join(", ") & ")"
  var post = "    auto tuckCs = rt.tuckCriticalEnter();\n"
  case v.delivery
  of edStream:
    let buf = eventStoreD(d, v, "Q")
    let head = eventStoreD(d, v, "QHead")
    let count = eventStoreD(d, v, "QCount")
    let dropped = eventStoreD(d, v, "Dropped")
    stores.add "__gshared " & elem & "[" & $q & "] " & buf & ";\n__gshared size_t " & head &
               ", " & count & ";\n__gshared uint " & dropped & ";\n"
    post.add "    if (" & count & " < " & $q & ") {\n" &
             "        " & buf & "[(" & head & " + " & count & ") % " & $q & "] = " & item & ";\n" &
             "        " & count & " += 1;\n    } else {\n"
    if v.overflow == "drop_oldest":
      post.add "        " & buf & "[" & head & "] = " & item & ";\n" &
               "        " & head & " = (" & head & " + 1) % " & $q & ";\n"
    post.add "        " & dropped & " += 1;\n    }\n"
  of edSignal:
    stores.add "__gshared uint " & eventStoreD(d, v, "Sig") & ";\n"
    post.add "    " & eventStoreD(d, v, "Sig") & " += 1;\n"
  of edLatest:
    stores.add "__gshared " & elem & " " & eventStoreD(d, v, "Slot") & ";\n__gshared bool " &
               eventStoreD(d, v, "Has") & ";\n"
    post.add "    " & eventStoreD(d, v, "Slot") & " = " & item & ";\n" &
             "    " & eventStoreD(d, v, "Has") & " = true;\n"
  of edNone: discard
  post.add "    rt.tuckCriticalExit(tuckCs);\n" &
           "    rt.tuckDeliveryPost(tuckDeliverˑ" & d.name & ", &tuckDrainˑ" & d.name & ");\n"
  "void " & raiseProcName(d.name, v.name) & "(" & params.join(", ") & ") {\n" & post & "}\n\n"

proc metalDrainPartD(ctx: var DCodegenCtx, d: Decl, v: VariantDef, q: int): string =
  ## One event's share of the registry's drain: take ONE posted occurrence
  ## and run the handlers on it, with `latest` set as a raise sets it.
  let evT = "TuckEvˑ" & d.name & "ˑ" & v.name
  let elem = if v.fields.len == 0: "bool" else: evT
  result = "    {\n        bool tuckGot = false;\n        " & elem & " tuckItem;\n" &
           "        auto tuckCs = rt.tuckCriticalEnter();\n"
  case v.delivery
  of edStream:
    let buf = eventStoreD(d, v, "Q")
    let head = eventStoreD(d, v, "QHead")
    let count = eventStoreD(d, v, "QCount")
    result.add "        if (" & count & " > 0) {\n" &
               "            tuckItem = " & buf & "[" & head & "];\n" &
               "            " & head & " = (" & head & " + 1) % " & $q & ";\n" &
               "            " & count & " -= 1;\n            tuckGot = true;\n        }\n"
  of edSignal:
    let sig = eventStoreD(d, v, "Sig")
    result.add "        tuckGot = " & sig & " > 0;\n        " & sig & " = 0;\n"
  of edLatest:
    result.add "        if (" & eventStoreD(d, v, "Has") & ") {\n" &
               "            tuckItem = " & eventStoreD(d, v, "Slot") & ";\n" &
               "            " & eventStoreD(d, v, "Has") & " = false;\n" &
               "            tuckGot = true;\n        }\n"
  of edNone: discard
  result.add "        rt.tuckCriticalExit(tuckCs);\n        if (tuckGot) {\n            did = true;\n"
  var assigns: seq[string]
  for f in v.fields:
    result.add "            auto " & f.name & " = tuckItem." & f.name & ";\n"
    assigns.add f.name & ": " & f.name
  let assignStr = if assigns.len > 0: ", " & assigns.join(", ") else: ""
  result.add "            latest" & d.name & " = " & d.name & "(" & d.name & "Kind." & v.name &
             assignStr & ");\n            " & latestRaisedName(d.name) & " = true;\n" &
             ctx.dRegistryHandlerCalls(d, v).indent(8) & "        }\n    }\n"

proc dRegistryRaiseProc*(ctx: var DCodegenCtx, d: Decl,
                        v: VariantDef): string =
  ## `raise_<Registry>_<Event>` — record the event as latest, then run its
  ## handlers. Lowering already flattened `Registry.raise Event {...}` into
  ## a call to this, so codegen never learns registries exist at the call
  ## site.
  var params: seq[string]
  var assigns: seq[string]
  for f in v.fields:
    params.add(ctx.dType(f.typ) & " " & f.name)
    assigns.add(f.name & ": " & f.name)
  let assignStr = if assigns.len > 0: ", " & assigns.join(", ") else: ""
  "void " & raiseProcName(d.name, v.name) & "(" & params.join(", ") &
    ") {\n    latest" & d.name & " = " & d.name & "(" & d.name & "Kind." &
    v.name & assignStr & ");\n    " & latestRaisedName(d.name) &
    " = true;\n" & ctx.dRegistryHandlerCalls(d, v) & "}\n\n"

proc genDHandlerCase*(ctx: var DCodegenCtx, d: Decl,
                     h: ActorMsgHandler): string =
  ## One dispatch arm: the envelope's fields are already named as the
  ## handler's params, so the body reads them directly. A bare name the
  ## checker resolved to one of the actor's fields prints as `self.<name>`.
  ctx.definedVars.clear()
  for p in h.params: ctx.definedVars.incl(p.name)
  ctx.indent = 3
  var body = ctx.genDStmtOrBlock(h.body)
  ctx.indent = 0
  var unpack = ""
  for p in h.params:
    unpack.add("            auto " & p.name & " = msg." & p.name & ";\n")
  "        case " & d.name & "MsgKind." & msgVariantName(h.name) & ":\n" &
    unpack & body & "            break;\n"

proc genDSendHelper*(ctx: var DCodegenCtx, d: Decl,
                    h: ActorMsgHandler): string =
  ## Enqueue an envelope. A FULL ring drops (spec 9.1) — matching the other
  ## backends, and see the actor playground for what that costs today.
  # NAMED arguments, not positional. The envelope holds the discriminator plus
  # the union of EVERY handler's payload fields, so the fields of any handler
  # but the first do not start at position 1 — positional construction put a
  # second handler's payload into the first handler's slot, and dmd answered
  # "cannot implicitly convert expression `n` of type `long` to `tuck_Level`".
  # Nim has always emitted this by name; now D does too.
  #
  # A CONTAINER PAYLOAD IS COPIED IN. `T[]` assignment copies the slice
  # header, so `Msg(xs: xs)` handed the actor the sender's own buffer: the
  # sender's next write landed in the actor's mailbox, breaking value
  # semantics and actor isolation at once, and under `--actors:thread` that
  # is two OS threads on one buffer with no synchronisation. EV-13.
  #
  # Copied here rather than at each send site because this function is the
  # one place every send goes through — and where a future move, which is
  # what a send really is, would replace the copy.
  var params: seq[string]
  var ctorArgs = TagField & ": " & d.name & "MsgKind." & msgVariantName(h.name)
  var copies = ""
  for p in h.params:
    params.add(ctx.dType(p.typ) & " " & p.name)
    ctorArgs.add(", " & p.name & ": " & p.name)
    if ctx.res.owning(ctx.module, p.typ):
      copies.add("    " & p.name & " = rt.tuckCopy(" & p.name & ");\n")
  let sep = if params.len > 0: ", " else: ""
  # The enqueue is the actor's `on_full` (R6): wait for room (the default),
  # stop the program, or drop — the bare enqueue every send used to be.
  let msg = d.name & "Msg(" & ctorArgs & ")"
  let actor = "\"" & actorLabel(d, d.name) & "\""
  let box = "self." & (if urgentSend(d, h.name): UrgentMailbox else: "mailbox")
  let enqueue =
    case actorOnFull(d)
    of ofDrop: "cast(void) rt.enqueue(" & box & ", " & msg & ")"
    of ofWait: "rt.sendWaiting(" & box & ", " & msg & ", " &
               actorSlotName(d.name) & ", " & actor & ")"
    of ofAssert: "rt.sendAsserting(" & box & ", " & msg & ", " & actor & ")"
  "void send" & h.name.capitalize() & "_" & d.name & "(ref " & d.name &
    " self" & sep & params.join(", ") & ") {\n" & copies &
    "    " & enqueue & ";\n" &
    # An urgent send is handed over at once, batch or not (`flushNow`).
    (if urgentSend(d, h.name): "    rt.flushNow(" & box & ");\n" else: "") &
    "    rt.tuckNotifySend(" & actorSlotName(d.name) &
    ");\n}\n\n"

proc genDActorState*(ctx: var DCodegenCtx, d: Decl,
                    hasMessages: bool): string =
  ## The actor's own fields and its mailbox.
  var fields = ctx.dActorFieldLines(d)
  # No handlers means no envelope type exists, so there is nothing to hold a
  # mailbox OF. Such an actor is a specimen (`actor X: ...`) and emits only
  # its state, matching what the Nim backend emits for the same source.
  if hasMessages:
    fields.add("    rt.Mailbox!(" & d.name & "Msg, " & actorQueueSize(ctx.module, d) &
               ") mailbox;")
    if actorHasUrgent(d):
      fields.add("    rt.Mailbox!(" & d.name & "Msg, " &
                 actorQueueSize(ctx.module, d) & ") " & UrgentMailbox & ";")
  if fields.len == 0: fields.add("    // no state")
  "struct " & d.name & " {\n" & fields.join("\n") & "\n}\n\n"

proc genDExternFwd*(ctx: var DCodegenCtx, mem: Decl): string =
  ## An rt-implemented extern emits a forwarder calling `rt.<name>` — D has
  ## no cross-module scope merge that would make the bare name resolve.
  if mem.kind != dkFn: return ""
  for (backend, module) in mem.externImpl:
    if backend == "d": return ctx.genDImplFwd(mem, module)
  let todo = dExternTodo(mem)
  if todo != "": return todo
  # A C-header extern binds a real symbol rather than forwarding to tuck_rt.
  if mem.externHeader != "": return ctx.genDCBinding(mem)
  let ret = mem.fnReturnType
  let retStr = ctx.dType(ret)
  let emitName = if mem.externEmit != "": mem.externEmit else: mem.name
  # A generic extern (`fn toStr[T]`) forwards as a D function template —
  # the same construct the runtime's own toStr(T)(T) already is.
  let tmplParams = if mem.fnGenerics.len > 0:
                     "(" & mem.fnGenerics.join(", ") & ")"
                   else: ""
  var args: seq[string]
  for p in mem.fnParams: args.add(p.name)
  let call = "rt." & emitName & ctx.externShapeArg(ret, retStr) &
             "(" & args.join(", ") & ")"
  let body = if retStr == "void": call else: "return " & call
  retStr & " " & mem.name & tmplParams & "(" &
    ctx.genDParams(mem.fnParams) & ") {\n" & "    " & body & ";\n" & "}\n"

proc genDPendingBlock*(ctx: var DCodegenCtx, d: Decl): string =
  ## A `pending` block: one stub per member, each of which fails loudly at
  ## runtime if called, so a sketch still compiles and links.
  for mem in d.mixinMembers:
    let code = ctx.genDPendingStub(mem)
    if code != "": result.add(code & "\n")

proc genDRegister*(ctx: DCodegenCtx, m: Module): string =
  ## What the entry point calls once, before main, to hand this module's
  ## handlers for other modules' registries to those registries, and its
  ## members of an interface another module declares to that module's
  ## function references (implVarName).
  if not registersAnything(m): return ""
  result = "void " & RegisterProc & "() {\n"
  for h in foreignHandlers(m):
    let reg = ctx.res.registryOfHandler(h)
    let pre = if reg == nil: "" else:
      ctx.pkgQualifierD(declOrigin(m, ctx.realModules, reg.name, {dkRegistry}))
    result.add("    " & pre & ctx.res.handlerListOf(h) & " ~= &" &
               dHandlerFnName(h.name) & ";\n")
  for (iface, o) in movedSatisfiers(m):
    let pre = ctx.pkgQualifierD(moduleDeclaringType(m, iface.name))
    for mem in iface.ifaceMembers:
      if mem == nil or mem.kind != dkFn: continue
      result.add("    " & pre & implVarName(iface.name, mem.name, o.name) & " = &" &
                 memberProcName(o.name, implementingName(o, iface.name, mem.name)) & ";\n")
  result.add("}\n")

proc genDRegistry*(ctx: var DCodegenCtx, d: Decl): string =
  ## An event registry (spec Part 10): the event type, the latest-event
  ## global, and one raise proc per event.
  ##
  ## D resolves module-level declarations lazily like Odin, so a raise proc
  ## may call a handler declared after it — no forward declarations needed.
  result = ctx.dRegistryEventStruct(d) & "\n"
  result.add("__gshared " & d.name & " latest" & d.name & ";\n")
  result.add("__gshared bool " & latestRaisedName(d.name) & ";\n\n")
  # Handlers in other modules are handed to this registry as references: one
  # list per event, which the raise proc walks after its own module's.
  for v in d.variants:
    if not hasForeignHandlers(ctx.res, ctx.module, d, v): continue
    var params: seq[string]
    for f in v.fields: params.add(ctx.dType(f.typ))
    result.add("__gshared void function(" & params.join(", ") & ")[] " &
               handlerListName(d.name, v.name) & ";\n")
  var stores, drain, raises: string
  for v in d.variants:
    # On a board a `[stream]`/`[signal]`/`[latest]` event is delivered later,
    # from the registry's delivery frame (twin of the Nim emitter's).
    if metalBuild and v.delivery != edNone:
      let q = ctx.res.eventQueues.getOrDefault(writtenName(d) & "." & v.name,
                                               DefaultEventQueue)
      raises.add ctx.metalQueuedRaiseD(d, v, q, stores)
      drain.add ctx.metalDrainPartD(d, v, q)
    else:
      result.add(ctx.dRegistryRaiseProc(d, v))
  if drain != "":
    result.add stores & "\n__gshared rt.TuckDelivery tuckDeliverˑ" & d.name & ";\n" &
               "bool tuckDrainˑ" & d.name & "() {\n    bool did = false;\n" & drain &
               "    return did;\n}\n\n" & raises

proc genDDispatch*(ctx: var DCodegenCtx, d: Decl,
                  handlers: seq[ActorMsgHandler]): string =
  ## The switch routing an envelope to its handler.
  var cases: seq[string]
  for h in handlers: cases.add(ctx.genDHandlerCase(d, h))
  "void handleMsg_" & d.name & "(ref " & d.name & " self, " & d.name &
    "Msg msg) {\n    final switch (msg." & TagField & ") {\n" & cases.join("") &
    "    }\n}\n\n"

proc genDExternBlock*(ctx: var DCodegenCtx, d: Decl): string =
  ## An `extern` block: C structs and callback signatures become D types, and
  ## each fn becomes a forwarder to the runtime, an `impl: d` module, or a
  ## C-header binding (`genDExternFwd` decides).
  for mem in d.mixinMembers:
    if mem == nil: continue
    # A C struct or callback signature declared in the block, not a fn.
    if mem.kind == dkType:
      let t = ctx.genDCType(mem)
      if t != "": result.add(t & "\n")
      continue
    if mem.kind == dkFnSig:
      result.add(ctx.genDFnSig(mem) & "\n")
      continue
    let code = ctx.genDExternFwd(mem)
    if code != "": result.add(code & "\n")

proc genDActorInits(ctx: var DCodegenCtx, d: Decl): string =
  ## The singleton's starting field values (#87): a module constructor, so
  ## they are in place before main — and before any actor is started.
  var sets: seq[string]
  for f in d.actorFields:
    if f.default != nil:
      sets.add("    " & actorSingletonName(d.name) & "." & f.name & " = " &
               ctx.genDExpr(f.default) & ";\n")
  if sets.len == 0: return ""
  "shared static this() {\n" & sets.join("") & "}\n\n"

proc genDFnDecl*(ctx: var DCodegenCtx, d: Decl, nameOverride = "",
                refSelf = false): string

proc genDActorsBoot*(ctx: DCodegenCtx, m: Module): string =
  ## What an imported module hands the entry point to boot its actors: each
  ## drain started with its slot KEPT in this module. The starting field
  ## values are already in place (a module constructor, genDActorInits); the
  ## entry cannot start a drain that lives here (A18, A32).
  result = "void " & ActorsBootProc & "() {\n"
  for d in m.decls:
    if runsActor(d):
      result.add("    " & actorSlotName(d.name) & " = rt." & actorStarter(d) & "(&drain_" &
                 d.name & ");\n")
  result.add("}\n")

proc genDActor*(ctx: var DCodegenCtx, d: Decl): string =
  ## An actor is a SINGLETON SERVICE (spec 9.1): one instance per declared
  ## type, no construction, alive for the whole program. It emits its message
  ## envelope, state struct, the singleton itself, dispatch, a drain and one
  ## send helper per handler.
  if isActorTemplate(d): return ""   # `public: Box[T]`: a template, not code
  let handlers = collectHandlers(d)
  var variants: seq[string]
  for h in handlers: variants.add(msgVariantName(h.name))
  let hasMessages = variants.len > 0
  if hasMessages:
    result = ctx.genDMsgEnvelope(d, handlers, variants)
  result.add(ctx.genDActorState(d, hasMessages))
  # One instance per declared actor: sends and field reads target it, so
  # `Counter.total` means `counterSingleton.total`.
  result.add("__gshared " & d.name & " " & actorSingletonName(d.name) &
             ";\n\n")
  result.add(ctx.genDActorInits(d))
  if not hasMessages: return
  for m in actorMemberFns(d):
    # An actor's member `fn` (A24): `ref T self`, as the dispatch takes it.
    let copy = Decl(span: m.span, kind: dkFn, id: m.id, name: m.name,
                    fnParams: @[actorSelfParam(d.name, m)] & m.fnParams,
                    fnReturnType: m.fnReturnType, fnBody: m.fnBody,
                    fnEffects: m.fnEffects, fnDepth: m.fnDepth)
    result.add(ctx.genDFnDecl(copy, memberProcName(d.name, m.name),
                              refSelf = true) & "\n")
  result.add(ctx.genDDispatch(d, handlers))
  result.add(genDDrain(d))
  for h in handlers:
    result.add(ctx.genDSendHelper(d, h))

proc dTemplateParamList(generics: seq[string], params: seq[Param]): string =
  ## A generic fn is a D template — `T smaller(T)(T a, T b)` — and D treats
  ## every bare name in that list as a TYPE parameter. `Array[N, T]` breaks
  ## that: `N` is the array's LENGTH, a VALUE, and `T[N] items` is only
  ## legal D once `N` is declared `size_t N` — bare `N` reported "template
  ## `fn` is not callable using argument types `(long[4], long)`", D having
  ## silently failed to match the array length against a type parameter.
  ## Find which generic names are actually a size slot (`Array`'s first type
  ## argument, by position) among this fn's own params, and declare only
  ## those as `size_t`; everything else stays an ordinary type parameter.
  var sizeNames: seq[string]
  for p in params:
    let t = p.typ
    if t != nil and t.kind == tkApp and t.base != nil and
       t.base.kind == tkNamed and t.base.name == "Array" and
       t.args.len == 2 and t.args[0] != nil and t.args[0].kind == tkNamed and
       t.args[0].name in generics:
      sizeNames.add(t.args[0].name)
  var parts: seq[string]
  for g in generics:
    parts.add(if g in sizeNames: "size_t " & g else: g)
  parts.join(", ")

proc dProviderAliases(needs: seq[ProviderNeed]): string =
  ## `, alias size`: the providers of a group the fn's own module cannot name
  ## are template parameters the call site supplies (A34). They keep the
  ## requirement's own name, so the body is unchanged.
  for n in needs: result.add(", alias " & n.req)

proc enterReturnContext(ctx: var DCodegenCtx, retType: Type) =
  ## A fallible fn wraps every return in the carrier; the arms of its body
  ## need the payload type to name terr!(T). Cleared by leaveReturnContext.
  let payload = bangInner(retType)
  ctx.retWrapped = payload != nil
  ctx.retAbsentCapable = absentCapable(retType)
  ctx.retInnerT = payload
  ctx.retInnerD =
    if payload == nil: ""
    else:
      let inner = ctx.dType(payload)
      if inner == "void": "rt.TuckUnit" else: inner

proc leaveReturnContext(ctx: var DCodegenCtx) =
  ## Undoes `enterReturnContext` after a fn body, so the next emission — a
  ## sibling fn or a nested member — starts with no return carrier assumed.
  ctx.retWrapped = false
  ctx.retAbsentCapable = false
  ctx.retInnerD = ""
  ctx.retInnerT = nil
  ctx.providerParams.clear()

proc genDTwinWrapper(ctx: var DCodegenCtx, d: Decl, fnName, tmplStr, retStr,
                     movedP: string, refSelf: bool): string =
  ## The one-line `f` of a threaded-container fn: `.dup` its moved parameter
  ## (or each of its Seq fields) and delegate to the twin `f_moved`, which
  ## holds the body.
  result = ctx.dVisibility(d) & ctx.dCallConv(d) & retStr & " " & fnName &
           tmplStr & "(" & ctx.genDParams(d.fnParams, refSelf) & ") {\n"
  var argNames: seq[string]
  for p in d.fnParams: argNames.add(p.name)
  # The BORROWING entry: every parameter the body owns (rule P) is copied
  # whole and deep (rule G), and the body consumes the copies.
  for p in d.ownedParams:
    result.add("    " & p & " = rt.tuckCopy(" & p & ");\n")
  result.add("    return " & movedName(fnName) & "(" & argNames.join(", ") &
             ");\n}\n\n")

proc genDMemoWrapper(ctx: var DCodegenCtx, d: Decl, fnName: string): string =
  ## `fn memo(N) f` in D: module-level state is thread-local by default, so the
  ## cache is per thread. N direct-mapped slots, or an associative array.
  let v = memoVar(d)
  let raw = fnName & MemoRawSuffix
  let retT = ctx.dType(d.fnReturnType)
  var fieldDecls, names, params, cmp, assign, init: seq[string]
  for i, p in d.fnParams:
    let t = ctx.dType(p.typ)
    fieldDecls.add t & " k" & $i & ";"
    names.add p.name
    params.add t & " " & p.name
    cmp.add v & "[slot].k" & $i & " == " & p.name
    assign.add "    " & v & "[slot].k" & $i & " = " & p.name & ";\n"
    init.add p.name
  let sig = retT & " " & fnName & "(" & params.join(", ") & ") {\n"
  let call = raw & "(" & names.join(", ") & ")"
  let direct = memoDirectSize(d)
  if direct > 0:
    let idx = memoIndexExpr(d, proc (n: string, isBool: bool, half: int): string =
      if isBool: "(" & n & " ? 1 : 0)"
      elif half > 0: "cast(size_t)(cast(long) " & n & " + " & $half & ")"
      else: "cast(size_t) " & n)
    return "struct " & v & "Slot { bool used; " & retT & " r; }\n" & v & "Slot[" &
      $direct & "] " & v & ";\n" & sig & "    size_t slot = " & idx & ";\n" &
      "    if (" & v & "[slot].used) return " & v & "[slot].r;\n" &
      "    auto r = " & call & ";\n    " & v & "[slot].used = true;\n    " & v &
      "[slot].r = r;\n    return r;\n}\n"
  if d.memoSize == 0:
    let keyT = v & "Key"
    return "struct " & keyT & " { " & fieldDecls.join(" ") & " }\n" &
      retT & "[" & keyT & "] " & v & ";\n" & sig &
      "    auto key = " & keyT & "(" & init.join(", ") & ");\n" &
      "    if (auto hit = key in " & v & ") return *hit;\n" &
      "    auto r = " & call & ";\n    " & v & "[key] = r;\n    return r;\n}\n"
  var mix: seq[string]
  for n in names:
    mix.add "    h = (h ^ cast(ulong) " & n & ") * 1099511628211UL;\n"
  return "struct " & v & "Slot { bool used; " & fieldDecls.join(" ") & " " &
    retT & " r; }\n" & v & "Slot[" & $d.memoSize & "] " & v & ";\n" & sig &
    "    ulong h = 14695981039346656037UL;\n" & mix.join("") &
    "    size_t slot = cast(size_t)(h % " & $d.memoSize & ");\n" &
    "    if (" & v & "[slot].used && " & cmp.join(" && ") & ") return " & v &
    "[slot].r;\n    auto r = " & call & ";\n    " & v & "[slot].used = true;\n" &
    assign.join("") & "    " & v & "[slot].r = r;\n    return r;\n}\n"

proc genDFnDecl*(ctx: var DCodegenCtx, d: Decl, nameOverride = "",
                refSelf = false): string =
  ## A fn as D source: a template when generic, the MOVED twin plus its
  ## dup-and-delegate wrapper when it threads a container, and the body with
  ## its implicit tail return made explicit. `nameOverride` renames it.
  # A registry handler is declared as `Registry.Event`; the dot is not a D
  # identifier character, and the raise proc calls the sanitised name.
  let fnName = if nameOverride != "": nameOverride
               else: dHandlerFnName(d.name)
  if d.isMemo:
    return ctx.genDFnDecl(memoRawDecl(d), fnName & MemoRawSuffix) &
           ctx.genDMemoWrapper(d, fnName)
  let retStr = ctx.dType(d.fnReturnType)
  # A fallible fn wraps every return in the carrier; the arms below need to
  # know the payload type to name terr!(T). Restored after the body, since
  # a nested emission may set its own.
  ctx.enterReturnContext(d.fnReturnType)
  for need in providerNeeds(ctx.module, ctx.realModules, d):
    ctx.providerParams.incl(need.req)
  # Implicit return: the value flowing at the end of a body is the result.
  # ast_query's shared version, not a private port — the Odin backend kept
  # its own copy and it has since drifted (no matchArmsReturn guard, so a
  # tail match whose arms return gets wrapped in a value-position case).
  # A generic fn is a D TEMPLATE: `T smaller(T)(T a, T b)`. D infers the
  # template argument from the call, so the call site is unchanged — which is
  # what the runtime's own `T[] push(T)(T[] items, T value)` relies on.
  #
  # This backend used to refuse outright (`dUnsupported "generic fn"`).
  # Nothing in the corpus is a generic fn, so a whole language feature was
  # missing from a backend with nothing to notice.
  let tmplStr = if d.fnGenerics.len > 0:
                  "(" & dTemplateParamList(d.fnGenerics, d.fnParams) &
                    dProviderAliases(providerNeeds(ctx.module, ctx.realModules, d)) & ")"
                else: ""
  # A fn that threads a container through (`f(c, ...) -> c`) is emitted TWICE:
  # the real body as `f_moved`, which may read its container param without a
  # defensive `.dup`, and a one-line `f` that dups and delegates. A call site
  # that proves the old value dead — `x = f(x, ...)`, an immediate overwrite —
  # calls the twin; everything else calls `f` and is unchanged.
  #
  # Both dups have to go together or neither pays: measured on a 50k loop,
  # dropping the caller's alone gave 1.26s -> 0.69s and dropping the callee's
  # alone 0.76s, both still quadratic; dropping both gave 0.00s.
  #
  # A WRAPPER rather than a second body: the body is emitted once, so the two
  # cannot drift, and an unrecognised call site merely misses the speedup
  # instead of aliasing a live value.
  let movedP = if refSelf or nameOverride != "": "" else: movedFnParam(ctx.res, ctx.module, d)
  let emitName = if movedP != "": movedName(fnName) else: fnName
  if d.fnDepth > 0: result = "int " & depthVar(d) & ";\n"
  if movedP != "":
    result.add ctx.genDTwinWrapper(d, fnName, tmplStr, retStr, movedP, refSelf)
  result.add(ctx.dVisibility(d) & ctx.dCallConv(d) & retStr & " " & emitName & tmplStr & "(" &
             ctx.genDParams(d.fnParams, refSelf) & ") {\n")
  let savedMoved = ctx.movedParam
  ctx.movedParam = movedP
  ctx.indent = 1
  ctx.definedVars.clear()
  ctx.currentParams = paramFields(d)
  for p in d.fnParams:
    ctx.definedVars.incl(p.name)
  if d.fnDepth > 0:
    let v = depthVar(d)
    result.add("    " & v & "++;\n    scope(exit) " & v & "--;\n    if (" & v &
               " > " & $d.fnDepth & ") rt.tuckDepthExceeded(\"" &
               depthDisplayName(d) & "\", " & $d.fnDepth & ");\n")
  result.add(ctx.genDStmtOrBlock(d.fnBody))
  result.add(dTrailingReturn(d.fnBody, retStr, 1))
  ctx.indent = 0
  ctx.currentParams = @[]
  ctx.leaveReturnContext()
  ctx.movedParam = savedMoved
  result.add("}\n")

proc genDObjectDecl*(ctx: var DCodegenCtx, d: Decl): string =
  ## `object` — a plain D struct plus its member fns as qualified free
  ## procs. Composition (+Mixin) and satisfies arrive with the interface
  ## work.
  # A moved object's struct is the generated module's (iface_hoist); only its
  # members are emitted here.
  if d.hoistedTo == "":
    result = "struct " & d.name & " {\n"
    for f in d.objFields:
      result.add("    " & ctx.dFieldType(d.name, f) & " " & f.name & ";\n")
    result.add("}\n\n")
  for mem in d.objMembers:
    if mem == nil: continue
    if mem.kind == dkFn:
      # `ref` only for a member that changes its object; a reading member
      # takes `self` by value, so an rvalue receiver binds too.
      result.add(ctx.genDFnDecl(mem, memberProcName(d.name, mem.name),
                                refSelf = writesSelf(ctx.res, mem)) & "\n")
    elif isCompositionEntry(mem):
      return dUnsupported("object composition (+Type) in " & d.name)

proc genDMixinBlock*(ctx: var DCodegenCtx, d: Decl): string =
  ## A `mixin` is a named bucket of functions (spec §5.1), not a type.
  ##
  ## A member taking `self` MATERIALISES on every object that composes it —
  ## lowering.composeObject has already spliced it in there — so emitting it
  ## again here would define the same function twice. What is left is a
  ## member that takes no self: an ordinary free function that happens to be
  ## filed under a mixin.
  for mem in d.mixinMembers:
    if mem == nil or mem.kind != dkFn: continue
    if mem.isPending or mem.fnBody == nil or takesSelf(mem): continue
    result.add(ctx.genDFnDecl(mem) & "\n")

proc genDGenericRecord(ctx: var DCodegenCtx, d: Decl, body: Type): string =
  ## A generic RECORD is a D template struct — `struct Pair(K, V)`. Same
  ## answer the generic-fn fix reached: D's parameterisation IS templates,
  ## and the type params stay as written inside the body. Only a record: a
  ## parameterised enum has no meaning, and a parameterised payload sum is a
  ## separate shape this has not been asked for yet.
  if body == nil or body.kind != tkRecord:
    return dUnsupported("generic type " & d.name)
  var res = "struct " & d.name & "(" & d.generics.join(", ") & ") {\n"
  for f in body.fields:
    res.add("    " & ctx.dFieldType(d.name, f) & " " & f.name & ";\n")
  res.add("}\n")
  res

proc genDTypeDecl*(ctx: var DCodegenCtx, d: Decl): string =
  ## A `type` declaration as D: a payload-free sum becomes an `enum`, a record
  ## a `struct` (plus its validator and members), a rename an `alias`, and a
  ## payload sum a tagged struct. Anything else is refused with a diagnostic.
  let body = d.typeBody
  if d.generics.len > 0: return ctx.genDGenericRecord(d, body)
  if body == nil: return ""
  if body.kind == tkSum and not sumHasPayload(body):
    # A payload-free sum is exactly a D enum — same construct, same checks.
    var tags: seq[string]
    for v in body.variants: tags.add(v.name)
    return "enum " & d.name & " { " & tags.join(", ") & " }\n"
  if body.kind == tkRecord:
    # A named record is a plain D struct — the value type Tuck means.
    var res = "struct " & d.name & " {\n"
    for f in body.fields:
      res.add("    " & ctx.dFieldType(d.name, f) & " " & f.name & ";\n")
    res.add("}\n")
    res.add(ctx.genDValidate(d))
    for member in d.typeMembers:
      if member != nil and member.kind == dkFn:
        res.add("\n" & ctx.genDFnDecl(member) & "\n")
    return res
  if body.kind in {tkNamed, tkApp, tkRename, tkEffect}:
    # `type Ms = int` and friends. The DISTINCTNESS was enforced by the
    # checker; the emitted carrier is the underlying type, as in the Nim
    # backend where the distinct is likewise erased for arithmetic.
    let under = ctx.dDeclType(body)
    if under != "": return "alias " & d.name & " = " & under & ";\n"
    return dUnsupported("type alias " & d.name & " to an unmapped type")
  if body.kind == tkSum: return ctx.genDPayloadSum(d, body)
  dUnsupported("type " & d.name & " (unmapped type body)")

proc dPolicyName(p: ResourcePolicy): string =
  ## D spells the runtime enum's members qualified. Exhaustive, so a new
  ## policy states its spelling here or this stops compiling.
  case p
  of rpStrict: "rt.RtResourcePolicy.Strict"
  of rpLazy: "rt.RtResourcePolicy.Lazy"
  of rpExit: "rt.RtResourcePolicy.Exit"

proc dOnFullName(f: ResourceOnFull): string =
  ## How D spells a resource's on-full behaviour: the runtime enum member,
  ## qualified. Exhaustive, so a new behaviour must state its spelling here.
  case f
  of rofAbsent: "rt.RtOnFull.Absent"
  of rofError: "rt.RtOnFull.Error"

proc genDResourceTables(d: Decl): string =
  ## spec §7.4, the D twin of codegen_decl.genResourceTables. `__gshared`
  ## rather than plain module scope, exactly as a pool is: D module-level
  ## mutable state is thread-local by default, and a registry is the process's
  ## handle table, not one thread's.
  for k in d.resKinds:
    result.add("alias " & resourceHandleName(k.name) & " = rt.ResourceHandle;\n")
    let onFin = rtOnFinishProc(k.onFinish)
    result.add("__gshared rt.ResourceTable " & resourceTableName(k.name) &
               " = {kind: " & escape(k.name) & ", cap: " & $k.cap &
               ", policy: " & dPolicyName(k.policy) & ", onFull: " &
               dOnFullName(k.onFull) & ", sweepBatch: " & $k.sweepBatch &
               (if onFin == "": "" else: ", onFinish: &rt." & onFin) & "};\n")
  if d.resKinds.len == 0: return
  # §7.4's close-all, reached from the entry point. Reverse DECLARATION order
  # across kinds — the same LIFO reading the within-table order follows.
  result.add("void " & ResourceShutdownProc & "() {\n")
  for i in countdown(d.resKinds.len - 1, 0):
    result.add("    rt.shutdownResources(" &
               resourceTableName(d.resKinds[i].name) & ");\n")
  result.add("}\n")

proc genDConst(ctx: var DCodegenCtx, d: Decl): string =
  ## A literal is a true compile-time constant (`enum` is D's word for one);
  ## structured data becomes an immutable module-level value. The stated type
  ## (`const t: Seq[u64] = [1, 2]`) is the const's type: the initializer's own
  ## would be `long[]`.
  let stated = if d.constType != nil: ctx.dType(d.constType) & " " else: ""
  let value = ctx.genDExpr(d.constVal)
  if d.constVal != nil and d.constVal.kind == exkLit:
    "enum " & stated & d.name & " = " & value & ";\n"
  else:
    "immutable " & stated & d.name & " = " & value & ";\n"

proc genDDecl*(ctx: var DCodegenCtx, d: Decl): string =
  ## The D backend's declaration dispatch: one arm per DeclKind, no `else`, so
  ## a new kind fails to compile here until this backend handles it. Imported
  ## type decls print nothing — their own module emits them.
  if d == nil: return ""
  # Imported type decls are injected for checking only; the origin module
  # emits them (mirrors codegen.nim:1756 / codegen_odin.nim:2234).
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
  of dkResources: genDResourceTables(d)
  of dkImport, dkPublic: ""
  of dkSelect: dUnsupported("top-level on select (arrives with the Fiber runtime)")
  of dkFnSig: ctx.genDFnSig(d)
  of dkSatisfies: ""  # folded into the object's own list before checking
  of dkInterface: ctx.genDInterface(d)
  of dkGroup: ""  # a compile-time bound only (spec §5.5) — fully resolved
                  # and discarded before codegen ever runs, nothing to emit
  of dkWhen: ""   # resolved away by modules.resolveWhenBlocks before codegen
