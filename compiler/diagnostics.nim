# compiler/diagnostics.nim
#
# EVERY DIAGNOSTIC HAS A CODE. `TK-TY41`, `TK-PA07` — a stable identifier a
# user can look up, quote in a bug report, or search for, independent of how
# the message text is worded today.
#
# The code is `TK-` plus a two-letter CATEGORY plus a number within that
# category. The category says which rule was broken, not merely which stage
# noticed:
#
#   LX  lexical      the bytes do not form tokens
#   PA  parse        the tokens do not form the grammar
#   TY  type         a value does not fit where it flows
#   CO  conformance  an object does not keep a `satisfies` promise (spec 5.2)
#   DE  decision     a decision table is incomplete or contradictory (6.1)
#   ST  structure    a declaration is in a place the language does not allow
#   TR  transition   an illegal state transition, or a sealed type constructed
#   CN  const        a `const` is not compile-time data
#   EF  effect       a callee's effects exceed its caller's budget
#   PE  pending      a `pending:` declaration clashes with a real one
#   PO  policy       the `errors [policy: ...]` block is malformed
#   SE  sealed       a sealed type constructed outside its transitions
#   SM  semantic     everything else the checker rejects
#   AC  actor        an actor declaration the runtime could not honour (9.1)
#   ME  memory       a pool or arena whose size/count is not a real footprint
#   IV  invariant    an `invariant:` predicate that cannot mean anything (4.7)
#   RG  registry     the event registry's rules (Part 10)
#   RE  register     a memory-mapped register's layout or access mode (8.1)
#   TM  timing       a static timing/space budget report, not a rejection
#   CR  crash        a decoded post-mortem fault report, not a rejection
#   SC  state        data or a move the states of a `transitions:` type do not allow
#   LB  library      a library's C interface (`tuck iface`, docs/android/DESIGN.md)
#
# NUMBERS ARE PERMANENT. Once a code appears in a release it names that
# diagnostic forever. A diagnostic that is deleted RETIRES its number — the
# number is never reused for something else, because a user who searched for
# TK-TY41 last year must not land on an unrelated rule today. Add new
# diagnostics at the END of their category's block.
#
# The enum is the registry: `tuck explain TK-TY41` reads it, and a code with no
# call site is dead weight the compiler can be asked about.
import std/strutils

type
  DiagCode* = enum
    ## Every diagnostic the compiler can emit, by code. The enum's ORDER is not
    ## meaningful; the number in each name is what a user sees.
    dcNone = "TK-0000"          ## no code assigned yet — see UNCODED below

    # --- LX: lexical ------------------------------------------------------
    dcLxTab = "TK-LX01"                 ## a tab where indentation is expected
    dcLxUnterminatedStr = "TK-LX02"     ## string literal with no closing quote
    dcLxBadChar = "TK-LX03"             ## a byte that begins no token
    dcLxIndent = "TK-LX04"              ## indentation does not match any level
    dcLxIndentWidth = "TK-LX06"         ## a step in that is not exactly 2 spaces
    dcLxNumber = "TK-LX05"              ## malformed numeric literal
    dcLxBadEscape = "TK-LX07"           ## an escape sequence Tuck does not define

    # --- PA: parse --------------------------------------------------------
    dcPaExpectedExpr = "TK-PA01"        ## an expression was required here
    dcPaExpectedToken = "TK-PA02"       ## a specific token was required here
    dcPaNotADeclaration = "TK-PA03"     ## top-level word opens no declaration
    dcPaCallSyntax = "TK-PA04"          ## `f(args)` — calls are postfix
    dcPaDivision = "TK-PA05"            ## bare `/` — write `/i` or `/f`
    dcPaSatisfiesOrder = "TK-PA06"      ## `satisfies` after the object's fields
    dcPaStrayIndent = "TK-PA07"         ## indented line with nothing open above
    dcPaReservedWord = "TK-PA08"        ## a reserved word used as a plain name
    dcPaEmptyBlock = "TK-PA09"          ## a `:` opens nothing — no `discard`, no statement
    dcPaNoWhile = "TK-PA10"             ## `while` — Tuck spells it `for <cond>:`
    dcPaWordOperator = "TK-PA11"        ## `mod`/`div` — Tuck spells them `%`/`/i`
    dcPaHostKeyword = "TK-PA12"         ## a param or field named after a backend's keyword
    dcPaCallInPayload = "TK-PA13"       ## a payload call nested inside a payload
    dcPaChainAfterPayloadCall = "TK-PA14" ## `..` chained straight onto a bare
                                          ## `{payload} fn` call (parse-time;
                                          ## the `.field` sibling case needs
                                          ## name resolution — see TK-TY23)
    dcPaOnOutsideActor = "TK-PA15"      ## `on msg(...)` / `on select:` at a
                                          ## module's top level, outside an actor
    dcPaMixedBoolOps = "TK-PA16"        ## `and`/`or`/`xor` mixed without
                                          ## parentheses
    dcPaRenameArrow = "TK-PA17"         ## a rename written `old: new`
                                          ## instead of `old -> new`
    dcPaArenaBlock = "TK-PA18"          ## an arena written as a block
                                          ## (`arena X:` + body), not a decl
    dcPaFloatType = "TK-PA19"           ## the type `float`: write f64 or f32
    dcPaUnnamedEnum = "TK-PA20"         ## `{A, B}` where a type is used, not declared
    dcPaIfInPayload = "TK-PA21"         ## an `if` as the value of a payload field
    dcPaImportPlace = "TK-PA22"         ## an `import` below a declaration, or
                                          ## inside one
    dcPaTakeApart = "TK-PA23"           ## `let {a: x, b: y} = p` names no field,
                                          ## a field twice, or a name twice
    dcPaGuardedBuf = "TK-PA24"          ## a `Buf [reads]` / `Buf [writes]`
                                          ## binding that does not add up

    # --- TY: type ---------------------------------------------------------
    dcTyMismatch = "TK-TY01"            ## a value does not fit where it flows
    dcTyNoField = "TK-TY02"             ## no such field on that type
    dcTyUndeclared = "TK-TY03"          ## name is neither field nor fn
    dcTyUnhandledResult = "TK-TY04"     ## a !T dropped without handling
    dcTyComposedCollision = "TK-TY05"   ## composition contributes a name twice
    dcTyDuplicateMember = "TK-TY06"     ## field/param/variant declared twice
    dcTyPointerReturn = "TK-TY07"       ## extern returns a memory pointer
    dcTyPointerStored = "TK-TY08"       ## a pointer stored outside the boundary
    dcTyArgMismatch = "TK-TY09"         ## an argument does not fit its param
    dcTyCondNotBool = "TK-TY10"         ## an if/loop condition is not bool
    dcTyBranchDisagree = "TK-TY11"      ## if/match branches yield different types
    dcTyNotExhaustive = "TK-TY12"       ## a match leaves a variant unhandled
    dcTyImmutable = "TK-TY13"           ## assigning to something declared `let`
    dcTyBadIndex = "TK-TY14"            ## an index is not an int, or not one index
    dcTyParamMutation = "TK-TY15"       ## `..` on a parameter (a value, not a var)
    dcTyUninitRead = "TK-TY16"          ## reading a field the construction skipped
    dcTyInfiniteType = "TK-TY17"        ## a type contains itself by value
    dcTyDroppedValue = "TK-TY18"        ## a call's value is dropped in statement position
    dcTyMissingReturnValue = "TK-TY19"  ## bare `return` where a value is required
    dcTyUntypedEmptyList = "TK-TY20"    ## `[]` with nothing to say what it holds
    dcTyNoSuchField = "TK-TY21"         ## `with` naming a field the record has not got
    dcTyVariantPayload = "TK-TY22"      ## a sum variant's payload does not match its declaration
    dcTyChainAfterPayloadCall = "TK-TY23" ## `.field` chained straight onto a
                                          ## bare `{payload} fn` call's result —
                                          ## the fn's own name resolves to a
                                          ## plain top-level fn, not a value
                                          ## with fields, so this can only be a
                                          ## chain onto the call, not a slot call
    dcTyErrNeedsList = "TK-TY24"        ## a fn raises but declares no
                                        ## `[error: ...]` list
    dcTyUninspectedWrapper = "TK-TY25"  ## a `?T`/`!T` bound and never read
    dcTyCtorFieldType = "TK-TY26"       ## a construction field does not fit its
                                        ## declared type
    dcTyMemberShadowsFn = "TK-TY27"     ## one name is both an object's member
                                        ## and a top-level fn
    dcTyGenericActor = "TK-TY28"        ## an actor's type parameter has nothing
                                        ## to bind it yet
    dcTyFieldInitType = "TK-TY29"       ## an actor field's initialiser does not
                                        ## fit the field's type
    dcTyFieldInitNotActor = "TK-TY30"   ## an initialiser on a `type` or
                                        ## `object` field, which has no use
    dcTyPoolAddrInvariant = "TK-TY31"   ## `Pool.addr`/`address` on a pool whose element
                                        ## type carries an invariant
    dcTyReturnWithoutType = "TK-TY32"   ## `return <value>` in a body that
                                        ## declares no return type
    dcTySameTypeThroughIface = "TK-TY33" ## a member needing an argument of
                                        ## the receiver's own object type,
                                        ## called through an interface value
    dcTyIfaceArm = "TK-TY34"            ## an arm of a `match` on an interface
                                        ## value that is not `| Obj name ->`,
                                        ## `_` or a catch-all binding
    dcTyFillCount = "TK-TY36"           ## `[v; N]` whose N is not a known
                                        ## whole number, or does not match
                                        ## the destination Array's size
    dcTyFillValue = "TK-TY37"           ## `[v; N]` whose v is not a literal
                                        ## or a name, or not a scalar
    dcTyActorFieldNoInit = "TK-TY35"    ## an actor field with no initialiser
                                        ## that is not `T?`
    dcTyNoneNoPlace = "TK-TY38"         ## `none` where no `T?` is expected
    dcTyCastNotNumeric = "TK-TY39"      ## `x ~T` / `x ^T` where x or T is not numeric
    dcTyCastDirection = "TK-TY40"       ## `^` on a conversion that can lose, or `~` on one that cannot
    dcTyCastOutOfRange = "TK-TY41"      ## `70000 ~u16`: a known value that does not fit
    dcTyTypeAsValue = "TK-TY42"         ## a bare type name used as a value (`let k = K`)
    dcTyArithOnRecord = "TK-TY43"       ## arithmetic on a record, not on a number
    dcTyAmbiguousVariant = "TK-TY44"    ## a bare variant name two sum types declare, with nothing to decide
    dcTyAnonToNamed = "TK-TY45"         ## an anonymous record value passed where a named record is expected
    dcTyGuardNotAlone = "TK-TY46"       ## `.ok` of a `?T`/`!T` combined with more in one condition
    dcTyAmbiguousType = "TK-TY47"       ## a bare type name two imports both declare
    dcTyArithOnSeq = "TK-TY48"          ## `+ - * %` on a Seq or Array: no concatenation exists
    dcTyNotOnOptional = "TK-TY49"       ## `not` applied to a `T?`/`!T`: presence is tested with `.ok`
    dcTyFoldedName = "TK-TY50"          ## two names in one scope Nim folds to one (`my_val`, `myVal`)
    dcTyGeneratedName = "TK-TY51"       ## a type named like one the compiler makes (`<Pool>Handle`)
    dcTyTailNoValue = "TK-TY52"         ## a fn that owes a value can end without one
    dcTyWrapperArm = "TK-TY53"          ## an arm of a match on a `T?`/`T!` that is none of its cases
    dcTyIsTest = "TK-TY54"              ## `x is Name` where x can hold no Name
    dcTyRecordArm = "TK-TY55"           ## `{a: 1}:` as an arm of a match
    dcTyDistinctRule = "TK-TY56"        ## a distinct integer with no overflow rule
    dcTyConversionCall = "TK-TY57"      ## `{value: n} u8` for a value not known here
    dcTyNotImported = "TK-TY58"         ## a type, or its field or member, whose module is not imported
    dcTyMixedWrapped = "TK-TY59"        ## an `if` or `match` that gives a `T?` in one branch, a `T` in another
    dcTyCannotFail = "TK-TY60"          ## a plain value stored as a `T!`
    dcTyErrStored = "TK-TY61"           ## `err X` bound, assigned or passed on

    # --- CO / DE / ST / TR / CN / EF / PE / PO / SE / SM -------------------
    dcCoNotImplemented = "TK-CO01"      ## a `satisfies` member is missing
    dcCoUnknownIface = "TK-CO02"        ## `satisfies` names no interface
    dcCoNotAnObject = "TK-CO03"         ## `satisfies` subject is not an object
    dcCoUnknownRename = "TK-CO04"       ## a `{old -> new}` rename names no
                                        ## member of what it renames
    dcDeGap = "TK-DE01"                 ## a decision table has an uncovered case
    dcDeOverlap = "TK-DE02"             ## two rows match the same input
    dcDeBadValue = "TK-DE03"            ## a cell is not a value of its column
    dcStTopLevel = "TK-ST01"            ## a statement at module top level
    dcStDuplicateDecl = "TK-ST02"       ## two declarations share a name
    dcStAfterLeave = "TK-ST03"          ## a statement after `return`/`break`/`continue`/`exit`
    dcTrIllegal = "TK-TR01"             ## a transition the type does not allow
    dcTrNotNamed = "TK-TR02"            ## a state made, moved to or rewritten by a fn its edge does not name
    dcTrNotOwn = "TK-TR03"              ## a state given to another object than the one it is in
    dcTrIdentity = "TK-TR04"            ## a field of the type's `identity:` line given another value
    dcTrBadIdentity = "TK-TR05"         ## an `identity:` line that names no field, or not one field
    dcTrTaken = "TK-TR06"               ## what is handed over (`takeOut`'s, a `[handover]` value): not marked, handed over twice, used after, or lost
    dcTrHandoverUndeclared = "TK-TR07"  ## a type holding a `[handover]` value, not declared `[handover]` itself
    dcCnNotConst = "TK-CN01"            ## `const` initialised at runtime
    dcEfBudget = "TK-EF01"              ## callee's effects exceed the caller's
    dcEfUnused = "TK-EF02"              ## a declared [io] nothing in the body needs
    dcEfRestriction = "TK-EF03"         ## a [R] fn calls something not declared [R]
    dcEfCombination = "TK-EF04"         ## markers declared together that exclude or require each other
    dcEfAllocation = "TK-EF05"          ## an allocating construct in a [no_alloc] fn
    dcEfRecursion = "TK-EF06"           ## a [no_recursion] fn that can recurse
    dcEfIsrSend = "TK-EF07"             ## a send from an [irq_safe] fn (the mailbox takes a lock)
    dcEfMemo = "TK-EF08"                ## `fn memo` on a fn that cannot be memoized
    dcEfMemoUnbounded = "TK-EF09"       ## `fn memo` with no size: the cache grows without bound
    dcEfIsrShared = "TK-EF10"            ## state touched by both an ISR and normal code
    dcEfIsrProtected = "TK-EF11"         ## isrShared state accessed outside a critical section
    dcEfSharedState = "TK-EF12"         ## a [pure] fn touching shared state, or an [irq_safe] one waiting
    dcEfIsrPreempt = "TK-EF13"          ## two handlers at different priorities share state, unprotected
    dcPeClash = "TK-PE01"               ## `pending:` clashes with a real decl
    dcPoMalformed = "TK-PO01"           ## the errors policy block is malformed
    dcPoFinishedStub = "TK-PO02"        ## a finished (strict) library holds a stub
    dcPoFinishedImportsPartial = "TK-PO03"  ## a finished library imports a partial one
    dcPoInterruptShortcut = "TK-PO04"   ## interrupt code leaves an error unhandled or calls a stub
    dcPoStubValue = "TK-PO05"           ## warning: under `continue`, a stub's value is made up
    dcSeConstruction = "TK-SE01"        ## a sealed type built outside a transition
    dcCxComplexity = "TK-CX01"          ## a fn has too many independent paths
    dcCxLines = "TK-CX02"               ## a fn spans too many source lines
    dcSmOther = "TK-SM01"               ## a semantic rule with no code of its own

    # --- AC / IV / RG / RE: the DECLARATION side ---------------------------
    # Call sites were well checked long before declarations were: `send`,
    # task results, decision rows and transitions all validate, while the
    # things they refer TO — an actor's queue, an invariant's predicate, the
    # registry, a register's bit layout — were walked by nobody. Everything
    # here is a rule the spec already states; the codes are what makes the
    # rejection Tuck's rather than the backend's.
    dcAcQueueSize = "TK-AC01"           ## an actor's [queue: N] is not a positive count
    dcAcHandlerReturn = "TK-AC02"       ## a handler declares a return type; actors cannot reply yet
    dcAcHandlerCalled = "TK-AC03"       ## an `on` handler called like a fn; it is sent
    dcAcMemberOutside = "TK-AC04"       ## an actor's member `fn` called from outside the actor
    dcAcSendToMember = "TK-AC05"        ## a `send` naming an actor's member `fn`, not a handler
    dcAcOnFull = "TK-AC06"              ## an actor's [on_full: X] is not drop, wait or assert
    dcAcUnknownAttr = "TK-AC07"         ## an actor attribute other than queue and on_full
    dcAcSlabOwner = "TK-AC08"           ## a slab reached by an owner other than its own
    dcAcRefCrossing = "TK-AC09"         ## a slab reference crossing an actor boundary
    dcAcShutdown = "TK-AC10"            ## a `shutdown` arm, or a send of `shutdown`
    dcAcArmShape = "TK-AC11"            ## an `on select` arm longer than one line or call
    dcAcArmReturn = "TK-AC12"           ## an `on select` arm that `return`s
    dcAcUrgentPlace = "TK-AC13"         ## `[urgent]` on anything but an actor's `on` handler
    dcAcOutsideWrite = "TK-AC14"        ## an actor's field written by code outside it
    dcMeSizeCount = "TK-ME01"           ## a pool/arena size or count is not positive
    dcMeArenaInert = "TK-ME02"          ## RETIRED 2026-10-04: the arena is built
    dcMeSlabInValue = "TK-ME03"         ## a slab declared inside an object or mixin
    dcIvUnknownField = "TK-IV01"        ## an invariant names a field the type lacks
    dcIvNotBool = "TK-IV02"             ## an invariant predicate is not a bool
    dcRgUnknownEvent = "TK-RG01"        ## raise/handle names no declared event
    dcRgPayload = "TK-RG02"             ## an event payload does not match its variant
    dcRgNoHandler = "TK-RG03"           ## a declared event nothing handles
    dcRgSelfRaise = "TK-RG04"           ## a handler raises the event it handles
    dcRgDuplicate = "TK-RG05"           ## RETIRED 2026-11-22: one registry per
                                        ## program became one per module
    dcRgPerModule = "TK-RG06"           ## a module declares more than one registry
    dcRgNameClash = "TK-RG07"           ## two modules' registries share a name
    dcRgSignalPayload = "TK-RG08"       ## a `[signal]` event carries a payload
    dcRgOverflow = "TK-RG09"            ## `overflow:` off a stream, or an unknown policy
    dcRgIrqDelivery = "TK-RG10"         ## interrupt code raises an event with no delivery
    dcBdNotIrq = "TK-BD01"              ## `bind` names no `[irq]` fn
    dcBdLineTwice = "TK-BD02"           ## one interrupt line bound twice
    dcBdFnTwice = "TK-BD03"             ## one `[irq]` fn bound to two lines
    dcBdChannelUnbuilt = "TK-BD04"      ## `bind ... as Name`: ruled, not built yet
    dcBdSetting = "TK-BD05"             ## a priority or queue size out of range
    dcBdUnknownLine = "TK-BD06"         ## the board has no interrupt line by that name
    dcBfElem = "TK-BF01"                ## a buffer's element is not u8, u16 or u32
    dcBfAlign = "TK-BF02"               ## a buffer's address is not aligned to its element
    dcBfOverlap = "TK-BF03"             ## two `at` buffers overlap
    dcBfCount = "TK-BF04"               ## a buffer holds no elements
    dcKnFloat = "TK-KN01"               ## floating point in a kernel module
    dcKnAddress = "TK-KN02"             ## a physical address (`buffer`, `register at`) in a kernel module
    dcKnBind = "TK-KN03"                ## `bind` in a kernel module
    dcTgLacks = "TK-TG01"               ## a call for what the target does not have
    dcSyUndeclaredCall = "TK-SY01"      ## a call into another instance with no declared edge
    dcSyUnlistedOp = "TK-SY02"          ## a call the edge between two instances does not list
    dcSyNotServed = "TK-SY03"           ## a call to an operation the device does not serve
    dcSyUndeclaredRaise = "TK-SY04"     ## a raise the instance's device does not declare
    dcSyEventEdge = "TK-SY05"           ## an event handled in another instance with no edge
    dcSyForeignRegister = "TK-SY06"     ## a register another instance claims
    dcSyUnclaimedRegister = "TK-SY07"   ## a register no instance claims
    dcSyUnbackedEdge = "TK-SY08"        ## a declared edge no code makes
    dcSyBindMismatch = "TK-SY09"        ## a bind that disagrees with its instance's line
    dcSyUnboundLine = "TK-SY10"         ## a declared line nothing binds
    dcSyUnassigned = "TK-SY11"          ## an actor, [irq] fn or bound fn in no instance
    dcSyNever = "TK-SY12"               ## a `never` the code breaks
    dcSyBudget = "TK-SY13"              ## a chain whose upper bounds exceed its budget
    dcSySetupOutsideBoot = "TK-SY14"    ## a setup operation called by the running system
    dcSyProtocol = "TK-SY15"            ## an operation out of the device's protocol order
    dcSyLease = "TK-SY16"               ## a lent buffer touched, or a lease not returned
    dcSyPin = "TK-SY17"                 ## a pin another instance owns, or no instance owns
    dcSyUnknownName = "TK-SY18"         ## a system, instance or device that is not declared
    dcSyPendingBuilt = "TK-SY19"        ## an edge marked [pending] that the code already makes
    dcSyBareEdge = "TK-SY20"            ## an edge that names nothing it carries
    dcSyUnimplemented = "TK-SY21"       ## a served or setup operation no fn of the part implements
    dcSyOwnership = "TK-SY22"           ## a buffer's owner, lends or borrows disagree with the code
    dcSyShare = "TK-SY23"               ## a share touched outside its lock, by a part it is not shared with, ...
    dcSyShareUnused = "TK-SY24"         ## a share's sharer that never touches it
    dcSySupervise = "TK-SY25"           ## a supervisor that does not restart what it owns as declared
    dcSySystemForm = "TK-SY26"          ## enter/is/lend/take/lock naming nothing a system declares
    dcReReadOnly = "TK-RE01"            ## writing a field declared [read]
    dcReWriteOnly = "TK-RE02"           ## reading a field declared [write]
    dcReBitRange = "TK-RE03"            ## a bit index outside the register's width
    dcReOverlap = "TK-RE04"             ## two fields claim the same bit
    dcRsUnknownKind = "TK-RS01"         ## [resource: k] names no declared kind
    dcRsDuplicateKind = "TK-RS02"       ## two `resources:` blocks declare one kind
    dcRsUndeclared = "TK-RS03"          ## a caller does not declare a kind it acquires
    dcRsWrongKind = "TK-RS04"           ## `finish h, k` where h is another kind's handle
    dcRsNotRaw = "TK-RS05"              ## `acquire x, k, :c` where x is not what k holds
    dcRsBadEdge = "TK-RS06"             ## a transition endpoint names no state of the kind
    dcRsNoTerminal = "TK-RS07"          ## a kind's protocol has no single closing state
    dcRsUnreachable = "TK-RS08"         ## a state nothing can reach from the initial one
    dcRsCannotClose = "TK-RS09"         ## a state the closing one cannot be reached from
    dcRsBadStatesType = "TK-RS10"       ## `states:` names no sum type, or one with no edges
    dcRsIncoherent = "TK-RS11"          ## two knobs on one kind that cannot both mean anything
    dcRsUnfinished = "TK-RS12"          ## a handle that can reach an exit open: not finished or handed on, on some path
    dcRsFinishedTwice = "TK-RS13"       ## `finish` of a handle that can be finished already
    dcRsUsedAfterFinish = "TK-RS14"     ## a use of a handle that can be finished
    dcRsHoldsNothing = "TK-RS15"        ## acquire or finish of a kind that names no type
    dcRsBadCloser = "TK-RS16"           ## a closing fn that cannot close what the kind holds
    dcRsHandleArm = "TK-RS17"           ## a match on a handle whose arms are not `Open` and `Closed`
    dcScNoStateData = "TK-SC01"         ## a field read or written where the value can be in a state without it
    dcScStateNotTaken = "TK-SC02"       ## an argument that can be in a state the param does not take
    dcScStateNotReturned = "TK-SC03"    ## a value returned in a state the signature does not name
    dcScBadStates = "TK-SC04"           ## states written where, or of a type for which, none are kept
    dcScArmReplaced = "TK-SC05"         ## a match arm reads its variant's field after its subject may have been replaced
    dcTmCriticalNest = "TK-TM01"        ## `critical:` blocks nested inside each other
    dcTmStackDepth = "TK-TM02"          ## approximate worst-case stack, reported not rejected
    dcCrDecoded = "TK-CR01"             ## a decoded crash fault, reported post-mortem
    dcLbNotExportable = "TK-LB01"       ## a callable listed in `public:` cannot cross the C boundary
    dcLbSkipped = "TK-LB02"             ## an implicitly public name left out of the C interface
    dcLbHost = "TK-LB03"                ## a host function (TuckHost) the C interface cannot carry

const UncodedNote* = """
UNCODED DIAGNOSTICS. `dcNone` exists because codes are being adopted site by
site rather than in one sweep — a diagnostic that has not been assigned one
still reports, just without a code to look up. It is not an error state, and it
is not permanent: the count only goes down.
"""

proc code*(d: DiagCode): string =
  ## The user-facing code, `TK-TY41`. Empty for dcNone, so a message with no
  ## code assigned yet reads exactly as it did before.
  if d == dcNone: "" else: $d

proc categoryName*(d: DiagCode): string =
  ## The human word for a code's category — the same word the messages have
  ## always led with, so a coded diagnostic reads as before plus its code.
  if d == dcNone: return ""
  case ($d)[3 .. 4]
  of "LX": "Lexical"
  of "PA": "Parse"
  of "TY": "Type"
  of "CO": "Conformance"
  of "DE": "Decision"
  of "ST": "Structure"
  of "TR": "Transition"
  of "CN": "Const"
  of "EF": "Effect"
  of "PE": "Pending"
  of "PO": "Policy"
  of "SE": "Sealed"
  of "CX": "Complexity"
  of "RS": "Resource"
  of "AC": "Actor"
  of "ME": "Memory"
  of "IV": "Invariant"
  of "RG": "Registry"
  of "BD": "Bind"
  of "BF": "Buffer"
  of "KN": "Kernel"
  of "TG": "Target"
  of "SY": "System"
  of "SC": "State"
  of "RE": "Register"
  of "TM": "Timing"
  of "CR": "Crash"
  of "LB": "Library"
  else: "Semantic"   # SM, and a category added without a word here

const WarningCodes* = {dcTyMemberShadowsFn, dcMeArenaInert,  # ME02 retired
                       dcTmCriticalNest, dcTmStackDepth,     # reports, never gates
                       dcCrDecoded, dcLbSkipped, dcPoStubValue}
  ## Codes that REPORT without stopping the build. Kept beside the registry
  ## rather than inferred from the category letters, because severity is a
  ## property of the individual diagnostic and not of its category — TY holds
  ## both. `tuck explain` reads this so it cannot label a warning "Error".

proc severityOf*(d: DiagCode): string =
  ## "Warning" for a code in `WarningCodes`, else "Error" — the word
  ## `tuck explain` and `withSeverity` print.
  if d in WarningCodes: "Warning" else: "Error"

proc withSeverity*(d: DiagCode, severity, msg: string): string =
  ## `Type Error [TK-TY05]: ...` / `Type Warning [TK-TY27]: ...`
  ##
  ## The category word stays: it is what a reader understands without a lookup,
  ## and the code is what they search for. An uncoded diagnostic passes through
  ## untouched, so a message keeps whatever prefix it already wrote itself.
  if d == dcNone: msg
  else: categoryName(d) & " " & severity & " [" & $d & "]: " & msg

proc withCode*(d: DiagCode, msg: string): string =
  ## An error message tagged with its code: `withSeverity` at "Error". The
  ## common case; warnings call `withSeverity` directly.
  withSeverity(d, "Error", msg)

type PendingWarning* = tuple[msg, path: string, line, col: int]
  ## A warning waiting to be printed: its text and source position. Collected
  ## in `warnings` rather than raised, so checking continues past it. `path`
  ## is the imported module it is about, "" for the file being compiled.

var warningPath*: string
  ## The imported module being checked, "" for the program's own: a library's
  ## warning named a line of the application's file.

var warnings*: seq[PendingWarning]
  ## Diagnostics that do NOT stop the build.
  ##
  ## Module-level for the same reason `fail` raises: a warning is reported
  ## from deep inside the checker, where threading a collector through every
  ## proc would touch far more than the warning is worth. Drained once by the
  ## driver, which is the only thing that knows the FILE the line belongs to.

proc warn*(d: DiagCode, msg: string, line, col: int) =
  ## Report without stopping. Deduplicated on the exact text and position, so
  ## a checker path reached twice does not say the same thing twice.
  let w: PendingWarning = (withSeverity(d, "Warning", msg), warningPath, line, col)
  if w notin warnings: warnings.add(w)

proc takeWarnings*(): seq[PendingWarning] =
  ## Hand over what has accumulated and reset, so a second check in the same
  ## process does not re-report the first one's findings.
  result = warnings
  warnings = @[]

proc lexExplanation(d: DiagCode): string =
  ## LX — the bytes do not form tokens.
  case d
  of dcLxTab:
    "Indentation is spaces only. A tab is rejected rather than assigned a " &
    "width, because any width would be a guess that differs between editors."
  of dcLxUnterminatedStr:
    "A string literal reached the end of the line with no closing quote."
  of dcLxBadChar: "A byte that begins no token in Tuck."
  of dcLxIndent:
    "This line's indentation does not line up with any block it could be in. " &
    "Fix: match it to the block you meant — either the one above, or a level " &
    "you have already closed."
  of dcLxIndentWidth:
    "Going one level in is exactly two spaces. This line went in by a " &
    "different amount. Fix: use two spaces per level. Tuck fixes the width " &
    "because indentation is structure here — if any amount nested, two files " &
    "that look different could be the same program."
  of dcLxNumber: "A numeric literal the lexer cannot read."
  of dcLxBadEscape:
    "A backslash in a string literal begins an escape, and this is not one " &
    "Tuck defines. The whole set is \\\\, \\\", \\n, \\t, \\r and \\0. " &
    "An unknown escape is rejected rather than passed through, because " &
    "passing it through would hand the backslash to whichever backend built " &
    "the program and let the same source mean different things on each."
  else: ""

proc parseExplanation(d: DiagCode): string =
  ## PA — the tokens do not form the grammar.
  case d
  of dcPaExpectedExpr:
    "An expression was required at this position and something else was found."
  of dcPaExpectedToken: "A specific token was required at this position."
  of dcPaNotADeclaration:
    "A module's top level holds declarations only. The FIRST word decides " &
    "which declaration follows, so a word that opens none is rejected on the " &
    "spot rather than parsed as a statement — usually a misspelled keyword."
  of dcPaCallSyntax:
    "Calls are postfix in Tuck: `{payload} fnName`, not `fnName(args)`."
  of dcPaDivision:
    "`/` is not an operator. Write `/i` for integer division (truncating) or " &
    "`/f` for float division — the operator names the arithmetic, so the " &
    "result cannot depend on how the operands were inferred."
  of dcPaSatisfiesOrder:
    "A `satisfies` line comes before the object's fields, so what the object " &
    "PROMISES is visible before its data. Fix: move the `satisfies` line above " &
    "the first field."
  of dcPaStrayIndent:
    "This line is indented, but there is nothing above it to be inside of. " &
    "Usually the declaration it belongs to is missing, or its name is " &
    "misspelled so the compiler never opened a block. Fix: check the line " &
    "above — it should be a declaration ending in `:`."
  of dcPaReservedWord:
    "This word belongs to the language, so it cannot also be a name. " &
    "Reservation is total — a keyword is reserved everywhere, which is what " &
    "keeps `pending:` and `when TARGET == \"...\"` decidable no matter what " &
    "the surrounding code declares. Attribute names (`error`, `priority`, " &
    "`stack`, `io`, …) are reserved words too, and name nothing — no " &
    "parameter, local, fn, member, handler, field, variant or module — " &
    "because inside brackets an attribute word reads as an attribute: " &
    "`xs[stack]` would lose its index. Ruled 2026-09-27; fields, once the " &
    "one exception, were brought under the same rule 2026-09-28. Fix: " &
    "choose another name."
  of dcPaEmptyBlock:
    "A `:` opened a block with nothing inside it — no statement, and no " &
    "`discard`. An empty body reads as an accident (a stray blank line, a " &
    "forgotten implementation) rather than a deliberate no-op, so it is " &
    "never inferred either way. Fix: write `discard` if doing nothing here " &
    "is intentional, or add the statement that was meant to go here."
  of dcPaCallInPayload:
    "A payload field holds a VALUE — a literal, a name, a field read, an " &
    "expression over those. A call nested inside one goes to a `let` first, " &
    "so it has a name and a place: `let b = {value: v} u8` and then " &
    "`{items: xs, value: b} push`. A nested record LITERAL is still fine " &
    "(`{point: {x: 1, y: 2}} Thing`) — what is refused is a `{...}` applied " &
    "to a callee. Besides reading better, this makes a whole class of " &
    "performance bug unwriteable: `xs = {items: xs, ...} push` appends IN " &
    "PLACE, but the same call nested inside a construction does not, and " &
    "alloc.string shipped quadratic for exactly that reason."
  of dcPaIfInPayload:
    "A payload field holds a VALUE — a literal, a name, a field read, an " &
    "expression over those. A choice between two values is made in a `let` " &
    "first, where it has a name: `let size = if big: 9 else: 1`, and then " &
    "`{size: size} draw`. The payload then reads as the list of what goes " &
    "in. It is the same rule as TK-PA13, which is about a call."
  of dcPaImportPlace:
    "A file opens with its imports, before every other declaration; only " &
    "comments and blank lines may stand above them. So the top of a file " &
    "says all it depends on, whoever reads it and whatever it is built for. " &
    "An `import` further down, or inside a `when`, a `mixin`, a type or a " &
    "fn, is refused (ruled 2026-12-27). Fix: move it to the top. One line " &
    "may name several modules: `import console seq str`."
  of dcPaTakeApart:
    "`let {a: x, b: y} = p` binds fields of `p` to new names: `x` is `p.a`, " &
    "`y` is `p.b`. It names at least one field, each field once and each new " &
    "name once; a field left out is simply not bound. Fix: list each field " &
    "you want once, `let {a: x} = p`, or read it by name, `p.a`."
  of dcPaGuardedBuf:
    "A C fn in an `extern [c, header: ...]` block may take bytes as a guarded " &
    "`Buf`: `src: Buf [reads, size: srcSize]` is read, " &
    "`dst: Buf [writes, size: dstCapacity]` is written, and the fn says how " &
    "its bytes come back, `[gives: dst, length: result]`. Each `size:` names " &
    "an integer parameter of the same fn, used by that `Buf` alone; one `Buf` " &
    "at most is written; `length:` is `result` (C returns the length) or the " &
    "written `Buf`'s size parameter (C writes it back through its address). " &
    "Tuck fills in the sizes: a caller passes the bytes to read and the room " &
    "to write, `{dst: 4096, src: data}`, and gets `{result: .., dst: bytes}`. " &
    "Fix: make the declaration say each of these once."
  of dcPaChainAfterPayloadCall:
    "`{payload} fnName` is a complete statement's worth of value on its " &
    "own — a call or a construction, nothing more may follow the same " &
    "closing brace. Bind it to a `let` first, then chain from the name: " &
    "`let r = {x: v} f` and then `r..step {..}`, not `{x: v} f..step {..}`."
  of dcTyChainAfterPayloadCall:
    "`{payload} fnName.field` reads as `{payload} c.op` (a call THROUGH a " &
    "fnsig-typed slot) unless `fnName` cannot possibly hold one — a plain " &
    "top-level `fn` has no fields at all, so the only other reading left " &
    "is a call chained onto ITS result: `{payload} fnName` first, `.field` " &
    "second. Bind it to a `let` first, then chain from the name: " &
    "`let r = {x: v} f` and then `r.field`, not `{x: v} f.field`. Not only " &
    "style: this shape used to reach codegen as one expression and skip " &
    "verifying the call's OWN arguments against its declared params entirely."
  of dcPaHostKeyword:
    "A PARAMETER or a FIELD may not be named after a keyword of any backend " &
    "Tuck emits to. Every other user name gets a `tuck_` prefix that cannot " &
    "clash, but these two keep the name you wrote — so `fn replace({t: str, " &
    "what: str, with: str})` emitted `string tuck_replace(string t, string " &
    "what, string with)` and dmd answered \"found `with` when expecting " &
    "`)`\", and `type T:` with a field `out` emitted `out*: string`, which " &
    "nim refuses the same way. Both halves matter together: a payload field " &
    "binds to a parameter BY NAME, so a field you could declare but never " &
    "pass would be a worse hole than either one alone. " &
    "The word is refused here rather than renamed for you, so the emitted " &
    "code keeps saying what the source says. The list is MEASURED against " &
    "dmd, nim and odin rather than copied from their manuals: `body` and " &
    "`string` are not on it, because those hosts accept them. Fix: choose " &
    "another name."
  of dcTyErrNeedsList:
    "A fn whose body contains `err` must name the enums it can raise, in its " &
    "effect bracket: `[io, error: FsError | NetError]`. The list is not " &
    "decoration — it is what the compiler validates BOTH sides against. A " &
    "raise site is checked against it (`err AccesDenied` is caught as a typo " &
    "only because the list says which enum to look in), and so is the " &
    "CONSUMER's `match r.err`: an arm naming a variant that exists nowhere " &
    "used to be accepted when the producer declared no list, and emitted " &
    "`of Wibble:` straight into the host compiler. Re-raising (`err r.err`) " &
    "counts as raising — the caller still needs to know what can come out. " &
    "Fix: add `[error: <Enum>]`, listing every enum this fn can return."
  of dcTyUninspectedWrapper:
    "A `?T` or `!T` was bound to a name and then never read. Dropping one in " &
    "statement position was already an error (TK-TY04); KEEPING it and " &
    "ignoring it was not, which is the same mistake with a name attached — " &
    "and it is exactly the shape that forgets to check whether a pool handed " &
    "out a slot, on the exhaustion path nobody tests. " &
    "Reading it in ANY way discharges this: guard it (`if r.ok:`), pass it " &
    "on, return it, store it. Only ignoring it entirely is left. A `?T` " &
    "PARAMETER is exempt — that value is the caller's choice to pass, and a " &
    "callee that hands it straight through never reads it either."
  of dcTyMemberShadowsFn:
    "One name is declared both as an object's own member and as a top-level " &
    "fn. Both are reachable and they are different functions: a call through " &
    "a RECEIVER (`b.noise`) reaches the member, and a call that NAMES the fn " &
    "(`{n: 41} noise`) reaches the top-level one. That is not an error — it " &
    "is worth saying out loud, because the two read alike and picking the " &
    "wrong one compiles."
  of dcTyGenericActor:
    "An actor is a compile-time SINGLETON, so a type parameter on it has to " &
    "say which instantiation the singleton is of. It does: one singleton PER " &
    "INSTANTIATION. `Box[int]` and `Box[str]` are two actors, each with its " &
    "own mailbox, drain coroutine and registration, expanded from the one " &
    "declaration before typechecking. Write `Box[int] send put {...}` or read " &
    "`Box[int].field` and that instantiation is what gets built. This error " &
    "means the opposite: the actor is generic and NOBODY instantiated it, so " &
    "there is nothing to expand it against and its fields name a type that " &
    "does not exist. It is refused rather than dropped — dropping is what it " &
    "did before, emitting a field of undeclared type `T` so the author's own " &
    "mistake arrived as a host compiler error in code they never wrote."
  of dcTyFieldInitType:
    "An actor field's initialiser — `level: int = 80` — is the value the " &
    "actor's one instance starts with, so it has to be a value of the " &
    "field's type. It was unchecked, and before that it was thrown away: " &
    "every actor field started at its zero value whatever it said (#87)."
  of dcTyFieldInitNotActor:
    "Only an ACTOR field may have an initialiser, because only an actor has " &
    "an instance the language creates for you — the singleton, which starts " &
    "with it. A `type` or `object` value is always built by a construction " &
    "that names its fields, so an initialiser there would never be read. It " &
    "is refused rather than dropped: it used to be parsed and thrown away, " &
    "silently, on every kind of field."
  of dcTyReturnWithoutType:
    "`return` carries a value, but the fn (or task, or actor handler) declares " &
    "no return type, so nothing receives it — Nim, Odin and D each reject the " &
    "emitted code in their own words, or drop the value. Fix: declare the " &
    "type with `-> T`, or return nothing. An actor handler never replies " &
    "(spec 9.1), so there the value has to go somewhere else — a field, or a " &
    "`send`."
  of dcTyFillCount:
    "`[v; N]` is an Array of N copies of v — `txBuf: Array[256, u8] = [0; " &
    "256]` (ruled 2026-09-28). N is a size, written the way an Array's size " &
    "is: a whole-number literal or a `const` naming one, at least 1. Into a " &
    "declared `Array[M, T]`, N must be M. Fix: write the count as a literal " &
    "or a const, and make it match the Array it fills."
  of dcTyFillValue:
    "`[v; N]` copies ONE value into N slots, so two things must hold. The " &
    "value is read once, on every backend, so it is a literal or a name " &
    "(`[0; 256]`, `[blank; 16]`): bind anything else with `let` first. And " &
    "the element is a scalar — a number, a bool, a char or an enum — so " &
    "the copies share nothing: a `Seq` or `str` element would put one " &
    "buffer in every slot. Fix: a scalar value, named or literal; for other " &
    "elements write the list, or build it with a loop."
  of dcTyCastNotNumeric:
    "`x ~T` and `x ^T` convert between NUMERIC types; both the value and " &
    "the type after the sigil must be numeric (int, i8..i64, u8..u64, usize, " &
    "f32, f64, float). Strings, records and sums have their own conversions " &
    "(`parse`, construction), not a cast. Fix: cast a number, or call the " &
    "conversion that exists for this type."
  of dcTyCastDirection:
    "The sigil says which way a conversion goes. `~T` marks a conversion " &
    "that can LOSE something (narrower, or a sign crossing: `-5` into `u32` " &
    "is wider in bits and still lossy); `^T` marks one that cannot (u8 to " &
    "u16, f32 to f64). Writing the wrong one hides the thing a reader " &
    "greps for. `int` has 64 bits on a host and 32 on a board, so a " &
    "conversion that loses on either may be written `~`: `w ~int` from an " &
    "i64 builds for both. Fix: use the other sigil. A cast of a constant is exempt, " &
    "because there the compiler checks the value itself (TK-TY41)."
  of dcTyCastOutOfRange:
    "A cast of a literal or `const` is CHECKED, not trusted: the compiler " &
    "knows the value, so `70000 ~u16` is an error and `1200 ~u16` passes " &
    "silently. `~` therefore means \"I checked this\" wherever the " &
    "compiler can confirm it, and \"I accept the risk\" only where it cannot " &
    "see the value. Fix: use a type the value fits, or a smaller value."
  of dcTyTypeAsValue:
    "A type name stands for the type, not for a value of it. `let k = K` has " &
    "nothing to bind: no backend can build it, so the checker refuses it " &
    "instead of passing it on (issue #101). A value is built by a " &
    "construction that names each field: `K {}` for a type with no fields, " &
    "`K {x: 1}` otherwise."
  of dcTyArithOnRecord:
    "`+ - * /i /f` work on numbers. A record is not a number, even one with a " &
    "single field such as `{epochMs: u64}` from `nowMs`: it is a one-field record, " &
    "and no backend will treat it as the number inside. The checker refuses it " &
    "(issue #103) so that \"check OK\" means \"every backend builds\". " &
    "Fix: read the field, `b.epochMs - a.epochMs`."
  of dcTyAmbiguousVariant:
    "Two sum types in scope declare a variant of this name, and the place it " &
    "is written says nothing about which one (no parameter, field, match " &
    "subject or declared type to take it from). The checker will not pick " &
    "one for you: the emitted code would, and could pick differently on each " &
    "backend (issue #102). Fix: qualify it, `Fault.Hungup`, or give the " &
    "place a type: `let s: Fault = Hungup`."
  of dcTyAnonToNamed:
    "A record value written without a type name, kept in a variable or read " &
    "from a field, is an anonymous record. It is not a value of the named " &
    "record that has the same fields: the generated code for Nim would be " &
    "handed a different type (issue #127). A record literal written right " &
    "where the named type is wanted is fine, because the place names the " &
    "type. Fix: build the value with the type, `{x: 3} P`, or state it on " &
    "the binding (`let q: P = ...`, `const q: P = ...`)."
  of dcTyAmbiguousType:
    "Two modules this one imports each declare a type of this name, and a " &
    "bare name cannot say which is meant. Each module's type is its own: a " &
    "value of one does not have the other's fields. Ruled 2026-10-22: the " &
    "importer qualifies it. Fix: write `cli::Entry` or `map::Entry` — in a " &
    "type, a construction (`{...} cli::Entry`) or a variant (`cli::Entry.X`). " &
    "A module that declares the name itself means its own by the bare name, " &
    "and one import alone providing it is not ambiguous."
  of dcTyArithOnSeq:
    "`+ - * %` work on numbers. A `Seq` or `Array` is not a number, and " &
    "Tuck has no sequence concatenation, so `a + b` has no spelling on any " &
    "backend (A108). Fix: build the result with `push` in a loop, or use the " &
    "`seq` module's verbs."
  of dcTyNotOnOptional:
    "`not` takes a bool. A `T?` or `!T` is not one: `not maybe` reads as " &
    "\"is absent\" but is a type error on every backend (A107). Presence " &
    "is tested with `.ok`, as for a bare `let`. Fix: `not x.ok`, or bind " &
    "the result first (`let m = ...`) and guard it."
  of dcTyFoldedName:
    "Nim compares names ignoring case and `_` (a field's first character " &
    "exactly), so `my_val` and `myVal` are one name to it. Two such " &
    "spellings in one scope — top-level declarations of one kind, the names " &
    "a module's imports bring in, the fields of one record, the params of " &
    "one fn, the locals of one body — " &
    "built on Odin and D and failed on Nim (M17). A program is Tuck on " &
    "every backend or on none, so both are refused. Fix: rename one; a fn " &
    "from another module is renamed where it comes in, " &
    "`import kvmap {Map_set -> kvSet}`."
  of dcTyGeneratedName:
    "A `pool P` makes the type `PHandle`, a `slab S` and an `arena A` make " &
    "`SRef` and `ARef`, and a resource kind `udp` makes `UdpHandle`. A type " &
    "declared under one of those names where the pool (or slab, arena, kind) " &
    "is visible was silently replaced by the generated type (M23), so a " &
    "construction of it built the handle. Fix: rename the type."
  of dcTyTailNoValue:
    "A fn declared `-> int` gives an int on every path (#255). This one can " &
    "reach its end without: an `if` with no `else`, a match arm that does not " &
    "return, a loop that ends, or a last call that gives nothing, such as " &
    "`printLine`. Tuck has no default to put there. Fix: `return` a value on " &
    "the path that lacks one. A path may also end in `err`, or in " &
    "`{code: 1} sys::exit`, which never returns; a fn of your own that only " &
    "calls `exit` does not count, because its `-> void` says it returns."
  of dcTyIsTest:
    "`x is Name` asks which variant a sum value holds, so Name is a variant " &
    "of x's type; on a `T?`, `T!` or `T?!` it is `ok`, `none` or `err`. " &
    "`if s is Circle:` is a `match` with a `Circle:` arm and a `_:` arm, so " &
    "inside it the fields of `Circle` are read as in that arm. A value that is " &
    "not a sum has no variants: compare it with `==`. Which object an interface " &
    "value holds is asked by a match, `| Flac f ->`, which also names it."
  of dcTyDistinctRule:
    "A type declared over an integer has a range, and arithmetic or a " &
    "conversion can leave it. A `distinct` one says what happens then: " &
    "`[trapping]` stops the program, `[wrapping]` keeps the low bits, " &
    "`[saturating]` takes the nearest value the type has. Fix: add one, as in " &
    "`distinct Milliseconds = u32 [trapping]`, which is what a plain integer " &
    "does. Text, floats and handles need none."
  of dcTyConversionCall:
    "One number type becomes another by a postfix sigil, which says whether " &
    "the value can change: `n ~u8` can lose, `b ^int` cannot. Calling the " &
    "type (`{value: n} u8`, `n u8`) said neither, so it is kept for a value " &
    "the compiler knows and checks: `5 u8`, `{value: Limit} u8`. Fix: write " &
    "the sigil the message names. A type declared over a number is still " &
    "called, `{value: n} Milliseconds`: its attribute says what it does."
  of dcTyNotImported:
    "A module uses the types it imports, and an import is a line its author " &
    "wrote. A value can still arrive whose type comes from a module further " &
    "on: `outer` hands out a `Shape`, and the `Point` in it is declared in " &
    "`inner`. Such a value can be kept and passed on, but its fields and " &
    "members need the import, and so does writing the type's name. Fix: `import inner`, as the message says, or " &
    "a fn in `outer` that answers what you were going to look up."
  of dcTyMixedWrapped:
    "An `int?` and an `int` are different types: one of them may hold " &
    "nothing. An `if` or a `match` that gives an `int?` in one branch and an " &
    "`int` in another therefore has no one type, and the compiler does not " &
    "change either of them on its own. Fix: say which one you mean, " &
    "`let x: int? = if c: found else: 7`, or make both branches the same, " &
    "for example by testing `found.ok` first and reading `found.value`. " &
    "In the `return` of a fn that gives `int?` the type is written already, " &
    "so both may stand."
  of dcTyCannotFail:
    "`int!` is a fn's result: it says that the fn can fail, and with which " &
    "errors. A name can hold one that a fn gave, `let r: int! = {n: 4} f`, " &
    "but `let x: int! = 5` has nothing that could have failed. Fix: say " &
    "`int`. In a fn that gives `int!`, `return 5` is the good result and `return err X` the " &
    "error."
  of dcTyErrStored:
    "`err X` ends the fn with that error, as `return err X` does. So it is " &
    "not a value: `let r = err Bad.Neg` and `{r: err Bad.Neg} f` have nothing " &
    "to store or to pass on. What a fn gave can be stored, its error " &
    "included: `let r = {n: n} f`, then `r.ok` tells which it is. Fix: " &
    "`return err Bad.Neg`. As a branch it stands: " &
    "`let x = if n < 0: err Bad.Neg else: n`."
  of dcTyRecordArm:
    "An arm of a `match` names a variant, a constant or a literal. A record " &
    "has fields to test instead, and a test of several is an `if` with `and`, " &
    "or a `decision` table, which also proves that every combination is " &
    "covered. Fix: `if r.a == 1:`, or match on the one field, `match r.a:`."
  of dcTyWrapperArm:
    "A `T?`, a `T!` and a `T?!` are one sum with up to three cases: `ok`, " &
    "there is a value; `none`, there is none (not in a `T!`); `err`, it " &
    "failed (not in a `T?`). A match on one names those cases, and `ok:` " &
    "reads the value as `r.value`:\n\n" &
    "    match r:\n      ok: r.value\n      none: 0\n\n" &
    "The subject is a name or a field of one, so there is something to read " &
    "`.value` from: write `let r = {n: 1} find` first. In `err:`, " &
    "`match r.err:` asks which error it is. Ruled 2026-12-24."
  of dcTyGuardNotAlone:
    "A condition that tests `.ok` of a `T?` or `!T` is that test alone: " &
    "`if r.ok:` or `if not r.ok:` (an `elif` and a conditional `for` the " &
    "same). The guard is what lets the branch read `r.value`, and a guard " &
    "mixed into `and`/`or` reads as one while narrowing nothing: in " &
    "`if r.ok and n > 0:` the branch still cannot read `r.value`, and in " &
    "`if not a.ok or not b.ok: return` neither is known after it. Ruled " &
    "2026-10-22. Fix: nest the test, `if r.ok:` and inside it `if n > 0:`; " &
    "for `or`, one early return per guard: `if not a.ok: return 1` then " &
    "`if not b.ok: return 1`."
  of dcTyNoneNoPlace:
    "`none` is the absent value of a `T?` — no `next` yet, no result, nothing " &
    "found. It names no T itself, so it takes one from where it is written: " &
    "a `T?` field in a construction (`{data: 1, next: none} Node`), a " &
    "`-> T?` return, an assignment into a `T?` place, a `T?` parameter. " &
    "Anywhere else there is nothing to say what it is absent OF. Fix: write " &
    "it in such a place, or state the binding's type (`var x: int? = none`)."
  of dcTyActorFieldNoInit:
    "An actor is one instance the language creates for you, before any " &
    "message arrives, so each field starts with its initialiser — " &
    "`level: int = 80`. A field with none used to start at whatever the host " &
    "zero-fills (0, an empty record, an enum's first variant), and a handler " &
    "that read it before anything wrote it read that zero as data (#85). " &
    "Ruled 2026-09-28: every actor field has an initialiser, or is `T?`, " &
    "which declares that it starts absent and makes every read say what " &
    "happens then. Fix: add `= value`, or write the type as `T?`."
  of dcTyIfaceArm:
    "A `match` on an interface value asks which object it holds. Each arm is " &
    "`| Flac f ->` — an object that satisfies the interface, and the name " &
    "the arm reads it by, typed as that object — or `| _ ->`, or a catch-all " &
    "name bound to the interface value. `| Flac ->` without a name is " &
    "refused rather than read as a catch-all named `Flac`, which is what it " &
    "silently was before 2026-09-28. The match must cover every object that " &
    "satisfies the interface, or end in `| _ ->`."
  of dcTySameTypeThroughIface:
    "`fn splice[A: Self, B: Self]({self: A, other: A, next: B})` says `other` " &
    "is the SAME object type as the receiver, whichever that is; `next` may " &
    "be any satisfier. Through an interface value the receiver's type is " &
    "known only at run time, so nothing can check that `other` matches it — " &
    "and Tuck does not check it at run time (ruled 2026-09-27). Call it on a " &
    "concrete object (`flac.splice {other: flac2, ...}`), or inside a " &
    "generic fn bounded by the interface (`fn join[T: AudioSource]`), where " &
    "the type is fixed at compile time."
  of dcTyPoolAddrInvariant:
    "`Pool.addr {h}` hands a cell's bytes to an extern to fill — a DMA " &
    "controller, an ISR — and `Pool.address {h}` hands its address to a " &
    "DMA register. Memory filled that way was never built by a " &
    "construction, so nothing checked it against the element type's " &
    "invariant, and the next `read` would hand the program a value that may " &
    "break it. A pool whose element carries an invariant therefore has no " &
    "`addr` or `address`. Fix: fill a plain buffer pool (`Array[N, u8]`), " &
    "and build the checked value from it with a construction, which " &
    "validates."
  of dcTyCtorFieldType:
    "A field given in a construction does not fit the type the declaration " &
    "gives it. This was unchecked: the value rode to codegen and only the " &
    "BACKEND's compiler objected, in generated code the author never wrote."
  of dcPaFloatType:
    "There is no type `float`. A float's width is a precision and a cost: on a " &
    "microcontroller with a single-precision FPU `f32` is native and `f64` is " &
    "emulated in software, and a bare `float` that silently meant f64 hides " &
    "both. Every use is `f32` or `f64`, so the places accuracy can be lost are " &
    "the places you can search for. Fix: write `f64` (what `float` used to " &
    "mean) or `f32`. A float LITERAL with nothing to take a width from is an " &
    "f64, and one written where an f32 is expected is an f32."
  of dcPaUnnamedEnum:
    "An enum is a type of its own, so it has a name. `state: {Red, Green}` " &
    "gave a field an enum nothing else could name: no other field, parameter " &
    "or list could hold one of its values, and a list of one built on no " &
    "backend (#300). Ruled 2026-12-25. Fix: declare it, " &
    "`type Light = {Red, Green}`, and write `state: Light`. A record may " &
    "still be written in place, `{x: int, y: int}`: two records with the same " &
    "fields are the same type, and two enums are not."
  of dcPaWordOperator:
    "`mod` and `div` are word-operators in Nim, Pascal and Python; in Tuck " &
    "they are `%` and `/i`. Left alone, a bare word between two operands " &
    "parses as a POSTFIX CALL on the left one (`a mod b` becomes `mod(a)`) " &
    "and the right operand is silently dropped — the expression typechecks " &
    "and emits wrong code, which is why this is rejected outright. Fix: " &
    "`a % b` for modulo, `a /i b` for truncating integer division, `a /f b` " &
    "for float division."
  of dcPaOnOutsideActor:
    "`on` opens a HANDLER, and a handler belongs to whatever delivers to it. " &
    "`on name({payload}):` handles a message sent to an actor, and " &
    "`on select:` waits on an actor's or a task's sources, so both belong " &
    "inside that `actor` (or, for `on select:`, a `task`) body. At a " &
    "module's top level nothing delivers to them: `on put({v: int}):` used " &
    "to be accepted as an ordinary fn named `put`, which nothing ever " &
    "called. The one handler that does live at the top level is a " &
    "registry event's, and it names the registry: " &
    "`on Registry.Event({payload}):`."
  of dcPaMixedBoolOps:
    "`and`, `or` and `xor` have no precedence over one another in Tuck, so " &
    "an expression that mixes two of them must say how it groups. " &
    "`a and b or c` is refused; write `(a and b) or c` or `a and (b or c)`. " &
    "(Ruled 2026-09-27. Before the ruling the three shared one level and " &
    "grouped to the right, so `a and b or c` meant `a and (b or c)` — false " &
    "for a = false, b = true, c = true, where C, Python and Nim give true.) " &
    "One operator repeated needs no parentheses: `a and b and c`, " &
    "`a or b or c`."
  of dcPaRenameArrow:
    "Tuck has one way to write a rename: `old -> new`. It is the same in " &
    "every place a name can be renamed — a value's fields " &
    "(`ext alias(trackId -> id)`), a composed type's fields " &
    "(`A + B {x -> bx}`), an interface's members at `satisfies` and a " &
    "mixin's fns at `+`. A colon inside braces or parentheses means " &
    "\"field: value\" everywhere else (`{id: 42}`), so `alias(trackId: id)` " &
    "read like a record and meant something else; it was retired " &
    "2026-09-27. Fix: write `->` between the old name and the new one."
  of dcPaNoWhile:
    "Tuck has no `while` keyword — `while` is an ordinary, unreserved " &
    "identifier, so `while cond:` parses `while` as a bare name and then " &
    "fails on what follows. `for` covers both counted and conditional " &
    "loops: `for x in 1 .. 10:` counts, and `for <condition>:` (no `in`) " &
    "is the while-equivalent — it lowers straight to a native while loop. " &
    "Fix: `for i < 10:` instead of `while i < 10:`."
  else: ""

proc nameExplanation(d: DiagCode): string =
  ## TY — the name does not resolve, or the shape does not carry it.
  case d
  of dcTyNoField:
    "That type has no field by this name. Fix: check the spelling, and check " &
    "you are reading the value you think you are — the type is named in the " &
    "message."
  of dcTyUndeclared:
    "The name is neither a field of the value on the left nor a function in " &
    "scope. Fix: check the spelling first, then whether the module declaring " &
    "it is imported — a helper like `ms` lives in std/time and needs " &
    "`import time`."
  of dcTyComposedCollision:
    "Composition is set union (spec 4.5), so a field name contributed by two " &
    "members is a conflict. The compiler does not pick a winner: rename one " &
    "at the composition site, `type C = A + B {oldName -> newName}` (2.5)."
  of dcTyDuplicateMember:
    "A field, parameter or variant name appears twice in one declaration. " &
    "Fix: rename one of them."
  else: ""

proc pointerExplanation(d: DiagCode): string =
  ## TY — the extern boundary, where unsafe types are allowed and nowhere else.
  case d
  of dcTyPointerReturn:
    "An extern may take a pointer INTO memory but never return one, because " &
    "the lifetime of what it addresses is C's and unknowable here. Fix: have " &
    "the binding return `str` or `Seq[u8]` and copy in the implementation. An " &
    "opaque handle — a fieldless extern type — is exempt: nothing to " &
    "dereference, so nothing to outlive."
  of dcTyPointerStored:
    "A pointer is legal only at the extern boundary, never stored, so none " &
    "outlives the expression that obtained it. Fix: copy what you need out of " &
    "it — into a `str` or a `Seq[u8]` — and keep that instead."
  else: ""

proc controlFlowExplanation(d: DiagCode): string =
  ## TY — the types a control-flow construct requires of its parts.
  case d
  of dcTyCondNotBool:
    "A condition must be a `bool`. Fix: compare something — `if n > 0:` " &
    "rather than `if n:`. Tuck has no truthiness, so a number or a string is " &
    "never a yes/no on its own."
  of dcTyBranchDisagree:
    "Every branch of an `if` or `match` used as a VALUE has to produce the " &
    "same type, because the whole expression has one type. Fix: make the " &
    "branches agree, or use it as a statement and return from each branch."
  of dcTyNotExhaustive:
    "A `match` has to cover every variant. Fix: add the missing arms — they " &
    "are named in the message. Tuck has no catch-all `else` here on purpose: " &
    "when a new variant is added later, this error is what finds every place " &
    "that has to handle it."
  else: ""

proc valueFitExplanation(d: DiagCode): string =
  ## TY — a value does not fit the position it reached.
  case d
  of dcTyMismatch:
    "A value's type is not the one this position needs. Fix: convert it, or " &
    "change the declaration to the type you actually meant. Tuck does not " &
    "convert silently — a widening you did not ask for is a bug you cannot see."
  of dcTyImmutable:
    "This name was declared with `let`, so it cannot be reassigned. Fix: use " &
    "`var` if it really does change, or bind a new name for the new value."
  of dcTyParamMutation:
    "A parameter is a VALUE the caller handed you, not a variable you own, " &
    "so `..` cannot mutate it — otherwise a function that looks like it only " &
    "reads (`{acct, fee} afterFee`) could quietly change the caller's record. " &
    "Fix: copy it first and return the copy — `var s = <param>`, chain on " &
    "`s`, `return s` — which is what every mutator in the corpus already " &
    "does. An object member mutating its own `self`, or an actor mutating " &
    "its own fields, is a different thing and stays legal: that is state the " &
    "callee owns."
  of dcTyInfiniteType:
    "A type that contains itself by value has no finite size — every value " &
    "would hold another one. Tuck has no references, so a field IS its " &
    "value and the cycle is real rather than a matter of representation.\n\n" &
    "A recursive SUM does not land here. Its variants end the chain — the " &
    "ones that do not recur are the base cases — so the compiler gives each " &
    "recursive edge a handle and `| Add({left: Expr, right: Expr})` simply " &
    "works. A handle rather than a pointer, so a subtree stays a VALUE: two " &
    "parents holding the same child hold two children, and editing one " &
    "cannot reach the other.\n\n" &
    "What still lands here: a RECORD containing itself, which has no variant " &
    "to end the chain — make it a sum, or hold the recursive part as " &
    "`Seq[T]` by hand. And `Array[N, T]` anywhere in the cycle, which stores " &
    "N values INLINE and so is not a handle at all."
  of dcTyUntypedEmptyList:
    "An empty list literal carries no element type, and nothing around it " &
    "supplies one. A list takes its type from its first item, or from the " &
    "place it is going (a parameter or field declared `Seq[T]`), and `var " &
    "xs = []` has neither — the emitted code would be an untyped empty " &
    "sequence the backend cannot name. Fix: seed it with the first element " &
    "(`var xs = [firstItem]`), or pass it straight into the `Seq[T]` " &
    "position that gives it a type. There is no local type annotation to " &
    "write instead."
  of dcTyVariantPayload:
    "A `Type.Variant {payload}` construction supplies the fields that variant " &
    "DECLARES, and only those, each at its declared type. This went " &
    "unchecked for a long time — the payload of a variant construction was " &
    "never synthesized at all, so a wrong type and a misspelled name both " &
    "passed, and the emitted code then read the payload through whichever " &
    "variant happened to declare that field first. Fix: check the name and " &
    "the type against the variant's declaration."
  of dcTyNoSuchField:
    "`with` is the copy-modify-return shortcut: it copies the receiver, " &
    "replaces the fields you name, and hands back the SAME type — which is " &
    "what lets `return self with {done: true}` satisfy `-> Task`. So every " &
    "name must already be a field of that record and keep its declared " &
    "type; a grown shape would no longer be the type the receiver was. Fix: " &
    "check the spelling against the type's declaration, or use `merge`, " &
    "which is the combinator that widens a record on purpose."
  of dcTyMissingReturnValue:
    "A bare `return` in a fn that declares a value type would hand back " &
    "whatever the backend zero-inits, which is the same thing TK-TY16 " &
    "refuses for a field nobody set: a zero is not a value. It stays legal " &
    "where the type SAYS so — `void` and `!void` carry nothing, and `?T`/" &
    "`!?T` lower a bare return to `tnone`, because absence is a declared " &
    "state there. Fix: return a value, or declare the return type `?T` if " &
    "\"nothing to return\" is a real outcome for this fn."
  of dcTyDroppedValue:
    "A call in statement position produced a value nothing receives. The " &
    "result is computed and thrown away, which is almost always a mistake — " &
    "and where it is not, saying so keeps the reader from having to guess. " &
    "Fix: bind it (`let x = ...`), return it, or write `discard` after it to " &
    "say the drop is deliberate. A fn returning `void` is unaffected, and a " &
    "fallible `!T` has its own rule (TK-TY04), which is stricter."
  of dcTyUninitRead:
    "The construction did not supply this field and nothing has assigned it " &
    "since, so there is no value to read — only whatever the backend would " &
    "zero-init. Partial construction is deliberately legal (it is how the " &
    "builder pattern works: construct, fill by chain, then read), so the " &
    "error is the READ, not the omission — a field you never read is fine. " &
    "Fix: set it first (`c.field = ...` or `c ..field {...}`), or declare it " &
    "`T?` if absence is a real state the type should carry. The marker is " &
    "compile-time only; nothing about it reaches the emitted code."
  of dcTyBadIndex:
    "An index must be a single `int`. Fix: check the value's type, and pass " &
    "exactly one index — `xs[i]`, not `xs[i, j]`."
  of dcTyUnhandledResult:
    "A function that can fail returned `!T`, and the result was thrown away " &
    "— so a failure would pass unnoticed. Fix: bind it with `let` and check " &
    "`.ok`, hand it to something that handles it, or return it as it is to " &
    "pass the failure up to your own caller."
  of dcTyArgMismatch:
    "An argument does not fit the parameter it fills. Fix: the message names " &
    "both types — convert the value, or change the parameter."
  else: ""

proc typeExplanation(d: DiagCode): string =
  ## TY — grouped by what the reader was doing when it fired.
  result = nameExplanation(d)
  if result.len == 0: result = pointerExplanation(d)
  if result.len == 0: result = controlFlowExplanation(d)
  if result.len == 0: result = valueFitExplanation(d)

proc ruleExplanation(d: DiagCode): string =
  ## The remaining categories — one declared rule each.
  case d
  of dcCoNotImplemented:
    "An object declaring `satisfies I` must implement every member of I, " &
    "with matching parameter names, types and order (spec 5.2)."
  of dcCoUnknownIface: "`satisfies` names something that is not an interface."
  of dcCoNotAnObject:
    "`X satisfies I` attaches a contract to an OBJECT — the promise is " &
    "recorded on that object's declaration, and dispatch reads it from " &
    "there. A primitive has no declaration to record it on, and neither " &
    "does a plain `type` record: only `object` declares members, and a " &
    "contract with no members to check is not a contract. To give a " &
    "primitive interface-like behaviour, wrap it in an object with the " &
    "primitive as a field, or pass a `fnsig` slot instead of a contract."
  of dcCoUnknownRename:
    "`satisfies I {old -> new}` implements I's member `old` under the name " &
    "`new`; `+ Name {old -> new}` brings in Name's fn or field `old` as " &
    "`new`. The name on the left of `->` must be a member of I (or of Name). " &
    "A rename of a name that does not exist would silently do nothing, so " &
    "it is refused."
  of dcDeGap: "A decision table leaves a combination of inputs unmatched."
  of dcDeOverlap: "Two rows of a decision table match the same input."
  of dcDeBadValue: "A cell holds something that is not a value of its column."
  of dcStTopLevel:
    "A module's top level is declarations; the runnable program is `fn main`."
  of dcStDuplicateDecl: "Two declarations share one name."
  of dcStAfterLeave:
    "Nothing after a `return`, `break`, `continue` or `sys::exit` in the same " &
    "block ever runs, so a statement there is a mistake (#238, #255). Fix: " &
    "delete it, or move it above."
  of dcTrIllegal:
    "A place that holds a sum type with `transitions:` moves only along the " &
    "listed edges; staying in the same state is always allowed. This covers a " &
    "variable, a record's field and an actor's or object's own field, and " &
    "`..c {v}` and `..step` as well as `=`; replacing a record moves every " &
    "state in it. Each state the place can be in is " &
    "followed on its own, so `c = {c: c} step` is legal when `step` gives " &
    "back, for every one of them, that state or one an edge leads to. A field " &
    "at the start of a handler can be in any state, and so can the result of " &
    "another module's fn. Fix: `match` the place and make the move in the arm " &
    "of a state that allows it, or add the edge if the type should have it."
  of dcTrNotNamed:
    "`Authing -> Authed: finishAuth, resume` names the only fns that may take " &
    "that edge. They are fns of the type's own module. Everyone else calls " &
    "one of them, or a fn that passes its result on, with the very value " &
    "being moved: `c = {c: c, ok: ok} finishAuth`. No other fn may build the " &
    "state such an edge leads to or write its fields, except along an edge " &
    "into it that names nobody. Comparing with the state (`c == Conn.Authed`) " &
    "builds it too: `match` instead. `Conn.Authed [unsafe]` builds it " &
    "anywhere, for a test or for data read back."
  of dcTrNotOwn:
    "A type with `transitions:` has a story: this connection opened, then " &
    "logged in. Its story is its own, so you can't give one connection's login " &
    "to another: `a.c = b.c`, `xs[0] = xs[1]` and a new object built with `b.c` " &
    "are refused, in a helper fn too. What you store in a field, an element, a " &
    "global or a slab cell, or send in a message, comes from that same place or " &
    "is new. Looking is free: read it, `match` it, print it, pass it to a fn. So " &
    "is taking an object out, changing it and putting it back: `var s = xs[i]`, " &
    "then `xs[i] = s`. Plain data in a state (`a.c.user`) is only data. Fix: " &
    "change the one the object has (`a.c = {c: a.c} step`), or give it a new one."
  of dcTrIdentity:
    "`identity: link` says which one a thing is by its `link`: set when it is " &
    "made, and never changed after. A transition carries it over from the same " &
    "place: `a.c = {link: a.c.link, user: u} Conn.Authed`, a `let` of it, or a " &
    "fn that does so (`a.c = {c: a.c} login`). A field that first appears in a " &
    "later state is set there. A state without it (`Closed`) ends that thing, " &
    "and what follows is a new one. Of a plain record, the field is not " &
    "written; copying it, whole or `with` another identity, is free. For a " &
    "new thing use a new name. `Conn.Authed [unsafe]` is for data read back."
  of dcTrBadIdentity:
    "Each name on an `identity:` line is a field of the type: of the record, " &
    "or of at least one state, with the same type in every state that has it. " &
    "It is named once."
  of dcTrTaken:
    "`{items: xs, index: i} takeOut` takes an element out of a list and gives " &
    "it to you, leaving `none` in its place, so the list is a `Seq[T?]`. `@` " &
    "marks the thing itself on the move: `let @s = {items: self.waiting, index: " &
    "i} takeOut`, then `if s.ok:` and `self.active = {items: self.active, " &
    "value: @s.value} push`. The name without `@` only looks: read it, print it, " &
    "pass it to a fn, before and after. On each way through the code where there " &
    "is something in `s`, `@s` is written once, where it is stored, sent, " &
    "returned or given to a fn that keeps it; `discard @s` lets it go. Something " &
    "you have just made needs no `@`.\n\n" &
    "A value of a `[handover]` type (a resource handle, or a type declared " &
    "`type Conn [handover]:`) is the one of its kind, so the same holds for it, " &
    "wherever it comes from: `let @h = acquire c, conn, :hangUp`, then " &
    "`Keeper send take {h: @h.value}` or `finish @h.value, conn`. Once it is " &
    "handed over it is not yours: the name may not even look at it. A fn's " &
    "parameter of such a type is in its hand when the fn hands it over " &
    "somewhere (`@p`), and the caller then writes `@` too; otherwise the fn only " &
    "looks, and the caller writes the plain name. A task and an `on` handler " &
    "own what they are given.\n\n" &
    "What holds such values hands them over too: `for @h in @hs:` hands over " &
    "the list and each element once a round; `let {under: @u, key: k} = @t` " &
    "takes a record apart, naming each part handed over with `@`; an actor's " &
    "field of one is `?T`, and `@conn` hands it over and leaves `none`, so it " &
    "is stored again (`conn = @c`) where it is known to be empty."
  of dcTrHandoverUndeclared:
    "A value of a `[handover]` type is never copied, so a type that holds one " &
    "is not copied either. That is said where the type is declared, so a " &
    "reader sees it there: `type Pair [handover]:`. A `?T` or a `Seq[T]` of " &
    "such a `T` is handed over with no word needed."
  of dcCnNotConst: "A `const` must be compile-time data."
  of dcEfBudget:
    "A callee's effects must fit inside its caller's declared budget: a pure " &
    "fn cannot call an `[io]` one. The effects a fn declares are written in " &
    "its own bracket, so that reading a signature tells you at a glance what " &
    "the body may do; the compiler works out what is REQUIRED and tells you " &
    "what to add, naming the call that needs it. Fix: add the effect to the " &
    "bracket of the fn it names (`fn outer() -> void [io]:`), or stop calling " &
    "the effectful fn from there."
  of dcEfRestriction:
    "A RESTRICTION marker (`no_alloc`, `irq_safe`, `pure`) is a promise about " &
    "everything below the fn that declares it: if `isr` is `[irq_safe]`, every " &
    "fn it calls has to be `[irq_safe]` too, or the promise is false. This is " &
    "the opposite direction to a capability like `[io]`, which a caller must " &
    "ADMIT to: a plain fn may call a restricted one freely, and only a " &
    "restricted fn is held to the rule. The callee has to carry the marker in " &
    "its own signature — an extern with no marker is not known to be safe, and " &
    "a spawned task is not safe in an interrupt, nor allocation-free, nor pure. " &
    "Calls to `pending` stubs are ignored (an unwritten body is not a claim). " &
    "Fix: declare the marker on the callee if it is true, or stop calling it " &
    "from there."
  of dcEfCombination:
    "Some markers exclude each other, and some imply another that must be " &
    "written out. An interrupt context cannot do I/O or block, so `irq_safe` " &
    "cannot be combined with `io` or `may_block`; it also cannot take the " &
    "allocator's lock, so it must be `no_alloc` as well; a `pure` fn does no " &
    "I/O and does not block. Implications are written, not inferred, so that a " &
    "signature tells the whole truth at a glance. Fix: add or remove the " &
    "marker the message names."
  of dcEfAllocation:
    "A `[no_alloc]` fn promises it never touches the heap. Most allocation is " &
    "syntax, not a call, so the call rule alone cannot see it: a `Seq` " &
    "literal, a `str + str` concatenation. Those are errors in the body. " &
    "NOT allocation: a fixed `Array`, a stack record, `pool`/`slab`/`arena` " &
    "operations (their storage is sized at declaration) and string literals. " &
    "Fix: use an `Array[N, T]` or a pool, or drop `[no_alloc]` from the fn."
  of dcEfRecursion:
    "`[no_recursion]` promises a bounded stack. Frame sizes are not known from " &
    "source, so the compiler checks the part it can decide: nothing the fn " &
    "calls, directly or through other fns, may call back into a cycle. A " &
    "recursive fn has no static depth bound, so it cannot carry the promise. " &
    "Fix: make the recursion a loop, or use `[recursion: N]` to allow it with a runtime limit, or drop the marker."
  of dcEfIsrSend:
    "A send enqueues into the actor's mailbox, and a mailbox takes a lock. An " &
    "interrupt that preempts the thread holding that lock and then sends " &
    "would wait for a lock it can never get: a deadlock. So an `[irq_safe]` " &
    "fn may not send. Fix: have the interrupt set a flag or write a ring " &
    "buffer that a task or actor drains; a lock-free single-producer mailbox " &
    "for ISR-only senders is a possible later addition."
  of dcEfSharedState:
    "A `[pure]` fn's answer depends on its arguments alone, which is what lets " &
    "it be memoized, run at compile time or reordered. State another thread " &
    "or the hardware owns breaks that: an actor's fields and `alive` (its " &
    "thread changes them), a send or a `waitUntil`, a pool's or slab's cells, " &
    "a register, the registry's `latest`. So a `[pure]` fn touches none of " &
    "them. Separately, an `[irq_safe]` fn may not `waitUntil`: an interrupt " &
    "cannot block. Fix: pass the value in as an argument, or drop the marker."
  of dcEfIsrPreempt:
    "Two interrupt handlers touch one piece of state, at least one writes it, " &
    "and their `bind`s give them different priorities. A more urgent handler " &
    "can then preempt the less urgent one halfway through its access: a read " &
    "sees a half-updated value, or one write overwrites the other. Equal " &
    "priorities cannot preempt each other, so they are safe. Fix: put the " &
    "less urgent handler's accesses inside `critical:`, or bind both at one " &
    "priority. `tuck audit FILE --isr` lists every handler and priority."
  of dcEfMemo:
    "`fn memo` caches a fn's result by its arguments, which is only correct " &
    "when the same arguments always give the same result. So the fn must be " &
    "declared `[pure]` (checked: no I/O, no state, only pure callees), take " &
    "only integer and bool parameters, and return an integer, bool or float. " &
    "Strings, sequences and references are refused because equal-looking " &
    "values are not always equal (a handle can name different contents) and " &
    "a cached copy would have to be owned. Fix: add `[pure]`, or narrow the " &
    "signature, or drop `memo`."
  of dcEfMemoUnbounded:
    "A warning. `fn memo name(...)` has no size, so its cache holds one entry " &
    "for every distinct argument list ever seen and never shrinks. On a " &
    "long-running or embedded program that is a slow memory leak. Fix: give " &
    "it a size, `fn memo(256) name(...)`: a fixed table that forgets old " &
    "entries instead of growing. A forgotten entry only costs a recompute."
  of dcEfIsrShared:
    "A piece of hardware state (a register, pool, slab, arena, actor or " &
    "registry) is touched by a function reachable from an `[irq]` handler " &
    "AND by normal code. An interrupt can preempt the other access at any " &
    "instruction: a read can see a half-updated value and two writes can " &
    "overwrite each other. `tuck audit FILE --isr` names every site. Fix: " &
    "make one context the sole writer (an ISR signals a task that writes it), " &
    "or keep both accesses inside one critical section."
  of dcEfIsrProtected:
    "A `critical:` block disables interrupts for the duration of its body. " &
    "It must therefore contain no I/O, no blocking wait and no allocation: " &
    "any of those would leave interrupts off for an unbounded time, which " &
    "is worse than the shared access the block was written to prevent. " &
    "Fix: move the I/O or allocation out of `critical:` and leave only the " &
    "short shared-state access inside it."
  of dcEfUnused:
    "A fn declares `[io]` but nothing in its body performs I/O, suspends or " &
    "spawns, so the marker promises a suspend point there is not. Declared " &
    "effects are read as a promise of what the body MAY do; an effect it never " &
    "does makes every caller carry it for nothing, and turns the fn into an " &
    "async one. This is a warning: the build carries on. Fix: remove `[io]` " &
    "from the bracket. Ignore it only when the signature must match an " &
    "interface or callback that does declare `[io]`."
  of dcPeClash: "A `pending:` declaration clashes with a real one."
  of dcPoMalformed: "The `errors [policy: ...]` block is malformed."
  of dcPoFinishedStub:
    "A library that declares `errors [policy: strict]` is FINISHED (owner " &
    "ruling 2026-11-22), and a finished library holds no stubs: no " &
    "`pending:` entry and no `...` body. Finished means the importing " &
    "application's policy cannot change it, and a stub's behaviour (trap, " &
    "zero, log) would. An application that declares it says the same of the " &
    "whole program, its partial libraries included (ruling 2026-12-23). Fix: " &
    "implement the stub, or remove the `strict` block so the module follows " &
    "the application's policy while it is in development."
  of dcPoStubValue:
    "Under `errors [policy: continue]` a program runs on past a fn that is not " &
    "written yet (`pending:` or `...`). A `-> void` stub returns, a `!T` gives " &
    "`Error.NotImplemented` and a `?T` is absent, so the caller sees that " &
    "there is no answer. A plain value cannot say so: the caller gets a zero " &
    "or an empty one nobody computed, and whatever it computes from it is " &
    "made up too. That is the walking skeleton's bargain, and this warning " &
    "marks where it is taken. A function has no such value, so that stub " &
    "stops the program. To be free of the warning, implement the fn, or " &
    "declare it `!T` or `?T` if it can really fail."
  of dcPoFinishedImportsPartial:
    "A finished library (`errors [policy: strict]`) imports a partial one. " &
    "A partial module follows the importing application's error policy, so " &
    "under `continue` it can carry on past an error and hand the finished " &
    "library a result that depends on which application imported it. " &
    "Finished must not depend on that. Fix: finish the imported module " &
    "(handle its errors and declare `errors [policy: strict]`), or make this " &
    "library partial too."
  of dcPoInterruptShortcut:
    "Interrupt code is always strict and complete, whatever the application's " &
    "error policy (owner ruling 2026-11-22: the embedded part is rigid). A fn " &
    "reachable from an `[irq]` handler may not leave an error to the policy's " &
    "`on unhandled` handler, which would run inside the interrupt, and may not " &
    "be or call a `pending` / `...` stub, whose run-time behaviour would leave " &
    "the interrupt unserviced. Fix: handle the error at its site (bind and " &
    "check `.ok`), and implement the stub."
  of dcSeConstruction:
    "A sealed type is constructed only through its declared transitions."
  of dcCxComplexity:
    "A fn has more independent paths through it than the size budget allows " &
    "(one per if, loop and `and`/`or`, plus one). Reported " &
    "worst-first on a normal build; fails a `--release` build. Split it, or " &
    "raise the limit with `--max-complexity:N` (`:0` disables). A `match` or " &
    "`on select` costs nothing for the construct itself — dispatching over " &
    "many variants is free; only what the arms DO is counted."
  of dcCxLines:
    "A fn spans more source lines than the size budget allows, counted from " &
    "its first line to its last. Reported worst-first on a normal build; " &
    "fails a `--release` build. Split it, or raise the limit with " &
    "`--max-fn-lines:N` (`:0` disables). Match and select arm bodies, and " &
    "`decision` tables, do not count toward the total."
  of dcSmOther: "A semantic rule with no code of its own yet."
  of dcMeSizeCount:
    "A `pool`'s `count` and an `arena`'s `size` ARE the allocation — the " &
    "footprint is fixed at compile time, which is the entire point of both " &
    "(spec 7.2, 7.3). So the number must be positive: zero or negative is " &
    "not a smaller reservation, it is one that cannot hold anything. The " &
    "number is a literal or a `const`, and a const may be computed by a fn " &
    "that declares no effects (`const Cap = {users: 4} slots`, #62). Fix: " &
    "give a real count or size."
  of dcMeArenaInert:
    "Retired 2026-10-04, when the arena was built over slabs (slab proposal " &
    "§9). It warned that an `arena` block parsed and did nothing: its body " &
    "was discarded and no backend emitted it. The block form itself is now " &
    "TK-PA18; the number stays reserved, as every retired code's does."
  of dcPaArenaBlock:
    "An arena is a declaration and a lifetime, not a block of statements " &
    "(ruled 2026-09-29, slab proposal Q5): `arena Frame [size: N]` at top " &
    "level or in an actor, then `Frame.new {value: v}` — a `FrameRef[T]` " &
    "for the value's type, or `?FrameRef[T]` under a `[size: N]` budget — " &
    "and `Frame.reset`, which frees everything the arena holds at once and " &
    "makes every reference into it stale. The old form scoped the arena to " &
    "a block, so nothing allocated in it could be handed back out; as a " &
    "declaration it is used wherever the program needs it, and a reference " &
    "kept past a reset stops the program when used. Fix: move the block's " &
    "statements to where they belong, and write the arena as a declaration."
  of dcMeSlabInValue:
    "A slab is declared at a module's top level, where it belongs to main's " &
    "thread, or inside an actor, where it belongs to that actor. An object " &
    "or a mixin cannot hold one: an object is a VALUE — copied when it is " &
    "assigned — so each copy would need a slab of its own, and a reference " &
    "made through one copy would name a cell in another's. Fix: declare the " &
    "slab at top level (or in the actor that uses it), and keep references " &
    "to its cells in the object's fields."
  of dcAcSlabOwner:
    "A slab belongs to where it is declared: at top level, to main's thread " &
    "(`main`, the fns it calls, tasks); inside an actor, to that actor. " &
    "Under `--actors:thread` an actor runs on a thread of its own, and a " &
    "slab is plain shared memory with no lock — so only its owner may " &
    "touch it, through any chain of calls. The message names the chain " &
    "from the owner that reached it to the operation or field access that " &
    "touched the slab. Fix: declare the slab inside the actor that uses it, " &
    "or send that actor the VALUES it needs (`Nodes.get {r}`) rather than " &
    "letting it reach the slab itself."
  of dcAcRefCrossing:
    "A slab reference names a cell in its owner's slab. Sent to an actor — " &
    "in a handler's payload, directly or inside a record, a Seq or a `?` — " &
    "or kept in an actor's field when it points into a slab the actor does " &
    "not own, it would let a second thread touch that slab. Only values " &
    "cross an actor boundary (spec 9.1). Fix: send the cell's value " &
    "(`Nodes.get {r}`) instead of the reference; an actor that needs " &
    "references of its own declares its own slab (`slab Nodes = Node` " &
    "inside the actor), whose references its fields may hold."
  of dcAcShutdown:
    "An actor is a singleton server that lives as long as the program: it " &
    "has no shutdown, no stop and no resume. It is started with the program " &
    "and its mailbox is simply never sent to again when nothing needs it. " &
    "`shutdown` used to be a reserved arm and a reserved message; it ended " &
    "the actor, but a `return` written in it (the documented way) did " &
    "not, and nothing it promised — cleanup, a drained mailbox — was " &
    "built. Fix: remove the arm, and if the actor must cease to act, give " &
    "it a flag a message sets and have the other arms check it."
  of dcAcArmShape:
    "An `on select` arm — an actor's or a task's — is ONE line or ONE call; " &
    "the call may sit on the next line. A multi-line arm reads as a handler " &
    "body hidden in a table of what is waited on, and the table is what a " &
    "reader scans. Fix: move the work into a fn (an actor's member fn, or a " &
    "task's helper) and make the arm call it: `| done -> {}: {} finish`."
  of dcAcUrgentPlace:
    "`[urgent]` marks a MESSAGE as one that jumps the queue: an actor takes " &
    "every waiting urgent message before the next ordinary one, so a " &
    "`reset` or `cancel` is not stuck behind a backlog of sends. Only an " &
    "actor's `on` handler receives messages, so only it may carry the " &
    "marker; on a fn, a member or a task it would mean nothing. Fix: remove " &
    "it, or move the work into an `on` handler of the actor."
  of dcAcOutsideWrite:
    "An actor's fields belong to its own thread. Code outside the actor may " &
    "read them, but a write would race with the message being handled. Fix: " &
    "give the actor an `on` handler that makes the change, and send it: " &
    "`Log send rename {name: \"zz\"}`. A plain fn counts as outside even when " &
    "only the actor calls it; an actor's own member `fn` is inside."
  of dcAcArmReturn:
    "An `on select` arm is void and ends nothing: an actor has no listening " &
    "loop for it to leave and no caller to hand a value to (a message is " &
    "fire-and-forget, TK-AC02), and a task returns from the task body, not " &
    "from a row of the select. Fix: remove the `return`. A task that wants " &
    "a value out of a race sets a local in the arm and returns it after the " &
    "select: `var code = 0`, `| read fd -> {}: code = 1`, then " &
    "`return {code: code}`."
  of dcAcHandlerReturn:
    "A handler declared a return type, but an actor message is " &
    "fire-and-forget (spec 9.1) and there is no reply channel: correlation " &
    "tokens are designed and not implemented. The declared type therefore " &
    "promises something nothing can deliver — before this was rejected, the " &
    "value was assigned to a local the emitter then discarded. Fix: drop the " &
    "return type and expose the value as a public field the caller reads " &
    "(`Counter.total`), or have the caller pass its own address and send a " &
    "message back."
  of dcAcHandlerCalled:
    "An `on` handler is a MESSAGE the actor receives: it runs on the actor's " &
    "own thread, one message at a time, when the actor takes it from its " &
    "mailbox. Called like a fn, it would run on the caller's thread, against " &
    "the actor's state, at the same time as the actor's own handlers. It " &
    "checked clean and built on no backend. Fix: send it — `Counter send add " &
    "{n: 5}`. For code the actor's own handlers share, declare a `fn` in the " &
    "actor instead."
  of dcAcMemberOutside:
    "A `fn` declared in an actor is its member: it reads and writes the " &
    "actor's fields, so only the actor's own handlers, `on select` arms and " &
    "member fns may call it — they run on the actor's thread, one message at " &
    "a time. Called from anywhere else it would run on the caller's thread " &
    "against state the actor is changing. Fix: send the actor a message whose " &
    "handler calls it."
  of dcAcSendToMember:
    "A `send` names a message: an actor's `on` handler or an `on select` arm. " &
    "A `fn` in an actor is a member its own code calls, not a message it " &
    "receives. Fix: send to a handler that calls the member, or declare the " &
    "member as `on name(...)` if it is meant to be a message."
  of dcAcOnFull:
    "`[on_full: ...]` says what a send does when it finds the actor's " &
    "mailbox full, and takes one of three words: `wait` (the default) holds " &
    "the sender until the actor makes room; `drop` loses the message; " &
    "`assert` stops the program, naming the actor. A send an actor makes to " &
    "itself cannot wait — it is the one that would make room — so under " &
    "`wait` that send stops the program instead. Fix: write one of the three."
  of dcAcUnknownAttr:
    "An actor takes two attributes: `queue` (its mailbox capacity) and " &
    "`on_full` (what a send does when the mailbox is full). Any other name " &
    "is read by nothing, so a misspelled `on_full` would silently mean the " &
    "default. (`priority` is not one: message priority, if it comes, belongs " &
    "on a handler rather than the actor — ROADMAP, deferred.) Fix: check the " &
    "spelling, or remove the attribute."
  of dcAcQueueSize:
    "An actor's `[queue: N]` is the exact capacity of its mailbox ring, so N " &
    "must be a positive whole number. Zero or negative is not a smaller " &
    "mailbox, it is a broken one — the emitted ring divides by its capacity, " &
    "so the program builds and then dies on the first send. N is a literal " &
    "or a `const`, and a const may be computed by a fn that declares no " &
    "effects (`const Cap = {users: 4} slots`, #62). Fix: give a real " &
    "count, or drop the attribute to take the default."
  of dcIvUnknownField:
    "An `invariant:` predicate may only name fields of the type it is " &
    "declared in — it runs wherever a value of that type is produced, where " &
    "nothing else is in scope. Fix: check the spelling, or add the field."
  of dcIvNotBool:
    "An `invariant:` predicate has to be a yes/no about the value, so it " &
    "must be a `bool`. Fix: compare something — `value <= 100` rather than " &
    "`value + 1`. Tuck has no truthiness, so a number is never a condition."
  of dcRgUnknownEvent:
    "`raise` and `on` may only name variants the `registry` declares, so the " &
    "whole event surface stays readable from the declaration plus its " &
    "handlers. Fix: check the spelling, or add the variant to the registry."
  of dcRgPayload:
    "An event's payload has to match the fields its registry variant " &
    "declares. Fix: pass exactly those fields — the variant's declaration is " &
    "the contract every raise site is checked against."
  of dcRgNoHandler:
    "Every declared event needs at least one handler: an event nothing " &
    "listens to is a signal that silently goes nowhere, which is the failure " &
    "the one-registry design exists to prevent. Fix: add an `on " &
    "<Registry>.<Event>` handler, or remove the variant."
  of dcRgSelfRaise:
    "A handler may not raise the event it handles — that is an infinite " &
    "loop, and raising is synchronous, so it is an immediate one. Fix: raise " &
    "a different event, or do the work directly."
  of dcRgDuplicate:
    "Retired 2026-11-22. It refused a second `registry` in a program, which " &
    "stopped a library declaring the events it raises. The owner's ruling " &
    "(interrupts are events) made it one registry per MODULE (TK-RG06) with " &
    "program-unique names (TK-RG07); the whole event surface is now a report, " &
    "`tuck audit --events`. The number stays reserved."
  of dcRgPerModule:
    "A module declares at most one `registry`: a driver owns its events, and " &
    "all of them read in one place in that module. Fix: merge them into one " &
    "registry, or move one to its own module."
  of dcRgSignalPayload:
    "A `[signal]` event merges repeats into a count, so there is no single " &
    "payload to deliver. Fix: drop the payload, or make it `[stream]` (every " &
    "occurrence, queued) or `[latest]` (the most recent value)."
  of dcRgOverflow:
    "Only a `[stream]` queues, so only a stream can overflow, and its driver " &
    "says what happens then: `overflow: drop_newest` (keep what is queued) or " &
    "`overflow: drop_oldest` (keep the newest). An interrupt can never wait. " &
    "Fix: remove `overflow:` from a signal or latest event, or name one of " &
    "the two policies."
  of dcRgIrqDelivery:
    "Code reachable from an `[irq]` handler raised an event with no delivery " &
    "kind. Its handlers would run inside the interrupt, with I/O and the " &
    "error policy. Fix: mark the event `[stream]`, `[signal]` or `[latest]`, " &
    "so the handlers run after the interrupt returns."
  of dcBdNotIrq:
    "A `bind` wires an interrupt line to a fn the line runs when it fires, " &
    "so that fn must be declared `[irq]`: interrupt code is held to stricter " &
    "rules (strict errors, no allocation, delivery kinds). Fix: name the " &
    "driver's `[irq]` fn, as `module.fn` when another module declares it."
  of dcBdLineTwice:
    "An interrupt line has one vector, so it runs one fn. Fix: remove one " &
    "of the binds, or bind the other fn to a different line."
  of dcBdFnTwice:
    "One `[irq]` fn bound to two lines needs a channel per binding " &
    "(`bind USART1 -> uart.onUart as Console`), so each line's events stay " &
    "apart. That is ruled but not built yet (TK-BD04). Fix: bind it once."
  of dcBdChannelUnbuilt:
    "`bind ... as Name` (a channel per binding, owner ruling 2026-11-22) is " &
    "ruled but not built yet. Fix: drop `as Name` and handle the driver's " &
    "own registry events."
  of dcBdSetting:
    "A bind's `priority` is the NVIC priority, 0 (most urgent) to 255; the " &
    "board keeps only its top bits. Its `queue` is how many messages each " &
    "`[stream]` event the fn raises can hold, at least 1. Fix: use a value " &
    "in range."
  of dcBdUnknownLine:
    "The board has no interrupt line by that name. Its lines are listed in " &
    "`boards/<board>/interrupts.conf`, taken from the chip's SVD or " &
    "reference manual. Fix: use one of the names the error lists."
  of dcBfElem:
    "A `buffer` is memory a DMA stream reads or writes by itself, so its " &
    "elements are the units a transfer moves: u8, u16 or u32. Fix: declare " &
    "`Array[N, u8]`, `Array[N, u16]` or `Array[N, u32]`."
  of dcBfAlign:
    "A buffer at a fixed address must start on a multiple of its element " &
    "size (4 for u32): a DMA stream, and the CPU with CCR.UNALIGN_TRP set, " &
    "faults on a misaligned one. Fix: round the address."
  of dcBfOverlap:
    "Two buffers declared `at` overlapping addresses would write into each " &
    "other. Fix: move one, or let the linker place it (drop `at`)."
  of dcBfCount:
    "A buffer of no elements has nothing for a DMA stream to move. Fix: " &
    "give `Array[N, T]` an N of at least 1."
  of dcLbNotExportable:
    "A library's C interface is its root module's `public:` list. A name " &
    "listed there explicitly must be a function C can call: not generic " &
    "(C has no type parameters), not a task or an actor, with a body, and " &
    "with parameters and a result the boundary carries (integers, floats, " &
    "`bool`, `str`, `Seq[u8]`, and `!T` of those; more later, " &
    "docs/android/DESIGN.md). Fix: export a plain function that wraps it, " &
    "or take the name out of `public:`."
  of dcLbSkipped:
    "With no `public:` block every top-level name is public, so `tuck " &
    "iface` exports what it can and leaves out what cannot be a C function, " &
    "listing each under `skipped` with the reason. Fix, if the interface is " &
    "meant: write a `public:` block naming exactly what the library offers."
  of dcLbHost:
    "A body-less `extern:` function with no C binding is one the app " &
    "supplies (TuckHost, docs/android/DESIGN.md §7): a library calls it " &
    "through a table the app installs. It must be declared in the root " &
    "module (for now), be marked `[io]` (it runs the app's code, so a pure " &
    "export must not reach it: Android forbids calling Java from the " &
    "cheapest native call), and take and return only what the boundary " &
    "carries (integers, floats, `bool`, `str`, `Seq[u8]`; not `!T` yet). " &
    "Fix: the signature, or move the extern into the root module."
  of dcKnFloat:
    "A kernel does not save the FPU's state when it enters kernel code, so " &
    "a module that touches it corrupts the user program it interrupted. A " &
    "Tuck kernel module is compiled without SSE or x87 at all, and " &
    "`--target:linux-kmod` / `windows-kmd` refuses `f32`, `f64` and float " &
    "literals in the program's own modules. Fix: integers, or fixed point " &
    "(a value scaled by a power of ten or two)."
  of dcKnAddress:
    "A kernel runs in virtual memory: a physical address from a datasheet " &
    "is not an address the module can read. `buffer` and `register NAME at " &
    "ADDR` are for boards. Fix: map the device with the kernel's API " &
    "(ioremap on Linux, MmMapIoSpace on Windows) and allocate DMA memory " &
    "with it (dma_alloc_coherent, AllocateCommonBuffer), both behind an " &
    "`extern [c]` the platform glue or a C file implements."
  of dcKnBind:
    "`bind` makes a function an entry in a board's vector table. A kernel " &
    "has no table a module can write: the driver asks the kernel for its " &
    "interrupt (request_irq on Linux, IoConnectInterruptEx on Windows) and " &
    "the kernel calls the handler. Fix: request it behind an `extern [c]`."
  of dcTgLacks:
    "The program is built for a board or a kernel (`--board:NAME`, " &
    "`--freestanding`, `--target:linux-kmod`), and this call needs what only " &
    "a computer with an operating system has: a clock (`sleepMs`, `monoNs`, " &
    "a ping, a timeout), files, a network, console input or processes. Fix: " &
    "bring the board's own (`extern [impl: ...]` or `extern [c]`, such as a " &
    "timer's tick), or keep the call out of this build with `when TARGET`."
  of dcSyUndeclaredCall:
    "A function belonging to one system instance calls an operation of another, and the `system` declares no edge between the two. The system declaration says who talks to whom; this call is a connection it does not show. Fix: declare it (`a -> b: op`) if it is intended, or route the call through an instance that is allowed to make it."
  of dcSyUnlistedOp:
    "The edge between the two instances exists, but it lists the operations it allows and this one is not among them. Fix: add the operation to the edge, or call one that is listed."
  of dcSyNotServed:
    "The called operation is not one the instance's device offers (`serves`, or `setup` for boot code). A device is a part's contract: its other functions are internal. Fix: add it to the device's `serves` line, or call an operation the device serves."
  of dcSyUndeclaredRaise:
    "An instance raises an event its device does not declare in `raises`. Fix: declare the event on the device, or raise it from the instance whose device does."
  of dcSyEventEdge:
    "An event raised by one instance is handled in another, and the system declares no edge carrying that event between them. Fix: declare `from -> to: Registry.Event`."
  of dcSyForeignRegister:
    "A register is claimed by another instance (its `hw:` prefix), so touching it here is an undeclared connection to that part of the hardware. Fix: ask the owning instance through an operation it serves, or move the access into that instance."
  of dcSyUnclaimedRegister:
    "No instance claims this register with `hw:`, and it is not listed as `shared:`. Every register the running system touches belongs to some part. Fix: claim it in the owning instance's `hw:`, or list it as `shared:` if every part may touch it (a write-1-to-clear or set/reset register)."
  of dcSyUnbackedEdge:
    "The system declares an edge no code makes: it is stale, or the code is not written yet. Fix: write the code, or remove the edge."
  of dcSyBindMismatch:
    "A `bind` names a line, priority or queue that disagrees with the line its instance declares. `bind` stays hand-written and the system checks it (ruled 2026-11-29). Fix: make the two agree."
  of dcSyUnboundLine:
    "An instance declares an interrupt line that no `bind` connects. Fix: bind it, or remove it from the instance."
  of dcSyUnassigned:
    "Every actor, `[irq]` fn and bound fn belongs to some instance, so the system accounts for all the code that can run on its own. Fix: `fulfils` it: a `fulfils System.instance` line in its module, `[fulfils: instance]` on the fn, or in the actor's attributes."
  of dcSySetupOutsideBoot:
    "A setup operation (a device's `setup` line) is called by the running system. Setup configures shared hardware and is allowed only at boot. Fix: call it from boot code (an instance with `phase: boot`), or make it an ordinary served operation."
  of dcSyNever:
    "A `never` prohibition is broken by the code. `never a -> b` forbids a direct connection; `never a ~> b` forbids any path. Fix: remove the connection, or change the prohibition if the design changed."
  of dcSyBudget:
    "The upper bounds declared by the devices on a chain add up to more than its budget. The budget is a sum of upper bounds (assumed or measured), so the chain cannot be shown to fit. Fix: tighten a bound (measure it), restructure the chain, or raise the budget."
  of dcSyProtocol:
    "A device's `protocol:` says in which order its operations may be used. This call is not allowed from any state the device can be in at this point of the code. Boot starts at the protocol's `start`; a handler of the device's own event starts where that event leads. Fix: make the calls in the order the protocol allows, or correct the protocol."
  of dcSyLease:
    "A buffer lent to hardware may not be read or written until it is back. Within one part, `B.lend` gives an affine `Lease`, returned with `lease.release` on every path. Between parts, `lend B to X` passes the buffer to X and only its owner's `take B from X` gets it back, in the handler of the event X's device `borrows B until`; meanwhile no code but X's may touch it, and an address is only of a lent buffer. Fix: finish with the buffer before lending it, and take it back (or release the lease) once the transfer is done."
  of dcSyPin:
    "A GPIO pin belongs to one instance (`pins:`), and does nothing useful until its mode is set: every pin starts as an input. This access drives or reads a pin another instance owns or none owns; or drives a pin not configured as an output (boot before configuring it, or anywhere when nothing does: the write has no effect); or a pin's declared direction (`[out]`, `[in]`, `[alt]`) is not how the code configures it. Fix: claim the pin in the instance that uses it, configure it (CRL/CRH, MODER) before driving it, or correct the declaration."
  of dcSyUnknownName:
    "A `fulfils`, an instance or an edge names a system, instance or device that is not declared. Fix: correct the name, or declare it."
  of dcSyBareEdge:
    "An edge names what it carries: `garden -> rtc: acknowledgeAlarm, readClock`. A bare `garden -> rtc` would hide which operations the code uses, and with them the check that each one listed is used and each one used is listed (owner, 2026-11-30). The message gives the list inferred from the code. Fix: write the edge with that list (or the subset you mean to allow, and fix the code)."
  of dcSyUnimplemented:
    "A device serves (or sets up) an operation that no fn of any instance of it implements: the contract promises something the code does not have. Fix: implement it (a fn of that name with `fulfils` the device or an instance), or remove it from the device."
  of dcSyOwnership:
    "A buffer is owned by one part (`owns:`), lent along a declared edge (`synth -> stream: lends Ping`) to a part whose device `borrows` it, and taken back by its owner. The code and these declarations disagree: a lend with no such edge, a part that does not borrow the buffer, a buffer owned twice, or a declared lend no code makes. Fix: correct the declaration, or the code."
  of dcSyShare:
    "A share (`share target: int = 0 between speed, current`) is the one way two parts hold the same value, so it is hard to misuse: only the listed parts touch it, only inside `lock target:` (unless one entry point is its only user), a lock holds no send, raise, I/O or other part's operation, and `[writer: p]` lets only p write it. Fix: touch it inside its lock, from a part it is shared with, and keep the lock short."
  of dcSyShareUnused:
    "A share lists a part whose code never touches it: the declaration says more is shared than is. Fix: remove the part from `between`, or use the share there."
  of dcSySupervise:
    "A supervisor (an actor part whose `owns:` names parts) restarts them when they fail: it handles every `fails on` event of every part it owns, resets what its strategy restarts (the failed part, or all with `restarts: one_for_all`) by the part's `reset` operation or `restart`, and enters each reset part's `start`. Parts that lend each other buffers or hold a share restart together. Only a part's supervisor resets it or sets it up after boot, and a reset must lead every protocol state back to `start`. Fix: handle the failure, restart what is coupled, or correct the declaration."
  of dcSySystemForm:
    "`enter x: S`, `x is S`, `lend B to X`, `take B from X` and `lock s:` are about hardware a `system` declares: a part (its protocol state, which the hardware can change behind the code), a `buffer`, a `share`. They are not ordinary Tuck: with no system, or naming something the system does not declare, they would name nothing, so they are refused whatever `[strict]` says. An ordinary value changes state by reassignment and is tested with `match`. Fix: name a declared part, buffer or share, or use `match` and reassignment."
  of dcSyPendingBuilt:
    "An edge marked `[pending]` is planned: the code does not make it yet, so no TK-SY08 is reported for it. This one the code now makes, so it is built. Fix: drop `[pending]` from the edge."
  of dcRgNameClash:
    "Registry names are unique across the program, because a handler names " &
    "its registry (`on UartEvents.Rx`) and must reach exactly one. Fix: " &
    "rename one, e.g. after its driver (`UartEvents`, `SpiEvents`)."
  of dcReReadOnly:
    "This register field is declared `[read]`, so writing it is a compile " &
    "error — on real hardware the write is either ignored or has a side " &
    "effect nobody wrote down. Fix: check the datasheet; if it really is " &
    "writable, declare it `[read, write]`."
  of dcReWriteOnly:
    "This register field is declared `[write]`, so reading it is a compile " &
    "error — a write-only field reads back as something undefined. Fix: keep " &
    "the value you wrote in a variable, or declare the field `[read, write]` " &
    "if the hardware supports it."
  of dcReBitRange:
    "A register field's bits must fit inside the register's width. Fix: " &
    "check the bit numbers against the datasheet — an index past the end " &
    "silently reads or writes nothing on hardware."
  of dcReOverlap:
    "Two fields of one register claim the same bit, so writing one would " &
    "corrupt the other. Fix: check the bit ranges — this is almost always a " &
    "transcription slip from the datasheet."
  of dcRsUnknownKind:
    "`[resource: k]` must name a kind some `resources:` block declares " &
    "(spec §7.4) — the same rule an `[error: E]` follows for an error enum. " &
    "Kinds are an open set: any module may declare its own, so the fix is " &
    "either a typo in the marker or a missing `resources:` line."
  of dcRsDuplicateKind:
    "Two `resources:` blocks declare the same kind. Kinds accumulate across " &
    "the program, so the second block's knobs would silently lose to the " &
    "first's — cap, policy and sweep batch all belong to ONE table. Fix: " &
    "pick one owner for the kind, or give them distinct names."
  of dcRsWrongKind:
    "`finish <handle>, <kind>` names the kind as well as the handle, and the " &
    "two must agree (spec §7.4). The kind is redundant on purpose — the " &
    "handle's type already decides which registry is touched — so stating it " &
    "is a claim the compiler checks, not information it needs. Fix: name the " &
    "kind the handle actually came from, or finish a different handle."
  of dcRsNotRaw:
    "`acquire <object>, <kind>, :<closing fn>` puts the object into the " &
    "kind's table, which holds one type: the one its `resources:` line names " &
    "(`file = File`, spec §7.4). Fix: acquire a value of that type, or name " &
    "the kind that holds this one."
  of dcRsHoldsNothing:
    "A kind's table holds objects of one type, and this kind's line names " &
    "none. Fix: `file = File [cap: 100]` in the `resources:` block of the " &
    "module that opens them. A line without a type (`file [cap: 8]`) only sets " &
    "knobs of a kind another module declares."
  of dcRsBadCloser:
    "`acquire f, file, :closeFile`: the closing fn runs once, when the handle " &
    "is finished or at the program's end, on the object as it is then. So it " &
    "takes that object and nothing else, and gives nothing back but perhaps an " &
    "error, which goes to the program's `on unhandled`: `fn closeFile({f: " &
    "File}) -> void! [io, error: IoError]`. A kind with nothing to close names " &
    "an empty fn."
  of dcRsHandleArm:
    "A `match` on a resource handle asks one thing: is the object it names " &
    "still open? So its arms are `Open` and `Closed`, or `_` for the one not " &
    "named: `match h:` with `Open: h.name` and `Closed: \"gone\"`. `if h is " &
    "Open:` asks the same. What state the object itself is in is a matter of " &
    "its own type, matched on a field: `match h.state:`."
  of dcRsBadEdge:
    "A `transitions:` edge inside a `resources:` kind must name states that " &
    "kind declares (spec §7.4, §4.4). Fix: check the spelling, or add the " &
    "missing state."
  of dcRsNoTerminal:
    "A kind's protocol needs exactly ONE closing state — the state with no " &
    "outgoing edge, which is where `finish` leaves the handle. It is DERIVED " &
    "rather than declared, so it cannot be declared wrong; what can be wrong " &
    "is the edge set. Too many means several states look final; none means " &
    "every state can still move, so the protocol never ends."
  of dcRsUnreachable:
    "Every state of a kind's protocol must be reachable from the first one, " &
    "which is where `acquire` starts. A state nothing can reach is a state " &
    "written by mistake — the same rule a [sealed] sum type already follows."
  of dcRsCannotClose:
    "The closing state must be reachable from EVERY state: a resource you " &
    "cannot close from where you are is a leak the type system promised to " &
    "prevent. Fix: add the missing edge, usually a direct one to the closing " &
    "state for the error path."
  of dcRsIncoherent:
    "A kind's knobs constrain each other: the COMBINATION is the declaration, " &
    "not the individual words. `on_full` needs a `cap`, because an unbounded " &
    "table never fills; `sweep_batch` needs `policy: lazy`, because no other " &
    "policy runs a sweep for it to size. Checked across every site that " &
    "declares the kind, since an app adding a cap is what makes a library's " &
    "`on_full` start to mean something."
  of dcRsUnfinished:
    "A warning. A local holds a resource handle (from `acquire`, from a call " &
    "that returns one, or a parameter its fn takes over), and on some path " &
    "the fn ends with it still open: not finished, returned, stored or passed " &
    "to a fn that takes it over. So it stays open until the program exits, " &
    "where OPEN RESOURCES lists it. Every path is followed: a handle finished " &
    "on one branch only, or left open by an early return, is reported. Fix: " &
    "release it where the work with it ends, usually `defer: finish h.value, " &
    "kind` right inside the `if h.ok:` guard, so every path out of the scope " &
    "releases it."
  of dcRsFinishedTwice:
    "`finish` of a handle that can be finished already on some path here. " &
    "Closing twice is never meant, so where the compiler can see it, it is " &
    "refused; where it cannot (two copies of one handle), the second finish " &
    "does nothing. Fix: finish it once, on every path — a `defer:` right after " &
    "the `if h.ok:` guard does."
  of dcRsUsedAfterFinish:
    "A handle that can be finished on some path here is read, passed or stored. " &
    "Its object is closed, and a use the compiler cannot see stops the program. " &
    "Fix: finish it after its last use."
  of dcRsBadStatesType:
    "`states: T` points a resource kind at its protocol: T must be a sum " &
    "type carrying a `transitions:` block. The kind NAMES it rather than " &
    "restating it because the two have different owners — a `resources:` " &
    "block is the app's, deciding which tables exist and how large, while " &
    "the protocol of an OS service belongs to the library wrapping it. Fix: " &
    "declare T as a sum type with transitions, or drop `states:`."
  of dcRsUndeclared:
    "A fn calling an acquire site must declare the kind itself, exactly as " &
    "it must declare an effect it reaches (spec §3.7 — explicit, not " &
    "inferred). Fix: add `[resource: k]` to this fn's own bracket, or " &
    "finish the handle here so it does not escape."
  of dcScNoStateData:
    "No state, no data. A sum type with `transitions:` holds a field only in " &
    "the states that declare it, so the field may be read or written only " &
    "where every state the value can be in has it, with one type. A `match` " &
    "arm narrows the value; so does an assignment, and the `_` arm to what the " &
    "arms before it left. A parameter, an element, an actor's field at the " &
    "start of a handler and the result of another module's fn can be in any " &
    "state; a fn of this module is followed to the states it returns. What is known " &
    "of a field path (`self.c`, `w.c`) ends when something that can write it " &
    "runs. Fix: `match` the value and use the field in the arm that has it; " &
    "bind a call's result or an element to a name first."
  of dcScStateNotTaken:
    "A fn says in its signature which states it takes: `c: Conn.Authed`, or " &
    "`c: Conn.Connected | Conn.Authed`. Every state the argument can be in " &
    "must be one of them, in this module or another. A plain `c: Conn` takes " &
    "any. Fix: `match` the value and call the fn in the arm of a state it takes."
  of dcScStateNotReturned:
    "`-> Conn.Authed | Conn.Closed` says which states the result can be in, " &
    "and callers rely on it. Every `return`, and the body's last value, must " &
    "be in one of them. Fix: `match` before returning, name the missing state " &
    "in the signature, or write `-> Conn` for any."
  of dcScBadStates:
    "States are written on a whole param or result of a fn, a decision table " &
    "or a task, and are states of a sum type with `transitions:`. An `on` " &
    "handler, a `fnsig`, an interface or group member and a fn used as a value " &
    "(`:f`) take none: whoever calls through them cannot see the state asked " &
    "for. Fix: take the plain type and `match` it inside."
  of dcScArmReplaced:
    "An arm of `match k.sh:` may read the fields of the variant it is for, " &
    "because the match has just checked it. That holds until something may " &
    "put another value there: an assignment to `k.sh` or to `k`, a member of " &
    "`k` that writes `sh`, a call that replaces the slab cell it is in, or " &
    "another task while a call waits. A field of another actor " &
    "(`match Log.sh:`) may be replaced at any moment, by that actor's own " &
    "thread. After that the arm no longer knows the " &
    "variant. Fix: read what you need into a `let` first, or `match` the " &
    "value again. Storing the arm's own variant (`k.sh = {w: \"x\"} Sh.Box`) " &
    "keeps it known. A `T?` or `T!` is such a sum too, `ok | none | err`: " &
    "`if r.last.ok:` is its `ok` arm, and `r.last.value` is read under the " &
    "same rule. Fix: `let it = r.last` before the test and use `it`, or test " &
    "`r.last.ok` again after the call."
  of dcTmCriticalNest:
    "A `critical:` block already disables interrupts for everything inside " &
    "it, so a `critical:` inside another adds nothing and hides the real " &
    "bound: a reader counting nesting cannot tell which section actually " &
    "runs. Fix: keep one block, or split the outer one so each section is " &
    "flat. Reported by `tuck timing`, never rejected."
  of dcTmStackDepth:
    "A static estimate, not a measurement: `tuck timing` sums a rough frame " &
    "size (header, parameters, locals) along the deepest resolved call path " &
    "from each fn. Use it to spot order-of-magnitude budget problems on a " &
    "small-SRAM target — never to size a real stack. The runtime's own " &
    "high-water mark is the authoritative number."
  of dcCrDecoded:
    "A post-mortem report from `tuck decode-crash`: the fault status bits, " &
    "the nearest symbol, and (with DWARF from `--debug-lines`) the Tuck " &
    "source line are decoded into a what/why/fix note for the developer. " &
    "It never rejects a build — the program already stopped. A stacked PC is " &
    "only trustworthy when the fault is precise; IMPRECISERR is reported as " &
    "such instead of being given a fake source line."
  else: ""

proc explanationOf*(d: DiagCode): string =
  ## What the code MEANS, beyond what one message said. `tuck explain TK-TY05`
  ## reads this. A message is written for the site that raised it; this is
  ## written for the reader looking the rule up afterwards.
  if d == dcNone: return "No code assigned to this diagnostic yet."
  result = lexExplanation(d)
  if result.len == 0: result = parseExplanation(d)
  if result.len == 0: result = typeExplanation(d)
  if result.len == 0: result = ruleExplanation(d)


proc parseCode*(s: string): DiagCode =
  ## Look up a code the user typed — `tuck explain TK-TY01`. Case-insensitive,
  ## and tolerant of a missing `TK-` prefix.
  let want = (if s.toUpperAscii.startsWith("TK-"): s else: "TK-" & s).toUpperAscii
  for d in DiagCode:
    if $d == want: return d
  dcNone

proc explainCode*(code: string): string =
  ## Explain a code given as a STRING — what an error carries, and what a user
  ## pastes back. The lexer reports codes as strings (it sits below this module
  ## and cannot import the enum), so this is the lookup both sides share.
  explanationOf(parseCode(code))

const ForeignSpellings*: seq[tuple[foreign, tuck, note: string]] = @[
  # Word operators and keywords other languages have and Tuck spells
  # differently. The parser rejects these by shape before they can silently
  # mis-parse; the entries here are what makes the message say the RIGHT
  # spelling rather than just "unexpected".
  ("mod", "%", "modulo is an operator, not a word"),
  ("div", "/i", "integer division truncates; `/f` divides as float"),
  ("while", "for <condition>:", "`for` covers counted AND conditional loops"),
  ("elseif", "elif", ""),
  # Function names someone reaches for from another stdlib. These reach the
  # user through the CHECKER's undeclared-name path, which is where a wrong
  # guess actually lands.
  ("print", "printLine", "std/console; `print` exists too, without the newline"),
  ("println", "printLine", "std/console"),
  ("puts", "printLine", "std/console"),
  ("toString", "toStr", "std/str"),
  ("str", "toStr", "std/str"),
  ("format", "toStr", "std/str, plus `+` to concatenate"),
  ("length", "len", "on a Seq"),
  ("size", "len", "on a Seq"),
  ("count", "len", "on a Seq"),
  ("append", "push", "std/seq — value semantics, it RETURNS the grown seq"),
  ("add", "push", "std/seq — value semantics, it RETURNS the grown seq"),
  ("split", "splitLines", "std/str splits on newlines only, for now"),
  ("contains", "containsChar", "std/str, for a length-1 str"),
  ("indexOf", "containsChar", "std/str only answers yes/no, for now"),
  ("charCodeAt", "ord", "std/str"),
  ("chr", "charAt", "std/str — a length-1 str, there is no char type"),
  ("readFileSync", "readFile", "std/fs"),
  ("writeFileSync", "writeFile", "std/fs"),
  ("mkdir", "makeDir", "std/fs — creates parents, idempotent"),
  ("exists", "fileExists", "std/fs"),
  ("random", "rollRange", "std/random, over a Dice you thread yourself"),
  ("rand", "rollRange", "std/random"),
  ("now", "nowMs", "std/time"),
  ("sleep", "sleepMs", "std/time"),
  ("abs", "", "not in std yet — std/math has sqrt and pow only"),
  ("floor", "", "not in std yet — std/math has sqrt and pow only"),
  ("min", "", "not in std yet"),
  ("max", "", "not in std yet"),
  ("sort", "", "not in std yet — std/seq has at/setAt/push"),
  ("result", "", "no implicit result — return a value, or bind a local"),
  # Names that exist in most stdlibs and not (yet) in this one. Saying so
  # outright beats "not declared", which reads as a typo the user has to go
  # hunting for.
  ("map", "", "no iterator combinators in std yet — write a `for` loop"),
  ("filter", "", "no iterator combinators in std yet — write a `for` loop"),
  ("reduce", "", "no iterator combinators in std yet — write a `for` loop"),
  ("each", "", "iteration is `for x in xs:`"),
  ("foreach", "", "iteration is `for x in xs:`"),
  ("join", "", "not in std yet — `+` concatenates two strs"),
  ("concat", "+", "`+` concatenates two strs"),
  ("trim", "", "not in std yet — std/str has toStr/charAt/containsChar/splitLines/ord"),
  ("upper", "", "no case conversion in std yet"),
  ("lower", "", "no case conversion in std yet"),
  ("substring", "", "not in std yet — charAt reads one character"),
  ("slice", "", "not in std yet — charAt reads one character"),
  ("parseInt", "", "no string-to-number parsing in std yet"),
  ("toInt", "", "no string-to-number parsing in std yet"),
  ("printf", "", "build the str with `+` and toStr, then printLine"),
  ("sprintf", "toStr", "std/str, plus `+` to concatenate"),
  ("assert", "static_assert", "compile-time only; `invariant:` states a runtime one"),
  ("panic", "", "no runtime abort in std — an unhandled `!T` reports itself"),
  # A builtin that is real but POSTFIX, so the prefix spelling reads as an
  # undeclared name.
  ("echo", "", "`echo` is postfix: write `x echo`, not `echo x`"),
]
  ## What someone reasonably typed -> what Tuck calls it. One table, so a
  ## wrong guess gets the same answer wherever it surfaces (the parser for
  ## keywords and operators, the checker for fn names) instead of each site
  ## inventing its own hint or, worse, saying nothing.

proc spellingHint*(name: string): string =
  ## "Did you mean" text for a name Tuck doesn't have, or "" when the name
  ## isn't one anybody has been observed to reach for. Kept as a suffix the
  ## caller appends, so each diagnostic keeps its own phrasing.
  for (foreign, tuck, note) in ForeignSpellings:
    if foreign != name: continue
    if tuck.len == 0:
      return " — Tuck has no `" & name & "`" &
             (if note.len > 0: " (" & note & ")" else: "")
    return " — did you mean `" & tuck & "`?" &
           (if note.len > 0: " (" & note & ")" else: "")
  ""
