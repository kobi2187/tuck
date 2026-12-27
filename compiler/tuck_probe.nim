# compiler/tuck_probe.nim: what a debug build's probes do at run time.
#
# `tuck b --track:FN.NAME` and its kin write a call here after every statement
# that writes the variable (compiler/probes.nim). It keeps each change with
# the line that made it, and stops where it was asked to: in the debugger when
# one is attached, else with the changes that led there on stderr and exit 1.
# Linked only into a program that has a probe.
#
# NOTHING HERE TOUCHES THE HEAP. The program runs with no memory manager, so a
# string made here would never be freed, and a probe in a loop runs millions
# of times. Text is built in buffers of a fixed size; what does not fit is cut
# with an ellipsis. It is still READ: a value's `sum` covers all of it, so a
# change past what is shown is a change.
#
# TUCK_TRACK_LOG=FILE   write the changes there, one JSON object to a line
#                       (docs/debugging.md), instead of to stderr
# TUCK_DEBUGGER=1       a debugger is attached (Linux finds out by itself)
import std/[atomics, enumutils, typetraits]
import ./tuck_say, ./tuck_debug

const
  TextRoom = 240       ## a value's text
  LastKept = 12        ## how many changes a stop shows
  Places = 256         ## variables told apart (a fn called again has its own)
  ItemsShown = 16      ## elements of a list, before the ellipsis
  LogLimit = 8 * 1024 * 1024  ## a change past this many bytes is not written

type
  Buf[N: static int] = object
    ## Text of at most N bytes.
    len: int
    cut: bool
    hidden: bool             ## for now only `sum` hears of what is put
    sum: uint64              ## of everything put, shown or not
    s: array[N + 4, char]    # room for the ellipsis and a zero

  Text = Buf[TextRoom]       ## a value as text
  Line = Buf[8 * TextRoom]   ## a line of output: two values, a path, a name

  Place = object
    ## One variable as last seen: whose probe, where it lives, what it held.
    label: cstring
    address: pointer
    now: Text

  Change = object
    count: int
    line: int
    file, label: cstring
    was, now: Text

# --- text -------------------------------------------------------------------

proc mix[N](t: var Buf[N], v: uint64) {.inline.} =
  t.sum = (t.sum xor v) * 0x9E3779B97F4A7C15'u64
  t.sum = t.sum xor (t.sum shr 29)

proc put[N](t: var Buf[N], c: char) =
  t.mix uint64(ord(c)) + 1
  if t.hidden: discard
  elif t.len < N:
    t.s[t.len] = c
    inc t.len
  elif not t.cut:
    t.cut = true
    for c in "\u2026":
      t.s[t.len] = c
      inc t.len

proc put[N](t: var Buf[N], s: openArray[char]) =
  for c in s: t.put c

proc put[N](t: var Buf[N], s: cstring) =
  for i in 0 ..< s.len: t.put s[i]

proc view[N](t: Buf[N]): cstring = cast[cstring](addr t.s)   # always ends in a zero

proc printedInto(into: var Text, format: cstring, v: float64) =
  proc snprintf(buf: ptr char, size: csize_t, frmt: cstring): cint
    {.importc, header: "<stdio.h>", varargs.}
  var b: array[40, char]
  discard snprintf(addr b[0], csize_t(b.len), format, v)
  into.put cast[cstring](addr b)
  for c in b:                      # a whole number is still a float: `2.0`
    if c in {'.', 'e', 'n', 'i'}: return
  into.put ".0"

proc digits[N](t: var Buf[N], v: uint64) =
  var b: array[20, char]
  var at = b.len
  var n = v
  while true:
    dec at
    b[at] = char(ord('0') + int(n mod 10))
    n = n div 10
    if n == 0: break
  t.put b.toOpenArray(at, b.high)

const Mark = "\u02D1"   ## what the compiler joins a name's parts with

proc has(s, part: string, at: int): bool =
  if at < 0 or at + part.len > s.len: return false
  for i in 0 ..< part.len:
    if s[at + i] != part[i]: return false
  true

proc lastMark(name: string): int =
  for i in countdown(name.len - Mark.len, 0):
    if name.has(Mark, i): return i
  -1

template plainName(name: string): openArray[char] =
  ## A Tuck name as written: `tuckˑvˑtotal` is `total`.
  let at = name.lastMark
  name.toOpenArray(if at < 0: 0 else: at + Mark.len, name.high)

proc show[T](t: var Text, v: T, depth = 0)

proc mixItem[T](t: var Text, v: T, depth: int) {.inline.} =
  ## An item past those shown. Numbers go in as they are: a long list is read
  ## whole at every write to it.
  when T is (SomeInteger or bool or char or enum): t.mix cast[uint64](ord(v))
  elif T is SomeFloat: t.mix cast[uint64](float64(v))
  else: t.show(v, depth)

proc showItems[T](t: var Text, items: openArray[T], depth: int) =
  t.put '['
  for i in 0 ..< items.len:
    if i > 0: t.put ", "
    if i == ItemsShown:
      t.put "\u2026 "
      t.digits uint64(items.len)
      t.put " items"
      let was = t.hidden
      t.hidden = true
      for k in i ..< items.len: t.mixItem(items[k], depth + 1)
      t.hidden = was
      break
    t.show(items[i], depth + 1)
  t.put ']'

proc showEnum[T: enum](t: var Text, v: T) =
  const named = block:
    var all: seq[(string, int)]
    when T is Ordinal:
      for e in T: all.add ($e, ord(e))
    else:                      # values with gaps between them
      for e in enumutils.items(T): all.add ($e, ord(e))
    all
  for i in 0 .. named.high:
    if named[i][1] == ord(v):
      t.put plainName(named[i][0])
      return
  t.show ord(v)

proc showStr(t: var Text, s: openArray[char]) =
  t.put '"'
  for c in s:
    case c
    of '\n': t.put "\\n"
    of '\t': t.put "\\t"
    of '\r': t.put "\\r"
    of '"': t.put "\\\""
    of '\\': t.put "\\\\"
    of '\0' .. '\8', '\11', '\12', '\14' .. '\31', '\127':
      const hex = "0123456789abcdef"
      t.put "\\x"
      t.put hex[ord(c) shr 4]
      t.put hex[ord(c) and 15]
    else: t.put c
  t.put '"'

proc showRecord[T: object | tuple](t: var Text, v: T, depth: int) =
  t.put '{'
  var first = true
  for name, field in v.fieldPairs:
    if not first: t.put ", "
    first = false
    t.put plainName(name)
    t.put ": "
    t.show(field, depth + 1)
  t.put '}'

proc showVariant[T: object](t: var Text, v: T, depth: int) =
  ## `Loading {progress: 3}`: a sum type is its state and that state's fields.
  t.showEnum v.kind
  for name, field in v.fieldPairs:
    when field is object:
      if name.has("tuck" & Mark & "variant", 0):
        t.put ' '
        t.showRecord(field, depth)

proc showResult[T: object](t: var Text, v: T, depth: int) =
  ## What a fallible or optional value came out as.
  case ord(v.status)
  of 0: t.show(v.value, depth)
  of 1:
    t.put "err "
    t.digits uint64(v.err)
  else: t.put "absent"

proc showNumber[T: SomeNumber](t: var Text, v: T) =
  when T is SomeFloat: t.printedInto("%.10g", float64(v))
  elif T is SomeUnsignedInt: t.digits uint64(v)
  else:
    if v < 0: t.put '-'
    t.digits(if v < 0: 0'u64 - cast[uint64](int64(v)) else: uint64(v))

proc showObject[T: object | tuple](t: var Text, v: T, depth: int) =
  ## Past some depth only `sum` hears of it.
  let was = t.hidden
  if depth > 6:
    t.put "\u2026"
    t.hidden = true
  when compiles(v.status) and compiles(v.err) and compiles(v.value): t.showResult(v, depth)
  elif T is object and compiles(ord(v.kind)): t.showVariant(v, depth)
  else: t.showRecord(v, depth)
  t.hidden = was

proc showText[T: char | string | cstring](t: var Text, v: T) =
  when T is char: t.showStr([v])
  elif T is string: t.showStr v
  else: (if v == nil: t.put "nil" else: t.showStr v.toOpenArray(0, v.len - 1))

proc showScalar[T](t: var Text, v: T) =
  when T is bool: t.put(if v: "true" else: "false")
  elif T is enum: t.showEnum v
  elif T is SomeNumber: t.showNumber v
  elif T is (ref or ptr or pointer or proc): t.put(if v == nil: "nil" else: "<ref>")
  else: t.put "<value>"

proc show[T](t: var Text, v: T, depth = 0) =
  ## A value as Tuck writes it, as far as there is room.
  when T is distinct: t.show(distinctBase(v), depth)
  elif T is (char or string or cstring): t.showText v
  elif T is (seq or array): t.showItems(v, depth)
  elif T is (object or tuple): t.showObject(v, depth)
  else: t.showScalar v

# --- the record ---------------------------------------------------------------

type CFile {.importc: "FILE", header: "<stdio.h>", incompleteStruct.} = object
proc fopen(path, mode: cstring): ptr CFile {.importc, header: "<stdio.h>".}
proc fclose(f: ptr CFile): cint {.importc, header: "<stdio.h>".}
proc fflush(f: ptr CFile): cint {.importc, header: "<stdio.h>".}
proc fputs(s: cstring, f: ptr CFile): cint {.importc, header: "<stdio.h>".}
proc rename(a, b: cstring): cint {.importc, header: "<stdio.h>".}
proc getenv(name: cstring): cstring {.importc, header: "<stdlib.h>".}
var cStderr {.importc: "stderr", header: "<stdio.h>".}: ptr CFile

var
  busy: Atomic[bool]                 ## one thread at a time below
  places: array[Places, Place]
  taken, evict: int
  kept: array[LastKept, Change]      ## the last ones, `changes mod LastKept`
  changes: int
  log: ptr CFile                     ## stderr when no file was asked for
  toFile: bool
  logged: int

proc enter() =
  while busy.exchange(true, moAcquire): discard

proc leave() = busy.store(false, moRelease)

proc openLog() =
  if log != nil: return
  let path = getenv("TUCK_TRACK_LOG")
  if path != nil and path.len > 0: log = fopen(path, "w")
  toFile = log != nil
  if log == nil: log = cStderr

proc rollLog() =
  ## Past the limit, start again: the file before it is FILE.1. What led to a
  ## stop is near the end, so the end is what is never lost.
  if not toFile or logged < LogLimit: return
  let path = getenv("TUCK_TRACK_LOG")
  var older: Line
  older.put path
  older.put ".1"
  discard fclose(log)
  discard rename(path, older.view)
  log = fopen(path, "w")
  logged = 0
  if log == nil:
    log = cStderr
    toFile = false

proc emit(line: var Line) =
  line.put '\n'
  logged += line.len
  discard fputs(line.view, log)
  if toFile: discard fflush(log)

proc quoted(line: var Line, s: cstring) =
  ## A JSON string. A value's own escapes are already in its text.
  line.put '"'
  for i in 0 ..< s.len:
    if s[i] in {'"', '\\'}: line.put '\\'
    line.put s[i]
  line.put '"'

proc fileName(path: cstring): cstring =
  ## The last part of a path.
  var at = 0
  for i in 0 ..< path.len:
    if path[i] in {'/', '\\'}: at = i + 1
  cast[cstring](addr path[at])

proc unseen(c: Change): bool = c.was.len > 0 and c.was.s == c.now.s
  ## The two read the same: the difference is in the part left out.

proc putChange(line: var Line, c: Change) =
  ## `app.tuck:12: main.total 3 -> 7`
  line.put fileName(c.file)
  line.put ':'
  line.digits uint64(c.line)
  line.put ": "
  line.put c.label
  if c.was.len > 0:
    line.put ' '
    line.put c.was.view
    line.put " -> "
  else: line.put " = "
  line.put c.now.view
  if c.unseen: line.put " (changed past what is shown)"

proc putJson(line: var Line, kind: cstring, c: Change) =
  line.put "{\"kind\": "
  line.quoted kind
  line.put ", \"n\": "
  line.digits uint64(c.count)
  line.put ", \"file\": "
  line.quoted c.file
  line.put ", \"line\": "
  line.digits uint64(c.line)
  line.put ", \"name\": "
  line.quoted c.label
  if c.was.len > 0:
    line.put ", \"was\": "
    line.quoted c.was.view
  if c.now.len > 0:
    line.put ", \"now\": "
    line.quoted c.now.view
  if c.unseen: line.put ", \"unseen\": true"
  line.put '}'

proc write(kind: cstring, c: Change) =
  openLog()
  rollLog()
  var line: Line
  if toFile: line.putJson(kind, c) else: line.putChange(c)
  line.emit

proc remember(c: Change) =
  kept[changes mod LastKept] = c
  inc changes

proc stop(why: cstring, c: Change) =
  ## In a debugger: pause there, and go on when it does. Otherwise say what
  ## led here and end the program.
  if tuckDebugged():
    if toFile: write("stop", c)
    leave()
    tuckBreak()
    return
  var line: Line
  line.put "tuck: "
  line.put why
  line.put " at "
  line.put fileName(c.file)
  line.put ':'
  line.digits uint64(c.line)
  line.put ": "
  line.put c.label
  line.put '\n'
  discard fputs(line.view, cStderr)
  if changes > 0: discard fputs("the last changes:\n", cStderr)
  for i in max(0, changes - LastKept) ..< changes:
    line = default(Line)
    line.put "  "
    line.putChange kept[i mod LastKept]
    line.put '\n'
    discard fputs(line.view, cStderr)
  if toFile: write("stop", c)
  quit(1)

proc placeOf(label: cstring, address: pointer): ptr Place =
  ## The variable's own record. When there is no room the oldest is given up:
  ## its next change reads as its first.
  for p in places.mitems:
    if p.label == label and p.address == address: return addr p
  if taken < Places:
    result = addr places[taken]
    inc taken
  else:
    result = addr places[evict]
    evict = (evict + 1) mod Places
  result[] = Place(label: label, address: address)

proc sameText(a, b: Text): bool =
  a.len == b.len and a.sum == b.sum and a.s == b.s

proc record(label, file: cstring, line: int, address: pointer, now: Text,
            pauses, isNew: bool) =
  enter()
  let place = placeOf(label, address)
  if not sameText(place.now, now):
    let c = Change(count: changes + 1, line: line, file: file, label: label,
                   was: place.now, now: now)
    place.now = now
    remember c
    write("change", c)
    if pauses and (c.was.len > 0 or not isNew):   # a first value is no change
      stop("a tracked variable changed", c)   # leaves the lock when it returns
      return
  leave()

proc judge(cond, file: cstring, line: int, holds: bool) =
  ## Stops when the condition STOPS being true, not at every write while it
  ## is not: going on from there would otherwise pause at each one.
  enter()
  let place = placeOf(cond, nil)
  let was = place.now.len == 0 or place.now.s[0] == 't'
  place.now = default(Text)
  place.now.put(if holds: "true" else: "false")
  if was and not holds:
    stop("not true", Change(count: changes, line: line, file: file, label: cond))
    return
  leave()

# --- what the emitted code calls --------------------------------------------------

proc tuckTracked*[T](label, file: cstring, line: int, address: pointer, v: T,
                     pauses, isNew: bool) {.noSideEffect, gcsafe, raises: [], noinline.} =
  {.cast(noSideEffect), cast(gcsafe), cast(raises: []).}:
    var now: Text
    now.show v
    record(label, file, line, address, now, pauses, isNew)

template tuckTrack*(label, file: cstring, line: int, v: untyped, pauses, isNew: bool) =
  ## After a statement that wrote `v`, or (`isNew`) declared it.
  when compiles(unsafeAddr v): tuckTracked(label, file, line, unsafeAddr v, v, pauses, isNew)
  else: tuckTracked(label, file, line, nil, v, pauses, isNew)

proc tuckHolds*(cond, file: cstring, line: int, holds: bool)
    {.noSideEffect, gcsafe, raises: [], noinline.} =
  ## After a statement that wrote a name the condition reads.
  {.cast(noSideEffect), cast(gcsafe), cast(raises: []).}: judge(cond, file, line, holds)
