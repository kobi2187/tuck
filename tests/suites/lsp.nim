## `tuck-lsp` (tools/lsp/): the language server, asked what an editor asks.
##
## The whole conversation goes in on stdin and the answers are read back, so
## what is asserted is the protocol an editor sees. The server is built beside
## `tuck`, whose std/ it reads, by the runner; that is why the verb is vBuild.
import std/[json, os, strutils]
import ../harness

const App = """
import shapes

## How big.
fn pick({n: int}) -> int:
  let half = n /i 2
  return half

fn main() -> int:
  let b = {w: 3} box
  return {n: b.w} pick
"""

const Shapes = """
type Box:
  w: int

fn box({w: int}) -> Box:
  return {w: w} Box
"""

proc frame(j: JsonNode): string =
  let body = $j
  "Content-Length: " & $body.len & "\r\n\r\n" & body

proc note(name: string, params: JsonNode): string =
  frame(%*{"jsonrpc": "2.0", "method": name, "params": params})

proc opened(path, text: string): string =
  note("textDocument/didOpen", %*{"textDocument": {"uri": "file://" & path,
       "languageId": "tuck", "version": 1, "text": text}})

proc changed(path, text: string): string =
  note("textDocument/didChange", %*{"textDocument": {"uri": "file://" & path, "version": 2},
       "contentChanges": [{"text": text}]})

proc asked(id: int, name, path: string, line, character: int): string =
  frame(%*{"jsonrpc": "2.0", "id": id, "method": name, "params": {
    "textDocument": {"uri": "file://" & path},
    "position": {"line": line, "character": character}}})

proc answers(text: string): seq[JsonNode] =
  ## Every message in the server's output.
  var at = 0
  while true:
    let head = text.find("Content-Length: ", at)
    if head < 0: return
    let eol = text.find("\r\n\r\n", head)
    let size = parseInt(text[head + "Content-Length: ".len ..< eol])
    result.add parseJson(text[eol + 4 ..< eol + 4 + size])
    at = eol + 4 + size

proc answerTo(all: seq[JsonNode], id: int): JsonNode =
  for j in all:
    if j.hasKey("id") and j["id"].getInt == id: return j["result"]
  raise newException(ValueError, "no answer to " & $id)

proc marks(all: seq[JsonNode], path: string): JsonNode =
  ## The last diagnostics sent for `path`.
  for j in all:
    if j{"method"}.getStr == "textDocument/publishDiagnostics" and
       j["params"]["uri"].getStr == "file://" & path: result = j["params"]["diagnostics"]
  if result == nil: raise newException(ValueError, "nothing said of " & path)

proc talk(t: var T, script: string): tuple[idx: int, said: seq[JsonNode]] =
  ## Send `script`, between the opening and closing messages.
  const file = "talk.txt"
  if t.phase == pCollect:
    t.addFile file, frame(%*{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {
      "rootUri": "file://" & t.curDir}}) & script & note("exit", newJObject())
  result.idx = t.needCmd(@["sh", "-c", "./tuck-lsp < " & quoteShell(t.curDir / file)], vBuild)
  if t.phase != pCollect and not t.skippedCmd(result.idx):
    result.said = answers(t.resultOf(result.idx)[1])

proc holds(t: var T, name: string, idx: int, good: proc (): bool) =
  if t.phase == pCollect: return
  if t.skippedCmd(idx): t.skip name; return
  let ok = try: good() except CatchableError: false
  if ok: t.ok name else: t.no name, t.resultOf(idx)[1]

proc answersAsked(t: var T) =
  t.src App
  t.addFile "app.tuck", App
  t.addFile "shapes.tuck", Shapes
  let app = t.curDir / "app.tuck"
  let shapes = t.curDir / "shapes.tuck"
  let (idx, said) = t.talk(opened(app, App) &
    asked(1, "textDocument/hover", app, 9, 20) &            # pick, at its call
    asked(2, "textDocument/definition", app, 8, 18) &       # box, in shapes
    asked(3, "textDocument/hover", app, 5, 10) &            # half, a local
    asked(4, "textDocument/definition", app, 5, 10) &
    asked(5, "textDocument/documentSymbol", app, 0, 0) &
    asked(6, "textDocument/hover", app, 9, 15))             # w, a field
  t.holds "a program that checks has no marks", idx, proc (): bool = said.marks(app).len == 0
  t.holds "hover on a call: the fn's signature and the comment above it", idx,
    proc (): bool =
      let text = said.answerTo(1)["contents"]["value"].getStr
      "fn pick({n: int}) -> int" in text and "How big." in text
  t.holds "go to definition crosses into an imported module", idx,
    proc (): bool =
      let at = said.answerTo(2)
      at["uri"].getStr == "file://" & shapes and
        at["range"]["start"] == %*{"line": 3, "character": 3}
  t.holds "hover on a local: its type", idx,
    proc (): bool = "let half: int" in said.answerTo(3)["contents"]["value"].getStr
  t.holds "...and its definition is its binding", idx,
    proc (): bool = said.answerTo(4)["range"]["start"]["line"].getInt == 4
  t.holds "the outline lists the declarations with their extent", idx,
    proc (): bool =
      let ys = said.answerTo(5)
      ys.len == 2 and ys[0]["name"].getStr == "pick" and
        ys[0]["range"]["end"]["line"].getInt == 5
  t.holds "hover on a field: its type", idx,
    proc (): bool = "w: int" in said.answerTo(6)["contents"]["value"].getStr

proc unsavedText(t: var T) =
  ## Nothing here is saved: the disk keeps the program that checks.
  let broken = App.replace("return half", "return \"a\"")
                  .replace("return {n: b.w} pick", "return \"b\"")
  t.src App & "\n"
  t.addFile "app.tuck", App
  t.addFile "shapes.tuck", Shapes
  let app = t.curDir / "app.tuck"
  let shapes = t.curDir / "shapes.tuck"
  let (idx, said) = t.talk(opened(app, App) & changed(app, broken) &
    asked(1, "textDocument/hover", app, 8, 18))
  t.holds "unsaved text is what is checked, and every broken fn is marked", idx,
    proc (): bool =
      let ds = said.marks(app)
      ds.len == 2 and ds[0]["range"]["start"]["line"].getInt == 5 and
        ds[1]["range"]["start"]["line"].getInt == 9 and
        "expects int" in ds[0]["message"].getStr
  t.holds "...and names still answer around the errors", idx,
    proc (): bool = "fn box" in said.answerTo(1)["contents"]["value"].getStr

  t.src App & "\n\n"
  t.addFile "app.tuck", App
  t.addFile "shapes.tuck", Shapes
  let app2 = t.curDir / "app.tuck"
  let shapes2 = t.curDir / "shapes.tuck"
  let (idx2, said2) = t.talk(opened(app2, App) & opened(shapes2, Shapes) &
    changed(shapes2, Shapes.replace("w: int", "wide: int").replace("{w: w}", "{wide: wide}")))
  t.holds "a change in an import checks the open file that uses it", idx2,
    proc (): bool = said2.marks(app2).len > 0
  discard shapes

proc projectFile(t: var T) =
  t.src App & "\n\n\n"
  t.addFile "tuck.toml", "max-complexty = 3\n"
  t.addFile "app.tuck", "fn main() -> int:\n  return 0\n"
  let app = t.curDir / "app.tuck"
  let (idx, said) = t.talk(opened(app, "fn main() -> int:\n  return 0\n"))
  t.holds "a mistake in tuck.toml is marked in tuck.toml", idx,
    proc (): bool =
      "max-complexity" in said.marks(app.parentDir / "tuck.toml")[0]["message"].getStr

proc run*(t: var T) =
  ## Registers the language server assertions.
  t.answersAsked()
  t.unsavedText()
  t.projectFile()
  t.finish()
