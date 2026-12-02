# compiler/codegen/odin/odin_util.nim
#
# Odin-backend helpers that need no OdinCodegenCtx. Split out of
# the Odin emitter, which was the largest file in the compiler.
#
# The seam is the same one used to split the Nim backend: everything here is a
# pure function of its arguments — a string, or a plain AST node — so it sits
# BELOW the backend in the dependency DAG and cannot call back up into
# expression emission. Anything wanting `ctx` (patternValue reading
# ctx.module, armValue reaching genOdinExpr) stays in the odin_* modules, where
# the context lives.
#
# Emission utilities: library specs and error-code literals. (Which declared
# sum owns a variant tag is answered in codegen_common, shared with D.)
import std/strutils
import ../../[ast_query]

proc odinLibSpec*(lib: string): string =
  ## `lib: "..."` -> Odin's `foreign import` spec. A bare name is a system
  ## library; a path rides through as-is. `.c` names vendored SOURCE, which
  ## Odin cannot compile — the Nim backend takes it via {.compile.}, so here it
  ## becomes the object file the project's build is expected to have produced.
  ##
  ## No `lib:` at all — `extern [c, header: "string.h"]` — is the C standard
  ## library, which every C program links anyway; foreignLibAlias names it
  ## `libc`. It used to print `"system:"`, which Odin refuses outright.
  if lib == "": "system:c"
  elif lib.endsWith(".c"): lib[0 ..< lib.len - 2] & ".o"
  elif '/' in lib or lib.endsWith(".a") or lib.endsWith(".so") or lib.endsWith(".o"): lib
  else: "system:" & lib

# repeat/capitalize are NOT here: they are strutils', re-exported by ast_query,
# which this backend already imports. They were private duplicates in
# codegen_odin.nim that local shadowing kept invisible until the split
# widened their scope and Nim reported the ambiguity.

proc errCodeLit*(name: string): string =
  ## An error variant's code as an Odin literal: its stable hash in hex, with
  ## the variant's name in a trailing comment for whoever reads the output.
  "0x" & toHex(errIdCode(name)) & " /* " & name & " */"

# genPatternStr is NOT here either — same story as repeat/capitalize:
# ast_query already exports it.
