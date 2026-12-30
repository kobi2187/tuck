# Compiler audit, phases 1 and 2: findings ledger

Six parallel reviewers, one per guarantee domain, each did its own inventory (phase 1)
and then adversarial bypass probes (phase 2) with the built compiler. This ledger merges
their reports. Repro programs are in `repros.tar.gz` (extract in a scratch directory;
paths below are relative to its root, e.g. `effects/fnsig/plain/t.tuck`).

**Evidence marks.** `V` = reproduced by me with `tuck ch` after the report (the checker
accepts the program). `R` = reported by a reviewer with a built-and-run repro, not yet
re-run by me. A finding is never listed unless its reviewer ran it.

**Severity.** S1 safety or identity bypass (checker accepts something its rules forbid, or
silent wrong or unsafe behaviour). S2 checker accepts, a backend rejects, or backends
disagree. S3 valid program rejected or compiler crash. S4 diagnostics.

Raw reports contain roughly 100 findings; many share a root cause. Below they are grouped
by the root cause, which is also the order I propose to fix them in.

## Status (updated as fixes land)

Each fix is at the root of its class, pinned in `tests/suites/known_bugs.nim`
(`bugFixed`, the repro as the assertion), and guarded by an invariant where one fits.

| Fixed | Pin | Invariant |
|---|---|---|
| E7 `main` privilege | A178 | `assertMainBudgetOnce` |
| T6 open-domain match, T7 match on a wrapper, T8a sealed bare variant | A179-A181 | |
| E3a restriction subset in conformance | A123 | one rule, `ast_ops.effectFitProblem` |
| Y9/Y10 operand kinds | A124 | |
| M9 two `fnsig Op`: each is its module's own (`type_identity`) | A125 | |
| Y17 body-spelled type edges | A126 | `typeEdgeErrors` covers body types |
| M3 const scope | A127 | per-module const table |
| E1 fnsig slots carry effects | A128 | `assertCallEdges`: a slot call has a contract |
| E3c interface calls in the restriction check | A129 | |
| E5 registry raise charges its handlers | A130 | `assertCallEdges`: a raise has a contract |
| E13 `..` step calls | A131 | `callSites`; edges checked for step calls |
| E10 invariants, E15 actor field initialisers effect-free | A132, A133 | |
| E12, E14 task restrictions; task calls get edges | A134 | `assertCallEdges` covers tasks |
| E6 `[pure]` touches no shared state; `[irq_safe]` does not wait (TK-EF12) | A135 | |
| E9 pending `[io]` members | A136 | |
| O1b `[writes: p]` on externs (`setAt`) | A137 | |
| O1c self-writes through an extern; views across them | A138 | |
| O5 member calls registered on every path | A139 | `unregisteredMemberCalls` |
| C3 slab ownership through slots, dispatch, predicates | A140 | |
| E2/M4 effect tables scoped per module by the checker's own scope | A141 | `typecheck.moduleScopes` is the one scope |
| M1 two files of one module name | A142 | `claimModuleName` at load |
| M2 `type`/`object` of one name; M8 two `group`s of one name | A143, A145 | `type_identity.Nominal` |
| M19 rename onto another import's name | A144 | |
| M13 a qualified extern call keeps its `[emit:]` (Nim reads it off the callee's declaration) | A147 | |
| M16, C12 actor member/handler names: every owner kept, the actor's own inside it, the module's fn outside | A148 | |
| M5 const/const and const/fn collisions across imports are explicit | A149 | |
| M6 a name with arguments in front is a fn call: the member the payload's `self` names, else own fn, else import's; a member is not exported as a module fn | A150 | |
| M21 imported tasks: task-ness from the call edge (`taskCallee`); the scheduler boots for the program's tasks, not the entry module's | A151 | |
| `mod::name` written bare is a value (const or nullary call); `:mod::name` is the reference | A152 | the id invariant caught the first draft |
| interfaces and actors of one name in two modules are told apart (`a::Logger send log`); an object's missing member is refused, not found on a namesake | A153-A155 | |
| M14 generic clones resolve names in the library's scope (a name the caller cannot reach is refused with the fix named) | A146 | |
| M7 a group requirement met in an imported module is found there (the receiver decides among imports); a generic group's provider keeps its arguments on Odin | A156 | |
| M10 a conversion to an imported alias, distinct or wrapping type names it through its module on Odin and D | A157 | the saturating-type constructor is looked up by the declared name |
| M17/M12 two spellings Nim folds to one (`my_val`/`myVal`) in one scope, or two module names, are refused on every backend: TK-TY50 (`name_fold.nim`) | A158 | |
| M18 `states:` is a type reference: ambiguous bare name is TK-TY47, `states: b::DbState` parses and resolves | A159 | |
| M24 a type written through its module (`{key: 4} a::Entry`, `a::Shape.Dot`) when only one module declares it | A160 | the parser read `{..} a::Shape.Dot` as `({..} a::Shape).Dot` |
| M20 mixins, pools, slabs, arenas, registers of one name in two modules are each their module's (type_identity) | A161 | a registry stays one per program (TK-RG05, by spec) |
| M23 a type named like a generated one (`<Pool>Handle`, `<Slab>Ref`, `<Arena>Ref`, `<Kind>Handle`) is refused: TK-TY51 | A162 | |
| M10b a module that renames at an import loads its imports from source, so a warm `tuck ch` agrees with a cold one | cross_module | |
| T1 a name narrowed on loop entry and un-narrowed in the body is checked un-narrowed on a second pass | A163 | |
| T2/T3 a write through a slab alias, `self ..f {v}`, or a call of the actor's own member ends field guards | A164 | |
| T10 TK-TY16 holes follow a parameter passed on, copied or returned, a partial local returned, a one-path fill and an assignment | A165 | (c16 was no bug: Tuck has no string interpolation) |
| O7 the arm's subject reassigned in its arm holds the new value's variant, for every sum | A166 | |
| O4 a copy is no final read when an overlapping place is first read in a later block (SSA `readAfter`) | A166 | |
| T8b/c only the construction a tracked assignment's transition produces may build a sealed non-initial variant | A167 | `transitionSite` replaces the flag |
| a group provider borrows its parameters (a generic body reaches it by name): Nim double-freed `keyOf`'s `self.s` | A156 | |
| T4 a result handed on (`return r`, `return f(..)`, `err r.err`) carries its producer's error enums, each of which the fn must declare | A168 | stdlib-project socket and net-http client now declare `NetError` |
| T5 a copy and a `mod::fn` result keep their error enum; with no knowable enum (a `!T` parameter) a bare capitalized arm is refused, not read as a catch-all binding | A168 | |
| T16 an arm after a catch-all, a variant matched twice, a misspelled variant and a literal against a sum are refused; `Door.Open:` counts as its variant | A169 | |
| T11 a decision row's literal has its input's type, its result the table's | A169 | |
| O1a a write through an element of a parameter or `let` (`xs[0] ..v {7}`, `xs[0].v = 7`) is refused | A170 | `mutationRoot` |
| O2 a call of the actor's own member ends views of its fields | A171 | |
| O3 a `for` whose body writes the walked collection walks a copy of it | A171 | |
| O6 a task owns its parameters: the caller hands over a copy or its last use, the task drops it | A172 | |
| C1 another actor's field read into a local is a copy, never a move | A173 | C2 is A322 |
| Y12 a record literal under a stated named type is that type's construction | A174 | |
| Y12, the rest: a bare record returned (`return`, a tail, `-> P?`) or assigned (`var s: P`, a field) as a named record, and from an imported module, built nowhere; now P's construction wherever the type is stated (found re-validating #197) | A194 | |
| Y13 a plain value into a `T?` is wrapped for a generic `T` field and branch by branch in an `if`/`match` value | A174 | |
| T14 `with` on a sum type is refused (spec: it replaces fields of a declared record) | A175 | |
| Y14 an imported extern's params are recorded, so extra payload fields are ignored (spec §2.5) instead of passed | A174 | the in-place `push` recogniser reads the exploded form too |
| Y2/Y3 division by zero, minimum `/i` -1 and out of bounds stop with a message and exit 1 on all three backends, as overflow and invariant traps already did (S3.1); `%` by -1 is 0; D flushes stdout before it stops | A176 | integer `/i` and `%` go through `tuckDivI`/`tuckModI`; Odin bounds checks no longer depend on `assert` |
| Y8 a `+ - *` chain STORED into a `[saturating]` type (`let`/`var` init, assignment, `+=`, field set, construction) is computed on a saturating 64-bit intermediate and clamped once, on every backend (spec 4.1); D builds it | A177 | `lowering_saturating` marks the stores (`Resolution.satStores`); a 64-bit base keeps the spec's stated ceiling |
| Overflow and division traps name the TUCK type (`i8`, not `int8`/`byte`): the emitter passes it, since D cannot tell `int` from `i64` | A177 | |
| Y15 `usize` is `size_t` on D; Y16 `0 .. top` with a narrow `top` names the type on both ends on Nim | A177 | |
| Y4 the minimum literal of a signed type (`-128` on `i8`, `-9223372036854775808`) is the type's minimum on Nim and D; a subnormal float literal is its exact hex form on D | A177 | |
| Y7 a float literal the checker typed `f32` is `'f32` on Nim; D float arithmetic on a literal no longer folds in 80-bit `real` (`0.1 + 0.2`) | A177 | |
| Y5 a const that divides by zero, or whose narrow-integer `+ - *` overflows, is a Const Error (it built on Odin only, stopping at start) | A177 | `int`/`i64` const overflow is Y1, untouched |
| An invariant violation reports the predicate as written and the type's Tuck name, one text on all three (it was each host's emitted code) | invariants suite | |
| Merge with main's registry rulings (2026-11-22): a synchronous raise is charged its handlers' effects (E5, confirmed 2026-11-23) only for handlers its own module sees; a queued event (`[stream]`/`[signal]`/`[latest]`) carries none; registries are no longer told apart per module (names are unique, TK-RG07); my shared-state rule moved to TK-EF12 (main took EF10/EF11); my A119-A122 pins renumbered A178-A181 (main's own A119-A122 kept) | A182 | the call-edge invariant skips a queued raise |
| C6/C7 stackless: a frame call on a path that may not run (value-`if` branch, `match` arm, right of `and`/`or`) is cut inside that path, not hoisted before the test; an operand left of a pause is pinned into a temp before it (`count + {ms: 20} nap`) | A183 | `stages.conditionalToTemp`, `hoistChildren`/`pin` |
| T15 (H) the SSA mirror walks a value that is control flow (`let z = match s:`, `return if ...`) by its blocks, not as one read; Odin's value `match` over a payload sum tests the variant through generated `S_is_V` procs | A184 | `ssa_build.walkValue` |
| C15 a task awaited from an actor handler builds on Nim stackless: the stage passes its frame's `tuckSlExit` to `tuckSlRet` instead of the runtime finding it by `mixin`, which `codeReordering` cannot see | A185 | |
| C8 `return err X` in a Nim stackless frame finishes the frame once (genRaise already did); C10 a written `<Pool>Handle` maps to the runtime's PoolHandle in every backend's type mapper (`resolution.poolOfHandleType`); C17 an actor with no handlers still has its singleton and member fns on Nim | A186 | |
| c_member/b a fn reference to an actor's member (`:bump`) is refused: it built on no backend, inside the actor or out (a bound method; recorded as a missing feature) | A187 | `failIfMemberRef` |
| C9 a stackless frame local takes its STATED type (`let o: Runner = o0`); a call through an interface whose member may wait runs on a helper stack (`stages.dispatchMayWait`) | A188 | |
| C14 main's `awaitResult` polls the reactor on every step on all three runtimes, so a task awaiting a sleeping child no longer hangs under stackful | A189 | |
| C13 `[queue: N]` holds per message under Nim's `--actors:batch` (room reserved per run against waiting + reserved messages, as Odin's batch mode): `on_full: drop` and `assert` now act | actor_mode suite | |
| C7 (Nim) a task's yield goes before the statement holding the [io] call, not inline (a statement-list expression Nim hoists ahead of the whole expression); a read of shared state left of a call is pinned first (`Counter.n + f()`, which C left unordered) | stackless suite: tests/stackless/paths.tuck | `genPinnedLeft`, `turns.writeTurns` |
| I: E18/M11 an error raised in an imported module by a whole-program check (name folding, generated names, registries) names that module's file (`semantics.inModule`); Y19 TK-TY41 keeps the sign, a value `if`/`match` with a returning branch says so; TK-EF02 fires for any declared I/O marker on a body that does none; a block-bodied `if` taken as a value (statement form by R2) is refused, where it built to a wrong value on Odin and D | A190 | |
| M14 (end state) a clone of a library's interface-bounded generic calls the library's private fns and its own imports' fns, as written in the library's scope (`resolution.cloneReach`: named for the clone only, emitted exported, Nim imports the module `import nil`); the caller's own code still cannot name them. A requirement call in payload form inside a bounded generic is typed from the contract (A191) | A146, A191 | |
| GitHub #239 a call's result is not a place to assign to: refused, as no backend could build it | A290 | |
| GitHub #249 a match pattern may be a negative literal | A291 | one rule, `ast_query.patternLit` |
| GitHub #250 a float division by a constant zero builds on Odin, as it did on Nim and D | A292 | |
| GitHub #242, #244 a backend's clone of the tree lowers the operands its calls hold, not a second copy of them | A293, A234 | `backend_prepare.relinkCalls`; `assertTreeIds` caught it |
| GitHub #262 an object into an interface field, of a record, an object or a variant: wrapped as an argument is | A294 | one question, `typecheck.entersIfaceSlot` |
| GitHub #263 a construction through a type alias builds the type it names | A295 | |
| GitHub #264 D: a match on a float switches on the arm's number | A296 | |
| GitHub #265 a member called without its argument names the argument, not `self` | A297 | |
| GitHub #221 a `waitUntil` predicate over several actors is tested again when any of them changes | A298 | `actor_watch.nim`; `stackless` runs `mixed_actors` in every actor mode |
| A `[pure]` fn that divides, or can overflow, builds on Nim | A299 | the traps in `tuck_rt.nim` print, which Nim counted as a side effect |
| GitHub #246 (Y1) `int`, `i64` and unary `-` trap on overflow on every backend | A300 | `codegen_common.overflowPlan`, `checkedNegation`; `overflow` suite |
| GitHub #272: a loop's bounds check stopped the program for an index it never computes | A301 | `bounds_guard`: the guard saturates, so an overflow answers "not proved" |
| GitHub #273: Nim read a left operand after the call on its right when the arithmetic was checked | A302 | `nim_ops.genBinary` pins the left operand before any form is printed |
| GitHub #267: a store into part of a place never freed the old value | A231, A303 | `ownership_elab.overwritePart`: any depth, a variant's field, an element's field, and `self` in a member that writes it |
| An argument read from the object a member changes could see the change | A304 | `ownership_write.separateFromSelf`: such an argument is a copy |
| Odin: a match arm read its payload from a stale copy after a member call | A305 | `odin_match.callsChangeIt`: the capture is taken by address |
| GitHub #257: a store into a variant's field | A306 | fixed earlier; now pinned |
| Nim lost the text `echo` makes, and a copy made when a value enters an interface | A307 | `tuckEcho`; `nim_expr` wraps the value's own bits |
| GitHub #274: a text, list or slab read was taken after the call on its right, and on Odin and D could be freed by it | A308 | `eval_order`: such a read is bound ahead of its statement, or copied where nothing can stand ahead |
| GitHub #276: a bare literal for an actor field, or for an object, checked but built nowhere | A309 | `checkFieldInits` uses `constructedAs`; `constructionName` knows objects |
| GitHub #275: a text built in a condition was never freed | A310 | `cond_statements` gives the condition statements of its own; `nim_control.genChosen` |
| GitHub #281: a value lent from a slab's cell was read after the cell changed | A311 | `cell_changes` finds which field of which slab each fn may change, by a call or while it waits; `eval_order.keepLent` and `walkCopies` take the value first |
| GitHub #277 (slab half): what a cell's field held was never freed when replaced | A312 | `ownership_write.replacesInCell`; Nim's `set` is `tuckReplace` |
| GitHub #284: an arm read its variant's field after its subject was replaced | A313 | `arm_subject` refuses it (TK-SC05), after the checker, over the whole program |
| GitHub #287: a text or list built in an interface call's argument was never freed | A314 | `eval_order.scanDispatch`: the arguments are the call's operands, taken once for every arm |
| GitHub #285: `n += f()` was lost when `f` changes `n` | A315 | `parser_expr`: the operand is a node of its own |
| GitHub #286: a store was lost when its value moved the cell | A316 | `eval_order.valueFirst` |
| GitHub #288: an actor reached main's slab through a raised event | A317 | `slab_owner`: a raise has an edge to each handler |
| GitHub #292: `{p: r.p, r: r} f`, with `r` read later, stopped the compiler | A318 | `analysis_liveness.stampSites` counts a whole read of a name that is still live |
| GitHub #289: `xs[c.next] += 5` ran its index twice | A319 | `eval_order.indexOnce` binds an index that makes a call |
| GitHub #291: a write was lost when a contiguous slab grew under a member | A320 | `eval_order.onCopy`: the member runs on a copy, stored back after it |
| GitHub #283: code outside an actor wrote its fields | A321 | `actor_writes` refuses it (TK-AC14) |
| GitHub #282 (audit C2): a read of another actor's text, list or record raced with its handler | A322 | the actor makes the copy between two messages (`actor_reads`, `tuckAsk`) |
| GitHub #277 (audit C1's other half): an actor's field kept every value it ever held | A323 | freed on replacement; a value lent from it is copied first when a member may replace it (`cell_changes`) |
| GitHub #284, across actors: an arm read its variant's field from the actor again | A324 | refused (TK-SC05): match on a `let` |
| GitHub #295: a store into a list or array inside another one's element changed a copy, or did not build | A325 | `genIndexedStore` prints the container as a place, in all three backends |
| GitHub #299: `xs[c.next] = c.n` could read `c.n` before the index ran; a text built for the value leaked | A326 | `eval_order.indicesFirst`, `ownership_write.liftStore` |
| A match on a `T?`, `T!` or `T?!` was refused, and `none` had no place in a `T?!` | A327 | `wrapper_match` turns it into `.ok` tests while it is checked; arms `ok`, `none`, `err` (TK-TY53) |
| GitHub #290: a call replaced a field after its `.ok` was tested | A328 | an `.ok` test is the `ok` arm: `arm_subject` asks what ran since (TK-SC05); an object's field narrows now |
| A tail `if` gave no value; `err X` in a tail `match` arm built nowhere | A329 | `implicitTailValue` judges an `if` as a `match`; `injectTailReturn` returns into the arms when one raises |
| `is` worked only on parts and a registry's latest event | A330 | `variant_is`: `if x is V` becomes the two-arm match before its branches are typed (TK-TY54) |
| GitHub #301, #302: a bool match naming both was incomplete; a record pattern built nowhere | A331 | literals count as covered; a record pattern is refused (TK-TY55) |
| On a board, Nim's runtime wrote through nil when the heap was spent and ran on (Odin and D stopped) | A332 | `tuck_mem.heapAlloc` looks at what malloc gave it; `panic_heap` in metal_runtime |
| Nim 2.4+ writes one C statement per line, so DWARF named the line after the Tuck one | A333 | `c_lines`: `--debug-lines` repeats the `#line` before each statement; `panic_bounds` in metal_runtime |
| `tuck ch` took 24 s on the drone: the protocol check walked every helper again at every call | A334 | a helper's result is kept per state entered; device_programs checks it within 10 s |
| A loop with 150 branches took 40 s to check: a removed phi was looked for in every value and every block of the body | A335 | `ssa_build` keeps who takes a value and where it is held; `scaling` |
| A long fn's time grew with its square: the live set was copied at each `if`, and Nim's `deepCopy` looks each node up in a list | A336 | `analysis_liveness.Live` changes in place; `tree_clone.clone` makes a backend's copy; `scaling` |
| Every `findDecl`/`findFn` read its module from the top | A337 | an index per module, renewed when `ast.declsChanged` says so (`-d:checkIndex` compares the two); `scaling` |
| An `elif` chain of 600 or a sum of 1000 terms crashed a debug compiler, and each `elif` was printed one level further in on Nim and Odin | A338 | `deep_stack` raises the stack limit; `genIf` prints the chain flat; `scaling` |
| `--dlang` under stackless printed its jumps in an order that changed from run to run | A339 | `stages.jumps` keeps insertion order |
| GitHub #307 `--stdlib:DIR` read DIR itself where the modules are in `DIR/modules` | A340 | `selectStdlib` looks in `modules/` first |
| GitHub #309 a `break` in a match arm left only the `switch` on Odin and D, and the loop went on | A341 | `codegen_common.labelledLoop`: the loop takes a label those breaks name |
| GitHub #310 `010` did not build on D, which reads it as octal | A342 | `decimalText` drops the zeros |
| `xs[i] == a + b` never freed the text on Odin and C: an element read counted as an effect, and nothing after one is lifted | A343 | `ownership_write.pure` accepts `readsElement` |
| A message's text and containers leaked on Odin and C: a send hands its payload over (rule T), and no handler freed it | A344 | `Decl.ownsMessage`, asked by `ownership_elab.consumesWhy`; the Odin send no longer copies what the sender gave away, and frees what `on_full: drop` drops |
| the result of a task nobody awaits was never freed on Odin | A345 | `tuckSlFinish` in `tuck_sl.odin`; stackful: `unawaitedCall` in `odin_calls.nim` |
| A task's loop that pushes and waits wrote past its Seq on D: cut into stages it lost the `reserve` and kept the unchecked pushes | A346 | `stages.unfill` |
| An actor's fn called `drain` or `handle`, or `sendX` beside `on X`, was defined twice in C | A347 | the `ˑˑ` names in `c_actors.nim` |
| A kernel build took the default concurrency mode, so `TUCK_CONCURRENCY=stackful` made a module with tasks fail to build | A348 | a kernel is stackless, as a board is (`tuck.nim`) |
| An extern that only an actor's handler, a select arm or an initialiser calls was missing from `tuck iface` and `tuck mock`, so such a library did not build | A349 | `mock_surface.reach` walks every expression a declaration owns, from `everyRoot` |
| A D library never started its actors or ran its module's statements: `_init` only started D's runtime | A350 | `tuckLibBegin`, the entry point's boot, in `d_emit.nim` |
| A Nim stackful library crashed when a thread other than `_init`'s awaited a task: only that thread had a reactor | A351 | `threadLoop()` in `tuck_async.nim` |
| An awaited signal (`sys::watchSignal`) ended a program that has an actor, or whose task had read a file: the runtime's other threads did not block it (#317) | A352 | `codegen_common.awaitsSignals`; `startedDeaf`, `createDeaf`, `startDeaf`, `start_deaf` |
| A program's fn called `alive`, `pingUs` or `waitUntil` was called in place of the actors' own member (#315) | A353 | `name_prefix.actorBuiltin` |
| Under `--actors:batch` a message a task sent while main waited stayed staged on main's thread, and the program hung (#318) | A354 | `aboutToSleep` in the three runtimes; `tests/stackless/late_batch.tuck` |
| With `--debug-lines` on Nim, so on every board, a `defer` ran where it stood: a value that owns storage was freed before its next use, and a `defer:` of the program ran at once (#314) | A355 | `genStmtCode` in `nim_stmts.nim` never wraps an `exkDefer` |
| On a board D freed no value that owns storage, and a copy shared what it held: a loop that built lists ran out of heap, and changing a copied list of records changed the original | A356 | `tuckDrop`, `tuckReplace`, `tuckCopy` in `tuckrt_d_metal/tuck_rt.d`; `tests/metal/owned_values.tuck` |
| An owned copy of a string literal did not build for a board on Odin and D | A357 | `tuckStrOwned` in both metal runtimes; `examples/49-chat-door.tuck` |
| With `import seq`, `.len` was accepted on any type, and the target's compiler refused the program (#312) | A358 | `failIfNoLength` in `typecheck.nim` |
| An argument copied for a call was copied once more for every list its record holds, and the first copies leaked (#308) | A359 | `resetMoves` in `ownership_write.nim` leaves a copied read alone |
| An `if` or `match` used as a value leaked what its branches built on the way, and a local that one branch moved (#321) | A360 | `cond_statements.nim` writes it as the statement it stands for; `exkEmpty` |
| On D every message leaked a copy of its payload: the call site copied it, and the send fn again | A361 | `genDSend` in `d_actors.nim` hands it on; `dTracked` in the harness |
| On a board D gave `int` 64 bits, and cut an `i64` for a C function to 32; a number too big for the board's `int` was found by Odin's compiler or not at all (#313) | A362 | `dPrimName` in `d_ctx.nim`; `wordIs32` in `typecheck_util.nim` |
| `import str`, and joining two strings, did not build for a board on Odin and D (#320) | A363 | `tuckrt_metal/tuck_text.odin`; std/str in `tuckrt_d_metal/tuck_rt.d` |
| On a board `resources` did not build on Odin and D, and a ping or `on_finish` ended in the target compiler's error on Nim, Odin and D (#319) | A364 | `tuckrt/tuck_resources.odin` (shared), `tuckrt_d_metal/tuck_rt.d`; `onFinishProc`, `failIfBarePing` in `codegen_common.nim` |
| `let g = f().tag` never freed the rest of the call's result (#296) | A365 | `takesField`, `liftOperands` in `ownership_write.nim` |
| `s.w` in a match arm called the fn `w` instead of reading the arm's field (#304) | A366 | `payloadHere`, `asVariantPayloadField` in `typecheck.nim` |
| `none` was refused as a tail value or an arm, and did not build beside a plain value (#305) | A367 | `givesNone`, `synthArm` in `typecheck.nim`; `lowerReturns` in `lowering_optional.nim` |
| In `return f(v) + g(v)`, `f` was given `v` to free and `g` read it (#323) | A368 | `deadAfter` in `ownership_write.nim` |
| Nim lost a copy of each message, awaited result, returned unnamed record and checked record; a result awaited into a variable leaked the old one on Nim, Odin and D (#324) | A369 | `byBits`, `genValidated` in `nim_calls.nim`; `enqueue`, `tuckSlFinish`; `awaitsInto`, `copyInstead` in `ownership_write.nim` |
| Under stackful, a task that moved or wrote its own parameter did not build on Odin (#325) | A360 | `shadowWritten` in `odin_fns.nim` |
| Nim took minutes to build an actor with a large mailbox (#297) | A370 | storage declared without a value, fields assigned: `nim_actors.nim` |
| The tracked builds listed an imported actor's state as leaks (#298) | A371 | `programActors` in `codegen_common.nim`; `actorFieldReleases` in `odin_emit.nim`, `d_emit.nim` |
| A type could not be renamed at its import (#203) | A372 | `typeRenames` in `import_renames.nim`; `Names`, `refuseOldName` in `type_identity.nim` |
| A record literal in a send, a task call or a raise did not build on Nim, Odin and D (#326) | A373 | `recordArg`, `settleMessagePayload`, `raiseArgs` in `lowering.nim` |
| A send's fields (Odin, D) and a raise's (Nim, Odin, D) were passed in the order written (#327) | A374 | as A373 |
| A raise kept its payload as the registry's latest: a leak per raise on Nim, freed texts on Odin and D (#328) | A375 | `latestSet` in the three `*_registry.nim` |
| Odin wrote a recursive sum with one data-carrying variant past the end of its block: 168 bytes into 88 (#329) | A376 | `genVariantStruct`: no variant of a recursive sum is empty |
| `==` on an imported sum with data did not build on Odin (#330) | A377 | `genDeepEquality` names the package |
| `xs.len.toStr` was refused by the C backend: "does not yet support the type 'int'" (#331) | A378 | `typeAt` gives a length and an ordinal through `canon`, as every other type |
| An enum written in place, `Seq[{Red, Green}]`, checked but built on no backend (#300) | A379 | ruled 2026-12-25: an enum is its own type, so it has a name; one with none is refused (TK-PA20) and the backends' code to name it is gone |
| A task in a C library that waited for a condition kept a processor core busy (#333) | A380 | `had_progress` in `tuck_task.c`: a look that finds nothing changed is no progress |
| A task that a call into a library left behind did not go on until its thread waited again (#316, Nim, Odin, D) | A381 | `tuck_gate.c`; `tuck_lib.nim`, `tuck_lib.odin`, the end of `tuck_coro.d` |
| Memory freed on another thread than the one that asked for it was never used again (#334, Nim release, Odin, D) | A382 | the depot in `tuck_malloc.c`, `tuck_arena.odin`, `tuck_arena.d` |
| A Nim `--lib --release` exported its own `malloc` and `free`, in place of the app's | A383 | `tuck_mem.nim` leaves `tuck_malloc.c` out of a library |
| On a board an `i64` became a 32-bit `int` without a word: cut on C, the target compiler's error on Nim, Odin and D (#322) | A384 | `numericCanon`, `canLose` in `typecheck_util.nim`; `synthRange` |
| A plain value into a member's `T?` parameter (`o.put {value: 5}`) passed the check and no backend built it (#336) | A385 | `lowerMarkedValues` in `lowering_optional.nim`: the stamped call too |
| A task started by an actor's handler never ran where actors have threads, the default on Nim, Odin and D (#339) | A386 | `actorMain` in `tuck_async.nim`, `tuck_coro.odin`, `tuck_coro.d`: the actor's thread runs its tasks between messages and sleeps in its reactor while one waits |
| A write to a peer that has left ended the program, by SIGPIPE, on Nim and Odin (#341) | A387 | `send` in `tuck_rt_os.nim`, `tuck_rt.odin`: `MSG_NOSIGNAL`; `openssl_shim` ignores the signal, as OpenSSL writes itself |
| In a task, two waiting loops over one name: Nim read the later list in both, silently; Odin and D did not build. A walk over a field or a call did not either (#342) | A388 | `stages.nim`: a stage knows the loops it stands in, `elements` gives each name one field, `nameIterable` names what is walked |
| A task's call of an object's member that waits built on no backend; Odin's actor members likewise (#343) | A389 | `frames.nim` `runsOnHelper`: a member has no frame, and runs on a helper stack; `odin_actors.nim` prints no frame form |
| `let r = someTask`, with no arguments, built on no backend (#344) | A390 | `bare_calls.nim`: the bound name becomes the call it stands for, right after the check |
| D: a loop in a task that fills a list from another did not build: `(xs).length` inside `with` reads as a type (#345) | A391 | `d_ctx.nim` `genDOperand`: a name takes no brackets |
| Every `recv` leaked its whole buffer on Odin and D, and at the end of a connection on Nim; each wait leaked on Odin and D too. On Nim a plain value given as an optional was copied and the copy lost (#346) | A392 | `roomToRead` in the three runtimes; `runOnce` in `tuck_coro.odin`, `newWorker` in `tuck_coro.d`; `exkWrapOk` in `nim_expr.nim` goes in by its bits |
| A fn that waits, called in a task as a statement by its bare name (`rest`), ran on the frame's own stack and stopped the program (#347) | A393 | `bare_calls.nim`: such a name, or a field read, becomes the call it stands for |
| A D program with a thread of the runtime's (a task had read a file, an actor) crashed now and then as it ended: D's last collection stops every thread, then frees the heap while one still wakes (#350) | A394 | `rt_options` in `tuck_rt.d`: no collection at the end |
| A resource kind a library declares: the app that used it built on Nim alone, and no backend closed the library's resources at the end of the program (#351) | A395 | `resourceOrigin`, `resourcesToClose` in `resolution.nim`: whose table it is, and one list of what the entry closes |
| The report of resources left open never printed on Odin: it asked for Odin's `-debug`, which Tuck does not pass | A395 | `TUCK_RELEASE` in `tuck_rt.odin`, passed with `--release` |
| A library that wraps a C file (`lib: "x.c"`) linked on Nim and C only: Odin and D compiled the entry module's C sources (#352) | A396 | `c_sources.nim`: the program's C files, one list for every backend |
| A number that does not fit its new type became something else on each backend, or did not build (#353) | A397 | `lowering_conversions.nim`: `~T` and a call of a number type are one node that says keep, low bits, stop or clamp; four printers |
| A const was another module's on Odin, D and C, and a slab two imports away did not build on Nim (#354) | A398 | `scope.nim`: one order for every lookup of a name; the Nim entry imports what it names, in one place |
| A value from C skipped its invariant on D and C, and on Odin when imported; a C `push` was the runtime's (#355) | A399 | `foreignInvariant`, `isForeign`: asked of the call's declaration |
| An object's list from `+ Record` was shared by its copies on Odin, D and C, and freed twice (#357) | A400 | `type_layout.nim`: what a type is made of, one answer for ownership, field order, floats and C's structs |
| A type parameter named `...Handle` leaked what it stood for (#358) | A401 | `isRefType`: a reference is one because a declaration hands it out |
| An imported object lost the fields `+ Record` brings (#359) | A402 | `injectImportedTypes`: composed where the object is written |
| A task whose `[io]` calls never wait kept every sleeping task from waking (#360) | A403 | `turns.writeTurns`, `tuckSlOnStack`, `runNext`: one pause rule and a bounded turn, on every backend |
| A loop whose body changes its bound ran a different number of times per backend, and read past its list on Nim (#363) | A406 | `range_ends`: an end the body could change, or that calls something, is bound ahead of the loop, for every backend |
| On a board `exit`, `echo`, `print`, `sqrt` and `hash` ended in the host compiler's error on Nim, Odin or D (#361) | A404 | the freestanding runtimes have them; `library_reach.dropLacking` leaves out the externs a target has nothing for |
| `tuck ch --board:X` accepted a program the board cannot run, and `--actors:thread` there (#362) | A405 | `run_target`: one record of what the target has; `target_rules.checkTarget` (TK-TG01) |
| `echo` of a float, `splitLines`, `fileExists` of a folder and `runTasksUntil` with nothing left to run differed between the runtimes (#364) | A407 | one answer each; `tests/suites/runtime_contract.nim` calls every extern of `std/` on all four backends, and on a board |
| `echo` and `toStr` of a list, a record or a sum printed each host's own form, with Tuck's internal names on Odin and D, and C refused (#365) | A408 | the text is the value as Tuck writes it; `contract_text.tuck` on all four backends and a board |
| a loop that waits for another actor's number never ended in a release build on Nim, Odin and D, and under `--actors:batch` on every backend when it had just sent (#367) | A409 | such a read is marked `othersWord` once and read anew by all four; `actor_mode` |
| D's `monoNs` overflowed and began again from 0 every 18.4 s, so a loop that waited across it never ended (#368) | A410 | `convClockFreq`, as the runtime's own clock had; A410 in `known_bugs` |
| A const that is a record had its fields' type and not its name, and an imported const's stated type was not read: C, D and Odin did not build it; no place on D took a const list (#369) | A411 | `typeOfConst` in the checker, `readD` in the D backend; A411 in `known_bugs` |
| A `public:` list naming an object left its members private on Nim, Odin and D (#371) | A412 | `isExportedDecl` asks for the member's owner; A412 in `known_bugs` |
| An imported object's member that asks for a state was judged in the importer, where the state's type is unknown (#373) | A413 | only a module's own declarations are judged; A413 in `known_bugs` |
| A field could not have the name of an import's fn or of any object's member (#370, ruling 2026-12-26: only the same type's member, or a plain fn of the same module, clashes) | A414 | `fieldNamesOwnFn`; A414 in `known_bugs`, the refusals in `duplicates` |
| `p ..at {at}`: a step that sets a field was renamed as the local or fn of its name (#374) | A415 | the mangler renames a step's target only when the step calls; A415 in `known_bugs` |
| A field or member of a value whose type is not imported was said not to exist (#372; ruling 2026-12-26: the import stays the author's to write) | A416 | TK-TY58 names the module, from `typeHomes`; A416 in `known_bugs` |
| A chain's step into a `T?` field stored the plain value; it built on no backend (#377) | A417 | the step's target carries the field's type, so `lowerAssigns` wraps it as it does `p.x = v`; A417 in `known_bugs` |
| `{...} sound` beside a local of that name: the check took the fn, the emitted code the local; with a slot parameter it was the other way about (#378) | A418 | a slot in scope is asked first (`isCallableBinding`), and the mangler reads a callee the checker resolved in the fn namespace (`mangleCallee`); A418 in `known_bugs` |
| A type of a module that is not imported could be spelled; the build failed (#379, by the ruling on #372) | A419 | TK-TY58 for every written type (`failIfTypesNotImported`); A419 in `known_bugs` |
| A one-line `if`, loop or arm that is a call leaked what its arguments build (#381) | A420 | `isOneStatement`: one answer to what a branch may be without a block, for all rules that need a statement position; A420 in `known_bugs` |
| An `if` or `match` with a `T?` in one branch and a `T` in another passed the check and built nowhere (#380) | A421 | Refused in both orders, TK-TY59, unless the place states a `T?`: neither type becomes the other on its own (ruled 2026-12-27). A421 in `known_bugs` |
| An `if` as the value of a payload field | A422 | Refused, TK-PA21 (ruled 2026-12-27): bound to a `let` first, as TK-PA13 asks for a call; A422 in `known_bugs` |
| `let x = if c: err X else: n` was refused, or passed the check and built on Nim alone | A423 | `err X` leaves the fn, so the other branches give the type; `cond_statements` makes such a choice a statement (ruled 2026-12-27); A423 in `known_bugs` |
| `let x: int! = 5` passed the check and built nowhere | A424 | Refused, TK-TY60 (ruled 2026-12-27); A424 in `known_bugs` |
| A `T?` was taken where a `T!` is wanted, and a `T!` where a `T?` is, which lost the error | A425 | Refused everywhere: `mixesAbsenceAndError`, asked by `compatible` (ruled 2026-12-27); A425 in `known_bugs` |
| `let r = err X`, `r = err X` and `{r: err X} f` passed the check and built nowhere | A426 | Refused, TK-TY61: `err` leaves the fn (ruled 2026-12-27); A426 in `known_bugs` |
| An `import` inside a mixin or a matching `when` was accepted and never loaded (#383, #384) | A427 | Refused, TK-PA22: imports open the file (ruled 2026-12-27); A427 in `known_bugs` |
| Two threads that opened TLS pipes at once could get one handle, or free the table under each other: a hang or a double free | A428 | The shim's tables are locked and an entry stays where it was made: `tlspipe_shim`, and `TUCK_TABLE` for every C shim; the other shims on Nim, Odin and D are #387; A428 in `stdlib_project` |
| `xs.map {f: :g}` was refused where `{items: xs, f: :g} map` passed: the method form read its generics off the receiver alone (#399) | A429 | `bindPayloadFields` adds what the payload names, and group bounds are checked there too; A429 in `known_bugs` |
| C: `k.bump * k.n` read `k.n` before the call that changes it, under gcc or ftlc: a wrong number (#400) | A430 | `genOperands` names a call's result when a later operand reads what it may have changed (`overtaken`); A430 in `c_backend`, built by gcc, clang and tcc |
| `names.sort`, a generic fn given only its receiver, answered `Seq[T]` (#399) | A431 | The receiver settles `T` there too (`genericResult`); A431 in `known_bugs` |
| Odin: `removeFile` could not remove a dangling link and deleted an empty folder (#401) | A432 | `unlink`, as the other runtimes; A432 in `known_bugs` |
| A branch ending in `xs ..push {...}` made a statement `if` a value `if`, and it was refused (#402) | A433 | `branchGives`: a block that ends in a step gives nothing; A433 in `known_bugs` |
| `hs ..push {value: {name: "a"}}` on a `Seq[Header]` checked and built only on C (#397) | A434 | The literal becomes the type's construction where the call settles `T` (`constructInPlace`); A434 in `known_bugs` |
| A program's `type K` replaced the type parameter `K` of any generic, `map`'s included: checked, built nowhere (#403) | A435 | The mangler leaves a declaration's own generics alone (`namesWithin`); A435 in `known_bugs` |
| `hashKey` had no seed, so anyone could choose table keys that collide; D's `osSeed` was not the system's entropy (#395) | A436 | SipHash-1-3 under a seed made as each program starts, in the four runtimes (a board has none to make); `contract_values` |
| Nim: a `match` on `r.err` that gives a value did not build (#398) | A437 | Its `else` stops the program where it had nothing to give; A437 in `known_bugs` |
| TK-EF02 told a fallible fn to remove the `[io]` the checker requires (#404) | A438 | Failure is an effect: the warning leaves such a fn alone; A438 in `known_bugs` |
| `xs ..push {value: v}` copied the whole Seq each time, on every backend (#411) | A439 | A method-style call says its arguments are in the parameters' order, as a lowered payload call does, so the append rule sees it; A439 in `known_bugs` |
| A `for`'s handle was refused as finished (TK-RS14) when an earlier variable had its name | A440 | `flow_walk`'s `loopEntry`: the variable is a new one each round; `resources` suite |
| `[pure]` let a resource kind's `acquire` and `finish` through, and a field read through a slab's reference or a resource handle | A441 | `semantics.cellsTouched` asks both (TK-EF12); `resources` suite |
| A task waiting on a socket its own program closed waited for ever, on every backend | A442 | `close` marks and wakes each wait of its thread on that number, whose call answers `Closed`; `task_select` suite |
| An actor using a resource kind was refused (TK-AC08), though the table is the program's (ruled 2026-12-30); allowed, two threads using one table at once stopped or crashed Nim, Odin and D | A443 | one table per kind: its changes under a lock, chunks that never move so a read takes none; a handle sent to an actor is the actor's (by A444 since); `resources`, `resources_rt` suites |
| GitHub #415 a copy of a sent handle kept where the compiler does not follow it (a record, a list, another name) was still usable | A444 | `[handover]` types (ruled 2026-12-30): a resource handle and any type holding one is moved, never copied; bound with `@`, handed over exactly once on every path, not looked at after (TK-TR06), the holding type declared `[handover]` (TK-TR07); TK-RS12's warning for a handle is that error now. What holds them: `for @h in @hs:`, `let {under: @u} = @t` (spec 2.2's one exception), an actor's `?T` field that `@conn` leaves `none` (lowering_handover); `resources`, `resources_rt`, `known_bugs`, `roadmap` suites |
| GitHub #243 recursive fields are keyed by variant and field, so a plain field of the same name is not boxed | A235 | |
| GitHub #245 a bare payload finds its field inside a generic fn | A236 | |
| GitHub #254 a member called with no payload is the receiver's, not the caller's own member of that name | A237 | |
| GitHub #240 a list holds one type: items are held to the stated element type, else to the first item (later literals and bare records are typed by it) | A238-A243, A248 | |
| GitHub #241 a bare record literal builds a stated generic record (Y12 for `Map[K, V]`) | A244 | |
| GitHub #247 the compiler's own `iface_variants` module does not make a strict library partial | A245 | |
| GitHub #252 only an enum some fn lists in `[error: ...]` has error ids to collide | A246, A247 | the id is 32 bits since the 2026-12-22 ruling, A259 |
| GitHub #238 a statement after `return`, `break` or `continue` in its block is refused: TK-ST03 | A249-A251 | `typecheck.failIfNeverRuns` |
| GitHub #253 names Nim folds to one are refused across imports too, and the first letter folds behind a prefix; a fn is renamed at its import | A252-A254 | `name_fold.checkImportFolding` |
| A fn renamed at its import leaves its old name out of the importer's scope, on every backend; the new name works as `x.new` and as a bare nullary call | A255-A258 | `ast_query.renamedFrom` / `renamedImport` |
| GitHub #252 an error id is 32 bits (`u32`), one number on every backend, positive as a C `int`; a handler taking the code as anything else is refused; plain variants sharing a code build under a policy | A259-A261 | `ast_query.errIdCode`, `collectErrPolicy`, `genErrNameTable` |
| GitHub #255 `sys::exit` never returns: it may end a fn or task that owes a value, a guard that exits narrows, and nothing may follow it; any other void call may not end such a fn (TK-TY52), and may end a `-> !void` one | A262-A271 | `Expr.endsProgram`, `lowerTailReturns` |
| A fn that owes a value and can reach its end without one is refused (TK-TY52, ruled 2026-12-23: Tuck has no default values); it gave a silent 0 on every backend, and a `?T` read as present | A272-A277 | `failIfEndGivesNothing`, `alwaysExits` |
| A stub (`pending:` or `...`) follows the application's error policy (#237, ruled 2026-12-23); every one gave a made-up zero and ran on, crashing when a fn value was owed | A278-A284 | `planFor`, `tuckPending` in the five runtimes |
| Two record types that match entirely are one type, else the difference is named (ruled 2026-12-23); a `Q` in a `P` place checked and built nowhere | A285-A289 | `typeDifference`, `compiler/type_merge.nim` |

**Ruled 2026-12-22: state contracts S1-S7**, all as proposed. S1: a field of a sum type may be
used only in a state that has it, for types with `transitions:` first; other sum types after
measuring what that refuses. S2: moves are checked in record and actor fields too. S3: a
signature may state the states it takes (`c: Conn.Connected | Conn.Authed`); no `when:`/`then:`,
no `@`. S4: returning a state is a move, returning nothing changes nothing. S5: edges may be
named, by functions of the type's own module. S6: first approved as decision rows that
name handlers; replaced the same day, see below. S7: flat states now, combined states later. **Built:** S1's first half
(`tests/suites/state_fields.nim`, TK-SC01). Measured for its second half: over the 328 `.tuck`
files of `examples/`, `std/`, `stdlib-project/` and `benches/`, covering every sum type refuses
one file (`stdlib-project/modules/std/encoding/toml.tuck`, `items` read off a `Json` call result).
Found and fixed on the way: A210-A213, and A120. **S2 built too** (`tests/suites/state_moves.nim`,
`compiler/state_trace.nim`): over the same 328 files it refused one program, `examples/46`, whose
decoder went from `Idle` to `Decoding`; the example was corrected. Fixed with it: A214, A215.
Outside S2 as built: an element of a collection, a field behind a slab reference. Replacing a whole
record was outside too, until ruled in the same day (owner: "check whole-record replacement too"): it
moves every state the record holds, at any depth. No `.tuck` file of the repository keeps a state in a
record, so the corpus says nothing about its cost. A record passed through another module's fn has
to keep its state by hand (`next with {c: b.c}`).
**S3 and S4 built** (`tests/suites/state_signatures.nim`, `compiler/typecheck_stated.nim`,
TK-SC02..SC04). The states ride on the type as the signature writes it (`Type.states`); every other
stage sees plain `Conn`. Fixed with them: A216 (a type named over a sum carried no states), A217 (a
field's move in `defer:` was not checked). As built: no states inside `?`, `!` or `Seq`, on fields or
variables; none on handlers, `fnsig`s, interface and group members, and such a fn is no fn value; a
`match` on a stated parameter still covers every variant or has `_`; two legal moves inside one body
do not make a legal return, since the caller sees one.
**S5 built** (`tests/suites/state_edges.nim`, `compiler/typecheck_edges.nim`, TK-TR02), with a list of
fns per edge (owner: "build step 4 with the optional function list"): `Authing -> Authed: finishAuth,
resume`. Wrappers need no naming; `[unsafe]` builds the state anywhere. As built: a fn that takes two
values of the type, unless named, is not followed; nor, outside a fn's own `return`, is a `var` a
result was kept in.

**Ruled 2026-12-22: S6 replaced.** A decision table returns data, as today: no `:handler` rows and
no new syntax. Its result is an enum, which is `match`ed, and the arms call the handling fns. The
state a value starts in is stated in the fn's parameters (S3: `fn whenAuthenticated({c:
Conn.Authenticated, m: Msg})`), so the compiler does not infer states back from a table's rows.
Whoever holds a value in any state, such as an actor's field, `match`es it once and calls the fn
for that state. **Built:** an input that carries data is a column like any other
(`tests/suites/decision_tables.nim`): it built on no backend, A218. Its completeness is proven now, so
no catch-all is needed, and a misspelt variant beside an open column is refused (A219).
**The manifest built** (step 6; `compiler/protocol_manifest.nim`, `tests/suites/protocol_manifest.nim`):
`tuck protocol FILE --write:F | --check:F`. Since rows name no handler, it lists the fns that take a
state from their signatures. It also lists fields that hold a state and `[unsafe]` states, which the
spec did not ask for.
**Mumble stage 1 built** (step 7; `stdlib-project/apps/mumble-server`, `tests/suites/mumble_attacks.nim`):
all 27 messages routed, the seven attacks of the spec's list refused, one transcript on Nim, Odin and D.
It found A220 to A228, each fixed at its root; A221 (an element store that shared its value's buffer) was
on `main` and needed none of this feature. It also showed that a state could be copied into another object
(`sessions[0] = sessions[1]`), ruled on next.

**Ruled 2026-12-22: a state belongs to its object.** Owner: "there can be many connections objects, the
point is their fields belong to that object, tied up, should not be able to move or copied to another";
for every type with `transitions:`, and no other type. What is stored where a state is kept must come
from that same place or be newly made; no `Seq` special case, no `[affine]`, no marker. **Built**
(`tests/suites/state_owner.nim`, `compiler/state_owner.nim`, TK-TR03): over the same 328 files it
refuses none, `mumble-server` included. As built: a local is a working copy and may hold anything, the
question is asked where a value is kept, or when a local's own field or element is written; an index is
compared by its text, so `xs[i]` goes back to `xs[i]` until `i` or `xs` is written, and `xs[j]` with
`j == i` is refused; swapping two by hand is refused (`swap`, below, does it); a list
rebuilt from its own elements may still take one of them twice under two index names (`ys` pushed `xs[i]`
and `xs[j]`), which is not seen; a fn that can't be read (extern, generic, a fn
value, one that calls itself) gives back what it was given and keeps nothing. `check` loads the bodies
of a program's imports when it has such a type.
**Fixed:** a field rebuilt from its own fields (`a.c = {link: a.c.link, user: "x"} P.Authed`) stopped the
compiler or gave empty values, on `main` too and with no `transitions:` (A229, A230).

**Ruled 2026-12-23: `identity:`.** Owner: "the user defines which parts of the type are essential - must be
explicit, no compiler guesses", as "an identity: line, with listing the field names". Version one promises
only that the listed fields never change for the life of the object. **Built** (`tests/suites/identity.nim`,
`compiler/typecheck_identity.nim`, `compiler/state_trace.nim`, TK-TR04, TK-TR05): over the same 328 files
it refuses none, and `mumble-server` took it on three types with no change of code. As built: a fn of another
module that does not state its result is not known to carry it over; an element replaced whole is not followed;
an `object` has no such line. Not in it: tying one type to another, moving a whole object (ruled next), uniqueness.

**Ruled 2026-12-23: moving a whole object, `takeOut` and `@`.** `let @s = {items: xs, index: i} takeOut`
takes an element out of a container and leaves `none` in its place, so the list keeps its length and must be a
`Seq[T?]`; it gives a `T?`. (An earlier entry here said the gap closes. That was a proposal, not a ruling.)
Only a container has it: a field is not taken from. The marker is the owner's ("this way, user actively sees
it"): `@` marks the thing itself on the move, a name without it only looks. What `takeOut` gives is bound with
`@`, for any element type. `@s` (or `@s.value`) hands it over, once; storing plain `s` is refused where the
element holds a type with `transitions:`. On every path where there is something in it, `@s` is stored or
`discard`ed. Reading `s` is free before and after. A newly made object needs no `@`. No `owned`, `move` or
`borrow`, and nothing in a signature. `{items: xs, a: 0, b: 1} swap` trades two elements in place.
*Built: `compiler/taken.nim`, `state_owner.nim`, TK-TR06, `tests/suites/take_out.nim`; guide `docs/safer-logic.md`.*

**Ruled 2026-11-24.** A value `if`/`match` may not have a branch that returns
(`let x = if c: 5 else: return 0`): refused, as it already was (pin A190, AGENTS.md §3).
A value `match` arm may not be an indented block, as a value `if` branch may not (R2/R3): it
checked clean and built nowhere, and is refused (pin A192). Block values were built and tried
first, then reverted by the owner: fewer forms. A value `if` with no `else` checked clean and
built nowhere; refused (pin A193).

**Waiting on a ruling.** E4 (does binding a task's result, an await, need `[io]` in the
caller?), E16 (`on select` arm budgets, F2), C18's second half (a predicate reading only its
own actor's fields; c_pred/a, b, d hang on Odin and D where Nim re-tests), the concurrency
items C2/C4/C5 (c_seqrace/r reads a torn `str` from another actor; c_poolrace/p and
r_res/race race a pool and a resource table), Y1 (int/i64 overflow policy), Y11 (generic
bodies: rigid type parameters, or re-checked per instantiation?), T13 (may a type parameter
bind a `T?`, so that `len` takes a `Seq[int]?` unguarded?), Y18 (`int` and `i64`: the
2026-08-25 ruling says they never need a cast, open bug A116 says the checker should refuse
the mismatch; today Odin returns 12 where Nim and D return 0 on types/mix1), T9 (spec
§4.4b rules out a loop fixed point for variant sets, so a transition legal on iteration 1 and
not on 2 passes), Y6 (what an out-of-range or NaN float `~int` gives: Odin 0, Nim and D the
minimum; and a constant one Nim and Odin refuse to build), Y8's other half (a `[saturating]`
chain that is compared, passed or returned rather than stored still wraps; spec 4.1 names only
stores), the precedence of `-128 Temp` (it is `-(128 Temp)`, so -127 on a saturating `i8`),
and two TK-TY16 holes the checker cannot follow: a partial record put in a
sum payload (un/c11) and a slab `new` that omits a field (sl2) — refuse the store, or track?

---

## Class A. Calls the checker cannot see (S1, the largest and most dangerous class)

The effect, ownership and slab rules are enforced per recorded call edge. Several call-like
forms never get an edge, so the rules do not apply to them.

| ID | What bypasses | Mark | Repro |
|---|---|---|---|
| E1 | A call through a `fnsig` slot (field, param or local) launders `[io]`; `[pure]`/`[no_alloc]` silently dropped; also loses suspend marking (two tasks interleave wrongly) | V | effects/fnsig/plain/t.tuck, effects/yield1 |
| E3a | Interface conformance subset rule inverted for restrictions: impl may allocate under a `[pure, no_alloc]` contract | V | effects/iface/t2.tuck |
| E3c | Interface member calls are `ckUnknown` in the restriction check | R | effects/iface/t7.tuck |
| E5 | Registry `raise` has no edge to its handlers; `[io]` handler effects launder | V | effects/registry/t.tuck, t2.tuck |
| E13 | `..` mutator chain steps are never resolved as calls (an `[io]` member runs in an unmarked fn) | V | effects/spell/s1d/t.tuck |
| E6 | `[pure]`/`[irq_safe]` ignore actor reads, `alive`, `waitUntil`, pool ops (TK-EF07 matches `exkSend` only) | R | effects/pure_state/t.tuck |
| E9 | `pending:` object members with `[io]` do not propagate | R | effects/pending1/t_c.tuck |
| E10 | A type invariant calling `[io]` is unchecked | R | effects/invariant/t.tuck |
| E11 | `[no_alloc]` is blind to implicit copies (`let ys = xs`) | R | effects/noalloc/c1.tuck |
| E12, E14 | Tasks ignore restrictions; imported tasks are not in `taskNames` (and do not link: M21) | R | effects/restr2/t2.tuck, effects/imptask |
| E15, E16 | Actor field initialisers and `on select` arms are not budget-checked (E16 is documented as pending ruling F2, not pinned) | R | effects/const2, effects/select1 |
| E4 | An unmarked fn awaits an `[io]` task (hidden yield point; `[pure]` is refused) | R | effects/task1/t.tuck |
| O1b | An explicit `setAt` call (void body-less extern) is never checked for write-through-parameter or write to a `let`; stale views follow | V | ownership/s10/a.tuck |
| O1c | A member whose only self-write is `self.recs.setAt {..}` is not classed as a self-writer | R | ownership/vw3 |
| O5 | A self-writing member in value position (`let r = h.bump`, `return h.bump`) is accepted on a parameter or a `let` | R | ownership/m6r |
| C3 | Slab ownership (TK-AC08/09) bypassed through fnsig callbacks, interface dispatch and `waitUntil` predicates | V | concurrency/c_slabown/a5.tuck, a6.tuck, c_slabpred/q.tuck |
| C18 | Spec says a `waitUntil` predicate is effect-free and reads one actor's fields, "checked rather than trusted"; nothing enforces it | R | concurrency/c_pred |

**Root cause.** `calleeDecl`/`assertCallEdges` cover ordinary calls. A call through a
fnsig slot, an interface, a registry raise, a chain step, an extern that writes, or a
predicate registered for another thread is resolved to nothing, and "nothing" passes.
**Fix by class:** every call-like node kind must either carry an edge or an explicit
conservative marker (a fnsig carries its effects as part of its type; an unresolvable call
requires the most restrictive reading); extend `assertCallEdges` to fail the build when a
call-like node kind has neither.

## Class B. Names where identity should be (S1/S2)

| ID | What | Mark | Repro |
|---|---|---|---|
| E2 / M4 | Effects and restrictions looked up by bare name program-wide, last writer wins; body fn vs extern clash is never "ambiguous"; the accepted state is written into `.tuck-cache` | R | effects/fncoll, effects/extbody, modules/eff1c |
| E7 | Any fn or member named `main`, in any module, gets main's full effect budget | V (`effects/mainpriv2/c.tuck`: `tuck ch` is OK) | effects/mainpriv2, mainpriv |
| M1 | Two modules with one file stem are one module (silent miscompile, exit differs) | R | modules/dupname |
| M3 | A private or non-imported const is reachable by bare name (Odin/D build and return it) | R | modules/m2.tuck family |
| M8 | `group` names collide across modules (last import wins) | R | modules/grp2 |
| M14 | Interface-bounded generic clones resolve bare names in the CALLER's scope | R | modules/ifg1, ifg2, ifg3 |
| M19 | `import ka {put -> putEntry}` hijacks `putEntry` exported by another import | R | modules/ren1 |
| M2 | Objects/interfaces/cross-kind types of one name in two modules get no TK-TY47; first copy wins | R | modules/typeobj |
| M9 | Two modules each declaring `fnsig Op` crash the compiler (KeyError) | R | modules/fnsig1 |
| M5, M7, M16/C12/E17 | const vs fn same name; local provider hides ambiguous imported providers; imported actor handler/member names poison same-named local fns (valid code rejected) | R | modules/coll1, grp1, eff2; concurrency/c_member/a.tuck |
| M13, M10, M21 | Qualified call drops `[emit:]`; imported alias/`[wrapping]`/`distinct` type fails on Odin/D; imported `task` does not link | R | modules/emit1, attr1, tsk2 |
| M6 | An object member named like an imported generic fn (`push`, `at`) shadows it for method calls | R | modules/mem1 |
| M17/M12, M18, M20, M23, M24 | Nim-style identifier folding collisions pass the checker; `states:` type names; singleton-name tables (mixins/pools); synthesised `XHandle` names shadow user types; qualified construction of non-colliding types | R | modules/style1, slug1, res1, mix1, gen2, qv |
| M10b | `check` fails after a warm cache where `build` passes (renames against the signature index) | R | modules/cache1 |

**Root cause.** About 24 checker-state tables and 11 resolution tables are keyed by a bare
string; a name is treated as an identity. **Fix by class:** key by declaration id (or
module id plus name), scope every lookup to the module's visible set, make `main`
privilege a property of the entry module's top-level fn, and make module ids path-based.

## Class C. Flow-insensitive narrowing and state (S1)

| ID | What | Mark | Repro |
|---|---|---|---|
| T1 | Narrowing of `r` survives a loop back edge (`s = s + r.value; r = none-able` in the body) | V | totality/t1/main.tuck |
| T2 | A slab reference alias defeats a field-path guard (`b = a; b.next = none; a.next.value`) | V | totality/t2 |
| T3 | Actor-field narrowing survives `self ..slot {none}` and helper writes | R | totality/t3, t4 (two variants) |
| T9 | Transition checking has no loop back edge (`Done -> Busy` on iteration 2) | R | totality/tr/c1 |
| T10 | TK-TY16 uninitialised-field holes launder through a second call, a return, a conditional fill, interpolation, slab `new` | R | totality/un, sl2 |
| O7 | Sum-type payload read after the scrutinee is reassigned inside the arm (Option narrowing is invalidated correctly; sum narrowing is not) | R | ownership/mt3 |
| O4 | A move (`var m = q`) judged final although `q.xs.len` is read later in a nested block (SSA carry across the edge) | R | ownership/mv2, mv3 |
| T8(b,c) | Sealed non-initial variants built inside a call argument on a tracked right-hand side; `transitionCtx` is one global flag | R | totality/s1, cx |

**Root cause.** Loop bodies are checked once against the entry state ("no fixed point, by
design"), and narrowing is keyed by a name path, not by the cell it denotes. **Fix by
class:** two-pass loop bodies (entry state joined with the back-edge state); alias-aware
invalidation for shared cells (slab/arena refs, actor fields); one narrowing implementation
for all three state kinds (optional, sum variant, uninit).

## Class D. Totality and exhaustiveness holes (S1, backends then disagree)

| ID | What | Mark | Repro |
|---|---|---|---|
| T4 | `err r.err` / `return r` propagates an error list that is not declared; nothing compares error lists (Nim fails, Odin returns, D throws) | V | totality/e1 |
| T5 | `match r.err` loses its enum for imported fns, copies, fields, fnsig results and `!T` params; unknown arms silently become catch-all binders | R | totality/imp_4, et4 |
| T6 | Match exhaustiveness skipped for inline sum types and for int/str subjects without `_` (Odin returns the wrong arm, Nim fails, D throws) | V | totality/x4, x6 |
| T7 | `match` on a `!T`/`T?` subject is accepted (silently discards the error); `discard r` is refused, so the two are inconsistent | V | totality/m1, mo |
| T8a | A bare payloadless variant of a sealed type is constructible (`return Locked`); the qualified form is refused | V | totality/bv2 |
| T11 | Decision-table row results and literal patterns are not type-checked | R | totality/dt5, dt6 |
| T16 | Qualified pattern `Door.Open:` not counted; a misspelled variant arm becomes a catch-all binder; duplicate arms and arms after `_` silent | R | totality/mt |

## Class E. Value-semantics and memory-safety holes (S1, silent reads of freed memory)

| ID | What | Mark | Repro |
|---|---|---|---|
| O1a | `x[i].f = v` and `x[i] ..f {v}` on a parameter or a `let`: `assignRoot` stops at the bracket; Odin and D mutate the caller's value | V | ownership/br5r/a.tuck |
| O2 | A view `let` is not invalidated by a member call that writes its source (double free on Nim, freed read on Odin/D) | R | ownership/vw4, av1 |
| O3 | The `for` binding is a view and the body may mutate the walked Seq (Nim assertion, Odin hang, D wrong result) | R | ownership/fr1 |
| O6 | A fire-and-forget task borrows the caller's buffer while the caller keeps mutating it (Nim segfault); contradicts "a task owns its parameters" | R | ownership/tk1, tk2 |
| C1 | Odin: reading an actor `str`/`Seq` field into a local aliases it then drops it (segfault) | R | concurrency/c_seqrace/s4.tuck |
| C2 | The documented "safe" cross-thread public-field snapshot is torn or use-after-free | R | concurrency/c_torn/p.tuck, c_seqrace/r.tuck |
| C4, C5 | A top-level pool and the resource registry table have no cross-thread ownership rule and are unlocked | R | concurrency/c_poolrace, r_res/race.tuck |

## Class F. Type-system escape hatches (S1/S2)

| ID | What | Mark | Repro |
|---|---|---|---|
| Y11 | A value of generic type `T` fits any slot inside a generic body; each instantiation is rechecked only by the backend | V | types/gp1/t.tuck, types/chk/h2.tuck |
| Y12 / T12 | A bare record literal under a stated named record type is accepted, built by no backend (TK-TY45 only covers call arguments) | V | types/rec1/t.tuck, totality/an1 |
| Y9, Y10 | Unary `-` and binary operators are not checked for operand kind (`not 5`, `5.5 % 2.0`, `true < false`, `Seq < Seq`) | R | types/neg2.., ar_a.. |
| Y13 | A plain value into an optional list element or `if` branch is not wrapped | R | types/opt2, opt3 |
| Y14 | Extra payload fields to an extern are forwarded as extra arguments | R | types/ex3 |
| T13, T14 | Generic parameter instantiated with a wrapper type bypasses the operand check; `with` on a sum type accepted | R | totality/lenopt, w1 |
| Y18 | A116 is wider than arguments: `int`/`i64` interchangeable in arithmetic, comparison, lets | R | types/mix1 |

## Class G. Backends disagree at run time (S2)

| ID | What | Mark |
|---|---|---|
| Y1 | `int`/`i64` overflow traps on Nim, wraps on Odin and D (docs say unchecked) | R |
| Y2 | Division by zero / MIN `/i` -1 exit code differs per backend (Nim 1, Odin 132, D 136); policy says exit 1 | R |
| Y3 | Out-of-bounds exit differs (Nim 1, Odin 132, D 134); D loses buffered stdout | R |
| Y4, Y5, Y6 | Literal edges (`i8 = -128` on D, `i64` min on Nim), constant overflow, float-to-int casts: accepted by the checker, different or failing per backend | R |
| Y7 | `f32` arithmetic with a float literal computed in `f64` on Nim | R |
| Y8 | `[saturating]` arithmetic does not saturate (only the `N Sat` constructor clamps); D does not build | R |
| Y15, Y16 | `usize` does not exist in D; `for i in 0 .. top` with `top: u8` fails on Nim | R |
| C6, C7 | Stackless hoists a frame call out of short-circuit, `if` and `match` arms (dead-branch side effects) and evaluates earlier operands after the pause | R |
| C13 | `--actors:batch`: Nim ignores `on_full: drop` and `assert` | R |
| C8, C9, C10, C15, C16, C17 | Nim stackless `return err X`; frame local with interface annotation; pool handle names unmangled; `tuckSlExit` undeclared; `waitUntil` hang under `--actors:single`; actor with fields and no handlers | R |
| C14 | Stackful hangs when a task awaits a child task that sleeps (stackless works) | R |

## Class H. Compiler crashes (S3)

| ID | What | Mark |
|---|---|---|
| Y17 = T15 | `var xs: Seq[Point] = [{x: 1}]` asserts at `lowering.nim:60` "no edge" | R |
| T15 | Assigning the matched subject in its own arm: "SSA mirror is malformed"; Odin `match` expression over payload sums: `Undeclared name tuckˑtypeˑSessKind` | R |
| M9 | Two `fnsig Op` (KeyError, above) | R |

## Class I. Diagnostics (S4)

E18/M11 (errors inside an imported module reported against the entry file); M22 (no description survives beyond the id; not reproducible as written); Y19
(TK-TY41 drops the sign; diverging branch in value position refused with "int vs unit");
TK-EF02 only fires for a bare unused `[io]`.

---

## Proposed order of work (fix by class, one invariant per class)

1. **Class A.** Call-edge completeness for every call-like node, fnsig effects as part of
   the type, extern write-through checks (`setAt`), conservative reading of the unresolvable.
   Invariant: extend `assertCallEdges`.
2. **Quick, low-risk S1 fixes** in the same pass: E7 (`main` privilege only for the entry
   module's top-level `main`), T6/T7 (closed domains, match subject handled), T8a, E3a (invert
   the restriction subset test), Y9/Y10 operand kinds, M3 const visibility, M9/Y17 crashes.
3. **Class B.** Declaration-id keyed tables and scoped lookups; path-based module ids.
   Invariant: a debug check that no bare-name lookup crosses a module boundary unscoped.
4. **Class E and C.** Views and borrows (`assignRoot` through indexes, member-call writes,
   `for` bindings, task parameter ownership); two-pass loops and alias-aware narrowing.
5. **Class F (Y11).** Generic bodies checked with rigid, opaque type parameters instead of
   "flexible" ones (or rechecked per instantiation like interface-bounded generics).
6. **Class G.** Decide the numeric and trap policy once (overflow, division, bounds, exit
   codes) and add a differential harness: whatever the checker accepts must build and agree
   on all three backends; add it to CI.
7. **Class D, H, concurrency rules (C1-C5, C18).** Per-finding, with the C-rules needing a
   language decision (cross-thread reads of multi-word fields, pool/registry ownership).

## Method notes and coverage gaps

- Reviewers covered effects, ownership/value semantics, totality, modules and names,
  type system and numerics, concurrency and regions. Not yet audited: the parser and
  rewrite stages, lowering passes as a group, the optional `-O` passes, the three runtimes
  against a written contract (#106), and the signature cache beyond the cases in M4/M10b.
- Slabs and arenas, task spawn in a loop, and `with` on registers were flagged unprobed.
- Findings marked `R` should be re-run by whoever fixes them; the repro commands are in
  the reviewers' helper scripts inside the archive (`run3.sh`, `q.sh`, `run6.sh`).
