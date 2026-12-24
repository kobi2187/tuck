# compiler/codegen/nim/nim_os.nim
#
# Does an emitted program use the OS half of the runtime (tuck_rt_os.nim)?
# Asked of the code itself: it is left out only when no name that file declares
# occurs anywhere in it, so a miss is a slower build and never a wrong one.
import std/[os, sets, strutils]

proc wordsOf(text: string): HashSet[string] =
  var i = 0
  while i < text.len:
    if text[i] in IdentStartChars:
      var j = i
      while j < text.len and text[j] in IdentChars: inc j
      result.incl text[i ..< j]
      i = j
    else: inc i

proc declaredIn(source: string): HashSet[string] =
  ## Every routine `source` exports.
  for line in source.splitLines:
    if line.startsWith("proc ") and '*' in line:
      let name = line[5 .. ^1].split({'*', '[', '('})[0]
      if line[5 + name.len] == '*': result.incl name

const osSource = staticRead("../../tuck_rt_os.nim")

proc osDefine*(emitted: openArray[string]): string =
  ## The `nim c` flag that leaves the OS half out of a program made of the files
  ## `emitted`, or "" when one of them needs it, or cannot be read.
  let names = declaredIn(osSource)
  for path in emitted:
    if not fileExists(path): return ""
    if not disjoint(names, wordsOf(readFile(path))): return ""
  " -d:tuckNoOs "
