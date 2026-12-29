## stdlib-project's HTTP and TLS code against peers that misbehave: bodies cut
## short, lengths no int holds, heads without end, silence, a certificate that
## is another host's (#388, #389, #390). tests/hostile/peers.py plays them.

import std/[os, strutils]
import ../harness

const Want = """
cut short of its length: cut off
a chunk size past an int: bad response
the largest chunk size: bad response
a body over the limit: too large
a status past an int: bad response
a head without end: too large
chunks, one with an extension: taken: Wiki
a stated length: taken: hello
silence: timed out
a url with a line break: bad url
a body over the server's limit: 413
a head without end: 431
no request at all: 400
a request: 200
the server ended: 0
localhost's certificate at localhost: trusted
localhost's certificate at 127.0.0.1: refused
"""

const Backends = [("nim", "", ""), ("odin", "--odin", "_odin"), ("d", "--dlang", "_d"), ("c", "--c --concurrency:stackless", "_c")]
  ## Label, flags, and what the backend adds to the binary's name. C has no
  ## stackful tasks, whatever mode the suites run under.

proc run*(t: var T) =
  for (label, flag, suffix) in Backends:
    if (label == "odin" and findOdin() == "") or (label == "d" and findDmd() == ""): continue
    let dir = getTempDir() / ("tuck-hostile-" & label)
    let idx = t.needCmd(@["sh", "-c",
      "mkdir -p " & dir & " && ./tuck b tests/hostile/hostile.tuck " & flag &
      " --stdlib:stdlib-project -o:" & dir & " > " & dir & "/log 2>&1 || " &
      "{ tail -20 " & dir & "/log; exit 99; }; " &
      "exec python3 tests/hostile/peers.py " & dir & "/hostile" & suffix], vRun)
    if t.phase == pCollect: continue
    let what = "misbehaving HTTP and TLS peers [" & label & "]"
    if t.skippedCmd(idx): t.skip what; continue
    let (rc, got) = t.resultOf(idx)
    if rc == 0 and got.strip == Want.strip: t.ok what
    else: t.no what, "exit " & $rc & "\n--- got\n" & got & "\n--- want\n" & Want
  t.finish()
