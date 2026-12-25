# compiler/codegen/c/c_helpers.nim
#
# What a value of a type can have done to it: dropped, copied, compared, put
# into text. D and Odin have a generic runtime proc for each; C has none, so
# one is written per type the first time a program asks, walking the type's
# layout. WHERE each happens is the tree's to say (ownership_write).
import std/[sets, strutils]
import ./c_ctx, ./c_types

proc owns*(ctx: var CCodegenCtx, s: Shape): bool =
  ## Can a value of this type hold a block somebody frees?
  case s.kind
  of skStr, skSeq, skEdge: true
  of skArray: ctx.owns(ctx.elemShape(s))
  of skCarrier: s.elem != nil and ctx.owns(ctx.elemShape(s))
  of skRecord:
    for f in s.fields:
      if ctx.owns(ctx.shapeOf(f.typ)): return true
    false
  of skSum, skIface:
    for v in s.variants:
      if v.payload != nil and ctx.owns(v.payload): return true
    false
  of skVoid, skInt, skFloat, skBool, skEnum, skFn, skRaw: false

proc begin(ctx: var CCodegenCtx, name, signature: string): bool =
  ## Is `name` still to be written? Then it is declared, so that a type which
  ## holds a Seq of itself can call the helper being written.
  if name in ctx.prog.done: return false
  ctx.prog.done.incl name
  ctx.prog.protos.add "static " & signature & ";\n"
  true

proc finish(ctx: var CCodegenCtx, signature, body: string) =
  ctx.prog.helpers.add "static " & signature & " {\n" & body & "}\n"

proc eachElement(count, stmt: string): string =
  "  for (int64_t i = 0; i < " & count & "; i++) " & stmt & "\n"

proc dropStmt*(ctx: var CCodegenCtx, s: Shape, place: string): string

proc dropBody(ctx: var CCodegenCtx, s: Shape): string =
  case s.kind
  of skSeq:
    let e = ctx.elemShape(s)
    eachElement("v->len", ctx.dropStmt(e, "((" & e.c & " *)v->p)[i]")) &
      "  tk_seq_free(v);\n"
  of skEdge:
    let e = ctx.elemShape(s)
    "  if (*v == NULL) return;\n  " & ctx.dropStmt(e, "*(" & e.c & " *)*v") &
      "\n  tk_free(*v);\n  *v = NULL;\n"
  of skArray:
    eachElement($s.count, ctx.dropStmt(ctx.elemShape(s), "v->a[i]"))
  of skCarrier: "  " & ctx.dropStmt(ctx.elemShape(s), "v->value") & "\n"
  of skRecord:
    var body = ""
    for f in s.fields:
      let code = ctx.dropStmt(ctx.shapeOf(f.typ), "v->" & f.c)
      if code != "": body.add "  " & code & "\n"
    body
  of skSum, skIface:
    var body = "  switch (v->kind) {\n"
    for v in s.variants:
      let code = if v.payload == nil: "" else: ctx.dropStmt(v.payload, "v->u." & v.member)
      if code != "": body.add "  case " & v.tag & ": " & code & " break;\n"
    body & "  default: break;\n  }\n"
  of skVoid, skInt, skFloat, skBool, skStr, skEnum, skFn, skRaw: ""

proc dropStmt*(ctx: var CCodegenCtx, s: Shape, place: string): string =
  ## Free what `place` owns, and leave it empty. "" when it can own nothing.
  if not ctx.owns(s): return ""
  if s.kind == skStr: return "tk_str_drop(&" & place & ");"
  if s.kind == skSeq and not ctx.owns(ctx.elemShape(s)):
    return "tk_seq_free(&" & place & ");"
  let name = "dropˑ" & s.key
  let sig = "void " & name & "(" & s.c & " *v)"
  if ctx.begin(name, sig): ctx.finish(sig, ctx.dropBody(s))
  name & "(&" & place & ");"

proc copyText*(ctx: var CCodegenCtx, s: Shape, value: string): string

proc copyBody(ctx: var CCodegenCtx, s: Shape): string =
  case s.kind
  of skSeq:
    let e = ctx.elemShape(s)
    let slot = "((" & e.c & " *)r.p)[i]"
    "  tk_seq r = tk_seq_dup(v, sizeof(" & e.c & "));\n" &
      eachElement("r.len", slot & " = " & ctx.copyText(e, slot) & ";") & "  return r;\n"
  of skEdge:
    let e = ctx.elemShape(s)
    "  if (v == NULL) return v;\n  " & e.c & " *r = tk_alloc(sizeof(" & e.c & "));\n" &
      "  *r = " & ctx.copyText(e, "*(" & e.c & " *)v") & ";\n  return r;\n"
  of skArray:
    eachElement($s.count, "v.a[i] = " & ctx.copyText(ctx.elemShape(s), "v.a[i]") & ";") &
      "  return v;\n"
  of skCarrier:
    "  v.value = " & ctx.copyText(ctx.elemShape(s), "v.value") & ";\n  return v;\n"
  of skRecord:
    var body = ""
    for f in s.fields:
      let fs = ctx.shapeOf(f.typ)
      if ctx.owns(fs):
        body.add "  v." & f.c & " = " & ctx.copyText(fs, "v." & f.c) & ";\n"
    body & "  return v;\n"
  of skSum, skIface:
    var body = "  switch (v.kind) {\n"
    for v in s.variants:
      if v.payload != nil and ctx.owns(v.payload):
        let at = "v.u." & v.member
        body.add "  case " & v.tag & ": " & at & " = " & ctx.copyText(v.payload, at) &
          "; break;\n"
    body & "  default: break;\n  }\n  return v;\n"
  of skVoid, skInt, skFloat, skBool, skStr, skEnum, skFn, skRaw: ""

proc copyText*(ctx: var CCodegenCtx, s: Shape, value: string): string =
  ## A value that shares nothing with `value`.
  if not ctx.owns(s): return value
  if s.kind == skStr: return "tk_str_copy(" & value & ")"
  if s.kind == skSeq:
    let e = ctx.elemShape(s)
    if not ctx.owns(e): return "tk_seq_dup(" & value & ", sizeof(" & e.c & "))"
  let name = "copyˑ" & s.key
  let sig = s.c & " " & name & "(" & s.c & " v)"
  if ctx.begin(name, sig): ctx.finish(sig, ctx.copyBody(s))
  name & "(" & value & ")"

proc eqText*(ctx: var CCodegenCtx, s: Shape, a, b: string): string

proc eqBody(ctx: var CCodegenCtx, s: Shape): string =
  case s.kind
  of skSeq:
    let e = ctx.elemShape(s)
    let at = "((" & e.c & " *)$1.p)[i]"
    "  if (a.len != b.len) return false;\n" &
      eachElement("a.len", "if (!" & ctx.eqText(e, at % "a", at % "b") & ") return false;") &
      "  return true;\n"
  of skEdge:
    let e = ctx.elemShape(s)
    "  return " & ctx.eqText(e, "*(" & e.c & " *)a", "*(" & e.c & " *)b") & ";\n"
  of skArray:
    eachElement($s.count, "if (!" & ctx.eqText(ctx.elemShape(s), "a.a[i]", "b.a[i]") &
      ") return false;") & "  return true;\n"
  of skCarrier:
    # The value counts only where there is one, the code only where it failed.
    let value = if s.elem == nil: "true" else: ctx.eqText(ctx.elemShape(s), "a.value", "b.value")
    "  if (a.status != b.status) return false;\n" &
      "  if (a.status == TK_ERR) return a.err == b.err;\n" &
      "  return a.status != TK_OK || " & value & ";\n"
  of skRecord:
    var tests: seq[string]
    for f in s.fields: tests.add ctx.eqText(ctx.shapeOf(f.typ), "a." & f.c, "b." & f.c)
    "  return " & (if tests.len == 0: "true" else: tests.join(" && ")) & ";\n"
  of skSum, skIface:
    var body = "  if (a.kind != b.kind) return false;\n  switch (a.kind) {\n"
    for v in s.variants:
      if v.payload != nil:
        body.add "  case " & v.tag & ": return " &
          ctx.eqText(v.payload, "a.u." & v.member, "b.u." & v.member) & ";\n"
    body & "  default: return true;\n  }\n"
  of skVoid, skInt, skFloat, skBool, skStr, skEnum, skFn, skRaw: ""

proc eqText*(ctx: var CCodegenCtx, s: Shape, a, b: string): string =
  ## `a == b`, by value all the way down.
  case s.kind
  of skInt, skFloat, skBool, skEnum, skFn, skRaw: return "(" & a & " == " & b & ")"
  of skVoid: return "true"
  of skStr: return "tk_str_eq(" & a & ", " & b & ")"
  of skSeq, skEdge, skArray, skCarrier, skRecord, skSum, skIface: discard
  let name = "eqˑ" & s.key
  let sig = "bool " & name & "(" & s.c & " a, " & s.c & " b)"
  if ctx.begin(name, sig): ctx.finish(sig, ctx.eqBody(s))
  name & "(" & a & ", " & b & ")"

proc enumText(ctx: var CCodegenCtx, s: Shape, value: string): string =
  ## An enum prints as the tag's name.
  let name = "textˑ" & s.key
  let sig = "tk_str " & name & "(" & s.c & " v)"
  if ctx.begin(name, sig):
    var body = "  switch (v) {\n"
    for v in s.variants:
      body.add "  case " & v.tag & ": return tk_str_copy(TK_LIT(\"" & v.name & "\"));\n"
    ctx.finish(sig, body & "  }\n  return tk_int_text((int64_t)v);\n")
  name & "(" & value & ")"

proc valueText*(ctx: var CCodegenCtx, s: Shape, value: string): string =
  ## `toStr`: any plain value in its display form, as a `str` of its own.
  case s.kind
  of skInt:
    if s.signed: "tk_int_text((int64_t)(" & value & "))"
    else: "tk_uint_text((uint64_t)(" & value & "))"
  of skFloat: "tk_float_text(" & value & ", " & $(s.c == "float") & ")"
  of skBool: "tk_bool_text(" & value & ")"
  of skStr: "tk_str_copy(" & value & ")"
  of skEnum: ctx.enumText(s, value)
  of skVoid, skSeq, skEdge, skArray, skRecord, skSum, skCarrier, skIface, skFn, skRaw:
    cUnsupported("the text of a " & s.key)
