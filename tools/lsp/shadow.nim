# tools/lsp/shadow.nim
#
# `tuck ch` over text that is not saved. The checker reads files, so the
# project's folder is mirrored: links to what is saved, and a real file for
# each one the editor holds a newer text of. Only the folders on the way to
# such a file are made; every other folder is one link.
import std/[json, os, osproc, streams, strutils, tables]
import ../../compiler/project_file

type
  Texts* = Table[string, string]   ## path -> the editor's text, where it differs

  Finding* = object
    severity*, code*, message*, path*: string
    line*, col*: int

const Skipped = [".tuck-cache", ".git", ProjectFileName]
  ## Never linked: the checker writes its cache beside a source, and the
  ## project file's settings go on the command line, from its real folder.

proc projectRootOf*(path, workspace: string): string =
  ## The folder mirrored for `path`: its project's, the one the editor has
  ## open, or its own.
  let toml = findProjectFile(path)
  if toml != "": toml.parentDir
  elif workspace != "" and path.isRelativeTo(workspace): workspace
  else: path.parentDir

proc mirror(root, shadow: string, texts: Texts) =
  createDir(shadow)
  for kind, p in walkDir(root):
    let name = p.extractFilename
    if name in Skipped: continue
    var holds = false
    for t in texts.keys:
      if t.isRelativeTo(p): holds = true
    if p in texts: writeFile(shadow / name, texts[p])
    elif kind == pcDir and holds: mirror(p, shadow / name, texts)
    else: createSymlink(p, shadow / name)

proc run(exe: string, args: seq[string]): string =
  ## `exe`'s stdout. Its stderr says the same for a person, and is dropped.
  let p = startProcess("/bin/sh", args = @["-c", "exec \"$0\" \"$@\" 2>/dev/null", exe] & args)
  result = p.outputStream.readAll
  discard p.waitForExit
  p.close

proc findingsOf(output, shadow, root: string): seq[Finding] =
  let j = try: parseJson(output) except JsonParsingError: return
  for d in j{"diagnostics"}.getElems:
    result.add Finding(severity: d["severity"].getStr, code: d["code"].getStr,
      message: d["message"].getStr.replace(shadow, root),
      path: d["path"].getStr.replace(shadow, root),
      line: d["line"].getInt, col: d["col"].getInt)

proc check*(exe, path, workspace: string, texts: Texts): seq[Finding] =
  ## What `tuck ch path` says of the project with `texts` in place of the
  ## files they are the newer text of.
  let flags = try: projectFlags(path, @[]).flags
              except ProjectError as e:
                let toml = findProjectFile(path)
                let parts = e.msg[toml.len + 1 .. ^1].split(": ", 1)
                return @[Finding(severity: "error", path: toml, message: parts[^1],
                                 line: parseInt(parts[0]), col: 1)]
  let args = @["--format:json", "--no-project"] & flags
  if texts.len == 0: return findingsOf(run(exe, @["ch", path] & args), "", "")
  let root = projectRootOf(path, workspace)
  let shadow = getTempDir() / "tuck-lsp-" & $getCurrentProcessId()
  removeDir(shadow)      # links go, never what they point at
  mirror(root, shadow, texts)
  defer: removeDir(shadow)
  var moved: seq[string]
  for a in args: moved.add a.replace(":" & root & "/", ":" & shadow & "/")
  findingsOf(run(exe, @["ch", shadow / path.relativePath(root)] & moved), shadow, root)
