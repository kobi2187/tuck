# tools/lsp/tuck_lsp.nim
#
# The language server: reads the editor's messages from stdin and answers on
# stdout (Language Server Protocol 3.17). See README.md beside it.
import std/[json, os, sets, strutils, tables]
import ../../lexer
import ../../compiler/[ast, deep_stack, diagnostics]
import front, positions, shadow

type Server = object
  tuck: string                       ## the compiler `tuck ch` runs
  workspace: string
  open: Texts                        ## path -> the text the editor shows
  programs: Table[string, Program]   ## the last one that checked, by entry
  shown: Table[string, HashSet[string]]   ## entry -> the files it has marks in
  marks: Table[string, Table[string, seq[Finding]]]  ## file -> entry -> its findings

const
  MaxErrors = 20        ## how many fns are looked at for a second error
  NotFound = -32601

# --- messages -----------------------------------------------------------------

proc send(j: JsonNode) =
  let body = $j
  stdout.write "Content-Length: " & $body.len & "\r\n\r\n" & body
  stdout.flushFile

proc notify(name: string, params: JsonNode) =
  send(%*{"jsonrpc": "2.0", "method": name, "params": params})

proc receive(): JsonNode =
  ## The next message; nil at the end of the input.
  var size = -1
  while true:
    var line: string
    if not stdin.readLine(line): return nil
    line = line.strip
    if line == "": break
    if line.toLowerAscii.startsWith("content-length:"):
      size = parseInt(line.split(':')[1].strip)
  if size < 0: return nil
  var body = newString(size)
  var got = 0
  while got < size:
    let n = stdin.readBuffer(addr body[got], size - got)
    if n <= 0: return nil
    got += n
  parseJson(body)

# --- diagnostics --------------------------------------------------------------

proc unsaved(s: Server): Texts =
  ## The open files whose text is not what is on disk.
  for path, text in s.open:
    if not fileExists(path) or readFile(path) != text: result[path] = text

proc everyFinding(s: Server, entry: string): seq[Finding] =
  ## What `tuck ch` says, then what it says once the fn that failed is a stub,
  ## and so on: the first error of each fn.
  var texts = s.unsaved
  while result.len < MaxErrors:
    let now = check(s.tuck, entry, s.workspace, texts)
    var failed: Finding
    for f in now:
      if f.severity == "error" and failed.message == "": failed = f
      if f notin result: result.add f
    if failed.line == 0: return
    let holed = withoutBody(textOf(texts, failed.path), failed.line)
    if holed == "": return
    texts[failed.path] = holed

proc diagnosticJson(f: Finding, text: string): JsonNode =
  result = %*{"range": wordRange(text, max(f.line, 1), max(f.col, 1)),
              "severity": (if f.severity == "error": 1 else: 2),
              "source": "tuck", "message": f.message}
  if f.code != "": result["code"] = %f.code

proc publish(s: Server, path: string) =
  ## Every open entry's findings in `path`, each once.
  var seen: seq[Finding]
  var ds = newJArray()
  for fs in s.marks.getOrDefault(path).values:
    for f in fs:
      if f in seen: continue
      seen.add f
      ds.add diagnosticJson(f, textOf(s.open, path))
  notify("textDocument/publishDiagnostics", %*{"uri": toUri(path), "diagnostics": ds})

proc setFindings(s: var Server, entry: string, found: seq[Finding]) =
  var touched = s.shown.getOrDefault(entry)
  for p in touched: s.marks[p].del entry
  var now: HashSet[string]
  for f in found:
    var f = f
    if f.path == "": f.path = entry
    now.incl f.path
    s.marks.mgetOrPut(f.path).mgetOrPut(entry).add f
  s.shown[entry] = now
  for p in touched + now + toHashSet([entry]): s.publish(p)

proc refresh(s: var Server, changed: string) =
  ## Check `changed`, and each other open file that imports it.
  for entry in @[changed] & (block:
      var others: seq[string]
      for path, p in s.programs:
        if path == changed or path notin s.open: continue
        for lm in p.mods:
          if lm.path == changed: others.add path
      others):
    let found = s.everyFinding(entry)
    s.setFindings(entry, found)
    var texts = s.open
    var p = analyse(entry, texts)
    for f in found:            # one stub per error leaves the rest to ask about
      if p != nil: break
      let holed = withoutBody(textOf(texts, f.path), f.line)
      if holed == "": continue
      texts[f.path] = holed
      p = analyse(entry, texts)
    if p != nil: s.programs[entry] = p

# --- requests -------------------------------------------------------------------

proc findingAt(s: Server, path: string, line, col: int): Finding =
  for fs in s.marks.getOrDefault(path).values:
    for f in fs:
      let l = lineOf(textOf(s.open, path), line)
      if f.line == line and f.code != "" and wordAt(l, col) == wordAt(l, f.col): return f

proc position(s: Server, params: JsonNode): tuple[path: string, line, col: int] =
  result.path = toPath(params["textDocument"]["uri"].getStr)
  result.line = params["position"]["line"].getInt + 1
  result.col = toColumn(lineOf(textOf(s.open, result.path), result.line),
                        params["position"]["character"].getInt)

proc answerAt(s: Server, params: JsonNode): Answer =
  let at = s.position(params)
  if at.path in s.programs: result = s.programs[at.path].ask(at.path, at.line, at.col, s.open)

proc hover(s: Server, params: JsonNode): JsonNode =
  let a = s.answerAt(params)
  let at = s.position(params)
  var parts: seq[string]
  if a.text != "": parts.add "```tuck\n" & a.text & "\n```"
  if a.about != "": parts.add a.about
  let f = s.findingAt(at.path, at.line, at.col)
  if f.code != "":
    parts.add "**" & f.code & "** " & explanationOf(parseCode(f.code))
  if parts.len == 0: newJNull()
  else: %*{"contents": {"kind": "markdown", "value": parts.join("\n\n")}}

proc definition(s: Server, params: JsonNode): JsonNode =
  let p = s.answerAt(params).place
  if p.line == 0: return newJNull()
  %*{"uri": toUri(p.path),
     "range": rangeJson(textOf(s.open, p.path), p.line, p.col, p.name.len)}

proc symbolKind(k: DeclKind): int =
  ## The protocol's number for the nearest thing it has a picture of.
  case k
  of dkFn, dkTask, dkBind: 12                              # Function
  of dkType, dkFnSig: 23                                   # Struct
  of dkObject, dkActor, dkMixin: 5                         # Class
  of dkInterface, dkGroup, dkSatisfies, dkFulfils: 11      # Interface
  of dkConst: 14                                           # Constant
  of dkRegistry, dkSelect: 24                              # Event
  of dkPool, dkSlab, dkArena, dkRegister, dkBuffer, dkDevice, dkSystem: 19   # Object
  of dkExtern, dkPending, dkWhen, dkPublic, dkErrors, dkResources, dkImport,
     dkStaticAssert, dkExpr: 3                             # Namespace

proc symbolJson(y: Symbol, text: string): JsonNode =
  let ls = lineOf(text, y.last)
  var children = newJArray()
  for c in y.children: children.add symbolJson(c, text)
  %*{"name": y.name, "detail": y.detail, "kind": symbolKind(y.kind),
     "range": {"start": {"line": y.line - 1, "character": 0},
               "end": {"line": y.last - 1, "character": toCharacter(ls, ls.len + 1)}},
     "selectionRange": rangeJson(text, y.line, y.col, y.name.len), "children": children}

proc symbols(s: Server, params: JsonNode): JsonNode =
  let text = textOf(s.open, toPath(params["textDocument"]["uri"].getStr))
  result = newJArray()
  try:
    for y in outline(text): result.add symbolJson(y, text)
  except SyntaxError: discard     # said as a diagnostic

proc initialize(s: var Server, params: JsonNode): JsonNode =
  s.workspace = toPath(params{"rootUri"}.getStr)
  let given = params{"initializationOptions", "tuck"}.getStr
  if given != "": s.tuck = given
  %*{"serverInfo": {"name": "tuck-lsp"},
     "capabilities": {"textDocumentSync": {"openClose": true, "change": 1, "save": true},
                      "hoverProvider": true, "definitionProvider": true,
                      "documentSymbolProvider": true}}

proc answer(s: var Server, name: string, params: JsonNode): JsonNode =
  ## A request's result; nil for one this server does not know.
  case name
  of "initialize": s.initialize(params)
  of "shutdown": newJNull()
  of "textDocument/hover": s.hover(params)
  of "textDocument/definition": s.definition(params)
  of "textDocument/documentSymbol": s.symbols(params)
  else: nil

proc noted(s: var Server, name: string, params: JsonNode) =
  ## A notification: the texts change, and what depends on them is checked.
  let path = toPath(params{"textDocument", "uri"}.getStr)
  if path == "": return
  case name
  of "textDocument/didOpen": s.open[path] = params["textDocument"]["text"].getStr
  of "textDocument/didChange": s.open[path] = params["contentChanges"][^1]["text"].getStr
  of "textDocument/didSave": discard
  of "textDocument/didClose":
    s.open.del path
    s.programs.del path
    s.setFindings(path, @[])
    return
  else: return
  s.refresh(path)

proc serve(s: var Server) =
  while true:
    let msg = receive()
    if msg == nil or msg{"method"}.getStr == "exit": return
    let name = msg{"method"}.getStr
    let params = if msg.hasKey("params"): msg["params"] else: newJObject()
    if not msg.hasKey("id"):
      s.noted(name, params)
      continue
    if name == "": continue       # the editor's answer to a request of ours
    let r = s.answer(name, params)
    if r != nil: send(%*{"jsonrpc": "2.0", "id": msg["id"], "result": r})
    else: send(%*{"jsonrpc": "2.0", "id": msg["id"],
                  "error": {"code": NotFound, "message": "no such method: " & name}})

when isMainModule:
  deepenStack()
  let beside = getAppDir() / "tuck"
  var s = Server(tuck: if fileExists(beside): beside else: "tuck")
  s.serve()
