## THE RUNTIME CONTRACT (#106). Each backend keeps a runtime of its own, in its
## own language; what keeps the four in step is this suite, not one
## implementation. A program under tests/contract/ calls every extern of some
## `std/` modules, edge cases and errors included, and prints what it got; all
## four backends print the text beside it (`contract_NAME.out`), and so does a
## board for what a board has.
##
## A new extern in `std/` fails "every extern is called" until a program here
## calls it. A difference between two runtimes is then a red line in this suite,
## not a surprise in an app.
import std/[os, strutils, sets, re]
import ../harness

const Backends = [("nim", "", ""), ("odin", "--odin", "_odin"),
                  ("d", "--dlang", "_d"), ("c", "--c", "_c")]

proc available(backend: string): bool =
  case backend
  of "odin": findOdin() != ""
  of "d": findDmd() != ""
  else: true

proc expected(t: T, name: string): string =
  readFile(t.root / "tests" / "contract" / ("contract_" & name & ".out"))

proc contract(t: var T, what, name: string, code: int, args = "", input = "") =
  ## `contract_<name>.tuck`, built and run by each backend, prints what its
  ## `.out` file says and exits with `code`. `args` is shell text.
  for (label, flag, suffix) in Backends:
    if not label.available: continue
    let dir = getTempDir() / ("tuck-contract-" & name & "-" & label)
    let program = "contract_" & name
    let idx = t.needCmd(@["sh", "-c",
      "rm -rf " & dir & " && mkdir -p " & dir & "/run && ./tuck b tests/contract/" & program &
      ".tuck " & flag & (if label == "c": " --concurrency:stackless" else: "") &   # C has the one mode
      " --max-fn-lines:0 -o:" & dir & " > " & dir & "/log 2>&1 || " &
      "{ cat " & dir & "/log; exit 99; }; cd " & dir & "/run && printf '" & input &
      "' | timeout 20 ../" & program & suffix & " " & args & " 2>../errors"], vRun)
    if t.phase == pCollect: continue
    let title = what & " [" & label & "]"
    if t.skippedCmd(idx): t.skip title; continue
    let (rc, text) = t.resultOf(idx)
    if rc == code and text.strip == t.expected(name).strip: t.ok title
    else: t.no title, "exit " & $rc & " (want " & $code & ")\n--- got\n" & text &
                      "\n--- want\n" & t.expected(name)

proc onBoard(t: var T, what, name: string) =
  ## The same program on a Cortex-M under QEMU prints the same text.
  for (label, flag, _) in Backends:
    let ready = findExe("qemu-system-arm") != "" and findExe("arm-none-eabi-gcc") != "" and
                dirExists(t.root / "build" / "picolibc" / "install") and
                (label != "d" or findExe("ldc2") != "") and (label != "odin" or findExe("odin") != "")
    let title = what & " [" & label & ", a board]"
    let idx = t.needCmd(@["env", "TUCK_OUT_DIR=" & getTempDir() / ("tuck-contract-board-" & name & "-" & label),
      "TUCK_SKIP_TUCK_BUILD=1", "TUCK_BOARD=lm3s6965evb", t.root / "tuck", "sim",
      t.root / "tests" / "contract" / ("contract_" & name & ".tuck"), "--tick:4",
      "--max-fn-lines:0"] & (if flag == "": @[] else: @[flag]), vRun)
    if t.phase == pCollect:
      if not ready: t.work[idx].skipped = true
      continue
    if t.skippedCmd(idx): t.skip title; continue
    let (rc, text) = t.resultOf(idx)
    let got = text.replace("\r", "")
    if rc == 0 and t.expected(name).strip in got: t.ok title
    else: t.no title, "exit " & $rc & "\n--- got\n" & got & "\n--- want\n" & t.expected(name)

proc externsOf(source: string): seq[string] =
  ## The fns a `std/` module's `extern:` blocks declare.
  var inside = false
  for line in source.splitLines:
    if line.startsWith("extern"): inside = true
    elif line.len > 0 and line[0] notin {' ', '#'}: inside = false
    elif inside and line =~ re"^  fn (\w+)": result.add matches[0]

proc everyExternIsCalled(t: var T) =
  if t.phase == pCollect: return
  var called: HashSet[string]
  for f in walkFiles(t.root / "tests" / "contract" / "*.tuck"):
    for line in readFile(f).splitLines:
      for word in line.split('#')[0].findAll(re"\w+"): called.incl word
  var missing: seq[string]
  for f in walkFiles(t.root / "std" / "*.tuck"):
    for name in readFile(f).externsOf:
      if name notin called: missing.add f.extractFilename & ": " & name
  if missing.len == 0: t.ok "every extern of std/ is called by a contract program"
  else: t.no "every extern of std/ is called by a contract program", missing.join(", ")

proc run*(t: var T) =
  t.everyExternIsCalled()
  t.contract "math, bits, hash, str and seq", "values", 0
  t.contract "the text of a value made of parts", "text", 0
  t.contract "files", "files", 0
  t.contract "sys, time, random and console input", "system", 5,
             args = "one 'two words'", input = "typed\\n"
  # A port of its own for each run: the backends run side by side.
  t.contract "net and scheduler", "net", 0, args = "$((20000 + $$ % 40000))"
  t.onBoard "math, bits, hash, str and seq", "values"
  t.onBoard "the text of a value made of parts", "text"
  t.finish()
