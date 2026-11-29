# compiler/system_pins.nim — pin ownership (TK-SY17), the system layer's GPIO
# check (docs/design/SYSTEM-DECLARATIONS.md).
#
# A GPIO port register is shared by every part wired to that port, so
# ownership by register (`hw:`) is too coarse: it is the PIN a part owns.
#
#   codec: Vs1063
#     pins: PA4 [out], PB0 [out], PB1 [in]
#
# Each access to a GPIO register is decoded into the pins it touches:
#   * BSRR = constant: bits 0..15 set pin n, bits 16..31 reset pin n - 16;
#     BRR = constant: bits 0..15 reset pin n;
#   * a field named for a pin: IDR1, ODR0, CRL.PIN4, CNF6, MODE6, MODER4...
#     (on CRH and AFRH a field below 8 is pin n + 8);
#   * a whole IDR / ODR / LCKR, or a BSRR written with a value the check
#     cannot compute: every pin of the port.
# The running system's code (not boot, whose job is to configure every pin)
# may touch only pins its own instance declares. A helper in no instance acts
# for its caller, as for calls and registers.
import std/[strutils, tables, sets, sequtils, algorithm]
import ast, ast_ops, resolution, diagnostics, system_check

type
  PinUse = object
    port: char
    pins: seq[int]        ## the pins touched; empty = cannot tell
    write: bool
    reg: string           ## `GPIOA_BSRR`

  Consts = Table[string, Expr]   ## const name -> its value

  PinWalk = object
    res: Resolution
    consts: Consts
    md: ptr SysModel
    reported: HashSet[string]

proc isGpio(reg: string): bool =
  reg.len > 6 and reg.startsWith("GPIO") and reg[4] in {'A'..'K'} and reg[5] == '_'

proc constOf(cs: Consts, e: Expr, depth = 0): (bool, uint64) =
  ## A value the check can compute: an integer literal, a const, `+` or the
  ## bitwise forms of them.
  if e == nil or depth > 8: return (false, 0'u64)
  case e.kind
  of exkLit:
    if e.litKind == lkInt:
      try: return (true, parseBiggestUInt(e.litValue.replace("_", "")))
      except ValueError:
        try: return (true, uint64(parseHexInt(e.litValue)))
        except ValueError: discard
  of exkBinary:
    let (a, x) = cs.constOf(e.left, depth + 1)
    let (b, y) = cs.constOf(e.right, depth + 1)
    if a and b and e.binOp == boAdd: return (true, x + y)
  of exkVar:
    if e.name in cs: return cs.constOf(cs[e.name], depth + 1)
  of exkCast:
    return cs.constOf(e.castOperand, depth + 1)
  else: discard
  (false, 0'u64)

proc trailingNumber(s: string): int =
  var i = s.len
  while i > 0 and s[i - 1] in Digits: dec i
  if i == s.len: return -1
  parseInt(s[i .. ^1])

proc setResetPins(cs: Consts, value: Expr): seq[int] =
  ## BSRR / BRR = constant: bit n (n < 16) sets or resets pin n, bit n >= 16
  ## resets pin n - 16. Empty when the value cannot be computed.
  let (known, v) = cs.constOf(value)
  if not known: return
  for b in 0 .. 31:
    if (v shr b and 1'u64) == 1'u64 and (b mod 16) notin result:
      result.add b mod 16

proc decode(cs: Consts, reg, field: string, value: Expr, write: bool): PinUse =
  result = PinUse(port: reg[4], write: write, reg: reg)
  let kind = reg[6 .. ^1]
  if kind in ["BSRR", "BRR"] and field in ["BSRR", "BRR", ""]:
    result.pins = cs.setResetPins(value)
    return
  let n = trailingNumber(field)
  if n >= 0 and n <= 15 and field != kind:
    result.pins = @[if kind in ["CRH", "AFRH"] and n < 8: n + 8 else: n]
    return
  result.pins = toSeq(0 .. 15)       # the whole port

proc ownerOf(md: SysModel, port: char, num: int): string =
  for inst in md.sys.instances:
    for p in inst.pins:
      if p.port == port and p.num == num: return inst.name

proc report(w: var PinWalk, site: Site, comp: string, u: PinUse) =
  for n in u.pins:
    w.md[].pinUses.incl comp & (if u.write: " drives P" else: " reads P") & $u.port & $n
  let verb = if u.write: " drives " else: " reads "
  if u.pins.len == 0:
    let k = $site & u.reg
    if k in w.reported: return
    w.reported.incl k
    w.md[].atCode(dcSyPin, site, comp & " writes " & u.reg & " with a value the check " &
      "cannot compute, so which pins it drives is unknown: write a constant " &
      "(`" & u.reg & ".BSRR = 16`, a const, or their sum)")
    return
  var foreign: Table[string, seq[string]]
  for n in u.pins.sorted:
    let o = w.md[].ownerOf(u.port, n)
    if o != comp: foreign.mgetOrPut(o, @[]).add "P" & $u.port & $n
  for o in toSeq(foreign.keys).sorted:
    let k = $site & o & foreign[o].join(",")
    if k in w.reported: continue
    w.reported.incl k
    let pins = foreign[o].join(", ")
    if o == "":
      w.md[].atCode(dcSyPin, site, comp & verb & pins & " (" & u.reg & "), which no " &
        "instance owns: claim " & (if foreign[o].len == 1: "it" else: "them") &
        " with `pins:` in " & comp)
    else:
      w.md[].atCode(dcSyPin, site, comp & verb & pins & " (" & u.reg & "), which " &
        o & " owns (pins:): ask " & o & " through an operation, or move the pin")

proc usesIn(w: var PinWalk, body: Expr): seq[(Expr, PinUse)] =
  ## Every GPIO access in `body`, decoded; an assignment's target is a write.
  var targets: HashSet[pointer]
  for n in body.nodes:
    if n.kind == exkAssign and n.target != nil and n.target.kind == exkField and
       n.target.receiver != nil and n.target.receiver.kind == exkRegisterRef and
       isGpio(n.target.receiver.refName):
      targets.incl cast[pointer](n.target)
      result.add (n.target, w.consts.decode(n.target.receiver.refName,
                  n.target.fieldName, n.assignVal, true))
  for n in body.nodes:
    if n.kind == exkField and n.receiver != nil and n.receiver.kind == exkRegisterRef and
       isGpio(n.receiver.refName) and cast[pointer](n) notin targets:
      result.add (n, w.consts.decode(n.receiver.refName, n.fieldName, nil, false))

proc walkPins(w: var PinWalk, d: Decl, comp: string, seen: var HashSet[int]) =
  if key(d) in seen or key(d) notin w.md.modOf: return
  seen.incl key(d)
  let (path, m) = w.md.modOf[key(d)]
  for body in d.ownExprs:
    if body == nil: continue
    for (n, u) in w.usesIn(body): w.report(siteOf(path, n.span), comp, u)
    for n in body.nodes:
      if n.kind notin {exkCall, exkVar}: continue
      let callee = w.res.resolvedCallee(m, n)
      if callee != nil and w.md.owner.getOrDefault(key(callee)) == "":
        w.walkPins(callee, comp, seen)    # a helper acts for its caller

proc checkPinClaims(md: var SysModel) =
  ## A pin is one instance's: two claiming it is a wiring the board can't have.
  var first: Table[string, string]
  for inst in md.sys.instances:
    for p in inst.pins:
      let prev = first.getOrDefault(p.name)
      if prev != "" and prev != inst.name:
        md.atCode(dcSyPin, Site(file: md.sysFile, line: p.line), p.name &
          " is claimed by both " & prev & " and " & inst.name)
      else: first[p.name] = inst.name

proc checkPins*(res: Resolution, md: var SysModel) =
  md.checkPinClaims
  var w = PinWalk(res: res, md: addr md)
  for id, d in md.declOf:
    if d.kind == dkConst and d.constVal != nil: w.consts[writtenName(d)] = d.constVal
  for (id, comp) in toSeq(md.owner.pairs):
    if comp == "" or md.phaseOf(comp) == "boot" or id notin md.declOf: continue
    var seen: HashSet[int]
    w.walkPins(md.declOf[id], comp, seen)
