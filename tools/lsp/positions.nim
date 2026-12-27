# tools/lsp/positions.nim
#
# Tuck counts lines and byte columns from 1; the protocol counts lines and
# UTF-16 units from 0.
import std/[json, strutils, unicode, uri]

proc utf16Len(s: string): int =
  for r in s.runes: result += (if int(r) > 0xFFFF: 2 else: 1)

proc lineOf*(text: string, line: int): string =
  ## Line `line`, from 1; "" when there is none.
  var n = 0
  for l in text.splitLines:
    inc n
    if n == line: return l

proc toCharacter*(line: string, col: int): int =
  ## The protocol's character for the byte column `col` of `line`.
  utf16Len(line[0 ..< clamp(col - 1, 0, line.len)])

proc toColumn*(line: string, character: int): int =
  ## The byte column of the protocol's `character` in `line`.
  var units = 0
  var at = 0
  for r in line.runes:
    if units >= character: break
    units += (if int(r) > 0xFFFF: 2 else: 1)
    at += r.size
  at + 1

const WordChars* = {'a'..'z', 'A'..'Z', '0'..'9', '_'}

proc wordAt*(line: string, col: int): tuple[word: string, start: int] =
  ## The name that covers byte column `col`, and the column it starts at.
  var a = min(col - 1, line.len)
  if a < line.len and line[a] notin WordChars and a > 0: dec a
  if a >= line.len: a = line.len - 1
  if a < 0 or line[a] notin WordChars: return
  var b = a
  while a > 0 and line[a - 1] in WordChars: dec a
  while b + 1 < line.len and line[b + 1] in WordChars: inc b
  (line[a .. b], a + 1)

proc rangeJson*(text: string, line, col, width: int): JsonNode =
  ## `width` bytes from `line:col`, as a protocol range.
  let l = lineOf(text, line)
  let row = max(line - 1, 0)
  %*{"start": {"line": row, "character": toCharacter(l, col)},
     "end": {"line": row, "character": toCharacter(l, col + width)}}

proc wordRange*(text: string, line, col: int): JsonNode =
  ## The name, number or string at `line:col`; one character when it is neither.
  let l = lineOf(text, line)
  var stop = max(col - 1, 0)
  if stop < l.len and l[stop] == '"':
    stop = l.find('"', stop + 1)
    stop = if stop < 0: l.len else: stop + 1
  else:
    while stop < l.len and l[stop] in WordChars: inc stop
  rangeJson(text, line, max(col, 1), max(stop - max(col - 1, 0), 1))

proc toPath*(uri: string): string =
  ## The path of a `file:` address; "" for any other (an unsaved new file).
  let u = parseUri(uri)
  if u.scheme != "file": "" else: decodeUrl(u.path, decodePlus = false)

proc toUri*(path: string): string =
  var parts: seq[string]
  for p in path.split('/'): parts.add encodeUrl(p, usePlus = false)
  "file://" & parts.join("/")
