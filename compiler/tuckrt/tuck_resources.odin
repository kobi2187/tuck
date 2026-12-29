// spec 7.4: the resource tables. No OS here, so the hosted runtime and a
// board's (compiler/tuckrt_metal) compile this same file. The report of what is
// still open is each runtime's own.
//
// The table holds the objects themselves, a row each. A handle is a plain value,
// the row's number and which tenancy of the row it was handed out for, so one
// kept past its object's life is caught, not followed.
package tuckrt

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
	value:      T, // the object
}

ResourceTable :: struct($T: typeid, $N: int) {
	kind:          string,
	cap:           int, // 0 = it grows; >0 = the bound, and `N`
	policy:        RtResourcePolicy,
	onFull:        RtOnFull, // only consulted when `cap` > 0
	sweepBatch:    int, // 0 = close every finished one; >0 = that many
	drop:          proc(v: ^T), // frees what an object owns; nil when it cannot
	fixed:         [N]ResourceRow(T),
	grown:         [dynamic]^ResourceRow(T), // a row never moves
	len:           int, // rows used so far
	free:          i32, // the first free one, plus one
	last:          i32, // the newest open one, plus one; closed first at the end
	count:         int,
	finishedCount: int,
}

@(private)
row_at :: #force_inline proc(t: ^ResourceTable($T, $N), i: int) -> ^ResourceRow(T) #no_bounds_check {
	when N > 0 {
		return &t.fixed[i]
	} else {
		return t.grown[i]
	}
}

// A row to fill: a freed one first, else one more.
@(private)
take_row :: proc(t: ^ResourceTable($T, $N)) -> int {
	if t.free != 0 {
		i := int(t.free) - 1
		t.free = row_at(t, i).next
		return i
	}
	when N == 0 do append(&t.grown, new(ResourceRow(T)))
	t.len += 1
	return t.len - 1
}

// Is the object `h` was handed out for still there to be used?
resourceOpen :: proc(t: ^ResourceTable($T, $N), h: SlabRef) -> bool {
	if int(h.slot) >= t.len do return false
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
	if !resource_room(t) {
		lost := v
		if t.drop != nil do t.drop(&lost)
		return tnone(SlabRef)
	}
	i := take_row(t)
	r := row_at(t, i)
	r^ = ResourceRow(T){state = .Open, gen = r.gen + 1, prev = t.last, close = close,
		site = site, value = v}
	if t.last != 0 do row_at(t, int(t.last - 1)).next = i32(i) + 1
	t.last = i32(i) + 1
	t.count += 1
	return tok(SlabRef{slot = u32(i), gen = r.gen})
}

// Close one object, then give up its row. It is out of the open list first: a
// closing fn may itself acquire and finish.
@(private)
resource_let_go :: proc(t: ^ResourceTable($T, $N), i: int) {
	r := row_at(t, i)
	if r.prev != 0 do row_at(t, int(r.prev - 1)).next = r.next
	if r.next != 0 { row_at(t, int(r.next - 1)).prev = r.prev } else { t.last = r.prev }
	if r.state == .Finished do t.finishedCount -= 1
	r.state = .Open // for the closing fn, whose handle this is
	r.close(SlabRef{slot = u32(i), gen = r.gen})
	if t.drop != nil do t.drop(&r.value)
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

// Every copy of `h` is dead from here on, whatever the policy says about when
// the object is closed. A handle finished already is left alone.
finishResource :: proc(t: ^ResourceTable($T, $N), h: SlabRef) {
	if !resourceOpen(t, h) do return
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

// The program's end: say what is still open, then close everything, last
// acquired first (a TLS session before the socket under it).
shutdownResources :: proc(t: ^ResourceTable($T, $N)) {
	reportOpenResources(t)
	for t.last != 0 do resource_let_go(t, int(t.last - 1))
	when N == 0 {
		for r in t.grown do free(r)
		delete(t.grown)
		t.grown = nil
		t.len = 0
		t.free = 0
	}
}
