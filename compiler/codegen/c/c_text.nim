# compiler/codegen/c/c_text.nim
#
# `toStr` and `echo` in C: the text of any value.
#
# A plain value's is the runtime's. One made of parts is written the way Tuck
# writes it (#365): a list is `[1, 2]`, a record `{x: 1, name: "a"} P`, a variant
# `{r: 2} Shape.Circle`, an option its value or `none`. What Tuck has no literal
# for is marked: `<err 7>`, `<ref 0.1>` (its cell and that cell's tenancy),
# `<fn>`. Each type gets one `put` helper that appends to the text being built.
# The twins are in tuck_rt.nim, tuck_values.odin and tuckrt_d/tuck_text.d;
# tests/contract/ holds the four to one answer.
import std/[strutils]
import ../../ast
import ./c_ctx, ./c_types, ./c_helpers

proc shownName(name: string): string =
  ## A type's own name: `tuckˑtypeˑP` is `P`.
  name.rsplit("ˑ", maxsplit = 1)[^1]

proc put(text: string): string =
  "tk_str_append(o, TK_LIT(" & escape(text) & "));"

proc plainText(s: Shape, value: string): string =
  ## A number's or a truth value's text; "" for any other kind.
  case s.kind
  of skInt:
    if s.signed: "tk_int_text((int64_t)(" & value & "))"
    else: "tk_uint_text((uint64_t)(" & value & "))"
  of skFloat: "tk_float_text(" & value & ", " & $(s.c == "float") & ")"
  of skBool: "tk_bool_text(" & value & ")"
  of skVoid, skStr, skEnum, skSeq, skEdge, skArray, skRecord, skSum, skCarrier, skIface,
     skFn, skRaw: ""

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

proc putStmt(ctx: var CCodegenCtx, s: Shape, place: string): string

proc putFields(ctx: var CCodegenCtx, s: Shape, place: string): string =
  var lead = "{"
  for f in s.fields:
    result.add put(lead & f.name & ": ") & " " & ctx.putStmt(ctx.shapeOf(f.typ), place & "." & f.c) & " "
    lead = ", "
  result.add put(if s.fields.len == 0: "{}" else: "}")

proc putLive(ctx: var CCodegenCtx, s: Shape): string =
  ## The live variant of a sum, or the object an interface's value holds.
  result = "  switch (v->kind) {\n"
  for v in s.variants:
    result.add "  case " & v.tag & ": "
    let at = "v->u." & v.member
    if s.kind == skIface: result.add ctx.putStmt(v.payload, at)
    else:
      if v.payload != nil: result.add ctx.putFields(v.payload, at) & " " & put(" ") & " "
      result.add put(shownName(s.decl.name) & "." & v.name)
    result.add " break;\n"
  result.add "  default: break;\n  }\n"

proc putBody(ctx: var CCodegenCtx, s: Shape): string =
  proc items(ctx: var CCodegenCtx, count, at: string): string =
    "  " & put("[") & "\n" &
      eachElement(count, "{ if (i) " & put(", ") & " " & ctx.putStmt(ctx.elemShape(s), at) & " }") &
      "  " & put("]") & "\n"
  case s.kind
  of skSeq: ctx.items("v->len", "((" & ctx.elemShape(s).c & " *)v->p)[i]")
  of skArray: ctx.items($s.count, "v->a[i]")
  of skEdge:
    let e = ctx.elemShape(s)
    "  " & ctx.putStmt(e, "(*(" & e.c & " *)*v)") & "\n"
  of skEnum:
    var body = "  " & put(shownName(s.decl.name) & ".") & "\n  switch (*v) {\n"
    for v in s.variants: body.add "  case " & v.tag & ": " & put(v.name) & " break;\n"
    body & "  }\n"
  of skCarrier:
    let value = if s.elem == nil or ctx.elemShape(s).kind == skVoid: put("ok")
                else: ctx.putStmt(ctx.elemShape(s), "v->value")
    "  if (v->status == TK_OK) { " & value & " }\n" &
      "  else if (v->status == TK_ERR) { " & put("<err ") &
      " tk_put_own(o, tk_uint_text(v->err)); " & put(">") & " }\n  else " & put("none") & "\n"
  of skRecord:
    let name = if s.decl == nil: "" else: " " & shownName(s.decl.name)
    "  " & ctx.putFields(s, "(*v)") & (if name == "": "" else: " " & put(name)) & "\n"
  of skSum, skIface: ctx.putLive(s)
  of skVoid, skInt, skFloat, skBool, skStr, skFn, skRaw: ""

proc putStmt(ctx: var CCodegenCtx, s: Shape, place: string): string =
  ## Append the text of `place`, as it is written inside another value: a text
  ## in quotes, a tag with its type's name.
  if s.c == "tk_ref":
    return put("<ref ") & " tk_put_own(o, tk_uint_text(" & place & ".slot)); " & put(".") &
      " tk_put_own(o, tk_uint_text(" & place & ".gen)); " & put(">")
  case s.kind
  of skInt, skFloat, skBool: return "tk_put_own(o, " & plainText(s, place) & ");"
  of skStr: return "tk_put_quoted(o, " & place & ");"
  of skFn: return put("<fn>")
  of skVoid: return put("ok")
  of skRaw: return put("<raw>")
  of skEnum, skSeq, skEdge, skArray, skCarrier, skRecord, skSum, skIface: discard
  let name = "putˑ" & s.key
  let sig = "void " & name & "(tk_str *o, const " & s.c & " *v)"
  if ctx.begin(name, sig): ctx.finish(sig, ctx.putBody(s))
  name & "(o, &" & place & ");"

proc valueText*(ctx: var CCodegenCtx, s: Shape, value: string): string =
  ## `toStr`: a value in its display form, as a `str` of its own.
  case s.kind
  of skInt, skFloat, skBool: plainText(s, value)
  of skStr: "tk_str_copy(" & value & ")"
  of skEnum: ctx.enumText(s, value)
  of skVoid, skSeq, skEdge, skArray, skRecord, skSum, skCarrier, skIface, skFn, skRaw:
    let name = "textˑ" & s.key
    let sig = "tk_str " & name & "(" & s.c & " v)"
    if ctx.begin(name, sig):
      ctx.finish(sig, "  tk_str text = {0}, *o = &text;\n  " & ctx.putStmt(s, "v") & "\n  return text;\n")
    name & "(" & value & ")"
