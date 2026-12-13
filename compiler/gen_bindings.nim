# compiler/gen_bindings.nim — `tuck gen`: the interface report rendered
# through a template folder (docs/android/DESIGN.md §5, step 3).
#
# A template folder holds:
#   NAME.mustache    rendered to NAME (the file name is a template too, so
#                    `{{module}}.h.mustache` writes `app.h`)
#   _NAME.mustache   a partial, `{{> NAME}}` (its final newline dropped)
#   types.json       the folder's type map: for each boundary kind, the
#                    fields its templates read (`{"int64": {"c": "int64_t"}}`)
#
# Before rendering, the report is joined with the type map — every type node
# gets its kind's fields — and given the few facts a logic-less template
# cannot compute itself: which parameter is the last (for separators),
# whether a list is empty, whether a result is void, and `outParam` (the C
# ABI's out pointer of a fallible fn with a value, docs/android/DESIGN.md
# §4a). That is the whole of the logic; the templates only print, and render
# with no HTML escaping, since they write code.
import std/[json, os, strutils, tables, algorithm]
import mustache

type GenError* = object of ValueError

proc kindKey*(t: JsonNode): string =
  ## A type node's key in a type map: `int64`, `uint8`, `float32`, `bool`,
  ## `str`, `bytes`, `void`. One key per C kind, so Tuck's `int` and `i64`
  ## share one entry.
  case t["kind"].getStr
  of "int": (if t["signed"].getBool: "int" else: "uint") & $t["bits"].getInt
  of "float": "float" & $t["bits"].getInt
  else: t["kind"].getStr

proc joinType(t: JsonNode, typeMap: JsonNode, where, folder: string) =
  ## `t` gains its kind's fields from the type map.
  let key = kindKey(t)
  if not typeMap.hasKey(key):
    raise newException(GenError, "template `" & folder & "` has no type `" &
      key & "` (" & where & ", Tuck `" & t{"spelled"}.getStr & "`) in its types.json")
  for k, v in typeMap[key]: t[k] = v
  t["isVoid"] = %(key == "void")

proc prepareEntry(e: JsonNode, typeMap: JsonNode, folder: string) =
  ## One export or import, joined and given its derived facts.
  let n = e["params"].len
  for i in 0 ..< n:
    let p = e["params"][i]
    joinType(p["type"], typeMap, e["name"].getStr & "." & p["name"].getStr, folder)
    p["first"] = %(i == 0)
    p["last"] = %(i == n - 1)
  joinType(e["result"], typeMap, e["name"].getStr & " result", folder)
  e["hasParams"] = %(n > 0)
  let fails = e{"fails"} != nil and e["fails"].getBool
  e["outParam"] = %(fails and not e["result"]["isVoid"].getBool)
  # `a,b` for a one-line note (the c-header's `tuck-sig:`, which h2tuck reads
  # back); a list has no separator syntax of its own in Mustache.
  var effects: seq[string]
  for x in e{"effects"}.getElems: effects.add x.getStr
  e["effectList"] = %effects.join(",")

proc prepare*(report, typeMap: JsonNode, folder: string): JsonNode =
  ## The data a template folder renders: the report, joined and annotated.
  result = report.copy
  for e in result["exports"]: prepareEntry(e, typeMap, folder)
  for i in result["imports"]:
    var skip = false
    for p in i["params"]:
      if p["type"]["kind"].getStr == "unsupported": skip = true
    if i["result"]["kind"].getStr == "unsupported": skip = true
    if not skip: prepareEntry(i, typeMap, folder)
  result["hasExports"] = %(result["exports"].len > 0)
  result["hasImports"] = %(result["imports"].len > 0)

proc templateDir*(name, appDir: string): string =
  ## `--with:NAME`: a built-in folder under templates/, else a path.
  if dirExists(appDir / "templates" / name): appDir / "templates" / name
  elif dirExists(name): name
  else: raise newException(GenError, "no template folder `" & name &
    "` (built in: templates/<name> beside tuck; or a directory path)")

proc genBindings*(report: JsonNode, folder, outDir: string): seq[string] =
  ## Render every template in `folder` into `outDir`; the paths written.
  let mapPath = folder / "types.json"
  let typeMap = if fileExists(mapPath): parseFile(mapPath) else: newJObject()
  var partials = initTable[string, string]()
  var mains: seq[string]
  for f in walkFiles(folder / "*.mustache"):
    let base = f.extractFilename
    if base.startsWith("_"):
      # A partial's final newline is the file's, not the text's: dropped, so
      # `{{> signature}};` can sit mid-line.
      var text = readFile(f)
      if text.endsWith("\n"): text.setLen(text.len - 1)
      partials[base[1 ..< base.len - ".mustache".len]] = text
    else: mains.add f
  mains.sort()
  let data = prepare(report, typeMap, folder.extractFilename)
  createDir(outDir)
  for f in mains:
    let stem = f.extractFilename[0 ..< f.extractFilename.len - ".mustache".len]
    let target = outDir / renderMustache(stem, data, partials, noEscape)
    writeFile(target, renderMustache(readFile(f), data, partials, noEscape))
    result.add target
