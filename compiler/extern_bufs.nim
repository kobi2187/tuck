# compiler/extern_bufs.nim
#
# Guarded byte buffers at the C boundary (owner, 2026-12-30).
#
# A C fn that reads or writes bytes takes a `BufRead` or a `BufWrite`, each
# with the parameter that carries its size:
#
#   extern [c, header: "zstd.h", lib: "zstd"]:
#     fn ZSTD_compress({dst: BufWrite [size: dstCapacity], dstCapacity: u64,
#                       src: BufRead [size: srcSize], srcSize: u64,
#                       level: i32}) -> u64 [gives: dst, length: result]
#
# Tuck calls it with the bytes to read and the room to write, and gets back the
# bytes written: `{dst: 4096, src: data, level: 3} ZSTD_compress` is a
# `{result: u64, dst: Seq[u8]}`. No pointer and no size is ever written in
# Tuck, so none can be wrong.
#
# Behind the call the runtime maps each buffer for that one call alone: what C
# reads is a copy in read-only pages, what it writes is fresh pages, and an
# unmapped page follows each. So the processor stops C at its first byte past
# a buffer, at any write to what it only reads, and (the pages are unmapped
# when the call returns) at any later use of a pointer it kept. The bytes come
# back as a copy of the length C reported, and only when that length fits the
# room. Hosted targets only: a board or a kernel has no page mapping, and the
# guarantee is not given in a weaker form (TK-TG01, target_rules).
#
# This module checks that a declaration adds up and rewrites its signature:
# `fnParams` and `fnReturnType` become what Tuck calls it with, and
# `externRawParams` / `externRawReturn` keep what C takes, for the backends.
import ast, strutils, sequtils

const
  Guarded* = ["BufRead", "BufWrite"]
  SizeTypes = ["u16", "u32", "u64", "i32", "i64", "int", "usize"]

proc bufRole*(t: Type): string =
  ## `BufRead` or `BufWrite`, or "" for any other type.
  if t != nil and t.kind == tkNamed and t.qualifier.len == 0 and t.name in Guarded: t.name
  else: ""

proc bufSize*(t: Type): string =
  ## The parameter a guarded buffer's `[size: n]` names, or "".
  if t != nil:
    for a in t.attrs:
      if a.name == "size": return a.value.strip

proc isGuarded*(d: Decl): bool =
  ## A C fn that takes a guarded buffer.
  d != nil and d.kind == dkFn and d.externRawParams.len > 0

proc returnsNothing*(t: Type): bool =
  t == nil or (t.kind == tkNamed and t.name == "void")

proc sizeOwner*(d: Decl, param: string): string =
  ## The guarded buffer whose size `param` carries, or "".
  for p in d.externRawParams:
    if bufRole(p.typ) != "" and bufSize(p.typ) == param: return p.name

proc hasGuarded*(m: Module): bool =
  ## Does the module declare a C fn that takes a guarded buffer?
  for d in m.decls:
    if d.kind == dkExtern:
      for mem in d.mixinMembers:
        if mem.isGuarded: return true

proc lengthByAddress*(d: Decl): bool =
  ## Does C write the length back through the size parameter's address
  ## (`[length: destLen]`), rather than return it (`[length: result]`)?
  d.isGuarded and d.externLength != "" and d.externLength != "result"

proc named(sp: Span, name: string): Type = Type(span: sp, kind: tkNamed, name: name)

proc bytesType(sp: Span): Type =
  Type(span: sp, kind: tkApp, base: named(sp, "Seq"), args: @[named(sp, "u8")])

proc sizeOf(d: Decl, p: Param): string =
  ## What is wrong with a guarded parameter's size, or "".
  let size = bufSize(p.typ)
  if size == "":
    return "`" & p.name & ": " & p.typ.name & "` names no size: write `" & p.name &
           ": " & p.typ.name & " [size: n]`, `n` being the parameter that carries it"
  let found = d.fnParams.filterIt(it.name == size)
  if found.len == 0: return "`[size: " & size & "]` names no parameter of " & d.name
  let t = found[0].typ
  if t == nil or t.kind != tkNamed or t.name notin SizeTypes:
    return "`" & size & "` carries the size of `" & p.name & "`, so it is an integer: " &
           SizeTypes.join(", ")

proc writtenBuffers(d: Decl, written: var seq[string]): string =
  ## Each buffer's size, checked; the written ones into `written`. What is
  ## wrong, or "".
  var sizes: seq[string]
  for p in d.fnParams:
    let role = bufRole(p.typ)
    if role == "": continue
    let wrong = d.sizeOf(p)
    if wrong != "": return wrong
    let size = bufSize(p.typ)
    if size in sizes: return "`" & size & "` is the size of two buffers: give each its own"
    sizes.add size
    if role == "BufWrite": written.add p.name

proc checkLength(d: Decl, dst: string): string =
  ## Where the length of what `dst` gives back comes from: `result`, an
  ## integer C returns, or `dst`'s size, written back through its address.
  let size = d.fnParams.filterIt(it.name == dst)[0].typ.bufSize
  let r = d.fnReturnType
  if d.externLength == "result":
    if r.returnsNothing or r.kind != tkNamed or r.name notin SizeTypes:
      return d.name & " returns no integer, so its result cannot be the length: " &
             "`[length: " & size & "]` if C writes it back through `" & size & "`"
  elif d.externLength != size:
    return "`[length: " & d.externLength & "]`: the length is `result` (C returns it) or `" &
           size & "` (C writes it back through its address)"

proc checkShape(d: Decl): string =
  ## What does not add up in a guarded declaration, or "".
  if d.externHeader == "":
    return d.name & " takes a guarded buffer, which only a C fn does: declare it in " &
           "an `extern [c, header: \"...\"]` block"
  var written: seq[string]
  let wrong = d.writtenBuffers(written)
  if wrong != "": return wrong
  if written.len > 1:
    return d.name & " writes " & written.join(" and ") & ": one written buffer at most"
  if written.len == 0:
    if d.externGives != "" or d.externLength != "":
      return d.name & " writes no buffer, so it gives none back: drop `gives:` and `length:`"
    return ""
  let dst = written[0]
  if d.externGives != dst:
    return d.name & " writes `" & dst & "`: say it gives its bytes back, `[gives: " & dst &
           ", length: result]`"
  d.checkLength(dst)

proc guardBuffers*(d: Decl): string =
  ## Check a declaration that takes a guarded buffer and rewrite its signature
  ## to the one Tuck calls; what is wrong with it, or "". Any other is left.
  if d.kind != dkFn: return ""
  if not d.fnParams.anyIt(bufRole(it.typ) != ""):
    if d.externGives != "" or d.externLength != "":
      return d.name & " takes no `BufWrite`, so it has nothing to give back: " &
             "drop `gives:` and `length:`"
    return ""
  let wrong = d.checkShape
  if wrong != "": return wrong
  var sizes: seq[string]
  for p in d.fnParams:
    if bufRole(p.typ) != "": sizes.add bufSize(p.typ)
  d.externRawParams = d.fnParams
  d.externRawReturn = d.fnReturnType
  var shown: seq[Param]
  for p in d.fnParams:
    if p.name in sizes: continue
    case bufRole(p.typ)
    of "BufRead": shown.add Param(name: p.name, typ: bytesType(p.span), span: p.span)
    of "BufWrite": shown.add Param(name: p.name, typ: named(p.span, "int"), span: p.span)
    else: shown.add p
  d.fnParams = shown
  if d.externGives != "":
    let sp = d.span
    var fields: seq[FieldDef]
    if not d.externRawReturn.returnsNothing:
      fields.add FieldDef(name: "result", typ: d.externRawReturn, span: sp)
    fields.add FieldDef(name: d.externGives, typ: bytesType(sp), span: sp)
    d.fnReturnType = Type(span: sp, kind: tkRecord, fields: fields)
