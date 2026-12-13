# compiler/h2tuck.nim — `tuck h2tuck`: a C header as Tuck extern declarations
# (docs/android/DESIGN.md §6, step 4).
#
# No C parser of our own: clang reads the header (macros, includes, `#if`s)
# and dumps its AST as JSON (`-Xclang -ast-dump=json`). This module turns
# that into the SAME interface report `tuck iface` writes — the header's
# functions as `imports` with `provider: "c"`, its types under `types` — and
# `templates/tuck-extern` prints it as an `extern [c, ...]` block. Report
# first, text second, so the round trip
#
#     app.tuck -> report -> c-header template -> app.h -> h2tuck -> report'
#
# can compare the two reports field by field.
#
# What maps (the FFI LANGUAGE-OVERVIEW §13 already has):
#   C integers, float/double, bool   iN / uN (LP64: long is 64 bits), f32/f64
#   a struct of such fields          `type P = {x: i32, y: i32}`, by value
#   an enum                          `type Op = {A = 10, B = 20}`, values kept
#   a function-pointer typedef       `fnsig BinOp = {p0: i32, p1: i32} -> i32`
#   a pointer to an incomplete type  an opaque handle, `type Counter = {}`
#   `const char*` parameter          `cstring` (never a result: the pointer rule)
# What does not, listed under `skipped` with the reason rather than guessed:
# variadic functions, other pointers (out-parameters, arrays, a pointer to a
# struct with fields), unions, bitfields, a returned `char*`.
#
# A header `tuck gen --with:c-header` wrote says more in a doc comment per
# function, `tuck-sig: fails effects=io,may_block`, which this reads back:
# the effects, and that the function is a Tuck `!T` (an int32 status plus the
# value through its last `out` pointer). Any other header's functions are
# declared `[io]`: what a C function touches is unknowable from its
# prototype, and the effect system must not be told "nothing" by default
# (`--pure` says so for a header known to be pure).
import std/[json, os, osproc, strutils, tables, sets, algorithm]
import ../lexer

type
  H2Error* = object of ValueError

  H2Options* = object
    header*: string         ## the .h to read
    headerSpelling*: string ## how the extern names it ("" = its file name)
    lib*: string            ## `lib:` of the extern block ("" = none)
    pure*: bool             ## no `[io]` default
    clangArgs*: seq[string] ## -I..., -D..., --target=...

  Scan = object
    typedefs: Table[string, string]    ## name -> its canonical C type
    tagOf: Table[string, string]       ## typedef name -> tag decl id
    tags: Table[string, JsonNode]      ## decl id -> RecordDecl / EnumDecl
    tagByName: Table[string, string]   ## `struct X` / `enum X` name -> id
    fnPtrs: Table[string, string]      ## typedef name -> `R (*)(A, B)`
    types: JsonNode                    ## the report's `types`, in order
    declared: HashSet[string]          ## names already in `types`
    failing: HashSet[string]           ## names that could not be declared
    skipped: JsonNode

const Builtins = {
  "char": "i8", "signed char": "i8", "unsigned char": "u8",
  "short": "i16", "unsigned short": "u16", "int": "i32", "unsigned int": "u32",
  "long": "i64", "unsigned long": "u64", "long long": "i64",
  "unsigned long long": "u64", "float": "f32", "double": "f64",
  "_Bool": "bool", "bool": "bool", "void": "void"}.toTable

iterator kids(n: JsonNode): JsonNode =
  ## A clang node's `inner` children; none when it has no such field.
  if n != nil and n{"inner"} != nil:
    for c in n["inner"]: yield c

proc scalarNode(spelled: string): JsonNode =
  ## A Tuck scalar spelling as a report type node.
  case spelled
  of "void": %*{"kind": "void", "spelled": "void"}
  of "bool": %*{"kind": "bool", "spelled": "bool"}
  of "f32", "f64": %*{"kind": "float", "bits": parseInt(spelled[1 .. ^1]), "spelled": spelled}
  else: %*{"kind": "int", "bits": parseInt(spelled[1 .. ^1]),
           "signed": spelled[0] == 'i', "spelled": spelled}

proc bare(c: string): string =
  ## A C type with its qualifiers and tag keywords dropped.
  var s = " " & c.strip & " "
  for q in [" const ", " volatile ", " restrict ", " __restrict "]:
    s = s.replace(q, " ")
  s = s.strip
  for tag in ["struct ", "enum ", "union "]:
    if s.startsWith(tag): s = s[tag.len .. ^1]
  s.strip

proc tuckName*(c: string, lowerFirst: bool): string =
  ## A C name as a legal Tuck name: a fn or field starts lower-case, and a
  ## reserved word gets a trailing `C`.
  result = c
  if lowerFirst and result.len > 0 and result[0] in {'A' .. 'Z'}:
    result[0] = toLowerAscii(result[0])
  if isReservedWord(result): result.add "C"

proc splitTop(s: string): seq[string] =
  ## `s` split on commas outside parentheses.
  var depth = 0
  var cur = ""
  for c in s:
    case c
    of '(': inc depth; cur.add c
    of ')': dec depth; cur.add c
    of ',':
      if depth == 0: result.add cur.strip; cur = ""
      else: cur.add c
    else: cur.add c
  if cur.strip != "": result.add cur.strip

proc splitFnType(t: string): (string, seq[string]) =
  ## `R (A, B)` or `R (*)(A, B)` into R and [A, B]; `(void)` is no params.
  let close = t.rfind(')')
  var depth = 0
  var open = -1
  for i in countdown(close, 0):
    if t[i] == ')': inc depth
    elif t[i] == '(':
      dec depth
      if depth == 0: open = i; break
  if open < 0: raise newException(H2Error, "not a function type: " & t)
  var ret = t[0 ..< open].strip
  if ret.endsWith("(*)"): ret = ret[0 ..< ret.len - 3].strip
  let args = splitTop(t[open + 1 ..< close])
  (ret, (if args == @["void"]: @[] else: args))

proc canonical(s: Scan, c: string): string =
  ## A C type with typedefs to plain types followed to the end.
  var t = bare(c)
  var guard = 0
  while t in s.typedefs and t notin s.tagOf and t notin s.fnPtrs and guard < 32:
    t = bare(s.typedefs[t])
    inc guard
  t

proc typeNode(s: var Scan, c: string, isParam: bool): (JsonNode, string)

proc declareRecord(s: var Scan, name: string, rec: JsonNode): string =
  ## `type NAME = {fields}` into `types`; "" or why it cannot be.
  if rec{"tagUsed"}.getStr == "union": return "a union"
  if not rec{"completeDefinition"}.getBool: return "incomplete"
  var fields = newJArray()
  var fieldDecls: seq[JsonNode]
  for f in kids(rec):
    if f["kind"].getStr == "FieldDecl": fieldDecls.add f
  for i, f in fieldDecls:
    if f{"isBitfield"}.getBool: return "a bitfield `" & f{"name"}.getStr & "`"
    let (n, why) = s.typeNode(f["type"]["qualType"].getStr, false)
    if n == nil: return "field `" & f{"name"}.getStr & "`: " & why
    fields.add %*{"name": tuckName(f{"name"}.getStr, true), "type": n,
                  "last": i == fieldDecls.high}
  s.types.add %*{"name": name, "kind": "record", "isRecord": true, "fields": fields}
  ""

proc declareEnum(s: var Scan, name: string, en: JsonNode) =
  var values = newJArray()
  var next = 0
  var consts: seq[JsonNode]
  for c in kids(en):
    if c["kind"].getStr == "EnumConstantDecl": consts.add c
  for i, c in consts:
    for x in kids(c):
      if x{"value"} != nil: next = parseInt(x["value"].getStr)
    values.add %*{"name": c["name"].getStr, "value": next, "last": i == consts.high}
    inc next
  s.types.add %*{"name": name, "kind": "enum", "isEnum": true, "values": values}

proc declareFnSig(s: var Scan, name, sig: string): string =
  let (ret, args) = splitFnType(sig)
  var params = newJArray()
  for i, a in args:
    let (n, why) = s.typeNode(a, true)
    if n == nil: return "parameter " & $i & ": " & why
    params.add %*{"name": "p" & $i, "type": n, "last": i == args.high}
  let (r, why) = s.typeNode(ret, false)
  if r == nil: return "result: " & why
  s.types.add %*{"name": name, "kind": "fnsig", "isFnSig": true,
                 "params": params, "result": r, "hasParams": args.len > 0}
  ""

proc named(s: var Scan, name: string, declare: proc (s: var Scan): string): (JsonNode, string) =
  ## A reference to type `name`, declaring it the first time.
  if name in s.failing: return (nil, "type `" & name & "` is skipped")
  if name notin s.declared:
    s.declared.incl name
    let why = declare(s)
    if why != "":
      s.failing.incl name
      s.skipped.add %*{"name": name, "reason": why}
      return (nil, "type `" & name & "` is skipped")
  (%*{"kind": "named", "spelled": name}, "")

proc tagFor(s: Scan, name: string): JsonNode =
  if name in s.tagOf: s.tags.getOrDefault(s.tagOf[name])
  elif name in s.tagByName: s.tags.getOrDefault(s.tagByName[name])
  else: nil

proc pointerNode(s: var Scan, c: string, isParam: bool): (JsonNode, string) =
  let target = bare(c[0 ..< c.rfind('*')])
  if target in ["char", "signed char", "unsigned char"] or s.canonical(target) == "char":
    if isParam: return (%*{"kind": "cstring", "spelled": "cstring"}, "")
    return (nil, "a returned `char*` (its lifetime is C's: wrap it in an impl " &
                 "module that copies it, LANGUAGE-OVERVIEW §13)")
  let tag = s.tagFor(target)
  if tag != nil and tag["kind"].getStr == "RecordDecl" and
     not tag{"completeDefinition"}.getBool:
    return s.named(target, proc (s: var Scan): string =
      s.types.add %*{"name": target, "kind": "opaque", "isOpaque": true}
      "")
  (nil, "a pointer `" & c.strip & "`")

proc typeNode(s: var Scan, c: string, isParam: bool): (JsonNode, string) =
  ## `c` as a report type node, declaring the types it needs; nil and why
  ## when the FFI cannot carry it.
  let b = bare(c)
  if b.endsWith("*"): return s.pointerNode(b, isParam)
  if b in ["TuckStr", "TuckBytes"]:
    return (%*{"kind": (if b == "TuckStr": "str" else: "bytes"), "spelled": b}, "")
  if b in s.fnPtrs:
    let sig = s.fnPtrs[b]
    return s.named(b, proc (s: var Scan): string = s.declareFnSig(b, sig))
  let tag = s.tagFor(b)
  if tag != nil:
    if tag["kind"].getStr == "EnumDecl":
      return s.named(b, proc (s: var Scan): string =
        s.declareEnum(b, tag)
        "")
    return s.named(b, proc (s: var Scan): string = s.declareRecord(b, tag))
  let canon = s.canonical(b)
  if canon in Builtins: return (scalarNode(Builtins[canon]), "")
  (nil, "type `" & c.strip & "`")

proc linkTypedef(s: var Scan, d: JsonNode) =
  ## A TypedefDecl into the tables: what it names, by tag or by type.
  let name = d["name"].getStr
  let t = d["type"]
  s.typedefs[name] = t{"desugaredQualType"}.getStr(t["qualType"].getStr)
  if "(*)" in t["qualType"].getStr: s.fnPtrs[name] = t["qualType"].getStr
  var stack = @[d]
  while stack.len > 0:
    let n = stack.pop
    let decl = n{"decl"}
    if decl != nil and decl{"kind"}.getStr in ["RecordDecl", "EnumDecl"]:
      s.tagOf[name] = decl["id"].getStr
      return
    for c in kids(n): stack.add c

proc sigNote(fn: JsonNode): string =
  ## The text after `tuck-sig:` in the function's doc comment, or "".
  var stack = @[fn]
  while stack.len > 0:
    let n = stack.pop
    if n{"kind"}.getStr == "TextComment":
      let t = n{"text"}.getStr
      let at = t.find("tuck-sig:")
      if at >= 0: return t[at + "tuck-sig:".len .. ^1].strip
    for c in kids(n): stack.add c
  ""

proc noteEffects(note: string, pure: bool): JsonNode =
  ## The effects a `tuck-sig:` note names; with no note, `[io]` unless the
  ## header was declared pure — a C function can do anything.
  result = if pure or note != "": newJArray() else: %["io"]
  for w in note.splitWhitespace:
    if w.startsWith("effects="):
      for e in w["effects=".len .. ^1].split(','):
        if e != "": result.add %e

proc failsResult(parms: var seq[JsonNode]): string =
  ## A Tuck `!T`: the int32 status is the C result; T is the last `out`
  ## pointer's target (taken off the parameters), or void without one.
  if parms.len == 0 or parms[^1]{"name"}.getStr != "out": return "void"
  let q = parms.pop()["type"]["qualType"].getStr
  q[0 ..< q.rfind('*')]

proc importOf(s: var Scan, fn: JsonNode, opts: H2Options): (JsonNode, string) =
  ## One FunctionDecl as an import entry, or why it is skipped.
  if fn{"variadic"}.getBool: return (nil, "variadic")
  let cname = fn["name"].getStr
  var parms: seq[JsonNode]
  for c in kids(fn):
    if c["kind"].getStr == "ParmVarDecl": parms.add c
  let note = sigNote(fn)
  let fails = "fails" in note.splitWhitespace
  let ret = if fails: failsResult(parms)
            else: splitFnType(fn["type"]["qualType"].getStr)[0]
  var params = newJArray()
  for i, p in parms:
    let pname = p{"name"}.getStr("p" & $i)
    let (n, why) = s.typeNode(p["type"]["qualType"].getStr, true)
    if n == nil: return (nil, "parameter `" & pname & "`: " & why)
    params.add %*{"name": tuckName(pname, true), "type": n}
  let (r, why) = s.typeNode(ret, false)
  if r == nil: return (nil, "result: " & why)
  (%*{"name": tuckName(cname, true), "symbol": cname, "provider": "c",
      "params": params, "result": r, "effects": noteEffects(note, opts.pure),
      "fails": fails}, "")

proc inMainFile(d: JsonNode, current: var string, main: string): bool =
  ## Whether a top-level decl is written in the header itself; clang names a
  ## decl's file only when it differs from the previous decl's.
  let loc = d{"loc"}
  if loc != nil:
    let at = if loc{"expansionLoc"} != nil: loc["expansionLoc"] else: loc
    if at{"file"} != nil: current = at["file"].getStr
  current != "" and sameFile(current, main)

proc clangAst*(opts: H2Options): JsonNode =
  ## The header's AST, from clang.
  let clang = findExe("clang")
  if clang == "":
    raise newException(H2Error, "clang is not installed (`tuck droid doctor` " &
      "names what each step needs)")
  var args = @["-Xclang", "-ast-dump=json", "-fsyntax-only", "-x", "c"]
  args.add opts.clangArgs
  args.add opts.header
  let (output, rc) = execCmdEx(quoteShellCommand(@[clang] & args))
  if rc != 0:
    raise newException(H2Error, "clang could not read " & opts.header & ":\n" &
      output[0 ..< min(output.len, 2000)])
  parseJson(output)

proc h2report*(ast: JsonNode, opts: H2Options): JsonNode =
  ## The interface report of the header `ast` came from.
  var s = Scan(types: newJArray(), skipped: newJArray())
  for d in ast["inner"]:
    case d["kind"].getStr
    of "TypedefDecl": s.linkTypedef(d)
    of "RecordDecl", "EnumDecl":
      s.tags[d["id"].getStr] = d
      if d{"name"}.getStr != "":
        # A completed definition replaces the forward declaration.
        if d["name"].getStr notin s.tagByName or d{"completeDefinition"}.getBool:
          s.tagByName[d["name"].getStr] = d["id"].getStr
    else: discard
  var imports = newJArray()
  var current = ""
  for d in ast["inner"]:
    if not inMainFile(d, current, opts.header): continue
    if d["kind"].getStr != "FunctionDecl" or d{"isImplicit"}.getBool: continue
    if d{"storageClass"}.getStr == "static": continue
    let (entry, why) = s.importOf(d, opts)
    if entry == nil:
      s.skipped.add %*{"name": d["name"].getStr, "reason": why}
      continue
    entry["header"] = %(if opts.headerSpelling != "": opts.headerSpelling
                        else: opts.header.extractFilename)
    if opts.lib != "": entry["lib"] = %opts.lib
    imports.add entry
  %*{"schema": 0, "module": opts.header.extractFilename.changeFileExt(""),
     "exports": [], "imports": imports, "types": s.types, "skipped": s.skipped,
     "source": {"header": opts.header.extractFilename}}

proc tuckText*(report: JsonNode, opts: H2Options, templateDir: string,
               render: proc (tpl: string, data: JsonNode): string): string =
  ## The report as a Tuck module: what `templates/tuck-extern` prints. An
  ## import only a Tuck library's header has (a `TuckStr`, a `!T`) is moved
  ## to `skipped`: Tuck code calls that library by importing its module.
  var data = report.copy
  var kept = newJArray()
  for i in data["imports"]:
    var why = ""
    if i["fails"].getBool: why = "a Tuck `!T` export"
    for p in i["params"]:
      if p["type"]["kind"].getStr in ["str", "bytes"]: why = "a Tuck `" & p["type"]["spelled"].getStr & "`"
    if i["result"]["kind"].getStr in ["str", "bytes"]: why = "a Tuck `" & i["result"]["spelled"].getStr & "`"
    if why != "":
      data["skipped"].add %*{"name": i["name"].getStr,
        "reason": why & ": import the Tuck module instead"}
      continue
    let n = i["params"].len
    for k in 0 ..< n: i["params"][k]["last"] = %(k == n - 1)
    i["hasParams"] = %(n > 0)
    var bracket: seq[string]
    for e in i["effects"]: bracket.add e.getStr
    if i["name"].getStr != i["symbol"].getStr:
      bracket.add "emit: \"" & i["symbol"].getStr & "\""
    i["bracket"] = %(if bracket.len > 0: " [" & bracket.join(", ") & "]" else: "")
    kept.add i
  data["imports"] = kept
  data["hasImports"] = %(kept.len > 0 or data["types"].len > 0)
  data["headerSpelling"] = %(if opts.headerSpelling != "": opts.headerSpelling
                             else: opts.header.extractFilename)
  data["libClause"] = %(if opts.lib != "": ", lib: \"" & opts.lib & "\"" else: "")
  data["hasSkipped"] = %(data["skipped"].len > 0)
  render(readFile(templateDir / "module.tuck.mustache"), data)
