# compiler/c_sources.nim — the C files a program brings along.
#
# `extern [c, header: "x.h", lib: "x.c"]` names a C source beside the module
# that declares it. Nim compiles it itself; Odin and D link the object built
# here. Which files those are is one question with one answer, for every module
# of the program: each backend once asked the entry module alone, so a library
# wrapping a C file linked on Nim only (#352).
import std/[os, osproc, strutils]
import ast, modules, module_ids, name_prefix

type CSource* = tuple[home: ModuleId, dir, file, header: string]
  ## The module naming it, that module's folder, and the paths as written.

proc shimIncludeDir*(): string =
  ## The runtime's C folder, on the include path of every compile of such a
  ## file: a shim includes `tuck_handles.h` from there, whichever backend
  ## builds it.
  getAppDir() / "compiler" / "tuckrt_c"

proc cSources*(prog: seq[LoadedModule]): seq[CSource] =
  ## Each C source of the program once, in module order, the entry's last.
  for lm in prog:
    for d in lm.m.decls:
      if d == nil or d.kind != dkExtern: continue
      for f in d.mixinMembers:
        if f.kind != dkFn or not f.isExtern or splitFile(f.externLib).ext != ".c": continue
        let one = (lm.m.id, parentDir(lm.path), f.externLib, f.externHeader)
        if one notin result: result.add one

proc linkedLibs*(path: string): seq[string] =
  ## What a C file's `#pragma comment(lib, "z")` lines ask the link for: the
  ## one way a C file a program brings says which libraries it needs, read the
  ## same for every backend (a shim for std.db links sqlite3 this way).
  const Mark = "#pragma comment(lib, \""
  if not fileExists(path): return
  for line in readFile(path).splitLines:
    if line.startsWith(Mark): result.add line[Mark.len ..< line.rfind('"')]

proc cLibraries*(prog: seq[LoadedModule]): seq[string] =
  ## The libraries the program's own C files ask for, each once.
  for s in prog.cSources:
    for lib in linkedLibs(s.dir / s.file):
      if lib notin result: result.add lib

proc buildCObjects*(prog: seq[LoadedModule], outDir, compile: string): seq[string] =
  ## The object of each, made by the command `compile`. The entry's go in
  ## `outDir`, an imported module's in its own folder there, where Odin's
  ## `foreign import` looks and where two modules' `shim.c` stay apart.
  for s in prog.cSources:
    let src = s.dir / s.file
    if not fileExists(src): continue
    let home = if s.home == prog[^1].m.id: outDir else: outDir / ("mod_" & moduleSlug(s.home))
    let obj = home / s.file.changeFileExt("o")
    if obj in result: continue
    createDir(obj.parentDir)
    if execCmd(compile & " " & quoteShell(src) & " -o " & quoteShell(obj)) != 0:
      raise newException(IOError, "failed to compile C source " & src)
    result.add obj
