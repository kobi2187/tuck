# compiler/system_syntax.nim — the system layer's own small syntax
# (docs/design/SYSTEM-DECLARATIONS.md), read from a block's source lines.
#
# The Tuck parser finds a `device NAME:` or `system NAME:` block, as it does a
# `register` or a `registry`, and hands its lines here, so the layer keeps a
# grammar of its own (line-oriented, like a decision table) while living in a
# Tuck module. A malformed line raises ValueError with its absolute line
# number; the parser reports it as a parse error at that line.
import std/[strutils, sequtils]
import system_types

proc indentOf(s: string): int =
  while result < s.len and s[result] == ' ': inc result

proc splitList(s: string): seq[string] =
  for p in s.split(','):
    let t = p.strip
    if t != "": result.add t

proc after(t, prefix: string): string = t[prefix.len .. ^1]

proc stripComment(s: string): string =
  let i = s.find('#')
  (if i >= 0: s[0 ..< i] else: s).strip(leading = false)

proc bad(ln: int, what: string) {.noreturn.} =
  raise newException(ValueError, $ln & ": " & what)

proc attrInt(attrs, key: string): int =
  ## `priority: 2` in `[priority: 2, queue: 64]`; -1 when absent.
  result = -1
  for part in attrs.strip(chars = {'[', ']', ' '}).split(','):
    let kv = part.split(':')
    if kv.len == 2 and kv[0].strip == key:
      try: result = parseInt(kv[1].strip)
      except ValueError: discard

proc parseBounds(text: string, ln: int): seq[SysBound] =
  ## `readGyro <= 40 us [measured], start <= 9 us`
  for b in splitList(text):
    let sides = b.split("<=")
    if sides.len != 2: bad(ln, "a bound is `op <= N us`: " & b)
    try:
      result.add SysBound(op: sides[0].strip, us: parseInt(sides[1].strip.split(' ')[0]),
                          measured: "measured" in b)
    except ValueError: bad(ln, "a bound's limit is a whole number of us: " & b)

proc parsePins(text: string, ln: int): seq[SysPin] =
  ## `PA4 [out], PB1 [in]`: the port letter and pin number are what count.
  for raw in splitList(text):
    let name = raw.split('[')[0].strip
    if name.len < 3 or name[0] != 'P' or name[1] notin {'A'..'K'}:
      bad(ln, "a pin is written PA4, PB12...: " & raw)
    let b = raw.find('[')
    let dir = if b >= 0: raw[b + 1 .. ^1].strip(chars = {']', ' '}) else: ""
    if dir notin ["", "out", "in", "alt"]: bad(ln, "a pin's direction is [out], [in] or [alt]: " & raw)
    try: result.add SysPin(name: name, port: name[1], num: parseInt(name[2 .. ^1]), dir: dir, line: ln)
    except ValueError: bad(ln, "a pin is written PA4, PB12...: " & raw)

proc addIncludes(dev: var DeviceDef, text: string) =
  for x in text.split('+'):
    if x.strip != "": dev.includes.add x.strip

proc protocolLine(dev: var DeviceDef, t: string, ln: int, perHandle = false) =
  ## `start: Unarmed`, `end: Closed` (per handle) or `Armed -> Alarmed: Minute`.
  if t.startsWith("start:"):
    if perHandle: dev.perStart = t.after("start:").strip
    else: dev.protoStart = t.after("start:").strip
    return
  if t.startsWith("end:"):
    if perHandle: dev.perEnds.add splitList(t.after("end:"))
    else: dev.protoEnds.add splitList(t.after("end:"))
    return
  let colon = t.find(':')
  let ends = (if colon >= 0: t[0 ..< colon] else: "").split("->")
  if colon < 0 or ends.len != 2: bad(ln, "a protocol line is `From -> To: operation`")
  for item in splitList(t[colon + 1 .. ^1]):   # `Ready -> Ready: read, write`
    if item.splitWhitespace.len != 1:
      bad(ln, "a protocol label is one operation or event; the code enters the " &
              "state it leads to (`enter x: State`): " & item)
    let tr = SysTransition(frm: ends[0].strip, to: ends[1].strip, label: item, line: ln)
    if perHandle: dev.perProtocol.add tr
    else: dev.protocol.add tr

proc deviceLine(dev: var DeviceDef, t: string, ln: int) =
  if t.startsWith("raises "): dev.raises.add splitList(t.after("raises "))
  elif t.startsWith("serves "): dev.serves.add splitList(t.after("serves "))
  elif t.startsWith("setup "): dev.setup.add splitList(t.after("setup "))
  elif t.startsWith("+"): dev.addIncludes(t)
  elif t.startsWith("bounds:"): dev.bounds.add parseBounds(t.after("bounds:"), ln)
  elif t.startsWith("fails on "): dev.failsOn.add splitList(t.after("fails on "))
  elif t.startsWith("reset "): dev.resetOp = t.after("reset ").strip
  elif t.startsWith("borrows "):
    let w = t.after("borrows ").split(" until ")
    dev.borrows.add SysBorrow(buffer: w[0].strip, line: ln,
                              until: (if w.len > 1: w[1].strip else: ""))
  elif t.startsWith("handle "):
    let h = t.after("handle ").strip
    dev.exclusive = "[exclusive]" in h
    dev.handle = h.split('[')[0].strip
  elif t.startsWith("needs ") or t.startsWith("facts"): discard   # documentation
  else: bad(ln, "a device line is raises, serves, setup, borrows, fails on, reset, handle, + Part, bounds:, protocol:, needs or facts: " & t)

proc parseDeviceBlock*(lines: seq[string], first: int): DeviceDef =
  ## `lines[0]` is the `device NAME[: + A + B]:` line, at source line `first`.
  let head = lines[0].strip.after("device ").strip(chars = {':', ' '}).split(':')
  result = DeviceDef(name: head[0].strip, line: first)
  if head.len > 1: result.addIncludes(head[1])
  var inProtocol, perHandle = false
  var protoIndent = 0
  for i in 1 ..< lines.len:
    let line = stripComment(lines[i])
    if line.strip == "": continue
    let ln = first + i
    let t = line.strip
    if inProtocol and indentOf(line) > protoIndent:
      result.protocolLine(t, ln, perHandle)
      continue
    inProtocol = false
    if t == "protocol:" or (t.startsWith("protocol per ") and t.endsWith(":")):
      inProtocol = true
      perHandle = t != "protocol:"
      protoIndent = indentOf(line)
      if perHandle and t["protocol per ".len .. ^2].strip != result.handle:
        bad(ln, "`protocol per X:` names the device's `handle` type, declared before it")
    else: result.deviceLine(t, ln)

proc instanceLine(inst: var SysInstance, t: string, ln: int) =
  if t.startsWith("hw:"): inst.hw.add splitList(t.after("hw:"))
  elif t.startsWith("pins:"): inst.pins.add parsePins(t.after("pins:"), ln)
  elif t.startsWith("phase:"): inst.phase = t.after("phase:").strip
  elif t.startsWith("owns:"): inst.owns.add splitList(t.after("owns:"))
  elif t.startsWith("restarts:"):
    inst.restarts = t.after("restarts:").strip
    if inst.restarts notin ["one_for_one", "one_for_all"]:
      bad(ln, "a supervisor restarts `one_for_one` or `one_for_all`: " & inst.restarts)
  elif t.startsWith("line:"):
    let rest = t.after("line:").strip
    let b = rest.find('[')
    inst.bindLines = splitList(if b >= 0: rest[0 ..< b] else: rest)
    let attrs = if b >= 0: rest[b .. ^1] else: ""
    inst.bindPriority = attrInt(attrs, "priority")
    inst.bindQueue = attrInt(attrs, "queue")
  else: bad(ln, "an instance line is hw:, pins:, owns:, restarts:, line: or phase: " & t)

proc neverLine(t: string, ln: int): SysEdge =
  ## `never a -> b`: no direct edge. `never a ~> b`: not reachable at all.
  let body = t.after("never ")
  let reach = "~>" in body
  let p = body.split(if reach: "~>" else: "->")
  if p.len != 2: bad(ln, "`never a -> b` or `never a ~> b`")
  SysEdge(frm: p[0].strip, to: p[1].strip, line: ln,
          items: (if reach: @["reach"] else: @[]))

proc chainLine(t: string, ln: int): SysChain =
  ## `chain a -> b -> c within 1000 us`
  let w = t.after("chain ").split(" within ")
  if w.len != 2: bad(ln, "`chain a -> b within N us`")
  try:
    SysChain(path: w[0].split("->").mapIt(it.strip),
             budgetUs: parseInt(w[1].strip.split(' ')[0]), line: ln)
  except ValueError: bad(ln, "a chain's budget is a whole number of us")

proc edgeLine(text: string, ln: int): SysEdge =
  ## `a -> b: x, y`, or `a -> b: x [pending]` (planned, not built yet)
  var t = text
  let pending = t.endsWith("[pending]")
  if pending: t = t[0 ..< t.len - "[pending]".len].strip
  let colon = t.find(':')
  let ends = (if colon >= 0: t[0 ..< colon] else: t).split("->")
  if ends.len != 2: bad(ln, "an edge is `a -> b: operation, Registry.Event`")
  let items = if colon >= 0: splitList(t[colon + 1 .. ^1]) else: @[]
  if items.len > 0 and items[0].startsWith("lends "):   # `a -> b: lends Ping, Pong`
    return SysEdge(frm: ends[0].strip, to: ends[1].strip, line: ln, pending: pending,
                   lends: @[items[0].after("lends ").strip] & items[1 .. ^1])
  SysEdge(frm: ends[0].strip, to: ends[1].strip, line: ln, pending: pending, items: items)

proc shareLine(t: string, ln: int): SysShare =
  ## `share target: int = 0 between speed, current [writer: speed]`
  var rest = t.after("share ").strip
  var writer = ""
  let b = rest.find('[')
  if b >= 0:
    let attrs = rest[b .. ^1].strip(chars = {'[', ']', ' '})
    if not attrs.startsWith("writer:"): bad(ln, "a share's attribute is `[writer: part]`")
    writer = attrs.after("writer:").strip
    rest = rest[0 ..< b].strip
  let parts = rest.split(" between ")
  let head = parts[0].split('=')
  let nt = head[0].split(':')
  if parts.len != 2 or head.len != 2 or nt.len != 2:
    bad(ln, "a share is `share name: type = value between part, part`")
  result = SysShare(name: nt[0].strip, typ: nt[1].strip, init: head[1].strip,
                    sharers: splitList(parts[1]), writer: writer, line: ln)
  const plain = ["int", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "bool"]
  if result.typ notin plain:
    bad(ln, "a share holds a plain value (an integer type or bool), copied in and " &
            "out of its lock, never a reference: " & result.typ)

proc systemLine(r: var SystemDef, t: string, ln: int): bool =
  ## One line of the system body. True when it opened an instance.
  if t.startsWith("share "): r.shares.add shareLine(t, ln)
  elif t.startsWith("never "): r.nevers.add neverLine(t, ln)
  elif t.startsWith("chain "): r.chains.add chainLine(t, ln)
  elif t.startsWith("shared:"): r.shared.add splitList(t.after("shared:"))
  elif "->" in t: r.edges.add edgeLine(t, ln)
  elif ':' in t:
    let kv = t.split(':', 1)
    r.instances.add SysInstance(name: kv[0].strip, device: kv[1].strip, line: ln,
                                bindPriority: -1, bindQueue: -1)
    return true
  else: bad(ln, "a system line is an instance (`x: Device`), an edge, never, chain or shared: " & t)

proc parseSystemBlock*(lines: seq[string], first: int): SystemDef =
  ## `lines[0]` is the `system NAME [strict]:` line, at source line `first`.
  let head = lines[0].strip.after("system ").strip(chars = {':', ' '})
  result = SystemDef(name: head.split('[')[0].strip, line: first,
                     strict: "strict" in head)
  var inst = -1
  var instIndent = 0
  for i in 1 ..< lines.len:
    let line = stripComment(lines[i])
    if line.strip == "": continue
    let ln = first + i
    let t = line.strip
    if inst >= 0 and indentOf(line) > instIndent:
      result.instances[inst].instanceLine(t, ln)
      continue
    instIndent = indentOf(line)
    inst = if result.systemLine(t, ln): result.instances.high else: -1
