// spec 7.4: the resource tables. No OS here, so the hosted runtime and a
// board's (compiler/tuckrt_metal) compile this same file. The report of what is
// still open is each runtime's own.
//
// The table holds the objects themselves, a row each. A handle is a plain value,
// the row's number and which tenancy of the row it was handed out for, so one
// kept past its object's life is caught, not followed.
//
// ONE TABLE FOR THE WHOLE PROGRAM (ruled 2026-12-30): main, actors and library
// code acquire into it and finish from it, each on its own thread. What changes
// the table is done under its lock, and only that: a closing fn runs with the
// lock let go, since it may wait, and may itself acquire and finish. Reading an
// object through a handle takes no lock: the handle has one owner, and a row
// never moves.
package tuckrt

import "base:intrinsics"
import "base:runtime"

// Chunks a growing table may have: 8 << 27 rows in the last.
RESOURCE_CHUNKS :: 28

RtResourcePolicy :: enum u8 {
	Strict, // the closing fn runs at `finish`. The embedded/debug default
	Lazy,   // ...at the inline watermark sweep
	Exit,   // ...at the program's end
}

RtOnFull :: enum u8 {
	Absent, // report absence; the caller decides (the default)
	Error,  // stop, naming the kind and its cap
}

// Closes the object in row `h`.
ResourceCloser :: #type proc(h: SlabRef)

RowState :: enum u8 {
	Free,
	Open,
	Finished, // `finish`ed, not closed yet
}

ResourceRow :: struct($T: typeid) {
	state:      RowState,
	gen:        u32, // moves on at `finish` and at each new tenancy
	prev, next: i32, // the rows acquired before and after it, plus one; a free
	                 // row's `next` is the next free one
	close:      ResourceCloser,
	site:       string, // where it was acquired: the report's whole value
	holders:    [dynamic]u32, // who is connected to it (the holders below)
	pending:    i32, // handles passed on and not yet received
	value:      T, // the object
}

// --- holders (docs/design/2027-01-02-resources-as-connections.md) -----------
// A holder is main (0), an actor, or a task: whoever runs now is
// tuckHolderCur, set by a task's frame stages, a coroutine's resume and an
// actor's drain. A row lists the holders connected to it, and each holder its
// connections, so a task's end ends every one. Both lists change under a
// lock: a row's under its table's, a holder's under holder_lock, in that order.
when ODIN_OS == .Freestanding {
	tuckHolderCur: u32 // a board has one thread
} else {
	@(thread_local) tuckHolderCur: u32
}

HolderLeave :: #type proc(t: rawptr, slot, gen, who: u32)

@(private)
HolderConn :: struct {
	leave:     HolderLeave, // ends `who`'s connection to row (slot, gen) of table `t`
	t:         rawptr,
	slot, gen: u32,
}

@(private)
HolderRec :: struct {
	prev:     u32, // the holder that ran before it entered
	nextFree: u32, // plus one
	leaves:   bool, // a task's: it lists its connections, to end them. Main and
	                // actors never leave (the end closes what they hold)
	conns:    [dynamic]HolderConn,
}

// The lists are the program's, whichever thread grows them: they allocate
// from the runtime's own heap, not a caller's context (a board's heap there).
@(private)
holders_context :: proc "contextless" () -> runtime.Context {
	when ODIN_OS == .Freestanding do return tuckMetalContext()
	else do return runtime.default_context()
}

@(private) holder_recs: [dynamic]HolderRec
@(private) holder_free: u32
@(private) holder_lock: i32

@(private)
lock_holders :: #force_inline proc() {
	when ODIN_OS != .Freestanding {
		for intrinsics.atomic_exchange_explicit(&holder_lock, 1, .Acquire) != 0 do intrinsics.cpu_relax()
	}
}

@(private)
unlock_holders :: #force_inline proc() {
	when ODIN_OS != .Freestanding do intrinsics.atomic_store_explicit(&holder_lock, 0, .Release)
}

// A free holder record; record 0 is main's. Holders locked.
@(private)
new_holder :: proc() -> u32 {
	context = holders_context()
	if len(holder_recs) == 0 do append(&holder_recs, HolderRec{})
	id: u32
	if holder_free != 0 {
		id = holder_free - 1
		holder_free = holder_recs[id].nextFree
	} else {
		id = u32(len(holder_recs))
		append(&holder_recs, HolderRec{})
	}
	clear(&holder_recs[id].conns)
	holder_recs[id].leaves = false
	return id
}

// A lasting holder, such as an actor's: it never leaves.
tuckHolderNew :: proc() -> u32 {
	lock_holders()
	defer unlock_holders()
	return new_holder()
}

// A task begins: it is a holder of its own from here on.
tuckHolderEnter :: proc() {
	lock_holders()
	id := new_holder()
	holder_recs[id].prev = tuckHolderCur
	holder_recs[id].leaves = true
	unlock_holders()
	tuckHolderCur = id
}

@(private)
holder_add :: proc(who: u32, leave: HolderLeave, t: rawptr, slot, gen: u32) {
	context = holders_context()
	lock_holders()
	defer unlock_holders()
	if int(who) >= len(holder_recs) || !holder_recs[who].leaves do return
	append(&holder_recs[who].conns, HolderConn{leave, t, slot, gen})
}

@(private)
holder_drop :: proc(who: u32, t: rawptr, slot, gen: u32) {
	lock_holders()
	defer unlock_holders()
	if int(who) >= len(holder_recs) || !holder_recs[who].leaves do return
	cs := &holder_recs[who].conns
	for c, i in cs {
		if c.t == t && c.slot == slot && c.gen == gen {
			unordered_remove(cs, i)
			return
		}
	}
}

// A task ends: each of its connections ends, then the holder that ran before
// it runs again. A closing fn runs here, in the task, as any `finish`'s does.
tuckHolderLeave :: proc() {
	who := tuckHolderCur
	for {
		lock_holders()
		r := &holder_recs[who]
		if len(r.conns) == 0 {
			tuckHolderCur = r.prev
			r.nextFree = holder_free
			holder_free = who + 1
			unlock_holders()
			return
		}
		c := pop(&r.conns)
		unlock_holders()
		c.leave(c.t, c.slot, c.gen, who)
	}
}


ResourceTable :: struct($T: typeid, $N: int) {
	kind:          string,
	cap:           int, // 0 = it grows; >0 = the bound, and `N`
	policy:        RtResourcePolicy,
	onFull:        RtOnFull, // only consulted when `cap` > 0
	sweepBatch:    int, // 0 = close every finished one; >0 = that many
	drop:          proc(v: ^T), // frees what an object owns; nil when it cannot
	fixed:         [N]ResourceRow(T),
	// a table that grows: chunk k holds 8 << k rows. A row never moves, and
	// nothing here is ever reallocated
	chunks:        [RESOURCE_CHUNKS][^]ResourceRow(T),
	lock:          i32, // ATOMIC: 1 while a thread changes the table
	len:           int, // ATOMIC: rows used so far
	free:          i32, // the first free one, plus one
	last:          i32, // the newest open one, plus one; closed first at the end
	count:         int,
	finishedCount: int,
}

// Which chunk row `i` of a growing table is in, and where in it.
@(private)
chunk_of :: #force_inline proc(i: int) -> (int, int) {
	k := int(63 - intrinsics.count_leading_zeros(u64(i >> 3) + 1))
	return k, i - 8 * ((1 << uint(k)) - 1)
}

@(private)
row_at :: #force_inline proc(t: ^ResourceTable($T, $N), i: int) -> ^ResourceRow(T) #no_bounds_check {
	when N > 0 {
		return &t.fixed[i]
	} else {
		k, at := chunk_of(i)
		return &t.chunks[k][at]
	}
}

@(private)
lock_table :: #force_inline proc(t: ^ResourceTable($T, $N)) {
	when ODIN_OS != .Freestanding {    // a board has one thread
		for intrinsics.atomic_exchange_explicit(&t.lock, 1, .Acquire) != 0 do intrinsics.cpu_relax()
	}
}

@(private)
unlock_table :: #force_inline proc(t: ^ResourceTable($T, $N)) {
	when ODIN_OS != .Freestanding do intrinsics.atomic_store_explicit(&t.lock, 0, .Release)
}

// A row to fill: a freed one first, else one more. The table is locked.
@(private)
take_row :: proc(t: ^ResourceTable($T, $N)) -> int {
	if t.free != 0 {
		i := int(t.free) - 1
		t.free = row_at(t, i).next
		return i
	}
	i := t.len
	when N == 0 {
		k, at := chunk_of(i)
		if at == 0 do t.chunks[k] = raw_data(make([]ResourceRow(T), 8 << uint(k)))
	}
	intrinsics.atomic_store_explicit(&t.len, i + 1, .Release)
	return i
}

// Is the object `h` was handed out for still there to be used?
resourceOpen :: proc(t: ^ResourceTable($T, $N), h: SlabRef) -> bool {
	if int(h.slot) >= intrinsics.atomic_load_explicit(&t.len, .Acquire) do return false
	r := row_at(t, int(h.slot))
	return r.state != .Free && r.gen == h.gen
}

// The row `h` names, if its object has not been finished.
resourceRow :: proc(t: ^ResourceTable($T, $N), h: SlabRef) -> ^ResourceRow(T) {
	if !resourceOpen(t, h) {
		tuckResourceMisuse(t.kind, tuckWords("this handle is already finished (slot ", h.slot, ")"))
	}
	return row_at(t, int(h.slot))
}

@(private)
resource_room :: proc(t: ^ResourceTable($T, $N)) -> bool {
	// The cap is the leak alarm as much as the budget: a table that FILLS is a
	// bug surfacing early. Shed load or stop is the kind's own `on_full`.
	// A full table that sweeps lazily closes what is finished first.
	if t.cap > 0 && t.count >= t.cap && t.policy == .Lazy do resource_sweep(t)
	if t.cap == 0 || t.count < t.cap do return true
	if t.onFull == .Error {
		tuckResourceMisuse(t.kind, tuckWords("table is full (cap ", t.cap,
			") and the kind declares `on_full: error`"))
	}
	return false
}

// `v`, held until it is finished; absent when the table is full.
acquireResource :: proc(t: ^ResourceTable($T, $N), v: T, site: string,
                        close: ResourceCloser) -> TuckResult(SlabRef) {
	lock_table(t)
	if !resource_room(t) {
		unlock_table(t)
		lost := v
		if t.drop != nil do t.drop(&lost)
		return tnone(SlabRef)
	}
	i := take_row(t)
	r := row_at(t, i)
	held := r.holders
	clear(&held)
	r^ = ResourceRow(T){state = .Open, gen = r.gen + 1, prev = t.last, close = close,
		site = site, holders = held, value = v}
	if t.last != 0 do row_at(t, int(t.last - 1)).next = i32(i) + 1
	t.last = i32(i) + 1
	t.count += 1
	h := SlabRef{slot = u32(i), gen = r.gen}
	row_connect(t, h, tuckHolderCur) // whoever acquires it holds it
	unlock_table(t)
	return tok(h)
}

// `who` holds row `h` from here on, once. The table is locked.
@(private)
row_connect :: proc(t: ^ResourceTable($T, $N), h: SlabRef, who: u32) {
	context = holders_context()
	r := row_at(t, int(h.slot))
	for x in r.holders do if x == who do return
	append(&r.holders, who)
	leave :: proc(t: rawptr, slot, gen, who: u32) {
		leave_as((^ResourceTable(T, N))(t), SlabRef{slot = slot, gen = gen}, who, false)
	}
	holder_add(who, leave, t, h.slot, h.gen)
}

// `who` no longer holds row `h`; false if it did not. The table is locked.
@(private)
row_disconnect :: proc(t: ^ResourceTable($T, $N), h: SlabRef, who: u32) -> bool {
	r := row_at(t, int(h.slot))
	for x, i in r.holders {
		if x == who {
			unordered_remove(&r.holders, i)
			return true
		}
	}
	return false
}

// Close one object, then give up its row. Called with the table locked, and
// returns with it locked; the closing fn runs with the lock let go. The row is
// out of the open list first, so nobody else closes it meanwhile.
@(private)
resource_let_go :: proc(t: ^ResourceTable($T, $N), i: int) {
	r := row_at(t, i)
	if r.prev != 0 do row_at(t, int(r.prev - 1)).next = r.next
	if r.next != 0 { row_at(t, int(r.next - 1)).prev = r.prev } else { t.last = r.prev }
	if r.state == .Finished do t.finishedCount -= 1
	r.state = .Open // for the closing fn, whose handle this is
	unlock_table(t)
	r.close(SlabRef{slot = u32(i), gen = r.gen})
	if t.drop != nil do t.drop(&r.value)
	lock_table(t)
	{
		context = holders_context()
		delete(r.holders)
	}
	r.holders = nil
	r.state = .Free
	r.next = t.free
	t.free = i32(i) + 1
	t.count -= 1
}

// Close finished objects, up to `sweepBatch` of them (0 = all).
@(private)
resource_sweep :: proc(t: ^ResourceTable($T, $N)) {
	left := t.sweepBatch if t.sweepBatch > 0 else t.len
	for i in 0 ..< t.len {
		if left == 0 do break
		if row_at(t, i).state == .Finished {
			resource_let_go(t, i)
			left -= 1
		}
	}
}

// The last connection is gone: every copy of `h` is dead from here on,
// whatever the policy says about when the object is closed. Locked.
@(private)
close_row :: proc(t: ^ResourceTable($T, $N), h: SlabRef) {
	r := row_at(t, int(h.slot))
	r.gen += 1
	r.state = .Finished
	t.finishedCount += 1
	switch t.policy {
	case .Strict:
		resource_let_go(t, int(h.slot))
	case .Lazy:
		// Swept inline, once ~75% of the cap is finished: no thread, no actor.
		if t.cap > 0 && t.finishedCount * 4 >= t.cap * 3 do resource_sweep(t)
	case .Exit:
	}
}

// `who`'s connection to `h` ends; the last one out closes it. One that is not
// connected (finished already, or never used it) changes nothing.
@(private)
leave_as :: proc(t: ^ResourceTable($T, $N), h: SlabRef, who: u32, listed: bool) {
	lock_table(t)
	defer unlock_table(t)
	if !resourceOpen(t, h) || !row_disconnect(t, h, who) do return
	if listed do holder_drop(who, t, h.slot, h.gen)
	r := row_at(t, int(h.slot))
	if len(r.holders) == 0 && r.pending == 0 do close_row(t, h)
}

// `finish h, kind`: the running holder's connection ends. A handle whose
// object was closed already is left alone.
finishResource :: proc(t: ^ResourceTable($T, $N), h: SlabRef) {
	leave_as(t, h, tuckHolderCur, true)
}

// `h` is given to a task or an actor. Until it takes it, the row stays open;
// given at the giver's last use of it, the giver's connection goes with it.
resourcePass :: proc {resource_pass, resource_pass_maybe}

@(private)
resource_pass :: proc(t: ^ResourceTable($T, $N), h: SlabRef, last: bool) {
	lock_table(t)
	defer unlock_table(t)
	if !resourceOpen(t, h) do return
	row_at(t, int(h.slot)).pending += 1
	if last && row_disconnect(t, h, tuckHolderCur) do holder_drop(tuckHolderCur, t, h.slot, h.gen)
}

@(private)
resource_pass_maybe :: proc(t: ^ResourceTable($T, $N), h: TuckResult(SlabRef), last: bool) {
	if h.status == .Ok do resource_pass(t, h.value, last)
}

// A task or an actor receives `h`: the running holder is connected to it.
resourceClaim :: proc {resource_claim, resource_claim_maybe}

@(private)
resource_claim :: proc(t: ^ResourceTable($T, $N), h: SlabRef) {
	lock_table(t)
	defer unlock_table(t)
	if !resourceOpen(t, h) do return
	r := row_at(t, int(h.slot))
	if r.pending > 0 do r.pending -= 1
	row_connect(t, h, tuckHolderCur)
}

@(private)
resource_claim_maybe :: proc(t: ^ResourceTable($T, $N), h: TuckResult(SlabRef)) {
	if h.status == .Ok do resource_claim(t, h.value)
}

// The program's end: say what is still open, then close everything, last
// acquired first (a TLS session before the socket under it).
shutdownResources :: proc(t: ^ResourceTable($T, $N)) {
	lock_table(t)
	reportOpenResources(t)
	for t.last != 0 do resource_let_go(t, int(t.last - 1))
	when N == 0 {
		for k in 0 ..< RESOURCE_CHUNKS {
			if t.chunks[k] != nil do delete(t.chunks[k][:8 << uint(k)])
			t.chunks[k] = nil
		}
		t.len = 0
		t.free = 0
	}
	unlock_table(t)
}
