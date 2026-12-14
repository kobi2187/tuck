## `tuck iface`: a library's C interface as data (docs/android/DESIGN.md §4,
## step 1). What the report says is what every binding is rendered from, so
## each claim the design makes about it is pinned here: which names are
## exported (D1), their C symbols and boundary kinds, the facts the Kotlin
## side reads (pure, blocking, fails), the imports and who provides them
## (D5), and the two library diagnostics (TK-LB01 error, TK-LB02 warning).

import std/[json, os, strutils]
import ../harness

proc iface(t: var T, name: string, json: bool,
           check: proc (rc: int, text: string): string) =
  ## Run `tuck iface` on the current snippet; `check` returns "" when the
  ## result is right, else why not.
  var argv = @["./tuck", "iface", t.curDir / "t.tuck", "--root:" & t.root]
  if json: argv.add "--json"
  let idx = t.needCmd(argv)
  if t.phase == pCollect: return
  let (rc, text) = t.resultOf(idx)
  let why = check(rc, text)
  if why == "": t.ok name else: t.no name, why & "\n" & text

proc gen(t: var T, name, with: string, setup: proc (dir: string),
         check: proc (rc: int, text, dir: string): string) =
  ## `tuck gen --with:WITH -o:<dir>/gen` on the current snippet; `setup`
  ## prepares the snippet dir first (a template folder of the test's own).
  let dir = t.curDir
  if t.phase == pCollect: setup(dir)
  let folder = if dirExists(t.root / "templates" / with): with else: dir / with
  let idx = t.needCmd(@["./tuck", "gen", dir / "t.tuck", "--with:" & folder,
                        "-o:" & dir / "gen", "--root:" & t.root], vEmit)
  if t.phase == pCollect: return
  if t.skippedCmd(idx): t.skip name; return
  let (rc, text) = t.resultOf(idx)
  let why = check(rc, text, dir)
  if why == "": t.ok name else: t.no name, why & "\n" & text

proc report(text: string): JsonNode =
  ## The JSON document in `text` (a warning on stderr may precede it).
  let start = text.find("{\n")
  if start < 0: return newJNull()
  try: parseJson(text[start .. ^1]) except CatchableError: newJNull()

proc exportNamed(r: JsonNode, name: string): JsonNode =
  if r.kind != JObject: return nil
  for e in r["exports"]:
    if e["name"].getStr == name: return e
  nil

proc run*(t: var T) =
  t.src """
public:
  onTap
  load

extern [c, header: "cam.h", lib: "cam"]:
  fn camOpen({id: int}) -> bool [io]

extern:
  fn askPermission({what: str}) -> bool [io]

fn onTap({x: int, y: int}) -> int:
  return x + y

fn load({path: str}) -> str [io, may_block]:
  if {what: path} askPermission:
    if {id: 1} camOpen:
      return path
  return ""

fn helper({n: int}) -> int:
  return n
"""
  t.iface "iface: public: names are the exports, private ones are not", true,
    proc (rc: int, text: string): string =
      let r = report(text)
      if rc != 0 or r.kind != JObject: return "no report"
      if r["schema"].getInt != 0: return "schema is not 0"
      if r["exports"].len != 2: return "want 2 exports"
      if exportNamed(r, "helper") != nil: return "helper is private"
      ""
  t.iface "iface: an export carries its C symbol and boundary kinds", true,
    proc (rc: int, text: string): string =
      let e = exportNamed(report(text), "onTap")
      if e == nil: return "no onTap"
      if e["symbol"].getStr != "tuck_t_onTap": return "symbol"
      if e["params"].len != 2 or e["params"][0]["name"].getStr != "x": return "params"
      let k = e["result"]
      if k["kind"].getStr != "int" or k["bits"].getInt != 64 or
         not k["signed"].getBool: return "result kind"
      ""
  t.iface "iface: pure and blocking come from the declared effects", true,
    proc (rc: int, text: string): string =
      let r = report(text)
      let tap = exportNamed(r, "onTap")
      let load = exportNamed(r, "load")
      if tap == nil or load == nil: return "missing exports"
      if not tap["pure"].getBool or tap["blocking"].getBool: return "onTap"
      if load["pure"].getBool or not load["blocking"].getBool: return "load"
      ""
  t.iface "iface: a header extern is provided by C, a bare one by the host", true,
    proc (rc: int, text: string): string =
      let r = report(text)
      if r.kind != JObject: return "no report"
      var seen = 0
      for i in r["imports"]:
        case i["name"].getStr
        of "camOpen":
          if i["provider"].getStr != "c" or i["lib"].getStr != "cam": return "camOpen"
          inc seen
        of "askPermission":
          if i["provider"].getStr != "host": return "askPermission"
          inc seen
        else: return "unexpected import " & i["name"].getStr
      if seen != 2: return "want 2 imports"
      ""
  t.iface "iface: the text report lists each export with its symbol", false,
    proc (rc: int, text: string): string =
      if rc != 0: return "rc"
      if "export  onTap(x: i64, y: i64) -> i64    # tuck_t_onTap (pure)" notin text:
        return "onTap line"
      if "import  askPermission(what: str) -> bool [io]    # host" notin text:
        return "host import line"
      ""

  t.gen "gen: c-header declares init, free and each export by its C ABI", "c-header",
    proc (dir: string) = discard,
    proc (rc: int, text, dir: string): string =
      if rc != 0 or not fileExists(dir / "gen" / "t.h"): return "no t.h"
      let h = readFile(dir / "gen" / "t.h")
      for want in ["void tuck_t_init(void);", "void tuck_t_free(void* p);",
                   "int64_t tuck_t_onTap(int64_t x, int64_t y);",
                   "TuckStr tuck_t_load(TuckStr path);"]:
        if want notin h: return "missing: " & want
      if "helper" in h: return "a private fn is declared"
      ""
  t.gen "gen: a folder of the user's own, with a partial and a renamed file", "my-tpl",
    proc (dir: string) =
      createDir(dir / "my-tpl")
      writeFile(dir / "my-tpl" / "types.json",
        """{"int64": {"kt": "Long"}, "str": {"kt": "String"}, "bool": {"kt": "Boolean"}}""")
      writeFile(dir / "my-tpl" / "{{module}}.txt.mustache",
        "{{#exports}}{{> line}}\n{{/exports}}")
      writeFile(dir / "my-tpl" / "_line.mustache",
        "{{name}}({{#params}}{{name}}: {{type.kt}}{{^last}}, {{/last}}{{/params}}): {{result.kt}}\n"),
    proc (rc: int, text, dir: string): string =
      let f = dir / "gen" / "t.txt"
      if rc != 0 or not fileExists(f): return "no t.txt"
      if readFile(f) != "onTap(x: Long, y: Long): Long\nload(path: String): String\n":
        return "rendered: " & readFile(f).escape
      ""

  t.src """
public:
  add
  shout
  wait
  check

type CheckError:
  | Bad

fn add({a: i32, b: i32}) -> i32:
  return a + b

fn shout({s: str}) -> str:
  return s

fn wait({val: u16}) -> u16 [may_block]:
  return val

fn check({n: int}) -> !int [io, error: CheckError]:
  if n < 0:
    err Bad
  return n
"""
  t.gen "gen: kotlin-jni picks each export's call by its report facts", "kotlin-jni",
    proc (dir: string) = discard,
    proc (rc: int, text, dir: string): string =
      let f = dir / "gen" / "t.kt"
      if rc != 0 or not fileExists(f) or not fileExists(dir / "gen" / "t_jni.c"):
        return "no t.kt / t_jni.c"
      let kt = readFile(f)
      # pure, numbers only: critical; a str or a failure needs the JNIEnv:
      # fast; may block: neither, and a suspend fun on Dispatchers.IO.
      for want in ["    @CriticalNative\n    @JvmStatic private external fun n_add(a: Int, b: Int): Int",
                   "    @FastNative\n    @JvmStatic private external fun n_shout(s: ByteArray): ByteArray",
                   "    @FastNative\n    @JvmStatic private external fun n_check(n: Long): Long",
                   "    suspend fun wait(`val`: UShort): UShort =\n        withContext(Dispatchers.IO) { n_wait(`val`.toShort()).toUShort() }\n    @JvmStatic private external fun n_wait",
                   "\"CheckError.Bad\""]:
        if want notin kt: return "missing: " & want
      let c = readFile(dir / "gen" / "t_jni.c")
      for want in ["{\"n_add\", \"(II)I\", (void*)tuckJni_add}",
                   "{\"n_shout\", \"([B)[B\", (void*)tuckJni_shout}",
                   "static jint tuckJni_add(TUCK_CRIT_HEAD jint a_a, jint a_b)"]:
        if want notin c: return "missing in glue: " & want
      ""

  t.src """
public:
  scale

fn scale({v: f64}) -> f64:
  return v
"""
  t.gen "gen: a boundary kind the type map lacks is an error naming it", "partial-map",
    proc (dir: string) =
      createDir(dir / "partial-map")
      writeFile(dir / "partial-map" / "types.json", """{"int64": {"c": "x"}}""")
      writeFile(dir / "partial-map" / "out.mustache", "{{#exports}}{{name}}{{/exports}}"),
    proc (rc: int, text, dir: string): string =
      if rc != 0 and "float64" in text and "scale" in text: "" else: "want an error naming float64"

  # TK-LB03: a host fn the library cannot bind is an error, naming why.
  for (label, src, why) in [
      ("not [io]",
       "extern:\n  fn ask({q: int}) -> int\n\nfn go({n: int}) -> int:\n  return {q: n} ask\n",
       "not marked [io]"),
      ("a type the boundary does not carry",
       "type Pt = {x: int}\n\nextern:\n  fn ask({q: Pt}) -> int [io]\n\n" &
       "fn go({n: int}) -> int [io]:\n  return {q: {x: n}} ask\n",
       "parameter `q`"),
      ("a !T result",
       "extern:\n  fn ask({q: int}) -> !int [io]\n\nfn go({n: int}) -> !int [io]:\n  return {q: n} ask\n",
       "returns !T")]:
    t.src "public:\n  go\n\n" & src
    let want = why
    t.iface "iface: a host fn that is " & label & " is TK-LB03", false,
      proc (rc: int, text: string): string =
        if rc != 0 and "TK-LB03" in text and want in text: "" else: "want TK-LB03: " & want
  t.src """
import side

public:
  go

fn go({n: int}) -> int [io]:
  return {q: n} ask
"""
  t.addFile "side.tuck", "extern:\n  fn ask({q: int}) -> int [io]\n"
  t.iface "iface: a host fn outside the root module is TK-LB03", false,
    proc (rc: int, text: string): string =
      if rc != 0 and "TK-LB03" in text and "root module" in text: "" else: "want TK-LB03 root"

  t.src """
public:
  ident

fn ident[T]({x: T}) -> T:
  return x
"""
  t.iface "iface: a generic fn listed in public: is TK-LB01", false,
    proc (rc: int, text: string): string =
      if rc != 0 and "TK-LB01" in text and "generic" in text: "" else: "want TK-LB01"

  t.src """
import console

fn ident[T]({x: T}) -> T:
  return x

fn parse({s: str}) -> !int [io]:
  if s == "":
    return 0
  {text: s} console::printLine
  return 3

fn sum({b: Seq[u8]}) -> u32:
  return 0
"""
  t.iface "iface: with no public: block, what cannot cross is TK-LB02 and skipped", true,
    proc (rc: int, text: string): string =
      if rc != 0: return "rc"
      if "TK-LB02" notin text or "ident" notin text: return "want the TK-LB02 warning"
      let r = report(text)
      if r.kind != JObject or r["skipped"].len != 1 or
         r["skipped"][0]["name"].getStr != "ident": return "skipped"
      ""
  t.iface "iface: !T is the T kind plus fails; Seq[u8] is bytes", true,
    proc (rc: int, text: string): string =
      let r = report(text)
      let p = exportNamed(r, "parse")
      let s = exportNamed(r, "sum")
      if p == nil or s == nil: return "missing exports"
      if not p["fails"].getBool or p["result"]["kind"].getStr != "int": return "parse"
      if s["params"][0]["type"]["kind"].getStr != "bytes": return "sum param"
      if s["result"]["bits"].getInt != 32 or s["result"]["signed"].getBool: return "sum result"
      ""
  t.finish()
