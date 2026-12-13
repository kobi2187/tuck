# compiler/iface_report.nim — `tuck iface`: a library's C interface, as data.
#
# docs/android/DESIGN.md §4. The report is what every binding is rendered
# from (`tuck gen`, Mustache templates): a C header, Kotlin/JNI, later Swift.
# Every decision a binding needs is made HERE, once, from the checked
# program, so a template only prints (the owner's "decide once, print three
# times"):
#
#   exports   the root module's `public:` surface (D1): every listed
#             callable that can be a C function, with its C symbol, its
#             parameter and result types as boundary kinds, and the facts
#             the Kotlin side reads off the checker: effects, blocking,
#             pure, fails
#   imports   the program's own reachable externs with no Tuck body (the
#             mock surface, #70): `provider: "c"` when a header or a library
#             names their implementation, `"host"` when the app supplies
#             them (D5, `TuckHost`)
#   types     the records the signatures above use. Empty in schema 0: the
#             boundary carries no records yet
#   skipped   what is public but cannot cross, with the reason
#
# A callable LISTED in `public:` that cannot cross is TK-LB01, an error. With
# no `public:` block everything is public, so what cannot cross is skipped
# and reported once as TK-LB02, a warning. A public non-callable (a type, a
# const, a fnsig) is skipped without either: it is part of the module's Tuck
# interface, which `public:` also is, and the C boundary does not carry it
# yet.
import std/[algorithm, json, strutils]
import ast, ast_ops, modules, diagnostics, semantics, typecheck_util
import mock_surface
import ast_query, codegen_common

const IfaceSchema* = 0
  ## The report's version. 0 = unstable (D8): golden tests pin it; it becomes
  ## 1, a contract user templates may rely on, once the C-header and Kotlin
  ## templates have both used it.

type
  Boundary = tuple[node: JsonNode, why: string]
    ## A type as the boundary carries it, or (node = nil) why it does not.

proc scalar(name: string): JsonNode =
  ## The boundary kind of a primitive type name; nil when it is not one.
  case name
  of "int": %*{"kind": "int", "bits": 64, "signed": true}
  of "i8", "i16", "i32", "i64":
    %*{"kind": "int", "bits": parseInt(name[1 .. ^1]), "signed": true}
  of "u8", "u16", "u32", "u64":
    %*{"kind": "int", "bits": parseInt(name[1 .. ^1]), "signed": false}
  of "f32": %*{"kind": "float", "bits": 32}
  of "f64": %*{"kind": "float", "bits": 64}
  of "bool": %*{"kind": "bool"}
  of "str": %*{"kind": "str"}
  of "void": %*{"kind": "void"}
  else: nil

proc boundary(t: Type): Boundary =
  ## `t` as the boundary carries it (schema 0: scalars, `str`, `Seq[u8]`).
  ## Every node keeps Tuck's own spelling, so a generator that must convert
  ## (`int` vs `i64` are one C kind, two Tuck types) needs nothing else.
  if t == nil: return (%*{"kind": "void", "spelled": "void"}, "")
  var node: JsonNode = nil
  case t.kind
  of tkNamed: node = scalar(t.name)
  of tkApp:
    if t.base != nil and t.base.kind == tkNamed and t.base.name == "Seq" and
       t.args.len == 1 and t.args[0].kind == tkNamed and t.args[0].name == "u8":
      node = %*{"kind": "bytes"}
  of tkTuple, tkFunc, tkRecord, tkSum, tkUnion, tkEffect, tkRename: discard
  if node == nil:
    return (nil, "type `" & typeName(t) & "` does not cross the C boundary yet")
  node["spelled"] = %typeName(t)
  (node, "")

proc isFallible(t: Type): bool =
  t != nil and t.kind == tkApp and t.base != nil and t.base.kind == tkNamed and
    t.base.name == "!"

proc effectNames(d: Decl): seq[string] =
  for m in d.fnEffects: result.add effectName(m)
  result.sort()

const ImpureMarkers = {emIo, emIoNet, emIoFs, emIoClock, emIoConsole, emIoSys,
                       emMayBlock, emUnsafe, emIrq}
  ## A fn declaring none of these touches nothing outside its arguments: the
  ## effect discipline requires the declaration (ROADMAP "Effects §3.7").

proc exportOf(module: string, d: Decl): Boundary =
  ## `d` as an export entry, or why it cannot be one.
  case d.kind
  of dkTask: return (nil, "a task does not cross the C boundary yet")
  of dkActor: return (nil, "an actor does not cross the C boundary yet")
  of dkFn: discard
  else: return (nil, "not a function")
  if d.fnGenerics.len > 0: return (nil, "generic: C has no type parameters")
  if d.isExtern: return (nil, "an extern: its body is not Tuck's to export")
  if d.fnBody == nil: return (nil, "no body (pending)")
  var params = newJArray()
  for p in d.fnParams:
    let b = boundary(p.typ)
    if b.node == nil: return (nil, "parameter `" & p.name & "`: " & b.why)
    params.add %*{"name": p.name, "type": b.node}
  let fails = isFallible(d.fnReturnType) or d.fnErrorTypes.len > 0
  let res = boundary(if isFallible(d.fnReturnType): d.fnReturnType.args[0]
                     else: d.fnReturnType)
  if res.node == nil: return (nil, "result: " & res.why)
  var blocking = false
  var pure = true
  for m in d.fnEffects:
    if m == emMayBlock: blocking = true
    if m in ImpureMarkers: pure = false
  let name = writtenName(d)
  (%*{"name": name, "symbol": "tuck_" & module & "_" & name,
      "params": params, "result": res.node, "effects": %effectNames(d),
      "blocking": blocking, "pure": pure, "fails": fails}, "")

proc importOf(e: MockEntry): JsonNode =
  ## A reachable extern of the program's own, with who provides it.
  let d = e.decl
  var params = newJArray()
  for p in d.fnParams:
    let b = boundary(p.typ)
    params.add %*{"name": p.name,
                  "type": (if b.node != nil: b.node else: %*{"kind": "unsupported", "spelled": typeName(p.typ)})}
  let r = boundary(d.fnReturnType)
  let provider = if d.externHeader != "" or d.externLib != "": "c"
                 elif d.externImpl.len > 0: "backend"
                 else: "host"
  result = %*{"name": writtenName(d), "module": e.module, "provider": provider,
              "params": params,
              "result": (if r.node != nil: r.node else: %*{"kind": "unsupported", "spelled": typeName(d.fnReturnType)}),
              "effects": %effectNames(d)}
  if d.externHeader != "": result["header"] = %d.externHeader
  if d.externLib != "": result["lib"] = %d.externLib

proc fail(code: DiagCode, msg: string, sp: Span)

proc hostProblem(i: JsonNode, d: Decl, root: string): string =
  ## Why a host import cannot be bound (TK-LB03), or "".
  if i["module"].getStr != root:
    return "it is declared in module `" & i["module"].getStr & "`; a host " &
      "function goes in the root module, `" & root & "`, for now"
  if "io" notin effectNames(d):
    return "it is not marked [io]: it runs the app's code"
  if isFallible(d.fnReturnType): return "it returns !T, which a host function cannot yet"
  for p in i["params"]:
    if p["type"]["kind"].getStr == "unsupported":
      return "parameter `" & p["name"].getStr & "` is a `" &
        p["type"]["spelled"].getStr & "`, which the boundary does not carry"
  if i["result"]["kind"].getStr == "unsupported":
    return "its result is a `" & i["result"]["spelled"].getStr &
      "`, which the boundary does not carry"
  ""

proc fail(code: DiagCode, msg: string, sp: Span) =
  var err = newException(SemanticError, withCode(code, msg))
  err.line = sp.line
  err.col = sp.col
  raise err

proc publicList(m: Module): (bool, seq[string]) =
  ## Whether the module has a `public:` block, and the names it lists.
  for d in m.decls:
    if d != nil and d.kind == dkPublic:
      result[0] = true
      result[1].add d.publicNames

type Surface = object
  ## What the entry module's public names come to: exports, skips, and the
  ## implicit skips TK-LB02 names.
  exports, skipped: JsonNode
  implicitSkips: seq[string]
  firstSkip: Span

proc isPublicDecl(d: Decl, explicit: bool, listed: seq[string]): bool =
  ## A top-level declaration of the module's own that `public:` exposes.
  if d == nil or d.origin != NoModule: return false
  if d.kind in {dkPublic, dkImport, dkExpr, dkStaticAssert, dkWhen}: return false
  if writtenName(d) == "": return false
  not explicit or writtenName(d) in listed or d.name in listed

proc errorsOf(m: Module, module: string, d: Decl): JsonNode =
  ## The errors a failing export can return, by name with the status code the
  ## C function returns for each (`ast_query.errIdCode`, the runtime's hash),
  ## so a binding can turn a code back into the error's name.
  result = newJArray()
  for enumName in d.fnErrorTypes:
    for t in m.decls:
      if t == nil or t.kind != dkType or t.writtenName != enumName or
         t.typeBody == nil or t.typeBody.kind != tkSum: continue
      for v in t.typeBody.variants:
        let id = errNameFor(m, module, t.name, v.name)
        result.add %*{"name": enumName & "." & v.name, "code": errIdCode(id).int}

proc classify(s: var Surface, m: Module, module: string, d: Decl, explicit: bool) =
  ## `d`, a public name, into the exports or the skips; TK-LB01 when it is a
  ## listed callable that cannot cross.
  let e = exportOf(module, d)
  if e.node != nil:
    if e.node["fails"].getBool: e.node["errors"] = errorsOf(m, module, d)
    s.exports.add e.node
    return
  let name = writtenName(d)
  let callable = d.kind in {dkFn, dkTask, dkActor}
  if explicit and callable:
    fail(dcLbNotExportable, "`" & name & "` is listed in `public:` but cannot " &
      "be a C function: " & e.why & ". Fix: export a plain fn that wraps it, " &
      "or take it out of `public:`", d.span)
  s.skipped.add %*{"name": name, "reason": e.why}
  if callable:
    if s.implicitSkips.len == 0: s.firstSkip = d.span
    s.implicitSkips.add name

proc ifaceReport*(prog: seq[LoadedModule], entryPath: string): JsonNode =
  ## The report for the entry module (the last loaded). Raises SemanticError
  ## (TK-LB01) for a listed callable that cannot cross; warns (TK-LB02) once
  ## for implicit exports left out.
  let entry = prog[^1]
  let (explicit, listed) = publicList(entry.m)
  var s = Surface(exports: newJArray(), skipped: newJArray())
  for d in entry.m.decls:
    if isPublicDecl(d, explicit, listed): s.classify(entry.m, entry.name, d, explicit)
  if s.implicitSkips.len > 0:
    warn(dcLbSkipped, "no `public:` block, so every name is public; left out " &
      "of the C interface: " & s.implicitSkips.join(", ") &
      " (`tuck iface` lists why). Fix: a `public:` block naming the interface",
      s.firstSkip.line, s.firstSkip.col)
  var imports = newJArray()
  var host = false
  for e in mockSurface(prog, entryPath, ""):
    if not e.own: continue
    let i = importOf(e)
    if i["provider"].getStr == "host":
      let why = hostProblem(i, e.decl, entry.name)
      if why != "":
        fail(dcLbHost, "`" & i["name"].getStr & "` is supplied by the app " &
          "(an extern with no C binding), but " & why, e.decl.span)
      host = true
    imports.add i
  var lifecycle = %*{"init": "tuck_" & entry.name & "_init"}
  if host: lifecycle["install"] = %("tuck_" & entry.name & "_install")
  %*{"schema": IfaceSchema, "module": entry.name, "exports": s.exports,
     "imports": imports, "types": newJArray(), "skipped": s.skipped,
     "lifecycle": lifecycle}

proc typeText(t: JsonNode): string =
  case t["kind"].getStr
  of "int": (if t["signed"].getBool: "i" else: "u") & $t["bits"].getInt
  of "float": "f" & $t["bits"].getInt
  of "unsupported": t["spelled"].getStr
  else: t["kind"].getStr

proc sigText(e: JsonNode): string =
  var ps: seq[string]
  for p in e["params"]: ps.add p["name"].getStr & ": " & typeText(p["type"])
  result = e["name"].getStr & "(" & ps.join(", ") & ") -> " &
           (if e{"fails"} != nil and e["fails"].getBool: "!" else: "") &
           typeText(e["result"])
  var effs: seq[string]
  for x in e["effects"]: effs.add x.getStr
  if effs.len > 0: result.add " [" & effs.join(", ") & "]"

proc ifaceText*(r: JsonNode): string =
  ## The report for a person: one line per entry, boundary kinds spelled the
  ## way C sizes them (`i64`, `u8`, `f32`).
  result = "# interface of " & r["module"].getStr & " (schema " &
           $r["schema"].getInt & "): " & $r["exports"].len & " export(s), " &
           $r["imports"].len & " import(s), " & $r["skipped"].len & " skipped\n"
  for e in r["exports"]:
    var notes: seq[string]
    if e["pure"].getBool: notes.add "pure"
    if e["blocking"].getBool: notes.add "blocking"
    result.add "export  " & sigText(e) & "    # " & e["symbol"].getStr &
               (if notes.len > 0: " (" & notes.join(", ") & ")" else: "") & "\n"
  for i in r["imports"]:
    result.add "import  " & sigText(i) & "    # " & i["provider"].getStr &
               (if i{"lib"} != nil: " lib " & i["lib"].getStr else: "") & "\n"
  for s in r["skipped"]:
    result.add "skipped " & s["name"].getStr & ": " & s["reason"].getStr & "\n"
