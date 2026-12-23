# compiler/state_owner.nim — a state stays with the object it belongs to
# (TK-TR03, spec 4.4b; ruled 2026-12-22)
#
# A type with `transitions:` says what one thing went through: this connection
# logged in. Given to another object, by assignment or by copy, it says so of
# something that did not. So:
#
#   What is stored where a state is kept must come from that same place, or be
#   newly made.
#
#   self.c = {c: self.c, l: l} finishAuth     its own
#   var s = xs[i] ... xs[i] = s               taken out, changed, put back
#   a.c = b.c      xs[0] = xs[1]              refused: another object's
#
#   let @s = {items: xs, index: i} takeOut
#   ys = {items: ys, value: @s} push          moved: it left `xs` (4.4d)
#
# HOW. Every state a value holds has ORIGINS: the places it may have come from.
# None at all is a state made on the spot. A local is a working copy: it may
# hold anything, and what it holds keeps its origins, so the question is asked
# where a value is KEPT: a field, an element, a global, a slab cell, a message.
# A state made in a local is LOOSE until it is kept, and kept once.
#
# CALLS. A fn is read once, in terms of its params: which of them its result
# comes from, and which it keeps. The call then asks for the arguments. So a
# helper that stores the connection it is given is checked where it is called.
# A fn that can't be read (extern, generic, one that calls itself) is taken to
# give back what it was given, and to keep nothing.
#
# Runs on the whole program, after the check: it reads the types and the calls
# the checker recorded, and needs every module's bodies.
import std/[tables, sets, strutils, sequtils]
import ast, ast_ops, ast_query, resolution, diagnostics, flow_walk, call_args
import state_trace, semantics
import typecheck_util

type
  Part = tuple[path, sum: string]
    ## Where a type holds a state, and of which type: `c`, `sessions[*].c`.

  Origin = object
    key: string        ## a place: `self.c`, `xs[0].c`; a local's is `s#12.c`
    param: bool        ## rooted at a param of the fn being read
    loose: bool        ## not kept anywhere yet
    part: bool         ## read out of an object as a field: that object's
    twice: bool        ## in one value two times over
    held: string       ## what `takeOut` gave, read by its name without `@`
    moved, taker: string
      ## Taken out of a list in the local `taker`, a working copy of a kept
      ## place: `moved` is where in that copy the list is, `waiting[*].c`.
    less: string       ## in a list that `takeOut` took from: that local

  Origins = seq[Origin]
  Val = OrderedTable[string, Origins]
    ## A value: the origins of each state in it, by where it is.

  Env = object
    dead: bool
    vals: Table[string, Val]      ## each local: what it holds now
    home: Table[string, Val]      ## and what it was declared with
    hidden: seq[(string, Val, Val)]  ## outer locals an inner one hides

  Kept = object
    ## A fn keeps what a param holds: the call is asked about it.
    value: Origin
    targets: Origins
    place, sum: string

  Summary = ref object
    gives: Val                    ## what the result comes from
    keeps: seq[Kept]
    rebuilds: Origins             ## the collections it replaces whole

  Program = ref object
    res: Resolution
    types: Table[string, Decl]    ## every module's, by name
    homeOf: Table[NodeId, (string, Module)]   ## a fn's module and its file
    done: Table[NodeId, Summary]
    open: HashSet[NodeId]

  Walk = object
    p: Program
    m: Module
    sum: Summary
    fs: FlowState[Env]
    tails: seq[Expr]
    iters: Table[string, Expr]    ## a loop's variable and what it goes over
    laps: Table[NodeId, string]   ## a loop's body and its variable
    strays: seq[(string, Expr, string)]  ## locals built with another's state

const All = "[*]"

# --- places as text ---------------------------------------------------------

proc onto(a, b: string): string =
  ## The place at `b` in `a`.
  if a == "" or b == "": a & b
  elif b[0] == '[': a & b
  else: a & "." & b

proc below(path, name: string): (bool, string) =
  ## Is `path` at or under `name`, a field or `[*]`, and where in it?
  if path == name: (true, "")
  elif path.startsWith(name & "."): (true, path[name.len + 1 .. ^1])
  elif path.startsWith(name & "["): (true, path[name.len .. ^1])
  else: (false, "")

proc anyIndex(path: string): string =
  ## `path` with every index as `[*]`.
  var skip = false
  for ch in path:
    if ch == ']': skip = false
    elif skip: continue
    elif ch == '[':
      result.add All
      skip = true
    else: result.add ch

proc shown(key: string): string =
  ## A place as the source would write it.
  var skip = false
  for ch in key:
    if ch in {'#', '@'}: skip = true
    elif skip and ch in {'.', '[', ']'}: skip = false
    if not skip and ch notin {'<', '>', '\''}: result.add ch
  result = result.replace("[*]", "").replace("[?]", "").replace("[]", "")

proc rootOf(key: string): string =
  let at = key.find({'.', '['})
  if at < 0: key else: key[0 ..< at]

# --- the walk's state -------------------------------------------------------

proc isDead(s: Env): bool = s.dead
proc deadOf(t: typedesc[Env]): Env = Env(dead: true)
proc sameAs(a, b: Env): bool =
  a.dead == b.dead and a.vals == b.vals and a.home == b.home

proc addNew(a: var Origins, b: Origins) =
  for o in b:
    if o notin a: a.add o

proc merge(a: var Val, b: Val) =
  for path, os in b: a.mgetOrPut(path, @[]).addNew os

proc merge(a: var Table[string, Val], b: Table[string, Val]) =
  for name, v in b:
    if a.hasKey(name): a[name].merge v
    else: a[name] = v

proc join(a, b: Env): Env =
  if a.dead: return b
  if b.dead: return a
  result = a
  result.vals.merge b.vals
  result.home.merge b.home

# the walk's hooks (flow_walk.nim), declared before any `w.flow` instantiates it
proc step(w: var Walk, e: Expr, s: Env, handled: var bool): Env
proc atArm(w: var Walk, e: Expr, i: int, s: Env): Env
proc onReturn(w: var Walk, e: Expr, s: Env): Env
proc afterBlock(w: var Walk, e: Expr, s: Env): Env

# --- where a type holds a state ---------------------------------------------

proc parts(p: Program, t: Type, seen: seq[string] = @[]): seq[Part]

proc partsUnder(p: Program, at: string, t: Type, seen: seq[string]): seq[Part] =
  for (path, sum) in p.parts(t, seen): result.add (at.onto(path), sum)

proc fieldParts(p: Program, fields: seq[FieldDef], seen: seq[string]): seq[Part] =
  for f in fields: result.add p.partsUnder(f.name, f.typ, seen)

proc payloadParts(p: Program, t: Type, seen: seq[string]): seq[Part] =
  for v in t.variants:
    for part in p.fieldParts(v.fields, seen):
      if part notin result: result.add part

proc namedParts(p: Program, t: Type, seen: seq[string]): seq[Part] =
  let d = p.types.getOrDefault(t.name)
  if d == nil or t.name in seen: return
  let within = seen & t.name
  if d.kind == dkObject:
    let fields = if p.homeOf.hasKey(d.id): composedFields(p.homeOf[d.id][1], d)
                 else: d.objFields
    return p.fieldParts(fields, within)
  if d.typeBody != nil and d.typeBody.kind == tkSum and d.typeBody.transitions.len > 0:
    result.add ("", t.name)
  result.add p.parts(d.typeBody, within)

proc parts(p: Program, t: Type, seen: seq[string] = @[]): seq[Part] =
  ## Every state a value of the type `t` holds. An element is `[*]`; `T?` and
  ## `!T` are the `T` in them.
  if t == nil: return
  case t.kind
  of tkNamed: p.namedParts(t, seen)
  of tkRecord: p.fieldParts(t.fields, seen)
  of tkSum: p.payloadParts(t, seen)
  of tkEffect: p.parts(t.inner, seen)
  of tkRename: p.parts(t.underlying, seen)
  of tkApp:
    let at = if isWrapper(t) or isUninit(t): "" else: All
    var acc: seq[Part]
    for a in t.args: acc.add p.partsUnder(at, a, seen)
    acc
  of tkTuple:
    var acc: seq[Part]
    for a in t.elems: acc.add p.partsUnder(All, a, seen)
    acc
  of tkFunc, tkUnion: @[]

proc partsOf(w: Walk, e: Expr): seq[Part] =
  let t = w.p.res.typeFor(e)
  if t != nil or e == nil or e.kind != exkBracket: return w.p.parts(t)
  # `xs[i] = v`: the checker types `xs` and `v` only.
  for (path, sum) in w.partsOf(e.brReceiver):
    let (yes, rest) = path.below(All)
    if yes: result.add (rest, sum)

proc bodyOf(p: Program, t: Type): Type =
  ## The record a named type is, as `argOf` asks for it.
  if t == nil or t.kind != tkNamed: return t
  let d = p.types.getOrDefault(t.name)
  if d == nil: t
  elif d.kind == dkObject: Type(span: d.span, kind: tkRecord, fields: d.objFields)
  else: d.typeBody

# --- the origins of a value -------------------------------------------------

proc eval(w: Walk, e: Expr, s: Env): Val

proc placeVal(ps: seq[Part], root: string): Val =
  ## What is kept at `root`: each state there is that place's own.
  for (path, _) in ps: result[path] = @[Origin(key: root.onto(path))]

proc indexText(e: Expr): string =
  ## An index as text that is the same for the same element; a name is written
  ## `<i>`, so that a new value of it can be told (`staleIndex`).
  if e == nil: return "?"
  case e.kind
  of exkLit: e.litValue
  of exkVar: "<" & e.name & ">"
  of exkField: e.receiver.indexText & "." & e.fieldName
  of exkBinary: e.left.indexText & $e.binOp & e.right.indexText
  else: "@" & $e.id        # not a gap: read afresh each time, so like no other

proc element(v: Val, index: string): Val =
  ## One element of `v`: the states in it are that element's.
  for path, os in v:
    let (yes, rest) = path.below(All)
    if not yes: continue
    for o in os:
      var it = o
      it.loose = false
      it.key = if o.key.endsWith(path):
                 o.key[0 ..< o.key.len - path.len] & ("[" & index & "]").onto(rest)
               else: o.key & "@" & index
      it.moved = ""
      it.less = ""
      result.mgetOrPut(rest, @[]).addNew @[it]

proc namesType(w: Walk, e: Expr, s: Env): bool =
  ## Is `e` a type's name (`Conn` in `Conn.Closed`)?
  e != nil and e.kind == exkVar and not s.vals.hasKey(e.name) and
    w.p.types.hasKey(e.name)

proc nameVal(w: Walk, e: Expr, s: Env): Val =
  if s.vals.hasKey(e.name): s.vals[e.name]
  elif w.iters.hasKey(e.name): w.eval(w.iters[e.name], s).element("<" & e.name & ">")
  elif w.p.res.isOwnerField(e): placeVal(w.partsOf(e), "self." & e.name)
  else: placeVal(w.partsOf(e), e.name)

proc textOf(e: Expr): string =
  let path = pathOf(e)
  if path != "": path else: "@" & $e.id

proc fieldOfVal(v: Val, name: string, bundle: bool): Val =
  ## The field `name` of `v`. A `bundle` is no object, only values together.
  for path, os in v:
    let (yes, rest) = path.below(name)
    if not yes: continue
    result[rest] = os
    for o in result[rest].mitems: o.part = o.part or not bundle

proc fieldVal(w: Walk, e: Expr, s: Env): Val =
  if w.namesType(e.receiver, s): return      # `Conn.Closed`: made here
  let recvT = w.p.res.typeFor(e.receiver)
  if w.p.res.slabDerefOf(e) != nil or w.p.parts(recvT).len == 0:
    return placeVal(w.partsOf(e), e.textOf)
  let recv = w.eval(e.receiver, s)
  if isWrapper(recvT): recv
  else: recv.fieldOfVal(e.fieldName, recvT.kind == tkRecord)

proc isSame(a, b: string): bool =
  ## Are the two places one, or one an element of all the other stands for?
  a == b or All in a and b.anyIndex == a or All in b and a.anyIndex == b

proc isOneThing(a, b: Origin): bool =
  ## Are the two the same state? What `takeOut` took is no longer in its list,
  ## and two that it took are two.
  a.key.isSame(b.key) and
    not (a.taker != "" and (b.less == a.taker or b.moved != "" and b.taker == a.taker)) and
    not (b.taker != "" and a.less == b.taker)

proc together(vals: openArray[(string, Val)]): Val =
  ## One value made of several, each at its place. What is in two of them is in
  ## the whole twice.
  for (at, v) in vals:
    var this: Val
    for path, os in v:
      for o in os:
        var it = o
        for others in result.mvalues:
          for other in others.mitems:
            if other.isOneThing(it):
              other.twice = true
              it.twice = true
        this.mgetOrPut(at.onto(path), @[]).addNew @[it]
    result.merge this

proc structVal(w: Walk, e: Expr, s: Env): Val =
  together(e.fields.mapIt((it.name, w.eval(it.value, s))))

proc withVal(w: Walk, e: Expr, s: Env): Val =
  ## `b with {c: v}`: the fields it names are new, the others are `b`'s.
  let named = w.eval(e.combArg, s)
  for path, os in w.eval(e.combRecv, s):
    if not e.combArg.fields.anyIt(path.below(it.name)[0]): result[path] = os
  result.merge named

proc storageVal(w: Walk, e: Expr): Val =
  ## What a slab's or a pool's cell holds: read, or about to be replaced.
  let (store, cell) = if e.kind == exkSlabOp: (e.slabRef, e.slabArg)
                      else: (e.poolRef, e.poolHandle)
  let ps = if w.partsOf(e).len > 0: w.partsOf(e)
           else: w.partsOf(if e.kind == exkSlabOp: e.slabValue else: e.poolValue)
  placeVal(ps, store.refName & "[" & cell.indexText & "]")

# --- a place in a local --------------------------------------------------------

proc localRoot(w: Walk, e: Expr, s: Env): (string, string) =
  ## The local a place is in, and where in it; "" for a place that is kept.
  var at = e
  var path = ""
  while at != nil:
    case at.kind
    of exkField:
      # `s.value` of a `T?` is the `T` in it, as `parts` has it.
      if not isWrapper(w.p.res.typeFor(at.receiver)): path = at.fieldName.onto(path)
      at = at.receiver
    of exkBracket:
      path = All.onto(path)
      at = at.brReceiver
    of exkVar:
      return if at.name in s.home and at.name != "self": (at.name, path) else: ("", "")
    else: return

# --- calls ------------------------------------------------------------------

proc summaryOf(p: Program, d: Decl): Summary

proc givenList(call: Expr): seq[Expr] =
  ## What the call is handed, whichever way it is written.
  for a in call.args:
    if a != nil and a.kind == exkStruct: result.add a.fields.mapIt(it.value)
    else: result.add a

type Given = object
  ## What a call hands its callee, by param: the value, and its text for an
  ## index the callee chooses an element with.
  vals: Table[string, Val]
  texts: seq[(string, string)]

proc handedTo(w: Walk, call: Expr, d: Decl, s: Env): Given =
  let lone = if call.args.len == 1: w.p.bodyOf(w.p.res.typeFor(call.args[0])) else: nil
  for i, p in d.fnParams:
    let a = call.argOf(d.fnParams, i, lone)
    if a == nil: continue
    result.vals[p.name] = w.eval(a, s)
    result.texts.add ("<" & p.name & ">", a.indexText)

proc indexHere(index: string, given: Given): string =
  ## A callee's index as its caller would write it, or `?`: one that it
  ## worked out for itself says nothing here.
  if '<' notin index: return (if '@' in index: "?" else: index)
  result = index.multiReplace(given.texts)
  if index.multiReplace(given.texts.mapIt((it[0], ""))).contains({'<', '@'}): result = "?"

proc placeHere(rest: string, given: Given): string =
  ## A path in a callee's param, with the indices as the caller's.
  var at = 0
  while at < rest.len:
    let close = if rest[at] == '[': rest.find(']', at) else: -1
    if close < 0:
      result.add rest[at]
      inc at
    else:
      result.add "[" & rest[at + 1 ..< close].indexHere(given) & "]"
      at = close + 1

proc fromCaller(o: Origin, given: Given): Origins =
  ## The origin `o` of a callee, seen from its caller: a param's is its
  ## argument's. What the callee made itself is new to the caller.
  if '#' in o.key: return
  if not o.param: return @[o]
  let root = o.key.rootOf
  let (_, rest) = o.key.below(root)
  let path = rest.anyIndex
  for a in given.vals.getOrDefault(root).getOrDefault(path):
    var it = a
    it.less = ""
    if o.held == "" and o.moved != "":
      it.moved = o.moved
      it.taker = o.taker
    it.part = a.part or o.part
    it.twice = a.twice or o.twice
    if path != rest:
      it.loose = a.loose and it.moved != "" and it.moved == o.moved
      it.key = if a.key.endsWith(path):
                 a.key[0 ..< a.key.len - path.len] & rest.placeHere(given)
               else: a.key.replace(All, "[?]")
    result.add it

proc resultFrom(o: Val, given: Given): Val =
  for path, os in o:
    for x in os: result.mgetOrPut(path, @[]).addNew x.fromCaller(given)

proc tail(path: string): string =
  ## Where in an element the state is: `c` of `[*].c`, and of `c`.
  result = path.split(All)[^1]
  result.removePrefix '.'

proc passedOn(w: Walk, call: Expr, outs: seq[Part], s: Env): Val =
  ## The result of a fn that is not read: what it was given, wherever the same
  ## type is held in both.
  var got: seq[(string, Val)]
  for (path, sum) in outs:
    for a in call.givenList:
      let v = w.eval(a, s)
      for (from1, sum1) in w.partsOf(a):
        if sum1 != sum or from1.tail != path.tail or not v.hasKey(from1): continue
        var one: Val
        one[from1] = v[from1]
        if All in from1 and All notin path: one = one.element("?")
        for os in one.values:
          var at: Val
          at[path] = os
          got.add ("", at)
  together(got)

proc isReadable(p: Program, d: Decl): bool =
  d != nil and d.kind in {dkFn, dkTask} and d.fnBody != nil and d.fnGenerics.len == 0 and
    not d.isDecision and p.homeOf.hasKey(d.id)

proc takenFrom(w: Walk, call: Expr, d: Decl, s: Env): Val =
  ## What `takeOut` gives. From a kept place it has left, so it is as good as
  ## new. From a local, a working copy, it moved within that copy only.
  let items = w.p.res.writtenArg(call, d, "items")
  let (root, at) = w.localRoot(items, s)
  if root == "": return
  for path, os in w.eval(items, s):
    let (yes, rest) = path.below(All)
    if not yes: continue
    for o in os:
      let place = at.onto(path)
      if o.loose and not o.param and o.key.endsWith(place): continue   # new
      var it = o
      it.less = ""
      it.part = false
      if o.key.endsWith(place):
        it.key = o.key[0 ..< o.key.len - path.len] & "[?]".onto(rest)
        it.moved = place
        it.taker = root
      result.mgetOrPut(rest, @[]).addNew @[it]

proc callVal(w: Walk, call: Expr, outs: seq[Part], s: Env): Val =
  let c = call.callee
  let d = calleeDecl(w.p.res, w.m, call)
  if d == nil and (w.namesType(c, s) or
                   c != nil and c.kind == exkField and w.namesType(c.receiver, s)):
    # `{...} Session`, `{...} Conn.Authed`: the states in it are its fields'.
    return if call.args.len == 1: w.eval(call.args[0], s) else: Val()
  if isTakeOut(d): return w.takenFrom(call, d, s)
  if w.p.isReadable(d):
    let sum = w.p.summaryOf(d)
    if sum != nil: return sum.gives.resultFrom(w.handedTo(call, d, s))
  w.passedOn(call, outs, s)

proc branchesVal(w: Walk, e: Expr, s: Env): Val =
  var tails: seq[Expr]
  tails.addTails e
  for t in tails:
    if t != e: result.merge w.eval(t, s)

proc isReadCall(w: Walk, e: Expr): bool =
  ## A name or a field that the checker found to be a call, or an operation on
  ## a pool or a slab.
  e.kind in {exkVar, exkField, exkCall} and w.p.res.hasCall(e) and w.p.res.call(e) != e

proc eval(w: Walk, e: Expr, s: Env): Val =
  if e == nil: return
  if w.isReadCall(e):
    let call = w.p.res.call(e)
    return if call.kind == exkCall: w.callVal(call, w.partsOf(e), s) else: w.eval(call, s)
  case e.kind
  of exkVar:
    var v = w.nameVal(e, s)
    if e.handsOver:
      for os in v.mvalues:
        for o in os.mitems: o.held = ""
    v
  of exkField: w.fieldVal(e, s)
  of exkBracket: w.eval(e.brReceiver, s).element(e.brArgs[0].indexText)
  of exkCall: w.callVal(e, w.partsOf(e), s)
  of exkIf, exkMatch, exkBlock: w.branchesVal(e, s)
  of exkStruct: w.structVal(e, s)
  of exkList: together(e.items.mapIt((All, w.eval(it, s))))
  of exkCombinator: (if e.comb == ckWith: w.withVal(e, s) else: w.eval(e.combRecv, s))
  of exkSlabOp, exkPoolOp: w.storageVal(e)
  else: Val()        # not a gap: no other value holds a state it did not make

# --- keeping ----------------------------------------------------------------

proc refuse(o: Origin, place, sum: string, sp: Span) =
  let whose = o.key.shown
  if o.held != "":
    fail(dcTrTaken, "`" & o.held & "` only looks at what you took out. To put it in `" &
         place & "`, write `@" & o.held & "`", sp)
  if o.twice:
    fail(dcTrNotOwn, "This puts the " & sum & " of `" & whose & "` in `" & place &
         "` twice. Each " & sum & " keeps its own story, so it is in one place. " &
         "Fix: make a new " & sum & " for the other one", sp)
  fail(dcTrNotOwn, "This gives the " & sum & " of `" & whose & "` to `" & place &
       "`. Each " & sum & " keeps its own story. To change the one in `" & place &
       "`, hand that one to the step and store what it gives back. To start " &
       "over, give it a new " & sum, sp)

proc comesHome(o: Origin, targets: Origins, all: Origins): bool =
  ## An element of the collection that is being replaced whole, when the rest of
  ## it is not also put there as it was.
  for t in targets:
    if All in t.key and o.key.anyIndex == t.key and
       not all.anyIt(it.key == t.key): return true

proc isOwn(o: Origin, targets, all: Origins): bool =
  "[?]" notin o.key and targets.anyIt(it.key == o.key) or o.comesHome(targets, all)

proc cameAlong(o: Origin, whole: string): bool =
  ## Was `o` moved from one list to another inside the thing that is put back at
  ## `whole`? Then the list it left is put back too, without it.
  whole != "" and o.moved != "" and o.key.anyIndex.below(whole.anyIndex)[0]

proc give(s: var Env, o: Origin, targets: Origins, place: string, inLocal = false) =
  ## The loose state `o` is kept now: every local that holds it holds what is
  ## the keeper's. A keeper that is itself a local (`inLocal`) may be moved on;
  ## what is its own then goes back to it and to nothing else.
  var kept = if targets.len > 0: targets[0] else: Origin(key: place)
  kept.key = kept.key.replace(All, "[?]")
  kept.loose = false
  kept.part = inLocal
  for v in s.vals.mvalues:
    for os in v.mvalues:
      for x in os.mitems:
        if x.key == o.key: x = kept

proc askCaller(w: var Walk, o: Origin, targets: Origins, place, sum: string) =
  ## Whether a param's state may be kept there is the caller's to say. A move
  ## within a copy here does not vouch for another place.
  var value = o
  value.moved = ""
  value.taker = ""
  w.sum.keeps.add Kept(value: value, targets: targets, place: place, sum: sum)

proc keep(w: var Walk, s: var Env, os, targets: Origins, place, sum: string,
          sp: Span, whole = "") =
  ## The states `os` are kept where `targets` are; `whole` is the place that
  ## gets a new value.
  for o in os:
    if o.twice or o.held != "": refuse(o, place, sum, sp)
    if o.isOwn(targets, os) or o.cameAlong(whole): continue
    if not o.loose or o.part: refuse(o, place, sum, sp)
    if o.param: w.askCaller(o, targets, place, sum)
    s.give(o, targets, place)

proc renameKeys(s: var Env, rename: proc (key: string): string) =
  for t in [addr s.vals, addr s.home]:
    for v in t[].mvalues:
      for os in v.mvalues:
        for o in os.mitems: o.key = rename(o.key)
        os = os.deduplicate

proc staleIndex(s: var Env, name: string) =
  ## `name` has a new value: an element it chose is no longer the one it names.
  s.renameKeys proc (key: string): string = key.replace("<" & name & ">", "<" & name & "'>")

proc staleElements(s: var Env, targets: Origins) =
  ## A collection was replaced: what was at an index may be at another.
  for t in targets:
    let at = t.key.find(All)
    if at < 0: continue
    let head = t.key[0 .. at]
    s.renameKeys proc (key: string): string =
      if key.startsWith(head) and not key.startsWith(head & "*]") and
         not key.startsWith(head & "'"): head & "'" & key[head.len .. ^1]
      else: key

# --- statements -------------------------------------------------------------

proc named(v: Val, ps: seq[Part], root: string): Val =
  ## `v`, with what is new in it called after the local that holds it.
  for (path, _) in ps:
    result[path] = v.getOrDefault(path)
    if result[path].len == 0:
      result[path] = @[Origin(key: root.onto(path), loose: true)]

proc buildsWithOther(w: Walk, e: Expr, v: Val, s: Env): string =
  ## Is `e` a new object, written out, that holds a state of another? Whose.
  if e == nil or e.kind != exkCall or not w.namesType(e.callee, s): return ""
  for os in v.values:
    for o in os:
      if o.part or not o.loose: return o.key

proc failIfTwice(w: Walk, v: Val, ps: seq[Part], place: string, site: Expr) =
  for (p, sum) in ps:
    for o in v.getOrDefault(p):
      if o.twice: refuse(o, place, sum, site.span)

proc declare(w: var Walk, e: Expr, s: var Env) =
  let name = e.target.name
  let v = w.eval(e.assignVal, s)
  let ps = if w.partsOf(e.target).len > 0: w.partsOf(e.target)
           else: w.partsOf(e.assignVal)
  w.failIfTwice(v, ps, name, e)
  s.staleIndex name
  if s.home.hasKey(name): s.hidden.add (name, s.vals[name], s.home[name])
  let root = name & "#" & $e.id
  # The state this declaration made on the last pass of a loop is another one.
  s.renameKeys proc (key: string): string =
    if key.rootOf == root: root & "'" & key[root.len .. ^1] else: key
  let whose = w.buildsWithOther(e.assignVal, v, s)
  if whose != "": w.strays.add (name, e, whose)
  s.vals[name] = v.named(ps, root)
  if e.takes:
    for os in s.vals[name].mvalues:
      for o in os.mitems: o.held = name
  s.home[name] = s.vals[name]

type Spot = object
  ## What a store writes: the target, or the field `sub` of it (`..c {v}`).
  root, path: string      ## the local it is in, and where in that; or none
  ps: seq[Part]
  now, first: Val         ## what is there, and what the local began with
  text: string

proc atHome(s: Env): Env =
  result = s
  result.vals = s.home

proc placeText(e: Expr): string =
  ## The place as it was written, an element on the way too: `self.xs[i].c`.
  if e.kind == exkBracket: e.brReceiver.placeText & "[" & e.brArgs[0].indexText & "]"
  elif e.kind == exkField and pathOf(e) == "": e.receiver.placeText & "." & e.fieldName
  else: e.textOf

proc spotOf(w: Walk, target: Expr, s: Env, sub = ""): Spot =
  (result.root, result.path) = w.localRoot(target, s)
  result.ps = w.partsOf(target)
  result.now = w.eval(target, s)
  if result.root != "": result.first = w.eval(target, s.atHome)
  result.text = target.placeText
  if sub != "":
    result.path = result.path.onto(sub)
    result.now = result.now.fieldOfVal(sub, bundle = true)
    result.first = result.first.fieldOfVal(sub, bundle = true)
    result.text = result.text & "." & sub
    let whole = result.ps
    result.ps = @[]
    for (path, sum) in whole:
      let (yes, rest) = path.below(sub)
      if yes: result.ps.add (rest, sum)
  result.text = result.text.shown

proc targetsAt(at: Spot, p: string): Origins =
  result = at.now.getOrDefault(p)
  result.addNew at.first.getOrDefault(p)

proc storeWhole(w: Walk, s: var Env, at: Spot, v: Val, site: Expr) =
  ## A local gets another value: a working copy may be of anything.
  w.failIfTwice(v, at.ps, at.text, site)
  s.vals[at.root] = v.named(at.ps, at.root & "#" & $site.id)

proc staysIn(o: Origin, at: Spot, targets, all: Origins): bool =
  ## Is `o` this place's own, or moved here from another list of the same copy?
  o.isOwn(targets, all) or o in targets or o.taker == at.root and not o.part

proc backIn(o: Origin, there: Origins): Origin =
  ## `s.c = {c: s.c} login`: what was read out of `s` is in `s` again, as it was.
  result = o
  for t in there:
    if t.key == o.key: return t

proc failIfNotFree(o: Origin, own, inHand: bool, place, sum: string, sp: Span) =
  ## A state goes into a place that is not its own only when it is in no other.
  if o.held != "" and not (own and inHand) or not own and (o.part or not o.loose or o.twice):
    refuse(o, place, sum, sp)

proc storePart(w: var Walk, s: var Env, at: Spot, v: Val, site: Expr) =
  ## A local's own field or element holds something else: not kept yet, but no
  ## other object's either.
  let made = v.named(at.ps, at.root & "#" & $site.id & "." & at.path)
  for (p, sum) in at.ps:
    let targets = at.targetsAt(p)
    let there = s.vals[at.root].getOrDefault(at.path.onto(p))
    var held: Origins
    for o in made[p]:
      let own = o.staysIn(at, targets, made[p])
      o.failIfNotFree(own, o.held == at.root, at.text, sum, site.span)
      if own:
        if All notin at.path: held.addNew @[o.backIn(there)]
      elif o.param and targets.anyIt(it.param):
        w.askCaller(o, targets, at.text, sum)
        if All notin at.path: held.addNew targets
      else:
        s.give(o, targets, at.text, inLocal = true)
        held.addNew @[o]
    # What is in the hand stays in it, changed or not.
    for o in at.first.getOrDefault(p):
      if o.held != "":
        for x in held.mitems: x.held = o.held
    let path = at.path.onto(p)
    if All in at.path: s.vals[at.root].mgetOrPut(path, @[]).addNew held
    else: s.vals[at.root][path] = held

proc storeKept(w: var Walk, s: var Env, at: Spot, v: Val, site: Expr) =
  for (p, sum) in at.ps:
    let targets = at.targetsAt(p)
    let whole = if targets.len > 0 and targets[0].key.endsWith(p):
                  targets[0].key[0 ..< targets[0].key.len - p.len].strip(leading = false, chars = {'.'})
                else: ""
    w.keep(s, v.getOrDefault(p), targets, at.text, sum, site.span, whole)
    s.staleElements targets
    w.sum.rebuilds.addNew targets.filterIt(it.param and All in it.key)

proc storeAt(w: var Walk, s: var Env, at: Spot, v: Val, site: Expr) =
  if at.ps.len == 0: return
  if at.root == "": w.storeKept(s, at, v, site)
  elif at.path == "": w.storeWhole(s, at, v, site)
  else: w.storePart(s, at, v, site)

proc store(w: var Walk, target: Expr, v: Val, s: var Env, site: Expr) =
  ## `target = v`.
  if target.kind == exkVar: s.staleIndex target.name
  w.storeAt(s, w.spotOf(target, s), v, site)

proc handOver(w: var Walk, e: Expr, s: var Env) =
  ## A message, or a value given to a slab or a pool: kept from here on.
  let value = case e.kind
              of exkSend: e.sendPayload
              of exkSlabOp: e.slabValue
              else: e.poolValue
  if value == nil: return
  let there = if e.kind == exkSend or e.kind == exkSlabOp and e.slabOp == soNew: Val()
              else: w.storageVal(e)
  let place = case e.kind
              of exkSend: e.sendActor
              of exkSlabOp: e.slabRef.refName
              else: e.poolRef.refName
  let held = w.eval(value, s)
  for (path, sum) in w.partsOf(value):
    w.keep(s, held.getOrDefault(path), there.getOrDefault(path), place, sum, e.span)

proc listEffects(w: var Walk, call: Expr, d: Decl, s: var Env) =
  ## std/seq's fns that change a list in place. `setAt` is `xs[i] = v`; after
  ## the others an element may be at another index.
  if d.externWrites != @["items"]: return
  let items = w.p.res.writtenArg(call, d, "items")
  if items == nil: return
  if d.name == "setAt":
    let index = w.p.res.writtenArg(call, d, "index")
    let value = w.p.res.writtenArg(call, d, "value")
    let slot = Expr(span: call.span, kind: exkBracket, brReceiver: items, brArgs: @[index])
    w.store(slot, w.eval(value, s), s, call)
    return
  let (root, _) = w.localRoot(items, s)
  for os in w.eval(items, s).values:
    s.staleElements os
    w.sum.rebuilds.addNew os.filterIt(it.param and All in it.key)
  if root == "" or not isTakeOut(d): return
  for os in s.vals[root].mvalues:
    for o in os.mitems:
      if All in o.key: o.less = root

proc handedOver(e: Expr): Expr =
  ## The `@s` in `@s` or `@s.value`, or nil.
  result = if e != nil and e.kind == exkField and e.fieldName == "value": e.receiver else: e
  if result != nil and (result.kind != exkVar or not result.handsOver): result = nil

proc passesOn(sum: Summary, param: string): bool =
  ## Does the fn keep what `param` holds, or give it back?
  for k in sum.keeps:
    if k.value.key.rootOf == param: return true
  for os in sum.gives.values:
    for o in os:
      if o.param and o.key.rootOf == param: return true

proc checkPutSomewhere(w: Walk, call: Expr, d: Decl, sum: Summary) =
  ## `{s: @s} f`, where `f` only looks: what was taken out would be lost.
  for p in d.fnParams:
    let a = w.p.res.writtenArg(call, d, p.name).handedOver
    if a != nil and w.p.parts(p.typ).len > 0 and not sum.passesOn(p.name):
      fail(dcTrTaken, "`" & d.name & "` only looks at `" & a.name & "` and does not keep " &
           "it, so it would be lost. Fix: write `" & a.name & "` here, and store `@" &
           a.name & "`", a.span)

proc callEffects(w: var Walk, call: Expr, s: var Env) =
  ## What the callee keeps of its arguments, and the collections it replaces.
  if call.kind in {exkSlabOp, exkPoolOp}: w.handOver(call, s)
  let d = calleeDecl(w.p.res, w.m, call)
  if d != nil and d.fnBody == nil: w.listEffects(call, d, s)
  if not w.p.isReadable(d): return
  let sum = w.p.summaryOf(d)
  if sum == nil: return
  w.checkPutSomewhere(call, d, sum)
  let given = w.handedTo(call, d, s)
  for k in sum.keeps:
    var targets: Origins
    for t in k.targets: targets.addNew t.fromCaller(given)
    w.keep(s, k.value.fromCaller(given), targets, k.place, k.sum, call.span)
  for r in sum.rebuilds: s.staleElements r.fromCaller(given)

proc chainStep(w: var Walk, base: Expr, st: ChainStep, s: var Env, site: Expr) =
  let call = w.p.res.stepCall(st)
  if call != nil:
    w.callEffects(call, s)
    w.store(base, w.callVal(call, w.partsOf(base), s), s, site)
  elif st.target != nil and st.target.kind == exkVar:
    # `..c {v}`: the field, whose value is the payload's only one.
    let arg = st.arg.soleFieldValue
    w.storeAt(s, w.spotOf(base, s, st.target.name), w.eval(arg, s), site)

proc step(w: var Walk, e: Expr, s: Env, handled: var bool): Env =
  result = s
  if e in w.tails: discard w.onReturn(e, s)
  case e.kind
  of exkAssign:
    handled = true
    result = w.flow(e.assignVal, w.flow((if e.isDecl: nil else: e.target), s))
    if e.isDecl:
      if e.target.kind == exkVar: w.declare(e, result)
    else: w.store(e.target, w.eval(e.assignVal, result), result, e)
  of exkBracketAssign:
    handled = true
    result = w.flow(e.brValue, w.flowChildren(e.brTarget, s))
    w.store(e.brTarget, w.eval(e.brValue, result), result, e)
  of exkChain:
    handled = true
    result = w.flowChildren(e, s)
    for st in e.steps: w.chainStep(e.base, st, result, e)
  of exkSend, exkSlabOp, exkPoolOp:
    handled = true
    result = w.flowChildren(e, s)
    w.handOver(e, result)
  else:              # not a gap: a call, or nothing that keeps a value
    if e.kind != exkCall and not w.isReadCall(e): return
    handled = true
    result = w.flowChildren(e, s)
    w.callEffects((if w.p.res.hasCall(e): w.p.res.call(e) else: e), result)

proc onReturn(w: var Walk, e: Expr, s: Env): Env =
  w.sum.gives.merge w.eval(e, s)
  s

proc atArm(w: var Walk, e: Expr, i: int, s: Env): Env =
  result = s
  let p = e.arms[i].pattern
  if p == nil or p.kind != pkBind: return
  result.vals[p.name] = w.eval(e.subject, s)
  result.home[p.name] = result.vals[p.name]

proc afterBlock(w: var Walk, e: Expr, s: Env): Env =
  ## The block's locals end, and an outer one they hid is itself again.
  result = s
  if w.laps.hasKey(e.id): result.staleIndex w.laps[e.id]
  for st in e.stmts:
    if st == nil or st.kind != exkAssign or not st.isDecl or
       st.target.kind != exkVar: continue
    result.vals.del st.target.name
    result.home.del st.target.name
    if result.hidden.len > 0 and result.hidden[^1][0] == st.target.name:
      let (name, v, h) = result.hidden.pop
      result.vals[name] = v
      result.home[name] = h

# --- a whole fn -------------------------------------------------------------

proc keptValue(e: Expr): Expr =
  ## What the statement `e` stores or returns, or nil.
  case e.kind
  of exkAssign: (if e.isDecl: nil else: e.assignVal)
  of exkBracketAssign: e.brValue
  of exkReturn: e.returnVal
  else: nil

proc goesOn(w: Walk, d: Decl, name: string): bool =
  ## Is the local `name` stored or returned? Then that is what is checked.
  for n in d.fnBody.nodes:
    let v = n.keptValue
    if v != nil and v.mentionsName(name): return true
  w.tails.anyIt(it.mentionsName(name))

proc checkStrays(w: Walk, d: Decl) =
  ## `let b = {c: a.c, id: 9} Session` that goes nowhere: a second object with
  ## the state of the first.
  for (name, site, whose) in w.strays:
    if w.goesOn(d, name): continue
    let sums = w.partsOf(site.assignVal)
    refuse(Origin(key: whose), name, sums[0].sum, site.span)

proc entry(w: Walk, d: Decl, asMessage: bool): Env =
  ## The params: `self` is the caller's object, the others loose until the
  ## caller says what they are. A handler's come with the message, for good.
  for p in d.fnParams:
    let ps = w.p.parts(p.typ)
    if ps.len == 0: continue
    var v: Val
    for (path, _) in ps:
      let root = if asMessage: p.name & "#0" else: p.name
      v[path] = @[Origin(key: root.onto(path), param: not asMessage,
                         loose: p.name != "self")]
    result.vals[p.name] = v
    if p.name != "self": result.home[p.name] = v

proc read(p: Program, d: Decl, m: Module, asMessage = false): Summary =
  ## One body, checked, and what its callers need of it.
  result = Summary()
  var w = Walk(p: p, m: m, sum: result)
  if d.kind == dkFn: w.tails.addTails implicitTailValue(d.fnBody)
  for n in d.fnBody.nodes:
    if n.kind == exkFor and n.iter != nil and n.iter.kind in {pkVar, pkBind}:
      w.iters[n.iter.name] = n.iterable
      w.laps[n.body.id] = n.iter.name
  discard w.walkBody(d.fnBody, w.entry(d, asMessage))
  w.checkStrays d

proc summaryOf(p: Program, d: Decl): Summary =
  ## What `d` gives and keeps, or nil while it is itself being read.
  if p.done.hasKey(d.id): return p.done[d.id]
  if d.id in p.open: return nil
  p.open.incl d.id
  let (path, m) = p.homeOf[d.id]
  inModule(path): result = p.read(d, m)
  p.open.excl d.id
  p.done[d.id] = result

proc addModule(p: Program, path: string, m: Module) =
  for d in m.allDecls:
    if d.isImportedCopy or not d.id.isSet: continue
    if d.kind in {dkType, dkObject}: p.types[d.name] = d
    if d.kind == dkObject or d.kind in {dkFn, dkTask} and d.fnBody != nil: p.homeOf[d.id] = (path, m)

proc hasStates*(m: Module): bool =
  ## Does the module declare a type with `transitions:`?
  m.decls.anyIt(it != nil and it.kind == dkType and it.typeBody != nil and
                it.typeBody.kind == tkSum and it.typeBody.transitions.len > 0)

proc checkBodies(p: Program, path: string, m: Module) =
  for d in m.allDecls:
    if d.isImportedCopy: continue
    if d.kind == dkActor:
      for h in d.handlers:
        if h.fnBody != nil:
          inModule(path): discard p.read(h, m, asMessage = true)
    elif d.kind in {dkFn, dkTask} and d.fnBody != nil and not d.isDecision:
      if p.isReadable(d): discard p.summaryOf(d)
      else:
        inModule(path): discard p.read(d, m)

proc checkStateOwners*(res: Resolution, mods: seq[(string, Module)]) =
  ## Every body of the program, when it has a type with `transitions:` at all.
  if not mods.anyIt(it[1].hasStates): return
  let p = Program(res: res)
  for (path, m) in mods: p.addModule(path, m)
  for (path, m) in mods: p.checkBodies(path, m)
