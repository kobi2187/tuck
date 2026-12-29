# compiler/name_prefix.nim
#
# HOW A TUCK NAME IS SPELLED IN THE OUTPUT — the rule alone, with no pass
# around it, so the modules below `mangle` (resolution, ast_query) can spell
# a name the same way instead of gluing a prefix on by hand.
#
#     tuckˑ<kind>ˑ<name>          fn order     -> tuckˑfnˑorder
#                                 type Order   -> tuckˑtypeˑOrder
#                                 actor Tally  -> tuckˑactorˑTally
#                                 a local n    -> tuckˑvˑn
#
# THE PREFIX SAYS EXACTLY WHAT THE NAME IS, and cannot be confused. Nim
# compares identifiers ignoring case and underscores after the first
# character, so with `_` between the parts `fn sigHandler`
# (tuck_fn_sigHandler) and `fnsig Handler` (tuck_fnsig_Handler) were one
# identifier to Nim, and so were a local `typeName` and `type Name`.
#
# The separator is `ˑ` (U+02D1), a Unicode LETTER — which is what lets all
# three hosts take it in an identifier (checked: Nim, Odin and dmd each build
# and link it) — and it is outside Tuck's own alphabet: the lexer takes only
# ASCII in a name. So, by construction rather than by a list:
#
#   * The kind is always recoverable: it is the ASCII word between the first
#     two separators, and no name part can contain one. Two names of
#     different kinds differ there, however their names are spelled.
#   * No source name can look already renamed, so `isMangledName` is a sound
#     test of it with nothing reserved.
#   * No runtime or compiler-made name (all ASCII) can meet a user name — the
#     old `tuck_val_` spelling and its list of runtime names a local could
#     fold into are gone.
#
# One-way and rarely read by a person; that it cannot collide is the point.
#
# (Not `mangle_name.nim`: to Nim that module name IS `mangleName`, the proc
# every emitter imports from `mangle` — the same folding, one level up.)
import strutils, sets
import ast

type NameKind* = enum
  ## What a name is, and the word its mangled form carries. One per kind of
  ## declaration the renaming pass touches, plus the two kinds of name that
  ## are not declarations: a local, and a sum variant's tag field.
  nkLocal = "v"            ## a local or a parameter
  nkFn = "fn"              ## a fn — a pending one, a mixin member
  nkTask = "task"
  nkDecision = "decision"  ## a decision table
  nkType = "type"
  nkTypeParam = "param"    ## a type parameter that has the name of something
                           ## the program declares; any other keeps its own
  nkObject = "object"
  nkActor = "actor"
  nkFnSig = "fnsig"
  nkInterface = "iface"    ## an interface two modules declare (`a::Shape`):
                           ## only then is it renamed (mangle.isManglable)
  nkConst = "const"
  nkPool = "pool"
  nkSlab = "slab"
  nkArena = "arena"
  nkRegister = "register"
  nkRegistry = "registry"
  nkVariant = "variant"    ## the tag field of a payload-carrying sum variant
  nkModule = "mod"         ## the name an imported module is reached by

const KindSeparator* = "ˑ"   ## U+02D1: a letter to every host, never to Tuck
const MangledPrefix* = "tuck" & KindSeparator
  ## What every mangled name starts with, and no source name can.

static:
  doAssert KindSeparator[0].ord >= 128,
    "name_prefix: the separator must lie outside the ASCII a Tuck name is " &
    "written in, or a source name could spell a generated one"
  for k in NameKind:
    for c in $k:
      doAssert c in {'a'..'z'},
        "name_prefix: the kind word '" & $k & "' must be lowercase ASCII"

const AskField* = "ask" & KindSeparator & "field"
  ## The callee of a read an actor answers (actor_reads): no Tuck name.

const ActorWaits* = ["waitUntil", "alive", "pingUs"]
  ## The members every actor has, and each may keep its caller waiting.

func actorBuiltin*(member: string): string = member & KindSeparator & "actor"
  ## The callee such a call is given by the checker: no Tuck name, so a fn of
  ## the program's called `alive` is never taken for it (#315).

proc isMangledName*(name: string): bool =
  ## Already in its output spelling — the pass must be idempotent, since
  ## each backend lowers its own deep copy and re-runs it.
  name.startsWith(MangledPrefix)

proc writtenSpelling*(text: string): string =
  ## `text` with every mangled name in it spelled as the user wrote it:
  ## `tuckˑtypeˑTemp` is `Temp`, `tuckˑtypeˑcliˑEntry` is `cli::Entry`. For a
  ## message a program prints, which must read the same on every backend.
  result = text
  for k in NameKind: result = result.replace(MangledPrefix & $k & KindSeparator, "")
  result = result.replace(KindSeparator, "::")

proc joinedName*(owner, part: string): string =
  ## A name the compiler derives from two others — an object's member fn is
  ## `joinedName(<the object>, <the member>)`. Joined by the separator, which
  ## no Tuck name contains, so the boundary cannot move: with `_`, `Order` +
  ## `book` gave `Order_book`, which Nim (ignoring `_` and case after the
  ## first character) reads as the object `OrderBook`.
  owner & KindSeparator & part

proc prefixed*(name: string, kind: NameKind): string =
  ## `name` spelled as a `kind`. A type two modules declare is named with its
  ## module (`cli::Entry`, type_identity): the `::` becomes the separator, so
  ## each is an identifier of its own (`tuckˑtypeˑcliˑEntry`), and a module
  ## name's hyphen, no identifier character in any host, an underscore.
  MangledPrefix & $kind & KindSeparator &
    name.replace("::", KindSeparator).replace("-", "_")

proc spells*(actual, written: string, kind: NameKind): bool =
  ## Is `actual` the name `written`, before or after mangling? A lookup that
  ## runs on both sides of the mangling pass meets either spelling — a decl
  ## renamed, a reference the checker made and mangling never walked — and
  ## asks this rather than spelling the prefix out again (#60).
  actual == written or actual == prefixed(written, kind)

proc moduleSlug*(id: ModuleId): string =
  ## The module's name as a file or directory stem: `mod_<slug>` on disk, the
  ## part of `moduleAlias` after the prefix. A hyphen is not an identifier
  ## character in any host.
  nameOf(id).replace("-", "_")

proc moduleAlias*(id: ModuleId): string =
  ## What an imported module is CALLED in the emitted code: the import alias,
  ## and the qualifier of everything reached through it. Spelled like any other
  ## generated name, so a module called `fmt`, `os` or `seq` never meets the
  ## host's package or type of that name (#149). A hyphen is not an identifier
  ## character in any host, so it becomes an underscore.
  prefixed(moduleSlug(id), nkModule)

proc moduleQualifier*(used: ModuleUse, own, id: ModuleId): string =
  ## `<alias>.` for something module `id` declares, as written in module `own`;
  ## "" when it is `own`'s own. Asking is the record of the use: the file
  ## imports each module a qualifier was spelled for, and no other.
  if id == NoModule or id == own: return ""
  used.ids.incl id
  moduleAlias(id) & "."

proc declKind*(d: Decl): NameKind =
  ## The word a declaration's mangled name carries: exactly what it is. Asked
  ## only of the kinds the renaming pass touches — the rest emit no name of
  ## their own, so reaching one here is a bug in the caller.
  case d.kind
  of dkFn: (if d.isDecision: nkDecision else: nkFn)
  of dkTask: nkTask
  of dkType: nkType
  of dkObject: nkObject
  of dkActor: nkActor
  of dkFnSig: nkFnSig
  of dkInterface: nkInterface
  of dkConst: nkConst
  of dkPool: nkPool
  of dkSlab: nkSlab
  of dkArena: nkArena
  of dkRegister, dkBuffer: nkRegister
  of dkBind: nkFn       # never mangled: a bind declares no name
  of dkDevice, dkSystem, dkFulfils: nkFn   # never mangled: nothing is emitted
  of dkRegistry: nkRegistry
  of dkMixin, dkExtern, dkPending, dkExpr, dkStaticAssert, dkErrors,
     dkResources, dkImport, dkSelect, dkSatisfies, dkGroup,
     dkPublic, dkWhen:
    raiseAssert "name_prefix: a " & $d.kind & " declares no emitted name"
