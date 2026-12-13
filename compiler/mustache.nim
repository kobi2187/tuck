# compiler/mustache.nim — the template renderer `tuck gen` uses (D7,
# docs/android/DESIGN.md §5).
#
# Mustache, because a template with no logic forces every decision into the
# data — the interface report and the template's type map — which is the
# owner's "decide once, print three times" applied to bindings. Written here
# rather than taken from a package: the spec is short, a renderer of our own
# adds no dependency to pin, and it is tested against the official spec's
# cases (tests/suites/mustache_spec.nim, tests/mustache/spec/*.json).
#
# What it implements: interpolation (escaped `{{x}}`, raw `{{{x}}}` and
# `{{&x}}`), dotted names and `{{.}}`, sections over lists, objects and
# truthy values, inverted sections, comments, partials (standalone ones
# indented), set delimiters, and the standalone-line rules. Not the
# optional lambdas and inheritance modules.
#
# Falsey: `false`, `null`, an empty list, a missing name, and an empty
# string (the spec leaves "" to the language; for generated code "this
# binding has no header" reads best as a missing or empty field alike).
#
# Escaping is the caller's choice: `htmlEscape` is the spec's, and the spec
# suite uses it; `tuck gen` renders code, where `<` in `seq[T]` must stay
# `<`, so it passes `noEscape`.
import std/[json, strutils, tables]

type
  MustacheError* = object of ValueError

  TagKind = enum
    tkText, tkVar, tkSection, tkInverted, tkPartial

  Tag = ref object
    name: string
    case kind: TagKind
    of tkText: text: string
    of tkVar: escaped: bool
    of tkSection, tkInverted: children: seq[Tag]
    of tkPartial: indent: string

  Escaper* = proc (s: string): string {.nimcall.}

proc htmlEscape*(s: string): string =
  ## The spec's escaping of an interpolated `{{name}}`.
  for c in s:
    case c
    of '&': result.add "&amp;"
    of '<': result.add "&lt;"
    of '>': result.add "&gt;"
    of '"': result.add "&quot;"
    else: result.add c

proc noEscape*(s: string): string = s

proc isBlank(s: string, a, b: int): bool =
  ## `s[a ..< b]` is spaces and tabs only.
  for i in a ..< b:
    if s[i] notin {' ', '\t'}: return false
  true

type Parser = object
  src: string
  pos: int
  otag, ctag: string

proc lineEnd(src: string, i: int): int =
  ## Index just past the end of the line containing `i` (past its newline).
  let nl = src.find('\n', i)
  if nl < 0: src.len else: nl + 1

proc parseUntil(p: var Parser, closing: string): seq[Tag]

proc readTag(p: var Parser, start: int): tuple[sigil: char, body: string, stop: int] =
  ## The tag opening at `start`: its sigil, its trimmed content, and the
  ## index just past its closing delimiter.
  var j = start + p.otag.len
  var closeWith = p.ctag
  var sigil = ' '
  if j < p.src.len and p.src[j] in {'#', '^', '/', '!', '>', '&', '=', '{'}:
    sigil = p.src[j]
    inc j
    if sigil == '{': closeWith = "}" & p.ctag
    elif sigil == '=': closeWith = "=" & p.ctag
  let e = p.src.find(closeWith, j)
  if e < 0:
    raise newException(MustacheError, "unclosed tag at offset " & $start)
  (sigil, p.src[j ..< e].strip, e + closeWith.len)

type Placement = tuple[standalone: bool, lineStart, next: int]
  ## Where a tag sits: alone on its line or not, where that line starts, and
  ## where parsing resumes after it.

proc placement(p: Parser, sigil: char, start, stop: int): Placement =
  ## A standalone tag (alone on its line but for blanks) takes its whole line
  ## with it: the line holds markup, not output. Interpolation never does.
  let lineStart = if start == 0: 0 else: p.src.rfind('\n', 0, start - 1) + 1
  let eol = lineEnd(p.src, stop)
  var trailing = eol
  if eol > stop and p.src[eol - 1] == '\n':
    trailing = eol - 1
    if trailing > stop and p.src[trailing - 1] == '\r': dec trailing
  let alone = sigil in {'#', '^', '/', '!', '>', '='} and lineStart >= p.pos and
              isBlank(p.src, lineStart, start) and isBlank(p.src, stop, trailing)
  if alone: (true, lineStart, eol) else: (false, lineStart, stop)

proc setDelimiters(p: var Parser, body: string) =
  let parts = body.splitWhitespace
  if parts.len != 2:
    raise newException(MustacheError, "bad delimiter tag `" & body & "`")
  p.otag = parts[0]
  p.ctag = parts[1]

proc closeSection(body, closing: string) =
  if body != closing:
    raise newException(MustacheError, "`{{/" & body & "}}` closes nothing open" &
      (if closing != "": " (open: `" & closing & "`)" else: ""))

proc parseUntil(p: var Parser, closing: string): seq[Tag] =
  ## Tags up to the `{{/closing}}` that ends this section ("" = the end).
  while true:
    let start = p.src.find(p.otag, p.pos)
    if start < 0:
      if closing != "":
        raise newException(MustacheError, "section `" & closing & "` is not closed")
      if p.pos < p.src.len: result.add Tag(kind: tkText, text: p.src[p.pos .. ^1])
      p.pos = p.src.len
      return
    let (sigil, body, stop) = p.readTag(start)
    let at = p.placement(sigil, start, stop)
    let textEnd = if at.standalone: at.lineStart else: start
    if textEnd > p.pos: result.add Tag(kind: tkText, text: p.src[p.pos ..< textEnd])
    p.pos = at.next
    case sigil
    of '!': discard
    of '=': p.setDelimiters(body)
    of '#': result.add Tag(kind: tkSection, name: body, children: p.parseUntil(body))
    of '^': result.add Tag(kind: tkInverted, name: body, children: p.parseUntil(body))
    of '/':
      closeSection(body, closing)
      return
    of '>':
      result.add Tag(kind: tkPartial, name: body,
                     indent: (if at.standalone: p.src[at.lineStart ..< start] else: ""))
    of '&', '{': result.add Tag(kind: tkVar, name: body, escaped: false)
    else: result.add Tag(kind: tkVar, name: body, escaped: true)

proc parseTemplate(src: string): seq[Tag] =
  var p = Parser(src: src, otag: "{{", ctag: "}}")
  p.parseUntil("")

proc lookup(ctx: seq[JsonNode], name: string): JsonNode =
  ## `name` in the context stack, innermost first; a dotted name resolves its
  ## first part there and the rest inside what it found. nil when missing.
  if name == ".": return ctx[^1]
  let parts = name.split('.')
  for i in countdown(ctx.high, 0):
    let frame = ctx[i]
    if frame.kind == JObject and frame.hasKey(parts[0]):
      result = frame[parts[0]]
      for part in parts[1 .. ^1]:
        if result.kind != JObject or not result.hasKey(part): return nil
        result = result[part]
      return
  nil

proc falsey(v: JsonNode): bool =
  v == nil or v.kind == JNull or (v.kind == JBool and not v.getBool) or
    (v.kind == JArray and v.len == 0) or (v.kind == JString and v.getStr == "")

proc text(v: JsonNode): string =
  if v == nil: return ""
  case v.kind
  of JString: v.getStr
  of JInt: $v.getInt
  of JFloat: $v.getFloat
  of JBool: $v.getBool
  of JNull: ""
  of JObject, JArray: $v

proc render(tags: seq[Tag], ctx: var seq[JsonNode],
            partials: Table[string, string], esc: Escaper, depth: int): string

proc renderPartial(t: Tag, ctx: var seq[JsonNode],
                   partials: Table[string, string], esc: Escaper, depth: int): string =
  if depth > 64:
    raise newException(MustacheError, "partial `" & t.name & "` nests too deep")
  var src = partials.getOrDefault(t.name)
  if t.indent != "" and src != "":
    # Every line of a standalone partial is indented as the tag was.
    var lines = src.split('\n')
    for i in 0 ..< lines.len:
      if lines[i] != "" or i < lines.high: lines[i] = t.indent & lines[i]
    if lines[^1] == t.indent: lines[^1] = ""
    src = lines.join("\n")
  render(parseTemplate(src), ctx, partials, esc, depth + 1)

proc render(tags: seq[Tag], ctx: var seq[JsonNode],
            partials: Table[string, string], esc: Escaper, depth: int): string =
  for t in tags:
    case t.kind
    of tkText: result.add t.text
    of tkVar:
      let s = text(lookup(ctx, t.name))
      result.add(if t.escaped: esc(s) else: s)
    of tkSection:
      let v = lookup(ctx, t.name)
      if falsey(v): continue
      if v.kind == JArray:
        for item in v:
          ctx.add item
          result.add render(t.children, ctx, partials, esc, depth)
          discard ctx.pop
      else:
        ctx.add v
        result.add render(t.children, ctx, partials, esc, depth)
        discard ctx.pop
    of tkInverted:
      if falsey(lookup(ctx, t.name)):
        result.add render(t.children, ctx, partials, esc, depth)
    of tkPartial:
      result.add renderPartial(t, ctx, partials, esc, depth)

proc renderMustache*(src: string, data: JsonNode,
                     partials = initTable[string, string](),
                     esc: Escaper = htmlEscape): string =
  ## `src` rendered against `data`. Raises MustacheError on a malformed
  ## template (an unclosed tag or section, a stray close, a bad delimiter).
  var ctx = @[data]
  render(parseTemplate(src), ctx, partials, esc, 0)
