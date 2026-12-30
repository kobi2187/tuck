# lexer.nim
#
# STAGE 1 OF THE PIPELINE — text becomes tokens.
#
# Source code arrives as one long string. `fn main() -> void:` is 19
# characters; nothing in it says "this part is a keyword" or "this part is a
# name". The lexer chops the string into TOKENS, the words of the language, so
# that every later stage can stop worrying about characters:
#
#   fn main() -> void:
#     -> tkFn, tkIdent("main"), tkLParen, tkRParen, tkArrow,
#        tkIdent("void"), tkColon
#
# Why this is its own stage: without it, the parser would re-answer the same
# boring questions everywhere — is this whitespace, is this a comment, does
# this number have a decimal point, is `!=` one token or two. Answer them once
# here, and everything downstream deals in tokens.
#
# INDENTATION. Tuck uses indentation for blocks, like Python. The lexer tracks
# the indent level and emits tkIndent / tkDedent tokens when it changes. That
# turns "block structure" into ordinary tokens, so the parser can treat an
# indented block exactly like anything else with an opener and a closer. It is
# the standard trick for offside-rule languages, and it is why the parser never
# has to count spaces.
#
# What this stage does NOT do: it has no idea whether a program makes sense.
# `fn fn fn` lexes perfectly happily into three tkFn tokens. Deciding that this
# is nonsense is the parser's job (bad structure) and the typechecker's job
# (bad meaning). A lexer only knows how to spell, never what things mean.
#
# Depends on nothing in compiler/ — it sits at the very bottom of the DAG.
import os, tables

type
  TokenKind* = enum
    ## Every token the lexer produces: layout (newline, indent, dedent, EOF),
    ## literals and names, punctuation and operators, keywords, and `tkAttr` for
    ## the reserved attribute words.
    tkError,
    tkEOF,
    tkNewline,
    tkIndent,
    tkDedent,
    tkIntLit,
    tkFloatLit,
    tkStrLit,
    tkIdent,

    # Operators and Punctuations
    tkDot,        # .
    tkDotDot,     # ..  (tight — chain mutator)
    tkRange,      # spaced ` .. ` — inclusive range
    tkRangeLt,    # ..< — exclusive range
    tkColon,      # :
    tkColonColon, # ::
    tkComma,      # ,
    tkSemicolon,  # ;  only in an Array fill, `[0; 256]` (R8)
    tkArrow,      # ->
    tkFatArrow,   # =>
    tkPipe,       # |
    tkTilde,      # ~  postfix numeric cast: narrowing (issue #16)
    tkCaret,      # ^  postfix numeric cast: widening (issue #16)
    tkQuestion,   # ?
    tkBang,       # !
    tkBangQuestion,# !?
    tkAssign,     # =
    tkPlus, tkMinus, tkStar, tkPercent,
    tkAt,         # `@s` — the thing itself, on the move (takeOut)
    tkSlash,                      # bare `/` — rejected; see tkSlashInt
    tkSlashInt, tkSlashFloat,     # /i /f — divide names its arithmetic (R1)
    tkEq, tkNeq, tkLt, tkGt, tkLte, tkGte,

    # Grouping
    tkLParen, tkRParen,
    tkLBrace, tkRBrace,
    tkLBracket, tkRBracket,

    # Keywords
    tkFn, tkLet, tkVar, tkConst, tkIf, tkElif, tkElse,
    tkFor, tkIn, tkMatch, tkReturn, tkType,
    tkLoop, tkBreak, tkContinue, tkDiscard,
    tkTripleDot,   # `...` — an unwritten body. NOT tkDiscard: see exkTripleDot
    tkObject, tkMixin, tkInterface, tkGroup, tkActor, tkTask, tkFnsig,
    tkPublic,
    tkPending, tkOn, tkSelect, tkRegistry,
    tkDecision, tkPool, tkArena, tkRegister,
    tkWhen, tkDistinct, tkBake, tkImport,
    tkAnd, tkOr, tkXor, tkNot, tkTrue, tkFalse, tkNone,
    tkStaticAssert,
    tkAttr,   # an ATTRIBUTE name — sealed, io, error, stack, … (see keywords)

    tkSymbol, # legacy fallback
    tkPlusAssign, tkMinusAssign, tkStarAssign, tkSlashAssign,
    tkSlashIntAssign, tkSlashFloatAssign    # /i= /f=

  Token* = object
    ## One token: its kind, its exact source text (empty for layout tokens), and
    ## where it starts, 1-based.
    kind*: TokenKind
    value*: string
    line*: int
    column*: int

  Lexer* = object
    ## The lexer's state: the source and a cursor into it (with line/column),
    ## the indent stack, how many brackets are open, and tokens produced but not
    ## yet handed to the parser.
    source*: string
    position*: int
    line*: int
    column*: int
    indentStack*: seq[int]
    lastDrained*: TokenKind
      ## The kind most recently handed to the parser, so the newline rule can
      ## ask what came before it even after pendingTokens has been emptied.
    bracketDepth*: int
      ## How many `(`/`{`/`[` are still open. Inside one, a line break is not
      ## STRUCTURE: no indent step is emitted and the two-space rule does not
      ## apply, so a wrapped payload may align under its opening brace.
      ##
      ## The newline token itself is still emitted, because inside brackets a
      ## line break SEPARATES — it reads as a comma, which is what makes the
      ## last comma on a line optional (ruled 2026-09-15). The bracket-content
      ## parsers treat it that way; see parser_base.skipSeparators.
      ##
      ## This is the ONE place indentation is not structure in Tuck, and it is
      ## bounded by the brackets themselves — a group must close before the
      ## rule comes back.
    pendingTokens*: seq[Token]

  SyntaxError* = object of ValueError
    ## A malformed source file, from the lexer or the parser.
    ##
    ## RAISED, not printed-and-quit. The two front-end stages used to write
    ## the diagnostic to stderr and call `quit(1)` themselves, which made a
    ## rejection indistinguishable from a crash to anything calling them
    ## in-process — a test, a fuzz harness, an editor. The typechecker
    ## already raised (SemanticError), so this makes the whole front end
    ## agree: the stage says what is wrong, the DRIVER decides what to do
    ## about it.
    line*, col*: int
    context*: string   # the offending source line, for the caret display
    stage*: string     # "Lexical Error" / "Parse Error" — which stage rejected
    code*: string      # "TK-PA03" — the lookup code, empty when unassigned

const keywords = {
  "fn": tkFn, "let": tkLet, "var": tkVar, "const": tkConst,
  "if": tkIf, "elif": tkElif, "else": tkElse,
  "for": tkFor, "in": tkIn, "match": tkMatch,
  "loop": tkLoop, "break": tkBreak, "continue": tkContinue,
  "return": tkReturn, "type": tkType, "discard": tkDiscard,
  "object": tkObject, "mixin": tkMixin, "interface": tkInterface,
  "group": tkGroup, "public": tkPublic,
  "actor": tkActor, "task": tkTask, "fnsig": tkFnsig,
  "on": tkOn, "select": tkSelect,
  "registry": tkRegistry, "decision": tkDecision,
  "pending": tkPending, "when": tkWhen,
  "distinct": tkDistinct, "bake": tkBake, "import": tkImport,
  "and": tkAnd, "or": tkOr, "xor": tkXor, "not": tkNot,
  "true": tkTrue, "false": tkFalse, "none": tkNone,
  "static_assert": tkStaticAssert,

  # ATTRIBUTE NAMES — reserved globally, exactly like the keywords above.
  # They share one token kind because the parser never needs to tell them
  # apart lexically; it reads the name off the token's value.
  #
  # RESERVED MEANS RESERVED. Every attribute name is here, whether it stands
  # alone (`[sealed]`) or takes a value (`[error: E]`, `[align: 2]`), and
  # whether it heads a block (`invariant:`) or sits in a bracket. The word
  # belongs to the language, so it is never a user identifier — which is what
  # makes `Box[error]` an error rather than a guess.
  #
  # No NAME may be one (parser_base.expectName, TK-PA08) — fields included,
  # ruled 2026-09-28. The one place the parser reads the word outside a
  # bracket is a closed vocabulary's value (`[on_full: error]`,
  # expectVocabWord).
  #
  # NOT here: attribute PARAMETER names (count, size, queue, policy, read,
  # write, emit, impl, header, lib, c, nim, odin, at, bit, bits). Those are
  # the user's words in `[count: 4]`, not the language's.
  "saturating": tkAttr, "wrapping": tkAttr, "trapping": tkAttr,
  "sealed": tkAttr, "packed": tkAttr, "volatile": tkAttr, "handover": tkAttr,
  "big_endian": tkAttr, "little_endian": tkAttr, "invariant": tkAttr,
  "io": tkAttr, "unsafe": tkAttr, "may_block": tkAttr, "no_alloc": tkAttr,
  "irq_safe": tkAttr,
  "error": tkAttr, "stack": tkAttr, "no_recursion": tkAttr, "recursion": tkAttr, "align": tkAttr, "priority": tkAttr, "urgent": tkAttr, "pure": tkAttr
}.toTable()

proc isReservedWord*(word: string): bool =
  ## A keyword or attribute name, which no Tuck name may be (TK-PA08): what a
  ## generator renaming a foreign name (`tuck h2tuck`) has to avoid.
  word in keywords

proc getLineContext*(source: string, targetLine: int): string =
  ## The text of source line `targetLine` (1-based), without its newline — the
  ## line an error message quotes under its caret. "" past the end. Shared
  ## with the parser's reportError.
  var lineNum = 1
  var currentLine = ""
  for ch in source:
    if ch == '\n':
      if lineNum == targetLine:
        return currentLine
      currentLine = ""
      lineNum += 1
    else:
      currentLine.add(ch)
  if lineNum == targetLine:
    return currentLine
  return ""

proc reportError*(L: Lexer, message: string, line: int, col: int,
                  code = "") =
  ## Reject the source. Raises rather than printing and quitting, so a caller
  ## can tell a rejection from a crash; `tuck.nim` catches this and prints.
  ##
  ## `code` is the lookup code as a STRING rather than a DiagCode: the lexer
  ## sits below compiler/, so it cannot import the registry without inverting
  ## the dependency. tests/suites/diagnostics.nim checks the two agree.
  var err = newException(SyntaxError, message)
  err.line = line
  err.col = col
  err.context = getLineContext(L.source, line)
  err.stage = "Lexical Error"
  err.code = code
  raise err

proc describe*(kind: TokenKind, value = ""): string =
  ## How a token reads in a DIAGNOSTIC — the way the user wrote it, not the
  ## enum the compiler calls it.
  ##
  ## "Expected expression but got: tkPipe" tells a user nothing: `tkPipe` is
  ## not in the language, `|` is. Layout tokens have no spelling at all, so
  ## they are described by what they MEAN — an indent is "the start of an
  ## indented block", which is what the user has to change.
  case kind
  of tkIndent: "the start of an indented block"
  of tkDedent: "the end of an indented block"
  of tkNewline: "the end of the line"
  of tkEOF: "the end of the file"
  of tkIdent: (if value.len > 0: "`" & value & "`" else: "a name")
  of tkIntLit, tkFloatLit: (if value.len > 0: "`" & value & "`"
                            else: "a number")
  of tkStrLit: "a string"
  of tkAttr: (if value.len > 0: "the attribute `" & value & "`"
              else: "an attribute")
  else:
    # Everything else is punctuation or a keyword, and the lexer kept the
    # exact source text on the token.
    if value.len > 0: "`" & value & "`" else: "`" & ($kind)[2 .. ^1] & "`"

proc describe*(t: Token): string =
  ## How this token reads in a diagnostic — see the TokenKind overload.
  describe(t.kind, t.value)

proc peek*(L: Lexer, offset = 0): char =
  ## The character `offset` ahead of the cursor, or '\0' past the end — so
  ## lookahead never needs a bounds check.
  if L.position + offset < L.source.len:
    L.source[L.position + offset]
  else:
    '\0'

proc advance*(L: var Lexer) =
  ## Consumes one character, keeping line and column in step. A no-op at the
  ## end of the source.
  if L.position < L.source.len:
    if L.source[L.position] == '\n':
      L.line += 1
      L.column = 1
    else:
      L.column += 1
    L.position += 1

const IndentWidth* = 2
  ## One level of nesting, in spaces. Fixed rather than inferred: indentation
  ## IS structure here, so a single width means the same nesting always looks
  ## the same, and any other amount is a mistake the lexer can name.

proc measureIndent(L: var Lexer): int =
  ## Consume the leading spaces and report how many. A tab is rejected here
  ## rather than given a width: any width would be a guess that differs
  ## between editors.
  while L.peek() == ' ':
    result += 1
    L.advance()
  if L.peek() == '\t':
    L.reportError("Tabs are not allowed. Use spaces.", L.line, L.column,
                  "TK-LX01")

proc stepIn(L: var Lexer, spaces, currentIndent: int) =
  ## One level deeper. ONE STEP IN IS EXACTLY TWO SPACES: any width would
  ## nest, so accepting a mix means two files that look different are the same
  ## program, and a misaligned continuation reads as a block. Fixing the step
  ## also makes a stray indent diagnosable — at top level it can only be a
  ## mistake.
  if spaces - currentIndent != IndentWidth:
    L.reportError("Indent one level with exactly " & $IndentWidth &
                  " spaces — this line goes in by " & $(spaces - currentIndent) &
                  ". (Indentation is structure in Tuck, so one width keeps " &
                  "the same nesting looking the same.)", L.line, L.column,
                  "TK-LX06")
  L.indentStack.add(spaces)
  L.pendingTokens.add(Token(kind: tkIndent, value: "", line: L.line, column: L.column))

proc stepOut(L: var Lexer, spaces: int) =
  ## Back out to a shallower level, closing one block per level left. Landing
  ## between two levels closes nothing cleanly, which is the error.
  while L.indentStack.len > 0 and L.indentStack[^1] > spaces:
    discard L.indentStack.pop()
    L.pendingTokens.add(Token(kind: tkDedent, value: "", line: L.line, column: L.column))
  let activeIndent = if L.indentStack.len > 0: L.indentStack[^1] else: 0
  if activeIndent != spaces:
    L.reportError("This line lines up with no block above it — it is out by " &
                  $(spaces - activeIndent) & " space(s) from the nearest one.",
                  L.line, L.column, "TK-LX04")

proc handleIndent*(L: var Lexer) =
  ## At the start of a line: measures its indentation and emits the indent or
  ## dedent tokens the change calls for. Blank and comment-only lines are
  ## layout-neutral and change nothing.
  if L.indentStack.len == 0:
    L.indentStack.add(0)

  let spaces = L.measureIndent()

  if L.peek() == '\n' or L.peek() == '#' or L.peek() == '\0':
    return

  let currentIndent = L.indentStack[^1]
  if spaces > currentIndent:
    L.stepIn(spaces, currentIndent)
  elif spaces < currentIndent:
    L.stepOut(spaces)

proc handleEOF*(L: var Lexer) =
  ## Closes every block still open with a dedent, then emits EOF.
  while L.indentStack.len > 1:
    discard L.indentStack.pop()
    L.pendingTokens.add(Token(kind: tkDedent, value: "", line: L.line, column: L.column))
  L.pendingTokens.add(Token(kind: tkEOF, value: "", line: L.line, column: L.column))

proc escapeChar(L: var Lexer, c: char, line, col: int): char =
  ## One escape, DECODED — the token carries the real character, so every
  ## stage after this one sees the string the author meant rather than the
  ## bytes they typed. Each backend re-escapes on the way out (see
  ## resolution.escapeStringLit), which is what keeps one Tuck source meaning
  ## the same thing on Nim, Odin and D.
  ##
  ## An unknown escape is REJECTED. Passing it through was the old behaviour
  ## and it was not neutral: `"a\nb"` reached every backend as the two
  ## characters `\` and `n`, which each host then read as a newline — so the
  ## feature half-worked, undocumented, by way of whatever the target language
  ## happened to define.
  case c
  of '\\': '\\'
  of '"': '"'
  of 'n': '\n'
  of 't': '\t'
  of 'r': '\r'
  of '0': '\0'
  else:
    L.reportError("Unknown escape sequence '\\" & c &
                  "' in a string literal. Tuck defines \\\\, \\\", \\n, " &
                  "\\t, \\r and \\0.", line, col, "TK-LX07")
    '\0'

proc lexString*(L: var Lexer) =
  ## A string literal, with its escapes decoded into the token's value. An
  ## unterminated literal is rejected at its opening quote.
  let startLine = L.line
  let startCol = L.column
  L.advance() # eat opening '"'
  let startPos = L.position
  var escaped = false
  while L.peek() != '"' and L.peek() != '\0':
    if L.peek() == '\\' and L.peek(1) != '\0':
      escaped = true
      L.advance()   # the backslash; the escaped char is eaten below, so a
                    # `\"` does not end the literal
    L.advance()
  if L.peek() != '"':
    L.reportError("Unterminated string literal.", startLine, startCol)
    return
  let raw = L.source[startPos ..< L.position]
  L.advance() # eat closing '"'
  # The common literal holds no backslash at all, and keeps the single slice.
  var val = raw
  if escaped:
    val = newStringOfCap(raw.len)
    var i = 0
    while i < raw.len:
      if raw[i] == '\\' and i + 1 < raw.len:
        val.add(L.escapeChar(raw[i + 1], startLine, startCol))
        i += 2
      else:
        val.add(raw[i])
        i += 1
  L.pendingTokens.add(Token(kind: tkStrLit, value: val, line: startLine, column: startCol))

proc lexDigits(L: var Lexer, val: var string, digits: set[char],
               startLine, startCol: int) =
  ## A run of digits, with `_` allowed BETWEEN them as a readability
  ## separator: `10_000` is the number ten thousand, and the underscore is
  ## gone by the time anything downstream sees the value.
  ##
  ## The separator must SEPARATE — a doubled or trailing one is rejected
  ## rather than quietly ignored, because `1_` and `1__0` are typos every
  ## time, and a lexer that accepts them makes the next reader wonder whether
  ## they mean something.
  while L.peek() in digits or L.peek() == '_':
    if L.peek() == '_':
      if val.len == 0 or L.peek(1) notin digits:
        L.reportError("Broken numeric literal: `_` must sit between digits.",
                      startLine, startCol)
        L.advance()
        continue
      L.advance()
    else:
      val.add(L.peek())
      L.advance()

proc hasExponent(L: Lexer): bool =
  ## `e`/`E` that starts an exponent: followed by a digit, or by a sign and a
  ## digit. A lone `e` after a number stays an identifier (`5e` is a call of `e`).
  if L.peek() notin {'e', 'E'}: return false
  if L.peek(1) in '0'..'9': return true
  L.peek(1) in {'+', '-'} and L.peek(2) in '0'..'9'

proc lexExponent(L: var Lexer, val: var string, startLine, startCol: int) =
  ## `e+00`, `E-5`, `e3`: the mantissa becomes a float whatever it was (`1e9`
  ## is `1000000000.0`), as in every language that has the form.
  val.add('e')
  L.advance()
  if L.peek() in {'+', '-'}:
    val.add(L.peek())
    L.advance()
  var exp = ""
  L.lexDigits(exp, {'0'..'9'}, startLine, startCol)
  val.add(exp)

proc lexNumber*(L: var Lexer) =
  ## An integer (decimal or `0x` hex) or a float (`digits.digits`, with an
  ## optional exponent: `1.5e3`, `2.0e-05`, `6.02E23`, `1e9`). `_` separators are dropped from the value.
  let startLine = L.line
  let startCol = L.column
  var val = ""
  if L.peek() == '0' and (L.peek(1) == 'x' or L.peek(1) == 'X'):
    L.advance()
    L.advance()
    L.lexDigits(val, {'0'..'9', 'a'..'f', 'A'..'F'}, startLine, startCol)
    L.pendingTokens.add(Token(kind: tkIntLit, value: "0x" & val, line: startLine, column: startCol))
    return
  L.lexDigits(val, {'0'..'9'}, startLine, startCol)
  var isFloat = false
  if L.peek() == '.' and L.peek(1) in '0'..'9':
    isFloat = true
    val.add('.')
    L.advance()
    var frac = ""
    L.lexDigits(frac, {'0'..'9'}, startLine, startCol)
    val.add(frac)
    if L.peek() == '.':
      L.reportError("Broken numeric literal: multiple decimal points.", startLine, startCol)
  if L.hasExponent():
    isFloat = true
    L.lexExponent(val, startLine, startCol)
  L.pendingTokens.add(Token(kind: if isFloat: tkFloatLit else: tkIntLit,
                            value: val, line: startLine, column: startCol))

proc lexIdent*(L: var Lexer) =
  ## An identifier or keyword: the longest run of letters, digits and `_`,
  ## looked up in the keyword table.
  let startLine = L.line
  let startCol = L.column
  # An identifier is a contiguous run of the source, so take it as one slice.
  # Appending char by char regrows the string as it goes, and this is the
  # hottest allocator in the front end (~9,600 calls for a 400-fn file).
  let startPos = L.position
  while L.peek() in 'a'..'z' or L.peek() in 'A'..'Z' or L.peek() in '0'..'9' or L.peek() == '_':
    L.advance()
  let val = L.source[startPos ..< L.position]
  let kind = keywords.getOrDefault(val, tkIdent)
  L.pendingTokens.add(Token(kind: kind, value: val, line: startLine, column: startCol))

proc tryTwoChar*(L: var Lexer, match: string, kind: TokenKind): bool =
  ## Any fixed-length operator, longest-match-first at the call site. (Named
  ## for the two-char case it started with; `/i=` and `/f=` are three.)
  for i, c in match:
    if L.peek(i) != c: return false
  let startLine = L.line
  let startCol = L.column
  for _ in match: L.advance()
  L.pendingTokens.add(Token(kind: kind, value: match, line: startLine, column: startCol))
  return true

proc emitOneChar*(L: var Lexer, kind: TokenKind, val: string) =
  ## Emits a one-character token of `kind` at the cursor and consumes it.
  L.pendingTokens.add(Token(kind: kind, value: val, line: L.line, column: L.column))
  L.advance()

proc skipComment*(L: var Lexer) =
  ## Skips a `#` comment up to (not including) the end of the line.
  while L.peek() != '\n' and L.peek() != '\0':
    L.advance()

proc skipSpaces*(L: var Lexer) =
  ## Skips spaces between tokens. A tab is rejected (TK-LX01), as it is in
  ## indentation.
  while L.peek() == ' ' or L.peek() == '\t':
    if L.peek() == '\t':
      L.reportError("Tabs are not allowed. Use spaces.", L.line, L.column,
                  "TK-LX01")
    L.advance()

proc scanDotDot(L: var Lexer): bool =
  ## `..<` / `..` / `..name`. Returns whether it consumed anything.
  ##
  ## Spacing decides the meaning: a spaced ` .. ` is a RANGE, a tight `..name`
  ## is a chain mutator. That is the whole disambiguation, and it is why this
  ## has to be tried before the operator tables below.
  if not (L.peek() == '.' and L.peek(1) == '.'): return false
  let sl = L.line
  let sc = L.column
  # `...` — an unwritten body — is its OWN token. It used to arrive as
  # tkDotDot + tkDot and get rebuilt into an exkVar named "...", a magic
  # identifier that six places then compared against by string (typecheck's
  # own comment called it that). One token, one node, no string compares.
  if L.peek(2) == '.':
    L.advance(); L.advance(); L.advance()
    L.pendingTokens.add(Token(kind: tkTripleDot, value: "...", line: sl,
                              column: sc))
    return true
  if L.peek(2) == '<':
    L.advance(); L.advance(); L.advance()
    L.pendingTokens.add(Token(kind: tkRangeLt, value: "..<", line: sl,
                              column: sc))
    return true
  let spacedBefore = L.position > 0 and L.source[L.position - 1] == ' '
  let spacedAfter = L.peek(2) == ' '
  let kind = if spacedBefore and spacedAfter: tkRange else: tkDotDot
  L.advance(); L.advance()
  L.pendingTokens.add(Token(kind: kind, value: "..", line: sl, column: sc))
  true

const MultiCharOps: seq[tuple[spelling: string, kind: TokenKind]] = @[
  ## Every operator longer than one character, as DATA rather than a nest of
  ## guards. Two rules are baked into the order and must survive edits:
  ##
  ##   1. LONGEST MATCH FIRST within a first character — `/i=` before `/i`,
  ##      or `x /i= 2` lexes as `/i` then a stray `=`.
  ##   2. Division names its arithmetic (ruling R1, 2026-07-28): `/i` is
  ##      integer divide, `/f` is float, and a bare `/` does not exist. On
  ##      embedded a silently-wrong quotient is worse than a character of
  ##      typing.
  ("->", tkArrow), ("-=", tkMinusAssign),
  ("=>", tkFatArrow), ("==", tkEq),
  ("::", tkColonColon),
  ("?!", tkBangQuestion),          # T?! == T!? — same wrapper
  ("!?", tkBangQuestion), ("!=", tkNeq),
  ("<=", tkLte),
  (">=", tkGte),
  ("+=", tkPlusAssign),
  ("*=", tkStarAssign),
  ("/i=", tkSlashIntAssign), ("/f=", tkSlashFloatAssign),
  ("/i", tkSlashInt), ("/f", tkSlashFloat),
]

proc scanMultiChar(L: var Lexer, ch: char): bool =
  ## The two- and three-character operators. Returns whether one matched.
  ##
  ## Only the entries starting with `ch` are tried, so a `/` is never tested
  ## against "->", "==" and ten others — the same short-circuit the previous
  ## hand-written `case` gave, without one branch per operator.
  for op in MultiCharOps:
    if op.spelling[0] == ch and L.tryTwoChar(op.spelling, op.kind):
      return true
  false

proc scanOneChar(L: var Lexer, ch: char) =
  ## The single-character tokens — a lookup table written as a case, and the
  ## last word: anything reaching here that is not listed is a lex error.
  case ch
  of '.': L.emitOneChar(tkDot, ".")
  of ':': L.emitOneChar(tkColon, ":")
  of ',': L.emitOneChar(tkComma, ",")
  of ';': L.emitOneChar(tkSemicolon, ";")
  of '|': L.emitOneChar(tkPipe, "|")
  of '~': L.emitOneChar(tkTilde, "~")
  of '^': L.emitOneChar(tkCaret, "^")
  of '?': L.emitOneChar(tkQuestion, "?")
  of '!': L.emitOneChar(tkBang, "!")
  of '=': L.emitOneChar(tkAssign, "=")
  of '+': L.emitOneChar(tkPlus, "+")
  of '-': L.emitOneChar(tkMinus, "-")
  of '*': L.emitOneChar(tkStar, "*")
  # bare `/` is deliberately not a token — see the R1 note above. It reaches
  # the parser as tkSlash only to produce a message naming the replacement.
  of '/': L.emitOneChar(tkSlash, "/")
  of '%': L.emitOneChar(tkPercent, "%")
  of '@': L.emitOneChar(tkAt, "@")
  of '<': L.emitOneChar(tkLt, "<")
  of '>': L.emitOneChar(tkGt, ">")
  of '(':
    L.bracketDepth += 1
    L.emitOneChar(tkLParen, "(")
  of ')':
    if L.bracketDepth > 0: L.bracketDepth -= 1
    L.emitOneChar(tkRParen, ")")
  of '{':
    L.bracketDepth += 1
    L.emitOneChar(tkLBrace, "{")
  of '}':
    if L.bracketDepth > 0: L.bracketDepth -= 1
    L.emitOneChar(tkRBrace, "}")
  of '[':
    L.bracketDepth += 1
    L.emitOneChar(tkLBracket, "[")
  of ']':
    if L.bracketDepth > 0: L.bracketDepth -= 1
    L.emitOneChar(tkRBracket, "]")
  else:
    L.reportError("Unexpected character: " & ch, L.line, L.column)

# Tokens after which a line CANNOT have ended, so a break following one is a
# continuation rather than a separator or a terminator.
#
# Binary operators and the punctuation that owes a right-hand side. NOT the
# openers — those are covered by bracketDepth, which relaxes the indent rule
# for the same reason and by the same route.
const ContinuesLine* = {
  tkPlus, tkMinus, tkStar, tkPercent, tkSlashInt, tkSlashFloat,
  tkEq, tkNeq, tkLt, tkGt, tkLte, tkGte,
  tkAnd, tkOr, tkXor,
  tkComma, tkAssign}
# Deliberately NOT in the set, each for a measured reason:
#   tkColon — a trailing `:` OPENS A BLOCK. `fn main() -> int [io]:` ends one
#             and the body follows; swallowing that newline left the body's
#             indent with nothing to attach to.
#   tkDot   — `...`, the placeholder body, ends in a dot. Six examples stopped
#             parsing because the newline after `...` disappeared.
#   tkPipe, tkArrow, tkFatArrow, tkNot — a line ending in one of these is not
#             a shape anyone writes, and each is punctuation with structural
#             duties elsewhere (sum variants, select arms, decision rows).
#             Kept out until something real wants them.

proc lastSignificant*(L: Lexer): TokenKind =
  ## What came immediately before, whether or not the parser has taken it yet.
  if L.pendingTokens.len > 0: L.pendingTokens[^1].kind
  else: L.lastDrained

proc scanNext*(L: var Lexer) =
  ## One step of the lexer: emit whatever the next character starts.
  ##
  ## Four stages, in this order and for this reason:
  ##   indentation   only at column 1, and it can emit on its own
  ##   the openers   EOF, space, comment, newline, string, number, identifier
  ##   `..`          spacing-sensitive, so it must precede the operator tables
  ##   operators     multi-char first (longest match), then single-char
  if L.column == 1:
    if L.bracketDepth > 0 or L.lastSignificant() in ContinuesLine:
      # A continuation line — inside an open bracket, or after a token that
      # owes a right-hand side. Its leading spaces are ordinary whitespace:
      # no indent step, no width rule.
      discard L.measureIndent()
    else:
      L.handleIndent()
      if L.pendingTokens.len > 0:
        return

  let ch = L.peek()
  case ch
  of '\0': L.handleEOF()
  of ' ': L.skipSpaces()
  of '#': L.skipComment()
  of '\n':
    # A line that ends OWING something continues. `a +` cannot be a complete
    # expression, so the break is not a separator and not a terminator — it is
    # nothing at all, and the next line carries on. Go's semicolon rule, and
    # the same reasoning: wrapping a long expression is convenience, not a
    # safety or maintainability question, so the smooth path wins.
    if L.lastSignificant() in ContinuesLine:
      L.advance()
      return
    if L.pendingTokens.len > 0 or L.position > 0:
      L.pendingTokens.add(Token(kind: tkNewline, value: "\n", line: L.line,
                                column: L.column))
    L.advance()
  of '"': L.lexString()
  of '0'..'9': L.lexNumber()
  of 'a'..'z', 'A'..'Z', '_': L.lexIdent()
  else:
    if L.scanDotDot(): return
    if L.scanMultiChar(ch): return
    L.scanOneChar(ch)

proc nextToken*(L: var Lexer): Token =
  ## The next token for the parser. Scans until at least one token is pending
  ## (a single scan step may produce several, e.g. dedents), then hands them
  ## out in order.
  while L.pendingTokens.len == 0:
    let oldPos = L.position
    L.scanNext()
    if L.position == oldPos and L.pendingTokens.len == 0:
      break

  if L.pendingTokens.len > 0:
    result = L.pendingTokens[0]
    L.pendingTokens.delete(0)
    L.lastDrained = result.kind
  else:
    result = Token(kind: tkEOF, value: "", line: L.line, column: L.column)

proc main() =
  ## Stand-alone token dump: `nim c -r lexer.nim file.tuck` prints every
  ## token of the file. `tuck l` does the same through the driver.
  let cmdArgs = commandLineParams()
  if cmdArgs.len > 0:
    let source = readFile(cmdArgs[0])
    var lexer = Lexer(source: source, position: 0, line: 1, column: 1, indentStack: @[0])
    while true:
      let token = lexer.nextToken()
      echo token
      if token.kind == tkEOF:
        break

when isMainModule:
  main()