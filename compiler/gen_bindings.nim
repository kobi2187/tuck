# compiler/gen_bindings.nim — `tuck gen`: the interface report rendered
# through a template folder (docs/android/DESIGN.md §5, step 3).
#
# A template folder holds:
#   NAME.mustache    rendered to NAME (the file name is a template too, so
#                    `{{module}}.h.mustache` writes `app.h`)
#   _NAME.mustache   a partial, `{{> NAME}}` (its final newline dropped)
#   types.json       the folder's type map: for each boundary kind, the
#                    fields its templates read (`{"int64": {"c": "int64_t"}}`)
#   names.json       optional: the target language's reserved words and how
#                    one is escaped (`{"reserved": ["fun"], "escape": "`%s`"}`);
#                    every name gains `safeName`, itself or escaped
#
# Before rendering, the report is joined with the type map — every type node
# gets its kind's fields — and given the few facts a logic-less template
# cannot compute itself: which parameter is the last (for separators),
# whether a list is empty, whether a result is void, and `outParam` (the C
# ABI's out pointer of a fallible fn with a value, docs/android/DESIGN.md
# §4a). For an export, how to call it, decided here once for every binding
# language: `critical` (pure, never blocks, cannot fail, numbers only: the
# cheapest call a VM offers, JNI's @CriticalNative), `slow` (may block: off
# the UI thread, a Kotlin `suspend fun`), else `fast`. The module's `errors`
# are every failing export's, once each, for a code-to-name table. `tuck gen
# --flag:NAME` sets a top-level `NAME` true (kotlin-jni's `host`). That is
# the whole of the logic; the templates only print, and render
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

const CompoundKinds = ["record", "enum", "sum", "list"]
  ## The kinds that name a report `types` entry (compiler/iface_types.nim).

proc joinType(t: JsonNode, typeMap: JsonNode, where, folder: string) =
  ## `t` gains its kind's fields from the type map. A compound kind's fields
  ## are templates themselves, rendered against the node (`"c": "{{cName}}"`,
  ## `"kt": "List<{{of.kt}}>"`), so a list's element is joined first.
  let key = kindKey(t)
  if not typeMap.hasKey(key):
    raise newException(GenError, "template `" & folder & "` has no type `" &
      key & "` (" & where & ", Tuck `" & t{"spelled"}.getStr & "`) in its types.json")
  if t{"of"} != nil: joinType(t["of"], typeMap, where & " element", folder)
  for k, v in typeMap[key]:
    t[k] = if v.kind == JString and "{{" in v.getStr:
             %renderMustache(v.getStr, t, esc = noEscape)
           else: v
  t["isVoid"] = %(key == "void")
  t["compound"] = %(key in CompoundKinds)
  for k in CompoundKinds: t["is_" & k] = %(key == k)

type Names = object
  reserved: seq[string]
  escape: string

proc safe(n: Names, name: string): string =
  if name in n.reserved: n.escape.replace("%s", name) else: name

proc prepareEntry(e: JsonNode, typeMap: JsonNode, folder: string, names: Names) =
  ## One export or import, joined and given its derived facts.
  let n = e["params"].len
  var scalars = true
  for i in 0 ..< n:
    let p = e["params"][i]
    joinType(p["type"], typeMap, e["name"].getStr & "." & p["name"].getStr, folder)
    p["first"] = %(i == 0)
    p["last"] = %(i == n - 1)
    p["safeName"] = %names.safe(p["name"].getStr)
    if p["type"]["kind"].getStr in ["str", "bytes"] or
       p["type"]["compound"].getBool: scalars = false
  joinType(e["result"], typeMap, e["name"].getStr & " result", folder)
  e["safeName"] = %names.safe(e["name"].getStr)
  e["hasParams"] = %(n > 0)
  let fails = e{"fails"} != nil and e["fails"].getBool
  e["outParam"] = %(fails and not e["result"]["isVoid"].getBool)
  # `a,b` for a one-line note (the c-header's `tuck-sig:`, which h2tuck reads
  # back); a list has no separator syntax of its own in Mustache.
  var effects: seq[string]
  for x in e{"effects"}.getElems: effects.add x.getStr
  e["effectList"] = %effects.join(",")
  if e{"pure"} != nil:  # an export: how to call it
    if e["result"]["kind"].getStr in ["str", "bytes"] or
       e["result"]["compound"].getBool: scalars = false
    let slow = e["blocking"].getBool
    let critical = e["pure"].getBool and not slow and not fails and scalars
    e["slow"] = %slow
    e["critical"] = %critical
    e["fast"] = %(not slow and not critical)

proc readNames(folder: string): Names =
  let path = folder / "names.json"
  if not fileExists(path): return Names(escape: "%s")
  let j = parseFile(path)
  for w in j{"reserved"}.getElems: result.reserved.add w.getStr
  result.escape = j{"escape"}.getStr("%s")

proc moduleErrors(exports: JsonNode): JsonNode =
  ## Every failing export's errors, once each, in first-seen order.
  result = newJArray()
  var seen: seq[int]
  for e in exports:
    for x in e{"errors"}.getElems:
      if x["code"].getInt notin seen:
        seen.add x["code"].getInt
        result.add x

proc prepareFields(fields: JsonNode, typeMap: JsonNode, where, folder: string,
                   names: Names) =
  ## A record's or a variant's fields, joined, with `last` and `safeName`.
  let n = fields.len
  for i in 0 ..< n:
    let f = fields[i]
    joinType(f["type"], typeMap, where & "." & f["name"].getStr, folder)
    f["first"] = %(i == 0)
    f["last"] = %(i == n - 1)
    f["safeName"] = %names.safe(f["name"].getStr)

proc prepareType(t: JsonNode, typeMap: JsonNode, folder: string, names: Names) =
  ## One `types` entry: joined itself (its `c`, `kt`, ...), and its fields
  ## and variants.
  let name = t["name"].getStr
  joinType(t, typeMap, "type " & name, folder)
  t["safeName"] = %names.safe(name)
  if t{"fields"} != nil: prepareFields(t["fields"], typeMap, name, folder, names)
  if t{"variants"} != nil:
    let n = t["variants"].len
    for i in 0 ..< n:
      let v = t["variants"][i]
      v["first"] = %(i == 0)
      v["last"] = %(i == n - 1)
      v["safeName"] = %names.safe(v["name"].getStr)
      prepareFields(v["fields"], typeMap, name & "." & v["name"].getStr, folder, names)

proc prepare*(report, typeMap: JsonNode, folder: string, flags: seq[string] = @[],
              names = Names(escape: "%s")): JsonNode =
  ## The data a template folder renders: the report, joined and annotated.
  result = report.copy
  for t in result["types"]: prepareType(t, typeMap, folder, names)
  result["hasTypes"] = %(result["types"].len > 0)
  for e in result["exports"]: prepareEntry(e, typeMap, folder, names)
  for i in result["imports"]:
    var skip = false
    for p in i["params"]:
      if p["type"]["kind"].getStr == "unsupported": skip = true
    if i["result"]["kind"].getStr == "unsupported": skip = true
    if not skip: prepareEntry(i, typeMap, folder, names)
  result["hasExports"] = %(result["exports"].len > 0)
  result["hasImports"] = %(result["imports"].len > 0)
  # TuckHost: the imports the app supplies, in report order (the order of
  # the library's table, tuck_<m>_Host).
  var host = newJArray()
  for i in result["imports"]:
    if i["provider"].getStr == "host": host.add i
  result["hostImports"] = host
  result["hasHost"] = %(host.len > 0)
  result["hasNatives"] = %(host.len > 0 or result["exports"].len > 0)
  result["errors"] = moduleErrors(result["exports"])
  var anySlow = false
  for e in result["exports"]:
    if e{"slow"}.getBool: anySlow = true
  result["anySlow"] = %anySlow
  for f in flags: result[f] = %true

proc templateDir*(name, appDir: string): string =
  ## `--with:NAME`: a built-in folder under templates/, else a path.
  if dirExists(appDir / "templates" / name): appDir / "templates" / name
  elif dirExists(name): name
  else: raise newException(GenError, "no template folder `" & name &
    "` (built in: templates/<name> beside tuck; or a directory path)")

proc genBindings*(report: JsonNode, folder, outDir: string,
                  flags: seq[string] = @[]): seq[string] =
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
  let data = prepare(report, typeMap, folder.extractFilename, flags,
                     readNames(folder))
  createDir(outDir)
  for f in mains:
    let stem = f.extractFilename[0 ..< f.extractFilename.len - ".mustache".len]
    let target = outDir / renderMustache(stem, data, partials, noEscape)
    createDir(target.parentDir)
    writeFile(target, renderMustache(readFile(f), data, partials, noEscape))
    result.add target
