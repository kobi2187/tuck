# tools/lsp/front.nim
#
# A program checked in memory, from the editor's text, by the compiler's own
# front end: what a name is, where it is declared, and a file's outline.
# Diagnostics are NOT taken from here: `tuck ch` runs steps that are private to
# the driver, and it is the one that must be agreed with (shadow.nim).
import std/[algorithm, os, sets, strutils, tables]
import ../../lexer
import ../../compiler/[ast, ast_ops, ast_query, modules, resolution, semantics,
  typecheck, typecheck_util, import_renames, type_identity, iface_hoist,
  resolve_refs, diagnostics, project_file]
import shadow, positions

type
  Program* = ref object
    mods*: seq[LoadedModule]
    layer: Resolution

  Place* = object
    path*: string
    line*, col*: int
    name*: string

  Answer* = object
    text*: string          ## what hover shows, as Tuck
    about*: string         ## the comment above the declaration
    place*: Place          ## where it is declared; line 0 for nowhere

  Symbol* = object
    name*, detail*: string
    kind*: DeclKind
    line*, col*, last*: int
    children*: seq[Symbol]

proc textOf*(texts: Texts, path: string): string =
  if path in texts: texts[path]
  elif fileExists(path): readFile(path)
  else: ""

# --- loading ------------------------------------------------------------------

proc applyProject(path: string) =
  ## The project's settings that decide which files and blocks are the program.
  projectRoot = ""
  buildTarget = ""
  buildStdlib = ""
  stdlibRoot = ""
  for f in projectFlags(path, @[]).flags:
    if f.startsWith("--root:"): projectRoot = f["--root:".len .. ^1]
    elif f.startsWith("--target:"): buildTarget = f["--target:".len .. ^1]
    elif f.startsWith("--stdlib:"): selectStdlib(f["--stdlib:".len .. ^1])

proc load(entry: string, texts: Texts): seq[LoadedModule] =
  ## The import closure, imports first, as `loadProgram` orders it.
  var seen: HashSet[string]
  var order: seq[LoadedModule]
  proc visit(path: string) =
    if seen.containsOrIncl(path): return
    var m = parseSource(textOf(texts, path))
    let name = path.extractFilename.changeFileExt("")
    m.id = moduleId(name)
    for imp in importsOf(m):
      visit(normalizedPath(absolutePath(resolveImport(path, imp))))
    order.add LoadedModule(name: name, path: path, m: m)
  visit(entry)
  order

proc analyse*(entry: string, texts: Texts): Program =
  ## The checked program, or nil when it does not check.
  try:
    applyProject(entry)
    # A second check in one process reads the first one's notes without this.
    semLayer = newResolution()
    discard takeWarnings()
    var prog = load(entry, texts)
    for lm in prog.mitems: resolveWhenBlocks(lm.m, buildTarget)
    applyImportRenames(prog)
    qualifyCollidingTypes(prog)
    hoistSatisfierData(prog)
    injectImportedTypes(prog)
    composeImportedMixins(prog)
    resolveDeclRefs(prog)
    var mods: seq[tuple[name, path: string, m: Module]]
    for lm in prog: mods.add (lm.name, lm.path, lm.m)
    discard typecheckExpanding(mods)
    for i in 0 ..< prog.len: prog[i].m.decls = mods[i].m.decls
    result = Program(mods: prog, layer: semLayer)
  except CatchableError, Defect:
    result = nil      # `tuck ch` says what is wrong

# --- one fn's error at a time ---------------------------------------------------

proc startsFn(line: string): bool = line.startsWith("fn ") or line.startsWith("task ")

proc spare(line: string): bool = line.strip == "" or line.startsWith("#")

proc withoutBody*(text: string, line: int): string =
  ## `text` with the top-level fn around `line` made a `pending:` stub, every
  ## line keeping its number; "" when there is no such fn. The stub's
  ## `pending:` takes the line above it, blank or a comment.
  var ls = text.splitLines
  var head = min(line, ls.len) - 1
  while head > 0 and (ls[head].strip == "" or ls[head][0] in {' ', '#'}): dec head
  if head < 1 or head == line - 1 or not ls[head].startsFn or
     not ls[head].strip.endsWith(":") or not ls[head - 1].spare: return ""
  ls[head - 1] = "pending:"
  ls[head] = "  " & ls[head].strip[0 .. ^2]
  for i in head + 1 ..< ls.len:
    if ls[i].len > 0 and ls[i][0] != ' ': break
    ls[i] = ""
  ls.join("\n")

# --- what a name is -------------------------------------------------------------

proc paramsText(d: Decl): string =
  var parts: seq[string]
  for p in d.fnParams: parts.add p.name & ": " & signatureType(p.typ)
  if parts.len == 0: "()" else: "({" & parts.join(", ") & "})"

proc fnText(d: Decl): string =
  result = (if d.kind == dkTask: "task " else: "fn ") & writtenName(d) & paramsText(d)
  if d.fnReturnType != nil: result.add " -> " & signatureType(d.fnReturnType)
  var marks: seq[string]
  for m in d.fnEffects: marks.add effectName(m)
  if marks.len > 0: result.add " [" & marks.join(", ") & "]"

proc sourceText(d: Decl, text: string): string =
  ## A declaration that is not a fn, as it is written: its line and what is
  ## under it, up to twelve lines.
  let ls = text.splitLines
  if d.span.line < 1 or d.span.line > ls.len: return writtenName(d)
  result = ls[d.span.line - 1].strip(leading = false)
  let indent = result.len - result.strip(trailing = false).len
  for i in d.span.line ..< min(ls.len, d.span.line + 11):
    let l = ls[i].strip(leading = false)
    if l == "" or l.len - l.strip(trailing = false).len <= indent: break
    result.add "\n" & l

proc commentAbove(text: string, line: int): string =
  let ls = text.splitLines
  var lines: seq[string]
  var i = line - 2
  while i >= 0 and i < ls.len and ls[i].strip.startsWith("#"):
    lines.add ls[i].strip.strip(chars = {'#'}, trailing = false).strip
    dec i
  lines.reverse
  lines.join("\n")

proc homeOf(p: Program, d: Decl): string =
  ## The file declaring `d`, which may be an importer's copy of it.
  for lm in p.mods:
    for x in lm.m.allDecls:
      if x != nil and x.origin == NoModule and
         (x == d or x.id == d.id or (x.kind == d.kind and x.span == d.span and
          writtenName(x) == writtenName(d))): return lm.path

proc answerFor(p: Program, d: Decl, texts: Texts): Answer =
  let home = p.homeOf(d)
  if home == "": return
  let text = textOf(texts, home)
  let line = lineOf(text, d.span.line)
  let at = line.find(writtenName(d))
  result.text = if d.kind in {dkFn, dkTask}: fnText(d) else: sourceText(d, text)
  result.about = commentAbove(text, d.span.line)
  result.place = Place(path: home, line: d.span.line, name: writtenName(d),
                       col: if at >= 0: at + 1 else: d.span.col)

proc spelled(n: Expr): string =
  case n.kind
  of exkVar: writtenName(n)
  of exkField: n.fieldName
  of exkQualified: n.qualName
  of exkSend: n.sendHandler
  of exkActorRef, exkRegisterRef, exkBufferRef, exkRegistryRef, exkPoolRef,
     exkMixinRef, exkSlabRef, exkArenaRef: n.refName
  else: ""

proc enclosing(m: Module, line: int): Decl =
  ## The fn or task whose body `line` is in: the last one to start before it.
  for d in m.allDecls:
    if d != nil and d.kind in {dkFn, dkTask} and d.fnBody != nil and
       d.origin == NoModule and d.span.line <= line and
       (result == nil or d.span.line >= result.span.line): result = d

proc localPlace(p: Program, d: Decl, path, name: string, line: int): Answer =
  ## A `let`, `var`, loop name or parameter of `d`, bound at or before `line`.
  if d == nil: return
  for prm in d.fnParams:
    if prm.name == name:
      result.text = name & ": " & signatureType(prm.typ)
      result.place = Place(path: path, line: prm.span.line, col: prm.span.col, name: name)
  for n in d.fnBody.nodes:
    if n.span.line > line: continue
    if n.kind == exkAssign and n.isDecl and n.target != nil and
       n.target.kind == exkVar and writtenName(n.target) == name:
      let t = if n.declType != nil: n.declType else: p.layer.typeFor(n.assignVal)
      result.text = (if n.isMutable: "var " else: "let ") & name &
                    (if t != nil: ": " & signatureType(t) else: "")
      result.place = Place(path: path, line: n.span.line, col: n.span.col, name: name)
    elif n.kind == exkFor and n.iter != nil and n.iter.kind in {pkVar, pkBind} and
         n.iter.name == name:
      result.text = "for " & name
      result.place = Place(path: path, line: n.span.line, col: n.span.col, name: name)

proc nodeNamed(m: Module, name: string, line, col: int): Expr =
  ## The node on `line` that spells `name`, the nearest to `col`.
  var best = high(int)
  for b in m.bodies:
    for n in b.nodes:
      if n.span.line != line or n.spelled != name: continue
      let away = abs(n.span.col - col)
      if away < best:
        best = away
        result = n

proc declNamed(m: Module, name: string): Decl =
  for d in m.allDecls:
    if d != nil and writtenName(d) == name and d.kind notin {dkImport, dkExpr}: return d

proc declNamed(p: Program, m: Module, name: string): Decl =
  ## `m`'s own, else an imported module's: a fn made a stub has no nodes that
  ## the checker linked.
  result = m.declNamed(name)
  for lm in p.mods:
    if result != nil: return
    if lm.m != m: result = lm.m.declNamed(name)

proc declOf(p: Program, m: Module, n: Expr): Decl =
  ## What the checker linked the node to: a call's callee, else its declaration.
  if n == nil: return
  let c = if p.layer.hasCall(n): p.layer.call(n) else: n
  if c != nil and c.kind == exkCall: result = calleeDecl(p.layer, m, c)
  if result == nil: result = p.layer.declFor(n)
  if result == nil:
    for b in m.bodies:
      for x in b.nodes:
        if x.kind == exkCall and x.callee == n: return calleeDecl(p.layer, m, x)

proc ask*(p: Program, path: string, line, col: int, texts: Texts): Answer =
  ## What the name at `line:col` of `path` is. A local first, as the language
  ## reads it; then what the checker linked; then a declaration of that name.
  semLayer = p.layer
  let (word, start) = wordAt(lineOf(textOf(texts, path), line), col)
  if word == "": return
  for lm in p.mods:
    if lm.path != path: continue
    let n = nodeNamed(lm.m, word, line, start)
    if n == nil or n.kind == exkVar:
      result = localPlace(p, enclosing(lm.m, line), path, word, line)
      if result.place.line > 0: return
    var d = p.declOf(lm.m, n)
    if d == nil and (n == nil or n.kind != exkField): d = p.declNamed(lm.m, word)
    if d != nil: result = p.answerFor(d, texts)
    if result.text != "": return
    let t = if n != nil: p.layer.typeFor(n) else: nil
    if t != nil: result.text = word & ": " & signatureType(t)

# --- the outline ------------------------------------------------------------------

proc lastLine(ls: seq[string], first: int): int =
  ## The last line of what starts on `first`: all that is indented under it.
  proc indent(s: string): int = s.len - s.strip(trailing = false).len
  result = first
  if first > ls.len: return
  let own = indent(ls[first - 1])
  for i in first ..< ls.len:
    if ls[i].strip == "": continue
    if indent(ls[i]) <= own: break
    result = i + 1

proc symbolOf(d: Decl, ls: seq[string]): Symbol =
  result = Symbol(name: writtenName(d), kind: d.kind, line: d.span.line,
                  col: d.span.col, last: lastLine(ls, d.span.line))
  if d.kind in {dkFn, dkTask}: result.detail = paramsText(d)
  let written = ls[d.span.line - 1]
  if result.name == "": result.name = written.strip.strip(chars = {':'})
  let at = written.find(result.name)
  if at >= 0: result.col = at + 1
  for c in d.childDecls:
    if c != nil and c.span.line in 1 .. ls.len: result.children.add symbolOf(c, ls)

proc outline*(text: string): seq[Symbol] =
  ## Every declaration, in source order. Raises SyntaxError.
  let ls = text.splitLines
  for d in parseSource(text).decls:
    if d != nil and d.kind notin {dkImport, dkExpr} and d.span.line in 1 .. ls.len:
      result.add symbolOf(d, ls)
