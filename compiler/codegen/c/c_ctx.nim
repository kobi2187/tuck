# compiler/codegen/c/c_ctx.nim
#
# The C backend's codegen context: the program being written, the fn being
# emitted, and the output buffer. No dispatch here, only the hooks to it.
#
# HOW C DIFFERS FROM THE OTHER THREE. C has no modules, no generics, no scope
# exit and no statement inside an expression, so four things the other
# emitters hand to their host are done here:
#
#   ONE FILE, ON DEMAND. The whole program is one translation unit. A type, a
#   helper or a fn is written when something first asks for it, so what
#   nothing reaches is not emitted, and the C compiler never reads it.
#
#   CLOSED TYPES. A generic fn or type is written once per binding (`subst`).
#   c_types turns a Tuck type into a closed one, and everything keys on that.
#
#   LINES BEFORE. An expression returns its text, and may first append lines to
#   `buf`: a temporary, a switch that fills one. What must not run
#   unconditionally (the right of `and`, a branch) is captured and placed.
#
#   SCOPES. `scopes` holds what each open block still owes at its exit; a
#   return, a break and the block's own end each print it.
#
# THE HOOKS. genCExpr and genCStmt forward to proc variables c_expr.nim fills
# in when it is loaded, as in the other backends' *_ctx.nim.
import std/[json, tables, sets, strutils]
import ../../[ast, resolution, codegen_common, stages]
from ../../type_layout import floatName

type
  Owed* = object
    ## Something a scope runs at its exit: a `defer` of the tree, or one line.
    node*: Expr
    line*: string

  ScopeKind* = enum
    scBlock, scLoop, scSwitch

  Scope* = object
    kind*: ScopeKind
    owed*: seq[Owed]
    label*: string     ## a loop a `break` leaves from inside a C `switch`

  FnEntry* = object
    ## One callable of the program: its declaration in the prepared tree, and
    ## the module whose scope its body reads names in.
    d*: Decl
    home*: ModuleId
    name*: string      ## as a call names it (a member: its joined name)
    refSelf*: bool     ## a member that changes its object
    owner*: string     ## an actor's code: the C text of the state it works on

  JobKind* = enum
    jkFn, jkExtern, jkValidate, jkFrame

  Job* = object
    ## A body still to be written.
    kind*: JobKind
    fn*: FnEntry
    cname*: string
    moved*: bool       ## the twin that may take its container destructively
    subst*: Table[string, Type]
    providers*: Table[string, string]

  CFrame* = object
    ## A task, or a fn that can pause: the stages it is cut into (stages.nim).
    d*: Decl
    plan*: StagePlan

  CProgram* = ref object
    ## What every module's emission shares.
    types*, globals*, protos*, helpers*, bodies*, inits*: string
    done*: HashSet[string]          ## names already written or asked for
    jobs*: seq[Job]
    mods*: seq[Module]              ## fixed once emission starts
    modAt*: Table[ModuleId, int]
    modNames*: Table[ModuleId, string]
    fns*: Table[(ModuleId, string), FnEntry]
    entry*: ModuleId
    modPaths*: Table[ModuleId, string]   ## each module's file
    lib*: JsonNode                  ## the `--lib` interface, nil for a program
    usesSys*, usesStore*, usesNet*, usesTask*: bool   ## which runtime files it needs
    usesRegion*: bool               ## a C fn takes a guarded buffer (tuck_region.c)
    awaitsSignals*: bool
    usesStack*: bool                ## a statement or an actor runs on a helper stack
    frames*: Table[string, CFrame]  ## by C name
    libs*, sources*: OrderedSet[string]  ## what the link needs
    shims*: OrderedSet[string]      ## `impl: c` modules, from the output directory

  CCodegenCtx* = object
    res*: Resolution
    prog*: CProgram
    at*: ptr Module                 ## the module whose names are being read
    realModules* {.cursor.}: ModuleMap
    buf*: string                    ## the lines written so far
    indent*: int
    tuckLine*: int                  ## the statement being printed; 0: none
    tmpCounter*: int
    scopes*: seq[Scope]
    heldIndex*: Table[NodeId, string]  # a store's outer indices, already worked out
    locals*: Table[string, Type]    ## the names in scope, with their closed types
    declared: seq[(string, Type, bool)]   ## each declaration, and what it hid
    refs*: HashSet[string]          ## params passed by address
    inFrame*: HashSet[string]       ## the names that live in `tuckF`, the frame
    frameRet*: string               ## in a stage: the C fn that ends the frame
    frameJumps*: Table[pointer, seq[string]]  ## in a stage: what a `break`, a
                                    ## `continue` or an arm prints, by identity
    owner*: string                  ## in an actor's code: its state
    awaited*: HashSet[NodeId]       ## task calls whose value is wanted
    fastLoops*: HashSet[NodeId]     ## loops whose unchecked copy is printing
    currentParams*: seq[FieldDef]
    subst*: Table[string, Type]     ## this instance's type parameters, closed
    providers*: Table[string, string]
    matchNarrowed*: Table[string, string]
    retType*: Type                  ## the current fn's, closed; nil for void
    retAbsent*: bool                ## it admits absence: a bare return is one
    errPolicy*: string
    routing*: bool                  ## a dropped result is being handed on

const CKeywords = toHashSet([
  "auto", "break", "case", "char", "const", "continue", "default", "do",
  "double", "else", "enum", "extern", "float", "for", "goto", "if", "inline",
  "int", "long", "register", "restrict", "return", "short", "signed", "sizeof",
  "static", "struct", "switch", "typedef", "union", "unsigned", "void",
  "volatile", "while", "bool", "true", "false", "asm", "typeof", "NULL",
  "offsetof", "main"])

proc cName*(name: string): string =
  ## `name` as a C identifier. `ˑ` is a letter to C99 (Annex D), so a mangled
  ## name stands as it is; only C's own words need another spelling.
  if name in CKeywords: name & "ˑ" else: name

proc cUnsupported*(construct: string, e: Expr = nil) {.noreturn.} =
  ## The C backend refuses what it cannot yet emit, naming it: silent wrong
  ## code is the one outcome that is never allowed.
  let at = if e == nil or e.span.line == 0: "" else: " (line " & $e.span.line & ")"
  quit("tuck: C backend does not yet support " & construct & at, 1)

proc firstTime*(ctx: CCodegenCtx, name: string): bool =
  not ctx.prog.done.containsOrIncl(name)

template once*(ctx: var CCodegenCtx, name: string, body: untyped) =
  ## `body` the first time the program asks for `name`.
  if ctx.firstTime(name): body

proc line*(ctx: var CCodegenCtx, text: string) =
  ## One line at the current indent. A board build says which Tuck line it
  ## is from, for a fault, a failed check and gdb to name.
  if debugLineTags and ctx.tuckLine > 0:
    ctx.buf.add "#line " & $ctx.tuckLine & " \"" &
      ctx.prog.modPaths.getOrDefault(ctx.at.id).replace("\\", "/") & "\"\n"
  ctx.buf.add repeat("  ", ctx.indent) & text & "\n"

proc fresh*(ctx: var CCodegenCtx): string =
  ## A name no Tuck name can be.
  ctx.freshName("tk_")

template capture*(ctx: var CCodegenCtx, body: untyped): string =
  ## The lines `body` writes, taken out of the buffer.
  block:
    let outer = move ctx.buf
    ctx.buf = ""
    body
    let got = move ctx.buf
    ctx.buf = outer
    got

let hidNothing = Type(kind: tkNamed)

proc define*(ctx: var CCodegenCtx, name: string, t: Type) =
  ## `name` is in scope from here, holding a `t`.
  ctx.declared.add (name, ctx.locals.getOrDefault(name, hidNothing), name in ctx.inFrame)
  ctx.inFrame.excl name
  ctx.locals[name] = t

proc namesMark*(ctx: CCodegenCtx): int = ctx.declared.len

proc forgetTo*(ctx: var CCodegenCtx, mark: int) =
  ## Out of a scope: its names go, and those they hid come back.
  while ctx.declared.len > mark:
    let (name, hidden, inFrame) = ctx.declared.pop
    if inFrame: ctx.inFrame.incl name
    if hidden == hidNothing: ctx.locals.del name else: ctx.locals[name] = hidden

proc forgetAll*(ctx: var CCodegenCtx) =
  ctx.declared.setLen 0
  ctx.inFrame.clear()
  ctx.locals.clear()

proc defineInFrame*(ctx: var CCodegenCtx, name: string, t: Type) =
  ## `name` is a field of the frame: an assignment to it declares nothing.
  ctx.define(name, t)
  ctx.inFrame.incl name

proc localText*(ctx: CCodegenCtx, name: string): string =
  ## A local's or a param's C text.
  if name in ctx.inFrame: "tuckF->" & cName(name)
  elif name in ctx.refs: "(*" & cName(name) & ")"
  else: cName(name)

proc isActorSelf*(ctx: CCodegenCtx, e: Expr): bool =
  ## `self` in an actor's code: its state, which has no type of its own.
  ctx.owner != "" and e.kind == exkVar and e.name == "self"

template nested*(ctx: var CCodegenCtx, body: untyped) =
  ## `body` one level in, with its own names.
  block:
    let mark = ctx.namesMark
    inc ctx.indent
    body
    dec ctx.indent
    ctx.forgetTo(mark)

proc module*(ctx: CCodegenCtx): lent Module =
  ## The module whose names are being read. A pointer, because a Module is a
  ## value and changing module per fn would copy its declarations each time.
  ctx.at[]

proc moduleAt*(ctx: CCodegenCtx, id: ModuleId): lent Module =
  ctx.prog.mods[ctx.prog.modAt[id]]

proc enter*(ctx: var CCodegenCtx, id: ModuleId) =
  ctx.at = addr ctx.prog.mods[ctx.prog.modAt[id]]

proc moduleName*(ctx: CCodegenCtx): string =
  ctx.prog.modNames.getOrDefault(ctx.module.id)

var cExprGen*: proc(ctx: var CCodegenCtx, e: Expr): string {.nimcall.}
  ## The expression dispatch, installed by c_expr.nim at load.
var cStmtGen*: proc(ctx: var CCodegenCtx, s: Expr) {.nimcall.}
  ## The statement dispatch, likewise.

proc genCExpr*(ctx: var CCodegenCtx, e: Expr): string =
  ## One expression as C text; what must run before it is already in `buf`.
  result = cExprGen(ctx, e)
  # An atomic load (#424): a float's is its own, as __atomic_load_n takes none.
  # A length is a field in C; what has no place (an option's `.ok`) is a look.
  if ctx.res.isOthersWord(e):
    let f = floatName(ctx.res, ctx.module, ctx.res.typeFor(e))
    if e.kind == exkField and not (peekHasPlace(ctx.res, ctx.module, e) or e.fieldName == "len"):
      result = "tk_look(" & result & ")"
    else:
      result = (if f == "": "tk_peek(" else: "tk_peek_" & f & "(&") & result & ")"

proc genCStmt*(ctx: var CCodegenCtx, s: Expr) =
  ## One statement, written to `buf`.
  cStmtGen(ctx, s)
