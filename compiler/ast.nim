# compiler/ast.nim
# Tuck AST node definitions.
# This file contains the core syntax tree shape for the lexer/parser/compiler.
#
# SourceName
# ----------
# Three node types (Type, Expr, Decl) carry `sourceName: Option[string]`.
# The mangle pass renames top-level declarations and the references to them
# (`Feed` -> `tuck_Feed`) so no emitted name can clash in any backend. It used
# to do that destructively: the name the user wrote was gone, and anything
# needing it back guessed by stripping the prefix off the mangled one.
#
# Guessing was wrong twice. Error ids hash over the name, and so does the
# report that prints it to the user, so a mangled id both broke `match r.err`
# and leaked `tuck_` into output. `sourceName` records the original AT the
# rename, so the user-facing name is stored data rather than a convention:
#
#   none    -> never renamed; `name` IS the source name (the common case —
#              locals, params and externs are never mangled)
#   some(s) -> renamed; `s` is what the user wrote, `name` is what we emit
#
# It is common to all nodes but only meaningful on named ones, which is why
# it sits beside `id`/`span` rather than inside a `case` branch.

import hashes, std/options, std/tables
import module_ids
import system_types
export system_types
export module_ids

type
  Span* = object
    ## A source position: 1-based line and column, and the file. A node built
    ## by a later pass has line 0.
    line*: int
    col*: int
    file*: string

  Node* = ref object of RootObj
    ## What every AST node has: where it came from, and who it is.
    ##
    ## `id` is the handle the semantic layer uses. Before this existed only Expr
    ## carried one, so a Decl or a Type could be a lookup KEY but never a lookup
    ## TARGET — which is why passes ask "which declaration is named X" and scan
    ## the decl list to answer. Giving Decl and Type identity is what lets those
    ## scans become table reads, and what lets a reference point AT a declaration
    ## instead of describing it by name.
    id*: NodeId
    span*: Span

  EffectMarker* = enum
    ## The effects a fn may declare in its bracket (`[io]`, `[no_alloc]`, ...).
    ## `ast_ops.effectName` is each one's source spelling.
    emIo
    emNoAlloc
    emIrqSafe
    emUnsafe
    emMayBlock
    emNoRecursion
    emPriority
    emPure
    emIoNet       # [io: net]     — appended: the sig-index cache stores ordinals
    emIoFs        # [io: fs]
    emIoClock     # [io: clock]
    emIoConsole   # [io: console]
    emIoSys       # [io: sys]     
    emIrq         # [irq]          — ISR ENTRY POINT (a context, not a promise):
                  #                 roots isr-reachability for the shared-access
                  #                 report and the ISR gate. Appended: the
                  #                 signature cache stores marker ordinals. — arguments, environment, exit


  ResourcePolicy* = enum
    ## spec §7.4: when the OS handle actually closes. MARKING is unconditional
    ## and identical under all three — the handle dies at mark time whichever
    ## one is in force, so buggy code behaves the same way in every mode. Only
    ## reclamation moves.
    rpStrict   ## close at scope end. Deterministic; the embedded/debug default
    rpLazy     ## mark only; the inline watermark sweep reclaims
    rpExit     ## close-all at program end

  ResourceOnFull* = enum
    ## What a CAPPED table does when it fills. Only meaningful with a `cap` —
    ## an unbounded kind never fills, so naming this on one is a mistake the
    ## parser refuses rather than a setting that quietly does nothing.
    rofAbsent  ## report absence and let the caller decide (the default, and
               ## the same answer §7.2's pool gives when it runs out)
    rofError   ## abort, naming the kind and its cap. §7.4's `on_full: error`:
               ## a table that fills is a bug surfacing early, and a program
               ## that would rather die than shed load says so here

  ResourceKnob* = enum
    ## One tunable on a kind, tracked so a kind can be declared in more than
    ## one place without either site silently winning. `policy` counts as
    ## given only when a kind NAMES it — the block-level default does not,
    ## or a block default would collide with every app that tunes one kind.
    rkCap, rkPolicy, rkOnFull, rkSweepBatch, rkStates

  ResourceKindDef* = object
    ## One line of a `resources:` block — a kind of OS handle and the knobs
    ## its registry table runs under.
    name*: string
    elem*: Type           ## `file = File`: what the table holds; nil when
                          ## this site only sets knobs
    cap*: int             ## 0 = unbounded (seq-backed); >0 = the static array
                          ## bound, which is also the leak alarm §7.4 wants
    capText*: string      ## the source spelling, when it is not a literal —
                          ## a `const` NAME the CHECKER resolves. The parser
                          ## has no module, so it cannot evaluate one.
    sweepText*: string    ## same, for sweep_batch
    policy*: ResourcePolicy
    onFull*: ResourceOnFull
    sweepBatch*: int      ## 0 = evict every finished entry; >0 = that many
    statesType*: string   ## `states: DbState` — the NAME of a sealed sum type
                          ## whose transitions are this kind's protocol.
                          ## Optional; "" = no protocol beyond the registry's
                          ## own live/finished, the ordinary case (a file has
                          ## two states and the table already tracks both).
                          ##
                          ## A NAME rather than the states themselves, because
                          ## the two halves have different owners: a
                          ## `resources:` block is the APP's — it decides which
                          ## tables exist and how big they are — while the
                          ## protocol of an OS service belongs to the library
                          ## that wraps it. Decoupling them lets each be
                          ## written by whoever knows it.
    statesSpan*: Span     ## where `states:` was written, so the diagnostics
                          ## about the named type point at the reference and
                          ## not at the kind's first line
    given*: set[ResourceKnob]  ## which knobs THIS site wrote. A kind may be
                               ## declared by the library that owns it and
                               ## re-opened by the app that deploys it, so the
                               ## rule is per KNOB — each set at most once
                               ## program-wide — rather than one declaration
                               ## per kind. No last-writer-wins, no dependence
                               ## on import order, and the diagnostic can name
                               ## both sites.
    knobSpan*: array[ResourceKnob, Span]  ## where each given knob was written
    span*: Span

  TypeAttr* = object
    ## One `name` or `name: value` entry of an attribute bracket, with the value
    ## kept as source text.
    name*: string
    value*: string
    span*: Span

  FieldDef* = object
    ## One field of a record, variant payload, object or actor: its name, type,
    ## attributes and optional initialiser.
    name*: string
    typ*: Type
    attrs*: seq[TypeAttr]
    span*: Span
    default*: Expr   ## `level: int = 80` — the initialiser, or nil. Only an
                     ## ACTOR field may have one: the singleton starts with
                     ## it. On a `type` or `object` field it is refused
                     ## (TK-TY30) — it used to be parsed and thrown away.

  FieldInit* = tuple[name: string, value: Expr]
    ## One `name: value` pair of a record literal `{a: 1, b: 2}`.
    ## A NAMED tuple, so a reader sees `f.name` / `f.value` instead of
    ## having to know that index 0 is the name and index 1 the value.
    ## Structurally identical to the anonymous pair it replaced, so
    ## positional construction `(name, expr)` still compiles.

  EventDelivery* = enum
    ## How a registry event travels from an interrupt to its handlers (owner
    ## ruling 2026-11-22, DESIGN-interrupt-events §5). Only a registry event
    ## carries one; `edNone` is an ordinary, synchronous event, which code
    ## reachable from an `[irq]` handler may not raise (TK-RG10).
    edNone      ## no bracket: raised synchronously, never from an interrupt
    edStream    ## `[stream]`: every occurrence, queued (`queue: N` in `bind`)
    edSignal    ## `[signal]`: repeats merge into a count; no payload
    edLatest    ## `[latest]`: one slot, overwritten, read without tearing

  VariantDef* = object
    ## One variant of a sum type: its name and payload fields, plus an explicit
    ## ordinal when it mirrors a C enum.
    name*: string
    fields*: seq[FieldDef]
    value*: string  # `A = 10` — explicit ordinal, needed to match a C enum;
                    # empty = sequential from 0, Tuck's and C's default
    span*: Span
    delivery*: EventDelivery  # a registry event only: `[stream]` etc.
    overflow*: string         # `[stream, overflow: drop_newest]`, as written;
                              # the DRIVER fixes it (ruled 2026-11-22)

  Transition* = object
    ## One `From -> To` edge of a sum type's `transitions:` table.
    `from`*: string
    to*: string
    by*: seq[string]          # `A -> B: f, g`: the only fns of the type's module
                              # that may take it; empty for anyone (ruling S5)
    span*: Span

  TypeKind* = enum
    ## The shapes a type can take: a name, a tuple, an application
    ## (`Seq[int]`, `!T`), a fn type, a record, a sum, a `+` union, an effect
    ## annotation, or a field rename.
    tkNamed
    tkTuple
    tkApp
    tkFunc
    tkRecord
    tkSum
    tkUnion
    tkEffect
    tkRename

  Type* = ref object of Node
    ## A type as written (or as the checker built it): one case branch per
    ## TypeKind, plus the attributes on it and, once mangled, the name the
    ## user wrote.
    attrs*: seq[TypeAttr]
    sourceName*: Option[string]  ## see SourceName note below
    identity*: seq[string]       ## a record's or a sum's `identity:` line: the
                                 ## fields that say which one it is (spec 4.4c)
    case kind*: TypeKind
    of tkNamed:
      name*: string
      qualifier*: seq[string]  # `geo::Point` → @["geo"]; the checker confirms
                               # that module declares it, and every later
                               # stage reads the bare name (#36)
      states*: seq[string]     # `c: Conn.A | Conn.B` in a fn's signature: the
                               # states the param takes, or the result can be
                               # in; empty for any. The type is `Conn` either
                               # way: only the state checks (spec 4.4b,
                               # typecheck_stated) read this, off a signature
    of tkTuple:
      elems*: seq[Type]
    of tkApp:
      base*: Type
      args*: seq[Type]
    of tkFunc:
      params*: seq[Type]
      result*: Type
      paramNames*: seq[string]
      funcEffects*: seq[EffectMarker]  # what calling it may do: a `:fn`
                                       # reference carries its fn's bracket
    of tkRecord:
      fields*: seq[FieldDef]
      anonLiteral*: bool  ## typed from a bare `{...}` literal, no type name (TK-TY45)
    of tkSum:
      variants*: seq[VariantDef]
      transitions*: seq[Transition]
      recursive*: bool
        ## This sum reaches ITSELF through one of its variants' payloads —
        ## directly (`| Add {left: Expr}`) or through any number of hops
        ## (`Stmt` -> `Expr` -> `Stmt`), and whether or not a handle container
        ## breaks the cycle. Computed by typecheck_recursion.markRecursiveSums,
        ## never written by an author.
        ##
        ## Distinct from the question TK-TY17 asks. That one is about SIZE and
        ## stops at a handle, so `Seq[Expr]` is finite and legal. This one is
        ## about SHAPE: a tree is a tree either way, and the passes that care
        ## about representing one need to know.
    of tkUnion:
      members*: seq[Type]
    of tkEffect:
      inner*: Type
      effects*: seq[EffectMarker]
    of tkRename:
      underlying*: Type
      renames*: seq[(string, string)]

  Param* = object
    ## One fn parameter: a name and a type. Tuck fns take one payload record,
    ## so parameters are that record's fields.
    name*: string
    typ*: Type
    span*: Span

  PatternKind* = enum
    ## The shapes a match pattern can take.
    pkWild
    pkVar       # a bare name: a variant, an enum tag or an error name to test
    pkBind      # a bare name the checker found to BIND the subject in its arm
                # (`other: other + 1`) — it rewrites the pkVar it parsed.
                # A catch-all; lowering_match_binds turns it into `_` and
                # gives the arm the value (ROADMAP S2.9)
    pkLit
    pkRecord
    pkTuple
    pkOr
    pkTypeTest  # `| Flac f ->` on an INTERFACE value: the arm runs when the
                # value holds a Flac, with `f` bound to it (ruled 2026-09-28).
                # Lowered to an `if` chain (lowering_iface.lowerIfaceMatches)

  Pattern* = ref object
    ## One match pattern, one case branch per PatternKind. Or-patterns nest as
    ## a binary tree.
    span*: Span
    case kind*: PatternKind
    of pkWild:
      discard
    of pkVar, pkBind:
      name*: string
    of pkLit:
      litKind*: LitKind
      litValue*: string
    of pkRecord:
      fields*: seq[(string, Pattern)]
    of pkTuple:
      elems*: seq[Pattern]
    of pkOr:
      left*, right*: Pattern
    of pkTypeTest:
      testType*: string  # the object the value must hold (`Flac`)
      bindAs*: string    # the name it is bound to in the arm (`f`)

  DispatchArm* = object
    ## One satisfier's arm of an `exkIfaceCall`: the receiver's payload, taken
    ## as that object and bound to `bindName`, is the receiver of `call`.
    satisfier*: string   # the object's (mangled) declared name
    bindName*: string    # what `call` names the payload
    call*: Expr          # an ordinary member call; its args[0] reads bindName
    writesBack*: bool    # the member changes its object: the changed payload
                         # is stored back into the interface value, which
                         # the checker allows only when that is a `var`

  MatchArm* = object
    ## One arm of a `match`: pattern and body. (An arm guard field, never
    ## produced by the parser, was removed 2026-09-28.)
    pattern*: Pattern
    body*: Expr
    span*: Span

  SelectArm* = object
    ## `on select` arm (spec §9.3). Phase B: message sources only — `source` is a
    ## message handler name; timer/timeout/shutdown sources come later.
    source*: string      # actor: message handler name. task: "read"/"timeout".
    arg*: Expr           # task select: the fd (read) or ms (timeout); else nil
    binding*: seq[Param] # `-> {x, y}` payload binding (may be empty)
    body*: Expr
    span*: Span

  SelectSourceKind* = enum
    ## What a task select arm's `source` string MEANS. The parser stores the
    ## source verbatim — including dotted forms like `timeout.5s`, which it
    ## concatenates into one opaque string — so the raw field cannot be compared
    ## against "read"/"timeout" safely: `timeout.5s` is not `timeout`.
    ##
    ## An enum rather than those bare string compares, because the compare is
    ## what made a whole handler body vanish: an arm the emitter did not
    ## recognise fell through to `discard` and dropped its body with no
    ## diagnostic. Classifying once and matching exhaustively means a shape the
    ## backend cannot lower is a branch someone must WRITE, not a string that
    ## quietly matches nothing.
    sskRead              ## `read <fd>` — wait for the fd to become readable
    sskTimeout           ## `timeout <ms>` — plain deadline, arg carries the ms
    sskTimeoutTyped      ## `timeout.5s` — dotted duration; parsed, NOT lowered
    sskOther             ## anything else: an actor handler name, or unbuilt

  BinOp* = enum
    ## The binary operators. Division comes in two explicit forms; `and`,
    ## `or` and `xor` are strictly boolean.
    boAdd, boSub, boMul, boMod
    # Division names its arithmetic (R1): `/i` truncating integer divide,
    # `/f` float divide. There is no operand-inferred `/` — the two lower to
    # different instructions, so the source says which one runs.
    boDivInt, boDivFloat
    boEq, boNeq, boLt, boGt, boLe, boGe
    boAnd, boOr, boXor
    boRangeIncl, boRangeExcl

  UnaryOp* = enum
    ## The unary operators: negation, `not`, and a `+ Type` composition entry.
    ## There is no `?` propagation operator (LANGUAGE-OVERVIEW: propagation is
    ## `err r.err`); `uoPropagate` was declared for one and never produced.
    uoNeg
    uoNot
    uoComposition  # `+ Type` in an object/type body — a MEMBER, sifted out
                   # before any expression is emitted (ast_query.composedName)

  NodeId* = distinct uint32
    ## Identity for the semantic layer. Assigned once, right after parsing, and
    ## carried through every later pass — including a per-target clone — so the
    ## Resolution built during checking stays reachable from a rewritten tree.
    ## 0 means "not yet assigned" (a node built by a later pass).

  ChainStep* = object
    ## One `..step {arg}` of a builder chain: the step's name or call target, its
    ## payload, and its own id (a step resolves to a call). Every step is a
    ## `..` step: a plain `.` is a field access, never a chain step (the
    ## unused `ChainOp` enum that said so was removed 2026-09-28).
    target*: Expr
    arg*: Expr
    span*: Span
    id*: NodeId      # identity for the Resolution (a step can resolve to a call)

  PendingPlan* = enum
    ## What a stub (`pending:` or `...`) does when the program reaches it,
    ## after printing its name: the application's error policy decides
    ## (owner ruling 2026-12-23, #237). The checker sets it, the emitters
    ## print it.
    ppStop       ## no `errors` block: the program stops, exit 1
    ppRouteStop  ## `exit`, or `continue` where no value can stand in: the
                 ## `on unhandled` handler runs, then the program stops
    ppRoute      ## `continue`: the handler runs and the program goes on
    ppLog        ## a `--mock` stub: goes on, no handler

  ConvHow* = enum
    ## What a numeric conversion does with a value its target cannot hold.
    chKeep       ## nothing: every value arrives as it was
    chLowBits    ## keeps the low bits
    chTrap       ## stops the program
    chClamp      ## takes the nearest value the target has
    chByType     ## a type parameter's value: `chLowBits` for an integer,
                 ## `chTrap` for a float, known where it is instantiated
    chBits       ## the same bits read as the other type: `f64ToBits` and
                 ## its three twins (std/bits), a float and the unsigned
                 ## integer of its size; every pattern is a value of both

  ProbeKind* = enum
    ## What a debug build's probe does with the value it reads (probes).
    prTrack     # record it when it changed
    prPause     # ...and stop there
    prAssert    # stop when the condition is not true

  ExprKind* = enum
    ## Every expression and statement node kind. Each backend's and the
    ## checker's dispatch names all of them, so a new kind stops the build until
    ## every stage handles it.
    exkLit
    exkVar
    exkField
    exkQualified
    exkStruct
    exkList
    exkFill         # `[v; N]` — an Array of N copies of a scalar v (R8,
                    # ruled 2026-09-28); its own node, not a list of N items
    exkBracket
    exkBracketAssign
    exkCall
    exkChain
    exkBinary
    exkUnary
    exkCast         # `x ~u16` / `x ^u32` — an explicit numeric conversion (issue #16)
    exkBlock
    exkIf
    exkMatch
    exkFor
    exkWhile
    exkBreak
    exkContinue
    exkAssign
    exkReturn
    exkRaise
    exkDiscard   # `discard` / `discard <expr>` — an explicit, silent value drop
    exkTripleDot # `...` — a body that was never written. Deliberately NOT
                 # exkDiscard: `discard` says "I drop this value on
                 # purpose", `...` says "I have not written this yet",
                 # and only the second belongs in the PENDING report. A
                 # fn whose WHOLE body is `...` becomes a pending stub
                 # (ast_query.markUnimplemented); elsewhere — an actor
                 # body, an errors handler — it stays a no-op.
    exkStateIs   # `inverter is Armed` — a run-time test of a part's protocol state
    exkIs        # `s is Circle` — which variant a sum value holds. The checker
                 # replaces it by the match it stands for (variant_is), so
                 # nothing after the checker sees one.
    exkShareRef  # a system `share` named in code, read or written inside its `lock`
    exkRestart   # `restart synth` — lowered before checking to the actor part's field resets
    exkHandover  # `lend Ping to stream` / `take Ping from stream` — a buffer's owner passes it
    exkEnter     # `enter rtc: Armed` — the code moves a device to a protocol state
                 # (system layer); checked by system_protocol, emits nothing
    exkImport
    exkSend      # `ActorType send handler {payload}` — enqueue to an actor
    exkSelect    # task-body `on select:` — wait on read/timeout branches
    exkAcquire   # `acquire <raw>, <kind>` — spec §7.4's registration. The
                 # symmetric twin of exkFinish: same shape, same argument
                 # order, same checked kind name. It takes the RAW OS handle
                 # an extern produced and returns `?<Kind>Handle`, so the raw
                 # fd never reaches Tuck code and the table is written in the
                 # module that declares it.
    exkHandleOpen # `match h:` with `Open`/`Closed` on a resource handle: is its
                 # row open? Made by the checker (handle_match), never parsed.
    exkFinish    # `finish <handle>, <kind>` — spec §7.4's release INTENT.
                 # The kind is named rather than inferred from the handle's
                 # type: the type already decides the table, so naming it is
                 # redundant — and CHECKED, which is the point. A release is
                 # read far more often than written, and the one reading it
                 # should not have to find the declaration of `sock` to learn
                 # which registry is being touched.
    exkCritical  # `critical:` — an interrupt-disabled section. Its own node
                 # kind so every pass sees the boundary; it is NOT a call to
                 # CPSID/CPSIE and must never be mistaken for one.
    exkDefer     # `defer:` — a block that runs at scope exit, LIFO. A GENERAL
                 # statement: §7.4 needs it for release intent, but nothing
                 # about it is resource-specific, and all three backends have
                 # a native defer to lower it onto
    # The five below replace a bare exkVar that names a non-value
    # declaration outright — resolveDeclRefs (compiler/resolve_refs.nim)
    # rewrites the matching exkVar into one of these, between load and
    # typecheck, once, against the real declaration list. synthVar's
    # local/nullary-call/sum-variant chain never sees these names at all
    # afterward, so it never has to guess at them by string comparison.
    exkCombinator   # bake / with / alias / merge — see CombKind below
    exkActorRef     # a bare actor singleton name (`Sink` in `Sink.seen`)
    exkRegisterRef  # a bare memory-mapped register name (`CTRL` in `CTRL.EN`)
    exkBufferRef    # a bare `buffer` name (`Pulses` in `Pulses[3]`, `Pulses.address`)
    exkRegistryRef  # a bare registry name (`AppEvents` in `AppEvents.raise X`)
    exkPoolRef      # a bare pool name (`Bufs` in `Bufs.acquire`)
    exkMixinRef     # a bare mixin name (`Helpers` in `+ Helpers`)
    exkOrdinal      # the ORDINAL of an enum or bool value — its position in
                    # its type's value list. Never written by a user: built by
                    # lowering (a decision table's packed key is
                    # `ord(p0) * r + ord(p1)`), and it is its own node
                    # because `ord` is spelled differently by every target —
                    # Nim `ord(x)`, Odin `int(x)` or a bool ternary, D a
                    # cast. One node, three printers.
    exkValidate     # re-check a value against its type's `invariant:` block.
                    # Built by lowering at the end of a `..` chain, which
                    # validates ONCE, after all its steps — the intermediate
                    # states of a builder need not satisfy the invariant, the
                    # value it builds must. Nim spells it `validate(x)`, Odin
                    # and D `validate_T(x)`.
    exkIfaceCall    # a call through an INTERFACE value (`a.noise`), lowered
                    # (`lowering_iface`, ROADMAP M4.4): the receiver, and one
                    # arm per object that satisfies the interface, each an
                    # ordinary member call on that object's payload. Its own
                    # node rather than a `match`: it sits in VALUE position,
                    # where Odin's match is a ternary chain that can bind no
                    # payload and would evaluate the receiver once per arm.
    exkIfaceIs      # lowered only (lowering_iface): does interface value
                    # `tagSubject` hold a `tagObject`? A `| Flac f ->` arm's
                    # test. Every backend prints a comparison of the tag.
    exkIfacePayload # lowered only: the `tagObject` inside interface value
                    # `tagSubject` — what `f` of `| Flac f ->` reads. Every
                    # backend prints the variant's `<object>Val` field.
    exkWrapOk       # lowered only (lowering_optional): `optValue`, a plain
                    # `T`, held in a `?T` — an assignment into a `?T` place.
                    # Every backend prints its result carrier's typed
                    # constructor with status Ok.
    exkAbsent       # an absent `?T`. Written `none` (ruled 2026-09-29): the
                    # parser leaves `optInner` nil and the checker fills it
                    # from the `?T` the place expects (synthNone). Also built
                    # by lowering_optional for a `T?` actor field with no
                    # initialiser. The carrier's zero value is status OK (the
                    # enum's first member), not absent — so it is never left
                    # to a zero.
    exkPoolOp       # `Cells.acquire`, `Cells.read {h}`, ... — an operation on a
                    # pool (spec §7.2). Its own node, stamped by the checker:
                    # it used to be a call whose callee was the bare member
                    # name, so a program's own `fn read` was mangled into it,
                    # and backends found pool calls by name lists.
    exkSlabRef      # a bare slab name (`Nodes` in `Nodes.new {...}`)
    exkSlabOp       # `Nodes.new {...}`, `Nodes.free {r}`, ... — an operation on
                    # a slab, stamped by the checker as a pool op is
    exkArenaRef     # a bare arena name (`Frame` in `Frame.new {value: v}`)
    exkArenaReset   # `Frame.reset` — every slab of an arena reset at once
                    # (slab proposal §9); stamped by the checker, as a slab
                    # op is. `new`, `live`, `get` and `set` are slab ops on
                    # the arena's slab for the element type
    exkSlabCell     # lowered only (lowering_slab): the value in the cell a
                    # reference names, checked — what `r.field` reads and
                    # writes through. `r.data` becomes a field of this node,
                    # so every backend prints it with its ordinary field
                    # access, for a read and an assignment target alike.
    exkAppend       # prepared only (ownership_nodes): `xs = {items: xs,
                    # value: v} push`, or `s = s + t` on a backend whose
                    # strings grow, made the in-place growth it always was
                    # when printed. Its own node so the decision is in the
                    # tree, where every pass sees it, instead of re-derived by
                    # each emitter from the assignment's shape (ownership
                    # proposal §8, Stage C).
    exkCopy         # prepared only (ownership_write): a value copied where
                    # it is put to a sink that is not its final use (rule
                    # S), where the backend's own assignment would alias it
                    # (Odin, D). What the copy is, is rule G's (`copyKind`).
    exkDrop         # prepared only (ownership_nodes): release the storage the
                    # place `dropped` owns (rule D). Sits in a `defer` after
                    # the declaration it ends, or at the top of a body for a
                    # parameter it consumes. Every backend's tree has it; the
                    # one that frees by hand (Odin) prints it, ARC (Nim) and
                    # the collector (D) do that themselves.
    exkEmpty        # prepared only (cond_statements): the empty value of
                    # `emptyType`, which owns nothing. What a local starts as
                    # when the branches after it give it its value.
    exkProbe        # a debug build's (probes): what a tracked name holds here
    exkReset        # prepared only (ownership_write): the place `resetPlace`
                    # is empty after a move on some paths (rule M), so its
                    # drop frees nothing. Printed where drops are.
    exkLatestIs     # `Registry.latest is Event` — spec Part 10's query: was
                    # the most recently raised event of this registry `Event`?
                    # False before anything is raised. Its own node, not an
                    # interface `is` (exkIfaceIs) nor a call: the checker
                    # validates the event name against the registry and each
                    # backend prints it against the registry's latest slot.
    exkResConn      # a holder's connection to resources (lowering_connections,
                    # docs/design/2027-01-02-resources-as-connections.md): a
                    # task leaving, or a handle passed on or received. Made by
                    # the lowering only; never written, parsed or checked.

  ResConnOp* = enum
    rcEnter   ## a task begins: it holds resources as itself from here on
    rcLeave   ## a task ends: each of its connections ends
    rcPass    ## `connHandle` is given to a task or an actor (`connLast`: at the
              ## giver's last use of it, so the giver's connection goes with it)
    rcClaim   ## a task or an actor receives `connHandle`

  CopyKind* = enum
    ## What an `exkCopy` copies (rule S: a sink copies when it is not the
    ## value's final use; rule G: what a copy of a type means).
    cpSeq       ## a `Seq`'s buffer: the native assignment copies only a header
    cpStatic    ## a `str`, copied to the heap so its new owner can free it
                ## (Odin; D's strings are immutable and shared)
    cpDeep      ## anything else that owns storage (a Seq of owning elements, a
                ## record, a sum, a `?T`/`!T`, a str inside any of them):
                ## copied whole and deeply (rule G, `rt.tuckCopy`)

  SlabOpKind* = enum
    ## What a slab operation does (thoughts/shared/plans/
    ## 2026-09-29-slab-proposal.md, section 3).
    soNew     ## a cell holding a value: `<Slab>Ref`, or `<Slab>Ref?` if counted
    soFree    ## the cell is reusable; its references are stale
    soLive    ## `bool` — does the reference still name a live cell?
    soReset   ## every cell free, every reference stale
    soCount   ## `int` — cells holding a value
    soGet     ## the whole value, copied out
    soSet     ## the whole value, stored

  SlabStorage* = enum
    ## What a slab keeps its cells in (proposal section 5).
    ssChunked     ## the default: two levels, never copied
    ssFixed       ## `[count: N]`: a static array
    ssContiguous  ## `[storage: contiguous]`: one growable array

  PoolOpKind* = enum
    ## What a pool operation does. Its operands are fixed per kind: none for
    ## acquire; the handle for release, read and addr; handle and value for
    ## write — two fields rather than a list, nil where the kind takes none.
    poAcquire  ## `?Handle` — a free cell, now held and ABSENT
    poRelease  ## give the cell back
    poRead     ## `?T` — the cell's value, absent until something wrote it
    poWrite    ## store a value; the cell is present
    poAddr     ## the cell's bytes as a `Buf`, for an extern to fill
    poAddress  ## the cell's address as a u32, for a DMA register (2026-11-24)

  CombKind* = enum
    ## The record combinators. One family, one shape — a receiver and a struct
    ## payload, producing a record — so one node kind carrying which, exactly
    ## as exkBinary carries a BinOp rather than there being an exkAdd. They
    ## were `exkCall` with a magic callee name until 2026-09-06, matched by
    ## string in the checker and again in all three backends: 29 string
    ## literals across 7 files, every one of which had to be found by hand to
    ## add a combinator, and any missed one failing silently. A new arm here
    ## breaks every backend's `case` at compile time instead.
    ckBake     ## `recv bake {slot: value}` — fix a slot; partial application
    ckWith     ## `recv with {field: value}` — copy, replace, SAME type
    ckAlias    ## `recv alias(old: new)` — the same values, renamed
    ckMerge    ## `{a, b} merge` — flatten the union of the members' fields

  Expr* = ref object of Node
    ## An expression or statement: one case branch per ExprKind. Statements are
    ## expressions here (`if`, `match` and blocks can produce values).
    sourceName*: Option[string]  ## see SourceName note below
    movedOut*: bool  ## the ownership rules move this read of a place
                     ## (ownership_write): a backend whose assignment copies
                     ## (Nim's) prints it as a move; the rest as the read
    endsProgram*: bool
      ## The checker found this call to be `sys::exit`, which never returns
      ## (#255, ruled 2026-12-23): it leaves like a `return`, and has no value.
    case kind*: ExprKind
    of exkLit:
      litKind*: LitKind
      litValue*: string
    of exkVar:
      name*: string
      handsOver*: bool  # written `@s`: what `takeOut` gave, handed over (§4.4d)
    of exkField:
      receiver*: Expr
      fieldName*: string
      ctorUnsafe*: bool  # Type.Variant [unsafe] — sealed-construction escape hatch
      dotArg*: Expr      # `.fn {args}` — extra args for the method form
                         # (receiver rides as the fn's first parameter)
    of exkQualified:
      modulePath*: seq[string]
      qualModule*: ModuleId  # the module `modulePath[0]` names, NoModule for none
      qualName*: string
      isFnRef*: bool         # written `:name` / `:mod::name`: a REFERENCE. A
                             # bare `mod::name` is a value like any bare name:
                             # a call of a nullary fn, or a const. The two
                             # spellings parsed to one node, so `lib::seven`
                             # typed as `() -> int` (audit, class B)
    of exkStruct:
      fields*: seq[FieldInit]
    of exkList:
      items*: seq[Expr]
    of exkFill:
      fillValue*: Expr   # `[v; N]`'s v — a literal or a name, read once
      fillCount*: Expr   # N — a literal or a const, as an Array size is
    of exkBracket:
      # `recv[a, b, ...]`. The receiver decides the meaning, not the argument
      # count: a declared type is a type application, a value is an index.
      # The checker resolves it; the call lands in the Resolution.
      brReceiver*: Expr
      brArgs*: seq[Expr]
    of exkBracketAssign:
      # `recv[i] = v` — the checker resolves this to a setAt call
      brTarget*: Expr    # the exkBracket being assigned into
      brValue*: Expr
    of exkCall:
      callee*: Expr
      args*: seq[Expr]
      # The payload-to-param mapping the checker decides for this call lives
      # in the semantic layer (resolution.argFieldsFor / callParamsFor), not
      # here — it is derived, not syntax.
      refArgs*: seq[int]  # prepared only (by_ref): the arguments passed by
                          # reference, each a local the callee writes
      argsExploded*: bool
        ## lowering.explodePayload made `args` the callee's params in order.
        ## A call to a one-param fn whose argument is a record literal —
        ## `{b: {tag: 9}} take` becomes `take({tag: 9})` — otherwise LOOKS
        ## unexploded (one exkStruct argument), and the next pass exploded
        ## it again, finding no `b` (#97).
    of exkChain:
      base*: Expr
      steps*: seq[ChainStep]
    of exkBinary:
      binOp*: BinOp
      left*, right*: Expr
    of exkUnary:
      unaryOp*: UnaryOp
      operand*: Expr
    of exkCast:
      castOperand*: Expr
      castType*: Type
      castWiden*: bool    ## written `^T` (widening) rather than `~T` (narrowing)
      castHow*: ConvHow   ## what it does to a value that does not fit, with
      castFrom*, castTo*: string  ## the numbers under both types ("" for none):
                          ## lowering_conversions decides, an emitter prints
    of exkBlock:
      stmts*: seq[Expr]
    of exkIf:
      cond*, thenBranch*, elseBranch*: Expr
      isMatch*: bool     # a `match` on a `T?`/`T!` (wrapper_match), so as a
                         # fn's last statement its value is the fn's result
    of exkMatch:
      subject*: Expr
      arms*: seq[MatchArm]
    of exkFor:
      iter*: Pattern
      iterable*, body*: Expr
      consumes*: bool          # `for @h in @hs:` hands each element over (§4.4d)
      fillTargets*: seq[Expr]  # prepared only (append_fill): the Seqs this
                               # counted loop pushes to once per iteration;
                               # each backend reserves them before the loop
    of exkWhile:
      whileCond*: Expr        # nil = infinite loop (`loop:`)
      whileBody*: Expr
    of exkBreak, exkContinue:
      discard
    of exkAssign:
      target*, assignVal*: Expr
      isDecl*: bool     # true for `let x = ...` / `var x = ...`
      takes*: bool      # `let @x = ...`: what `takeOut` gives (§4.4d)
      parts*: seq[string]  # `let {under: @u, key: k} = @t` (§4.4d): the parser
                           # binds `@t` to a `tuckPartsN` with these fields
                           # named, then each part to its name by a `let` of
                           # its own; the checker asks that every handed-over
                           # field is among them
      dropsOld*: bool   # prepared only (ownership_nodes): the target's old
                        # value is released after the new one is built and
                        # before it is stored — drop-and-replace (rules D and
                        # E). Odin only; never on a declaration.
      dropsOldDeep*: bool  # and that drop walks the old value (rule G), as
                           # an `exkDrop`'s `dropDeep` does
      isMutable*: bool  # true only for `var`
      viewBinding*: bool  # prepared only (ownership_views): a `let` that is a
                          # VIEW of the place it reads — no copy at the
                          # binding, no drop at its scope's end; a sink of it
                          # copies, as of any place the body does not own
      inChain*: bool    # a step of a lowered `..` chain: NOT re-validated on
                        # its own — the chain validates once, at its end
                        # (exkValidate), as it always has
      declType*: Type   # `let x: T = ...` — the type the author STATED, or
                        # nil when they left it to inference. It is what an
                        # empty collection or a nullary generic call has to
                        # read to know what it is: `var t: Table[str, int] =
                        # newTable` has nothing else to go on.
    of exkReturn:
      returnVal*: Expr
    of exkRaise:
      raiseVal*: Expr
    of exkDiscard:
      discardVal*: Expr   # nil = bare `discard`, a pure no-op statement
    of exkTripleDot:
      stubFn*: string     # the fn whose body it stands in, as written; "" where
                          # `...` is a plain no-op (an actor body, an errors
                          # handler). Set by the checker, like the plan.
      stubPlan*: PendingPlan
    of exkRestart:
      restartPart*: string  # the part whose actor is reset
    of exkShareRef:
      shareName*: string    # the share (`target`)
      shareType*: string    # its plain type (`int`)
      shareSlot*: int       # its slot in the run-time share table
    of exkHandover:
      hoBuffer*: string     # the buffer
      hoPart*: string       # the part it is lent to, or taken back from
      hoTake*: bool         # `take ... from` (else `lend ... to`)
    of exkEnter, exkStateIs:
      enterTarget*: string  # the instance (`rtc`) or a session variable (`s`)
      enterState*: string   # the protocol state it enters, or is tested for
      partSlot*: int        # the part's slot in the run-time state table, +1
                            # (0: not numbered, e.g. a session: nothing to run)
      stateCode*: int       # the state's code in its protocol (`start` is 0)
    of exkImport:
      path*: seq[string]
    of exkSend:
      sendActor*: string   # the actor TYPE name (singleton target)
      sendActorArgs*: seq[Type]  # `Box[int] send put` — the instantiation, as
                                 # TYPES rather than a decorated name string.
                                 # An actor is a singleton per instantiation
                                 # (#18), so this is what says WHICH singleton;
                                 # generic_actors.nim consumes it and leaves a
                                 # plain sendActor behind before typechecking
      sendHandler*: string # the `on <handler>` name
      sendPayload*: Expr    # the `{...}` struct literal, or nil
    of exkSelect:
      selArms*: seq[SelectArm]  # read/timeout branches (spec §9.3)
    of exkCritical:
      criticalBody*: Expr  # the block that runs with interrupts disabled
      criticalLock*: string  # `lock target:`: the share it guards ("" for `critical:`)
    of exkDefer:
      deferBody*: Expr  # the block to run at scope exit
      deferReleases*: bool  # made by the ownership rules: it only releases
                            # storage (`exkDrop`s), printed where drops are
    of exkOrdinal:
      ordinalOf*: Expr  # the enum or bool value whose ordinal this is
    of exkPoolOp:
      poolOp*: PoolOpKind
      poolRef*: Expr               # the `exkPoolRef`
      poolHandle*: Expr            # the handle; nil for acquire
      poolValue*: Expr             # the value; write only, else nil
    of exkSlabOp:
      slabOp*: SlabOpKind
      slabRef*: Expr               # the `exkSlabRef`
      slabArg*: Expr               # the reference operated on; nil for new,
                                   # reset and count
      slabValue*: Expr             # new's construction, set's value; else nil
    of exkArenaReset:
      arenaRef*: Expr              # the `exkArenaRef`
    of exkSlabCell:
      cellSlab*: Expr              # the `exkSlabRef`
      cellRef*: Expr               # the reference whose cell this is
    of exkAppend:
      appendTarget*: Expr          # the place that grows, a bare name: the
                                   # READ of it the source wrote, so its stamps
                                   # (final use, owner field) stay attached
      appendValue*: Expr           # what is added at the end
      appendFilled*: bool          # prepared only (append_fill): room for this
                                   # push was reserved before its loop, so it
                                   # may store without asking
      appendFreesOld*: bool        # a str grown in a place the body owns
                                   # (ownership_write): the old bytes are
                                   # its, and freed where a backend frees
      appendsElement*: bool        # true: `appendValue` becomes the Seq's new
                                   # last element (a SINK — the container
                                   # keeps it). false: a str's bytes copied
                                   # onto the end (a BORROW — nothing kept)
    of exkCopy:
      copied*: Expr                # the value copied; it keeps its own id, so
                                   # every fact about it stays attached
      copyKind*: CopyKind
    of exkEmpty:
      emptyType*: Type
    of exkProbe:
      probeKind*: ProbeKind
      probeText*: string           # `main.total`, or the condition as written
      probeIsNew*: bool            # the write before it declared the name
      probeValue*: Expr            # the variable, or the condition
    of exkReset:
      resetPlace*: Expr            # the place, or the part of one, emptied
    of exkDrop:
      dropped*: Expr               # the place: a local or parameter, or a
                                   # path into one (`b.ask`)
      dropDeep*: bool              # rule G: its storage nests (or may), so
                                   # the drop walks it (`rt.tuckDrop`); else
                                   # it is a Seq of plain values (one free)
      dropType*: Type              # the type of what the slot holds, when the
                                   # rules know it: lets a backend drop it by
                                   # a procedure derived from the type instead
                                   # of one that reads type information
    of exkIfaceCall:
      dispatchRecv*: Expr          # the interface value, evaluated once
      dispatchIface*: string       # the interface's (mangled) type name
      dispatchArms*: seq[DispatchArm]
    of exkWrapOk, exkAbsent:
      optValue*: Expr              # the value held (exkWrapOk); nil if absent
      optInner*: Type              # T, the type inside the `?T`
    of exkIfaceIs, exkIfacePayload:
      tagSubject*: Expr            # the interface value (a place: read twice)
      tagIface*: string            # the interface's (mangled) type name
      tagObject*: string           # the object's (mangled) declared name
    of exkValidate:
      validated*: Expr  # the value to re-check; its TYPE names the invariants
    of exkAcquire:
      acquireRef*: Expr     # the object the table is to hold
      acquireCloser*: Expr  # the fn that closes it: `:name` as written, then
                            # the fn made from it (resource_cells)
      acquireKind*: string  # the kind whose table it goes into, as written
    of exkHandleOpen:
      openHandle*: Expr
      openKind*: string     # the resource kind whose table answers
    of exkFinish:
      finishHandle*: Expr   # the handle being released
      finishKind*: string   # the kind it belongs to, as written
    of exkCombinator:
      comb*: CombKind
      combRecv*: Expr   # the receiver; for ckMerge, the struct OF members
      combArg*: Expr    # the payload struct; nil for ckMerge
    of exkIs:
      isOf*: Expr            # the value asked about
      isName*: string        # the variant, as written: `Circle`, `Shape.Circle`
    of exkLatestIs:
      latestReg*: Expr       # the registry (exkRegistryRef once resolved)
      latestEvent*: string   # the event name, as written
    of exkResConn:
      connOp*: ResConnOp
      connKind*: string      # the resource kind, for rcPass / rcClaim
      connHandle*: Expr      # the handle, for rcPass / rcClaim: `h` or `h.value`
      connOptional*: bool    # `connHandle` is a `?H`: only when it holds one
      connLast*: bool        # rcPass: the giver's last use of it
    of exkActorRef, exkRegisterRef, exkBufferRef, exkRegistryRef, exkPoolRef,
       exkMixinRef, exkSlabRef, exkArenaRef:
      refReads*: seq[string]
        # On the `Tally` of `Tally.waitUntil {pred: :p}`: the other actors
        # `p` reads, or `*` where it cannot be known (actor_watch).
      refName*: string  # the resolved name; the Decl itself is one
                        # declFor(semLayer, e) away (resolution.nim) once
                        # resolveDeclRefs links it — not stored here, so
                        # this node stays small and deepCopy/JSON-safe

  LitKind* = enum
    ## The literal kinds. `none` is not one: it is an absent `?T`
    ## (exkAbsent), typed by where it is written.
    lkInt, lkFloat, lkStr, lkBool

const VariantsModule* = "iface_variants"
  ## The module iface_hoist generates to hold the data of types that satisfy an
  ## interface their own module cannot hand to the interface's module. A real
  ## module in the emitted program, readable on purpose.

# Legal type sentinels represent explicit abstraction or compiler bookkeeping.
# A missing type is reported before it can be stamped onto the typed AST.
const
  NamedTypeParamPrefix* = "<typeparam:"
    ## A type param that knows WHICH one it is: `<typeparam:K>`. Same
    ## abstraction as TypeParamName below and treated as unknown everywhere
    ## the same way; the name is read only where a generic binding has to
    ## tell K from V (constructing a generic type inside a generic fn).
  TypeParamName* = "<typeparam>"  # a generic's T inside its own body: not
                                  # unknown, but ANY type, fixed per call site
  PendingName* = "<pending>"      # declared, not implemented (spec §5.4). The
                                  # walking skeleton must still run, so this
                                  # one is deliberately permissive
  EmptyRecName* = "<emptyrec>"    # `{}` — a real type (the empty record), not
                                  # an absence of one
  AfterErrorName* = "<afterror>"  # a dummy returned after fail() has already
                                  # reported; nothing should ever check it
  BranchOutcomeName* = "<branchoutcome>"  # `on select:` as a task's own
                                  # tail: each arm returns explicitly, so
                                  # the construct's OWN synthesized value
                                  # is never consumed — not a gap, just
                                  # nothing to report a type for
  UninitName* = "<uninit>"        # a declared field the construction did not
                                  # supply. Wraps the field's own type
                                  # (`<uninit>[int]`), rides with the value so
                                  # nesting cannot launder it, and is erased
                                  # before codegen — the emitted record keeps
                                  # its declared field types exactly.

# A `satisfies I` line inside an object body (spec §5.2). parseObjectBody is
# shared with dkActor and has no out-param, so the line is collected as a dkExpr
# member carrying this sentinel, with the interface name in `Decl.name`; the
# dkObject arm sifts those into the object's `satisfies` field. Same shape as
# the `+ X` composition members, which are sifted by isCompositionEntry.
const satisfiesMark* = "<satisfies>"

type
  SigInfo* = object
    ## A function signature as stored in the .tuck-cache signature index:
    ## enough to typecheck an importer without deserializing the module's AST.
    ## What a module EXPORTS, in the form that survives to disk. This is the
    ## cross-module contract: msgpack'd into .tuck-cache so a later run can check
    ## against an import without re-reading its source, which is what keeps the
    ## stdlib out of every compile.
    ##
    ## Anything a caller must know to check a call correctly belongs here. If a
    ## field is missing, the check silently weakens the moment the callee comes
    ## from cache instead of source — effects were exactly that: without them an
    ## imported [io] fn looked pure to its callers.
    name*: string
    params*: seq[Param]
    ret*: Type
    generics*: seq[string]
    effects*: seq[EffectMarker]  # [io], [may_block], ... — propagates to callers
    resources*: seq[string]      # [resource: udp] — the kinds this fn acquires,
                                 # propagating to callers exactly as effects do.
                                 # Here for the reason the note above gives: a
                                 # cached signature that dropped them would make
                                 # an imported acquirer look non-acquiring, which
                                 # is the bug effects themselves once had
    errTypes*: seq[string]       # [error: FsError] — `match r.err` on a call
                                 # names its arms from these (R11, A30)
    isPending*: bool
    line*: int

  DeclKind* = enum
    ## Every declaration kind. `checkDecl`, `mangleMember` and the three
    ## backends' decl dispatches name all of them.
    dkType
    dkObject
    dkRegistry
    dkPool
    dkSlab    # `slab Nodes = Node [attrs]` — cells addressed by reference
    dkArena   # `arena Frame [size: N]` — one lifetime over a slab per element
              # type its `new`s name (slab proposal §9)
    dkFn
    dkMixin   # `mixin Name:` — fns materialised onto a composing object
    # `extern:` and `pending:` blocks parse into their own kinds rather than
    # a dkMixin distinguished by `name == "extern"` / `== "pending"`. They are
    # not mixins: nothing composes them, and consumers ask entirely different
    # questions of them (what C symbol does this bind, is this fn still
    # unimplemented). They keep `mixinMembers` because the payload — a list of
    # member decls — is genuinely the same shape.
    dkExtern  # `extern:` / `extern [c, header: "x.h"]:` — externally provided
    dkPending # `pending:` — declared, not yet implemented; stubs are emitted
    dkActor
    dkTask
    dkExpr
    dkConst   # compile-time data declaration: const name = <literal data>
    dkRegister
    dkBuffer    # `buffer NAME: Array[N, T] [at 0xADDR]` — a static block of
                # memory whose ADDRESS hardware can be given (a DMA stream),
                # as a number: `NAME.address` is a u32, never a pointer
                # (owner ruling 2026-11-23, bare-metal roadmap 2.0a).
    dkBind      # `bind LINE -> module.fn [priority: N, queue: N]` — the
                # APPLICATION wires an interrupt line to a driver's `[irq]` fn
                # (owner ruling 2026-11-22, DESIGN-interrupt-events §5). The
                # driver names no line, priority or queue size.
    dkDevice    # `device NAME:` — a part's contract: what it raises, serves,
                # runs at setup, its protocol and bounds (the system layer,
                # docs/design/SYSTEM-DECLARATIONS.md). Emits nothing.
    dkSystem    # `system NAME:` — the parts wired together: instances, their
                # hardware, edges, prohibitions, budgets. Emits nothing.
    dkFulfils   # `fulfils System.instance` — this MODULE implements that
                # instance, as `satisfies` names an interface. Emits nothing.
    dkStaticAssert
    dkErrors  # global error policy declaration (spec 4.9)
    dkResources # `resources:` — the OS-handle kinds this program registers
                # (spec §7.4). Its own kind, not a dkErrors carrying a list:
                # an errors block declares ONE policy and an optional handler,
                # a resources block declares N kinds each with their own knobs,
                # and every consumer asks a different question of the two.
    dkImport  # import <module> — loads <module>.tuck next to the importer
    dkSelect  # `on select:` — wait on multiple event sources (spec §9.3)
    dkFnSig   # `fnsig NAME = {params} -> ret` — named function-signature type
    dkSatisfies # `Obj satisfies Iface` at TOP LEVEL — a calling module attaching
                # an object it did not declare to a contract it did not declare
                # (spec §5.2). Its own kind rather than a dkExpr carrying a
                # marker: the object-body form is sifted into dkObject.satisfies
                # at parse time and disappears, whereas this one has to SURVIVE
                # as a declaration so a later module in the closure can see it.
                # Conformance is checked identically either way — attaching does
                # not weaken the contract, it only widens where it may be stated.
    dkInterface # `interface NAME:` — a contract (spec §5.2). Its own kind, NOT
                # a share of dkMixin's arm: a mixin's members are CODE that gets
                # composed into an object, an interface's are REQUIREMENTS that
                # get checked against one. Sharing an arm is what let a plain
                # mixin hold a cstring past the pointer rule (see
                # checkPointerContainment) — the same mistake twice would be
                # careless.
    dkGroup     # `group NAME:` — a compile-time bound for a generic type
                # parameter (spec §5.5). Same requirement-list body grammar as
                # dkInterface, but resolved and discarded entirely before
                # codegen: no dispatch, no tag, no copying-variant
                # representation, and — unlike dkInterface/dkSatisfies — no
                # type ever declares it belongs to one. `fn f[T: Sortable]`
                # checks, at each instantiation, that the concrete T has a
                # free fn matching the requirement; nothing is ever attached.
                # Its own kind rather than reusing dkInterface with a flag:
                # the two are checked at completely different times (object
                # declaration vs generic instantiation) by completely
                # different code paths, and a flag would just move the "which
                # kind is this really" question one field over.
    dkPublic    # `public:` — the module's export list, bare names only.
                # Tuck has no overloading (ROADMAP 2026-08-24), so a name is
                # the whole signature and an export list needs nothing else:
                # no parameters, no arity, no return type to keep in step with
                # the declaration it names.
    dkWhen      # `when TARGET == "value":` — compile-time platform selection
                # (spec §8.3). Resolved by modules.resolveWhenBlocks right after
                # load, BEFORE typecheck ever runs: a non-matching block's decls
                # are dropped from the module entirely (never checked, never
                # emitted), a matching block's decls splice in as if declared
                # directly. Never resolved inside parseSource/rewriteModule,
                # because those results are what the AST cache stores — caching
                # a resolved tree would key it to whichever --target happened to
                # be active on the run that wrote the cache.

  Decl* = ref object of Node
    ## A declaration: one case branch per DeclKind, with the name it declares
    ## (and, once mangled, the name the user wrote).
    name*: string
    sourceName*: Option[string]  ## see SourceName note below
    origin*: ModuleId
      ## For the importer's copy of a type, object, interface or actor: the
      ## module that declares it. NoModule for a declaration of the module it
      ## sits in.
    hoistedTo*: string
      ## A type or object whose DATA lives in a generated module of this name
      ## (iface_hoist): the declaration keeps its members, but no backend
      ## emits its struct, and a reference to it names the generated module.
    case kind*: DeclKind
    of dkType:
      generics*: seq[string]
      typeBody*: Type
      typeMembers*: seq[Decl]
      # declared INSIDE an `extern [c, header: ...]` block: the struct belongs
      # to the C library, so the backends must DECLARE it (Nim's
      # {.importc, header.}, Odin's #packed-free plain struct) rather than
      # define a layout-compatible duplicate the C compiler will reject.
      typeExternHeader*: string
    of dkObject:
      objFields*: seq[FieldDef]
      satisfies*: seq[string]  # `satisfies I` lines — the interfaces this object
                               # promises to implement (spec §5.2). Checked by
                               # checkConformance; a seq because an object may
                               # satisfy several. (Was `mixins`, which was
                               # written once as @[] and never read —
                               # composition arrives as uoComposition members.)
      satisfiesRenames*: seq[(string, string, string)]
        ## `satisfies I {noise -> machineNoise}`: (interface, contract
        ## member, the object's member that implements it). A contract member
        ## not listed is implemented under its own name. Read through
        ## ast_query.implementingName, never directly.
      objMembers*: seq[Decl]
      objAttrs*: seq[TypeAttr]  ## `object Line [handover]:`, the attributes
                                ## a `type` takes (spec 4.4d)
    of dkRegistry:
      variants*: seq[VariantDef]
    of dkPool:
      # spec 7.2: N slots of an arbitrary element type. `count` is required —
      # a pool without one has no static footprint, which is the whole point.
      poolElem*: Type
      poolCount*: int
      poolCountText*: string  ## the source spelling when `[count: N]` names a
                              ## const; resolved by the checker, which unlike
                              ## the parser can see the whole module.
    of dkSlab:
      # thoughts/shared/plans/2026-09-29-slab-proposal.md: cells of one type,
      # handed out as references (`<Slab>Ref`).
      slabElem*: Type
      slabStorage*: SlabStorage
      slabCount*: int          ## ssFixed only: the number of cells
      slabCountText*: string   ## `[count: N]` as written, when N names a const
      slabLeaksOk*: bool       ## `[leaks: ok]`: no report of unfreed cells
      slabOwner*: string       ## the actor declaring it, "" for the module —
                               ## main's thread (slab proposal §7; slab_owner)
      slabArena*: string       ## the arena this is the slab of, for one element
                               ## type; "" for a declared slab (typecheck)
      slabKind*: string        ## the resource kind whose objects this holds
                               ## (resource_cells); "" for a declared slab.
                               ## The backends print the kind's table for it
      slabTable*: ResourceKindDef   ## that kind, every knob settled
      slabCost*: int           ## an arena's slab: what one `new` charges the
                               ## arena's `[size: N]`, in bytes (type_size)
    of dkArena:
      # slab proposal §9: a lifetime shared by one slab per element type its
      # `new`s name — made by the checker (`slabArena`), reset together.
      arenaSize*: int          ## `[size: N]`: a byte budget; 0 = unbounded
      arenaSizeText*: string   ## `[size: N]` as written, when N names a const
      arenaOwner*: string      ## the actor declaring it, "" for the module
    of dkFn, dkTask:
      ## A task is a fn that runs as a coroutine: the same params, return
      ## type, effects, error types, resources and body.
      fnGenerics*: seq[string]
      fnGenericBounds*: seq[seq[Type]]   # parallel to fnGenerics; bounds[i] =
                                          # the `group`s required for
                                          # fnGenerics[i] (`[T: A + B]`), empty
                                          # seq = unconstrained. A TYPE, not a
                                          # name, so a generic group carries its
                                          # arguments: `[C: Indexable[E], E]` is
                                          # a tkApp whose args supply the
                                          # group's own parameters, exactly as
                                          # `Self` supplies the bound type.
                                          # Kept SEPARATE
                                          # from fnGenerics itself (rather than
                                          # widening its element type) because
                                          # every codegen backend reads
                                          # fnGenerics directly to emit a
                                          # generic parameter list, and a bound
                                          # is erased before codegen ever runs
                                          # — nothing there needs to change or
                                          # even know this field exists.
      fnParams*: seq[Param]
      fnReturnType*: Type
      fnEffects*: seq[EffectMarker]
      fnResourceKinds*: seq[string]  ## `[resource: udp]` — the registry kinds
                                     ## this fn acquires. SEPARATE from
                                     ## fnEffects because EffectMarker is a
                                     ## valueless enum and a kind is a name;
                                     ## the same reason fnErrorTypes sits
                                     ## beside it rather than inside it
      fnBody*: Expr
      closes*: string   # made from an acquire's closing fn: the kind it
                        # closes (resource_cells); "" for every other fn
      isPending*: bool  # declared in a `pending:` block; body is nil
      isMocked*: bool   # a `--mock` stub: an extern the build stands in for
      pendingPlan*: PendingPlan # what the stub does when reached (the checker's)
      isDecision*: bool # parsed from a `decision` table; body is match rows
      isExtern*: bool   # declared in an `extern:` block; implemented by the
                        # runtime (tuck_rt) or, with a header, imported from C
      externHeader*: string # extern [c, header: "uart.h"] — empty = rt-implemented
      externEmit*: string   # [emit: "nimProc"] — the exact runtime/C proc name
                            # to emit; empty = use the Tuck name
      externKeeps*: seq[string] # [keeps: value] — the parameters a body-less
                                # fn keeps (stores, or frees): the caller
                                # hands them over. Every other one is read.
      externView*: string   # [view: items] — its owning result is part of
                            # this argument, which it reads: not a fresh value
      externWrites*: seq[string] # [writes: items] — the arguments it changes
                                 # in place: each must be a `var` place, and a
                                 # member passing `self` there changes its
                                 # object (audit O1b, O1c)
      externGives*: string  # [gives: dst] — the `Buf [writes]` parameter whose
                            # bytes a guarded C fn gives back (extern_bufs)
      externLength*: string # [length: result] or [length: destLen] — where its
                            # length comes from: the C result, or the size
                            # parameter, passed by address
      externRawParams*: seq[Param] # a guarded C fn's own parameters, `Buf`s and
                                   # sizes as C takes them; empty = not guarded.
                                   # fnParams are the ones Tuck calls it with
      externRawReturn*: Type # and its own result, before `gives` adds the bytes
      externLib*: string    # extern [c, header: "zlib.h", lib: "z"] — the C
                            # library to link. Nim emits {.passL: "-lz".};
                            # Odin emits `foreign import z "system:z"`.
                            # Empty = header-only (or rt-implemented).
      externImpl*: seq[tuple[backend, module: string]]
                            # extern [impl: nim "std/strutils", odin "core:strings"]
                            # — the BACKEND-LANGUAGE module implementing these
                            # sigs, so a header-less extern can name a body
                            # module other than tuck_rt. The path is foreign
                            # (Nim's or Odin's own spelling), which is why it
                            # stays a string. A seq, not a Table: it holds one
                            # or two entries and rides the msgpack AST cache.
      isMemo*: bool     # `fn memo(N) name(...)` — results cached by arguments
      memoSize*: int    # N slots; 0 = unbounded (warned)
      fnDepth*: int     # [depth: N] — runtime recursion limit; 0 = none
      isInline*: bool   # `fn inline name(...)` — codegen hint ({.inline.} / [Inline])
      ownedParams*: seq[string] # prepared only (ownership_write, Odin): the
                                # parameters the body owns (rule P). A call
                                # hands them over; the copying wrapper `f`
                                # of a moved twin copies each one first.
      refParams*: seq[string]   # prepared only (by_ref): the parameters taken
                                # by reference; the body writes the caller's
      fnFulfils*: string # `[fulfils: radio]`: the system instance this fn
                         # belongs to (the system layer); "" = its module's
      ownsMessage*: bool # an actor's `on name(...)`: the send handed its
                         # payload over (rule T), so the body owns it
      isUrgent*: bool    # `on reset() [urgent]:` — taken ahead of every
                         # ordinary message (spec §9.1, message priority)
      isOnHandler*: bool # spelled `on name(...)`: in an actor, a MESSAGE
                         # handler; a `fn` there is a member the actor's own
                         # code calls (A24). Both parse to dkFn.
      fnErrorTypes*: seq[string]  # [error: FsError | NetError] — declared error enums
    of dkMixin, dkExtern, dkPending:
      mixinMembers*: seq[Decl]
    of dkPublic:
      publicNames*: seq[string]
      publicInsts*: seq[Expr]   # `public: Box[int]` — the bracket nodes, kept
                                # so generic_actors can read the instantiation
                                # off them. An export entry IS a use site: it
                                # is what makes `Box[int]` exist for an
                                # importer that never sends to it here (#18).
                                # publicNames already holds the EXPANDED name,
                                # so every export check works on identifiers
    of dkWhen:
      whenVar*: string          # the build setting compared: `TARGET` or `STDLIB`
      whenTargetValue*: string  # the string literal on the RHS of `TARGET ==`
      whenDecls*: seq[Decl]     # top-level declarations gated by this block
    of dkInterface:
      ifaceMembers*: seq[Decl]  # body-less dkFn sigs — the requirements
    of dkGroup:
      groupGenerics*: seq[string]
                                # `group Indexable[E]` — the group's OWN type
                                # parameters, bound at each use site
                                # (`[C: Indexable[int]]`). Distinct from `Self`,
                                # which is the bounded type itself and needs no
                                # declaring: a container's ELEMENT type cannot
                                # be recovered from the container type alone,
                                # which is why every collection contract needs
                                # this and no value contract does.
      groupMembers*: seq[Decl]  # body-less dkFn sigs — same shape as
                                 # ifaceMembers, checked at a different time
    of dkActor:
      actorGenerics*: seq[string]
        ## `actor Inbox[T]` — forwarded to the actor's own fields, so an
        ## actor whose machinery says nothing about what it carries is
        ## written once and reused per element type (spec 9.1).
      attrs*: seq[TypeAttr]
      actorFields*: seq[FieldDef]
      actorWatched*: bool
        ## A `waitUntil` predicate handed to ANOTHER actor reads this one
        ## (actor_watch): it is started under its name, to be found by it.
      handlers*: seq[Decl]
    of dkSatisfies:
      # `Obj satisfies Iface` / `Obj satisfies [A, B, C]` at TOP LEVEL.
      # `name` is the OBJECT; these are the interfaces being attached to it.
      # A seq because the list form attaches several at once, and because a
      # module may state several separate lines for the same object.
      satisfyTargets*: seq[string]
      satisfyRenames*: seq[(string, string, string)]
        ## Renames written after a target, same triples as
        ## dkObject.satisfiesRenames, into which checkConformance merges them.
    of dkFnSig:
      # `fnsig NAME[T, ...] = {params} -> ret` — a named function-signature
      # type (a named delegate). NAME becomes usable as a type for
      # slots/callbacks; the checker validates calls through it
      # (arity/param-types/ret), substituting `generics` from a slot's own
      # type args (`Mapper[int, str]`) when non-empty.
      sigGenerics*: seq[string]
      sigParams*: seq[Param]
      sigReturn*: Type
      sigEffects*: seq[EffectMarker]  # `fnsig Op = {..} -> int [io]`: what a
                                      # call THROUGH the slot may do. A fn
                                      # stored in it may do no more, and must
                                      # make its restrictions (audit E1)
      # declared INSIDE an `extern [c, ...]` block: a C function pointer, so it
      # must use the C calling convention. Nim's default {.closure.} is a
      # two-word (proc, env) pair that no C function pointer can receive.
      sigIsCCallback*: bool
    of dkExpr:
      expr*: Expr
      renames*: seq[(string, string)]
        ## `{old -> new, ...}` written after a `+ Name` composition entry or a
        ## `satisfies I` line inside an object body — Tuck's one rename
        ## spelling. Empty on every other expression declaration.
    of dkConst:
      constVal*: Expr
      constType*: Type  ## `const name: T = ...` — the stated type, or nil
    of dkRegister:
      regAddress*: string
      regFields*: seq[FieldDef]
    of dkBuffer:
      bufType*: Type         # `Array[N, T]` as written: what the name types as
      bufElem*: Type         # u8, u16 or u32: what a DMA stream moves
      bufCount*: int         # N
      bufAt*: string         # the address as written, "" = the linker places it
    of dkBind:
      bindLine*: string      # the interrupt line, as the board names it
      bindModule*: string    # `uart` in `uart.onUart`, "" for a local fn
      bindFn*: string        # the `[irq]` fn the line runs
      bindAs*: string        # `as Console`: a channel per binding (ruled, not built)
      bindPriority*: int     # NVIC priority, 0 = most urgent; -1 = not given
      bindQueue*: int        # messages a [stream] event it raises may hold; -1 = not given
    of dkDevice:
      device*: DeviceDef
    of dkSystem:
      system*: SystemDef
    of dkFulfils:
      fulfilsTarget*: string  # `Quad.radio` or `radio`
    of dkStaticAssert:
      assertExpr*: Expr
    of dkErrors:
      policyName*: string  # strict | continue | exit
      errHandler*: Decl    # the `on unhandled({code, site})` fn, nil if strict
    of dkResources:
      resKinds*: seq[ResourceKindDef]  # spec §7.4, one per line of the block
    of dkImport:
      importTarget*: ModuleId  # the module this import loads; its name is Decl.name
      typeOnly*: bool
        ## Made by type_merge, not written: the emitted module needs a type of
        ## that module, and the author's code sees no name of it.
      importRenames*: seq[(string, string)]
        ## `import iter {find -> iterFind}` — (old, new) pairs; applied by
        ## import_renames before anything resolves a name
      importHidden*: seq[string]
        ## Those of `importRenames` the module emits itself, as emitted
        ## (`tuckˑfnˑput`): Nim's import leaves them out of the scope
    of dkSelect:
      selectArms*: seq[SelectArm]

  Module* = object
    ## One parsed file: its path segments and its top-level declarations, in
    ## source order.
    path*: seq[string]
    decls*: seq[Decl]
    span*: Span
    id*: ModuleId
      ## Which module this is (module_ids), set when the program is loaded. The
      ## module an emitter is writing and the entries of a `ModuleMap` are
      ## compared by it.



  ModuleMap* = OrderedTable[ModuleId, Module]
    ## The imported modules of a program, by identity, in the order they load.

var declsVersion*: int
  ## Moves on when a declaration is renamed or a module's list of them is
  ## replaced, so that an index by name (`ast_query.findDecl`) starts afresh.

proc declsChanged*() = inc declsVersion

# --- SourceName: the name the user wrote -----------------------------------



# --- NodeId: identity for the semantic layer -------------------------------

proc `==`*(a, b: NodeId): bool {.borrow.}
proc hash*(a: NodeId): Hash {.borrow.}
proc `$`*(a: NodeId): string =
  ## A node id as dumps print it: `n42`.
  "n" & $uint32(a)

# Operations over these types (children/assignIds/clearIds/newNodeId/
# effectName/enumDomain/writtenName) now live in ast_ops.nim, imported and
# re-exported below so existing `import ast` call sites see no difference.
import ast_ops
export ast_ops
