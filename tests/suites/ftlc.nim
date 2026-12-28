## `TUCK_CC=ftlc`: FTLC as the C compiler of a development build (ftlc.nim).
##
## What is held here is when it is asked and what happens when it cannot do it.
## That needs no FTLC: a script of its name stands in, which notes that it was
## called and hands on to clang, or fails. Where the real one is on PATH, it
## builds the programs too.
import std/[os, strutils]
import ../harness

const
  Standin = "#!/bin/sh\necho called >> \"$CALLED\"\nexec clang \"$@\"\n"
  Failing = "#!/bin/sh\necho called >> \"$CALLED\"\necho 'x.c:1:1: error: no such thing here'\nexit 1\n"
  Note = "not built by ftlc"
  Plain = """
import seq

fn main() -> int:
  let xs = {items: [3, 4], value: 5} push
  var n = 0
  for x in xs:
    n += x
  return n
"""
  Waits = """
import time

extern:
  fn openSource({ms: int}) -> {fd: int} [io]   # an async read source

task readOrGiveUp({fd: int}) -> {code: int} [io]:
  var code = 0
  on select:
    | read fd          -> {}:  code = 1   # data arrived first
    | timeout {30.ms}  -> {}:  code = 2   # 30ms deadline fired first
  return {code: code}

fn main() -> int:
  let src = {ms: 500} openSource       # data really arrives after 500ms
  let r = {fd: src.fd} readOrGiveUp    # 30ms timeout wins first -> code 2
  return r.code
"""

proc script(t: var T, name, body: string, want: int, says, silentOn = "") =
  let r = t.needCmd(@["sh", "-c", "cd " & t.curDir & " && " & body], verb = vRun)
  if t.phase == pCollect: return
  if t.skippedCmd(r): t.skip name; return
  let (rc, output) = t.resultOf(r)
  if rc != want: t.no name, "exit " & $rc & ", want " & $want & ": " & output.strip
  elif says notin output: t.no name, "does not say `" & says & "`: " & output.strip
  elif silentOn != "" and silentOn in output: t.no name, "says `" & silentOn & "`: " & output.strip
  else: t.ok name

proc build(t: T, dir, standin, flags: string): string =
  ## Build t.tuck with the stand-in first on PATH, say how often it was called,
  ## and run the program: its exit code is the script's. Stackless, whatever the
  ## suite runs under: with stacks of its own no Nim program is FTLC's.
  let bin = if "--c" in flags.split: "t_c" else: "t"
  "mkdir -p " & dir & "/bin && printf '%s' " & quoteShell(standin) & " > " & dir & "/bin/ftlc && chmod +x " &
    dir & "/bin/ftlc && : > " & dir & "/called && export CALLED=$PWD/" & dir & "/called && PATH=$PWD/" & dir &
    "/bin:$PATH TUCK_CC=ftlc " & absolutePath("./tuck") & " b t.tuck --concurrency:stackless " & flags & " -o:" & dir &
    "/o --root:" & t.root & " > " & dir & "/log 2>&1 || { cat " & dir & "/log; exit 99; }; cat " & dir &
    "/log; [ -s " & dir & "/called ] && echo FTLC-WAS-CALLED; " & dir & "/o/" & bin

proc run*(t: var T) =
  if findExe("clang") == "":
    t.src Plain
    if t.phase != pCollect: t.skip "FTLC's stand-in needs clang"
    t.finish()
    return
  for (label, flag) in [("Nim", ""), ("C", "--c")]:
    t.src Plain
    let d = label.toLowerAscii
    t.script "a development build on " & label & " is FTLC's", t.build(d & "1", Standin, flag),
             12, "FTLC-WAS-CALLED", Note
    t.script "...what it cannot build, the usual compiler does, and says why (" & label & ")",
             t.build(d & "2", Failing, flag), 12, Note & ": x.c:1:1: error: no such thing here"
    t.script "...a release build is never its (" & label & ")",
             t.build(d & "3", Standin, flag & " --release"), 12, "built", "FTLC-WAS-CALLED"
    t.src Waits
    t.script "a program that switches stacks is not given to it (" & label & ")",
             t.build(d & "4", Standin, flag), 2, Note & ": it needs a stack", "FTLC-WAS-CALLED"
    if findExe("ftlc") == "":
      if t.phase != pCollect: t.skip "the real FTLC on " & label & " (no ftlc)"
      continue
    t.src Plain
    let bin = if flag == "": "t" else: "t_c"
    t.script "the real FTLC builds it on " & label & ", and it answers the same",
             "TUCK_CC=ftlc " & absolutePath("./tuck") & " b t.tuck --concurrency:stackless " & flag & " -o:real" & d & " --root:" &
             t.root & " 2>&1 || exit 99; real" & d & "/" & bin, 12, "built", Note
  t.src Plain
  t.script "asked for and not there, it says so", "TUCK_CC=/nowhere/ftlc " &
           absolutePath("./tuck") & " b t.tuck --c -o:none --root:" & t.root & " 2>&1", 1,
           "TUCK_CC=/nowhere/ftlc: there is no such program"
  t.finish()
