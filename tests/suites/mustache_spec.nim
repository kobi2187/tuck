## compiler/mustache.nim against the official Mustache spec (the required
## modules, vendored unmodified in tests/mustache/spec/), one assertion per
## spec file so a failure names its module and its case. The renderer is
## what `tuck gen` renders bindings with (docs/android/DESIGN.md, D7).

import std/[json, os, strutils, tables]
import ../harness
import ../../compiler/mustache

const SpecDir = currentSourcePath().parentDir / ".." / "mustache" / "spec"

proc run*(t: var T) =
  if t.phase == pCollect:
    t.finish()
    return
  var files = 0
  for f in walkFiles(SpecDir / "*.json"):
    inc files
    let doc = parseFile(f)
    var failed: seq[string]
    var cases = 0
    for c in doc["tests"]:
      inc cases
      var partials = initTable[string, string]()
      if c.hasKey("partials"):
        for k, v in c["partials"]: partials[k] = v.getStr
      var got: string
      try: got = renderMustache(c["template"].getStr, c["data"], partials)
      except MustacheError as e: got = "<error: " & e.msg & ">"
      if got != c["expected"].getStr:
        failed.add c["name"].getStr & ": want " & c["expected"].getStr.escape &
                   ", got " & got.escape
    let name = "mustache spec " & f.extractFilename & " (" & $cases & " cases)"
    if failed.len == 0: t.ok name else: t.no name, failed.join("\n")
  if files != 6: t.no "mustache spec: all six required modules present", "found " & $files
  else: t.ok "mustache spec: all six required modules present"

  # What `tuck gen` relies on beyond the spec.
  let data = %*{"xs": [1, 2], "e": ""}
  let r = renderMustache("{{#xs}}<{{.}}>{{/xs}}|{{^e}}empty{{/e}}", data,
                         initTable[string, string](), noEscape)
  if r == "<1><2>|empty": t.ok "mustache: noEscape keeps <, and \"\" is falsey"
  else: t.no "mustache: noEscape keeps <, and \"\" is falsey", r
  var raised = false
  try: discard renderMustache("{{#a}}x", %*{})
  except MustacheError: raised = true
  if raised: t.ok "mustache: an unclosed section is an error"
  else: t.no "mustache: an unclosed section is an error", "no error"
  t.finish()
