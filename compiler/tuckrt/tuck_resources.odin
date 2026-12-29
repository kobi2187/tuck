// spec 7.4: the resource tables. No OS here, so the hosted runtime and a
// board's (compiler/tuckrt_metal) compile this same file. The report of what is
// still open is each runtime's own.
//
// The table does not hold the objects: a kind's slab does, and a handle is that
// slab's reference (compiler/resource_cells.nim). The table says who is open,
// in what order, acquired where, and which fn closes each.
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

// Closes the object `h` reaches, and frees its cell.
ResourceCloser :: #type proc(h: SlabRef)

// One object of the table, at its cell's own index.
ResourceHeld :: struct {
	h:          SlabRef, // reaches the object: the handle, until `finish`
	close:      ResourceCloser,
	site:       string,  // where it was acquired: the report's whole value
	prev, next: i32,     // the ones acquired before and after it, plus one
	finished:   bool,    // `finish`ed, not closed yet
}

ResourceTable :: struct {
	kind:          string,
	cap:           int, // 0 = it grows; >0 = the bound
	policy:        RtResourcePolicy,
	onFull:        RtOnFull, // only consulted when `cap` > 0
	sweepBatch:    int, // 0 = close every finished one; >0 = that many
	held:          [dynamic]ResourceHeld,
	last:          i32, // the newest, plus one; closed first at the end
	count:         int,
	finishedCount: int,
}

@(private)
resource_room :: proc(t: ^ResourceTable) -> bool {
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
acquireResource :: proc(t: ^ResourceTable, s: ^$S, v: $T, site: string,
                        close: ResourceCloser) -> TuckResult(SlabRef) {
	if !resource_room(t) do return tnone(SlabRef)
	h := slab_fill(s, slab_take(s), v)
	for len(t.held) <= int(h.slot) do append(&t.held, ResourceHeld{})
	t.held[h.slot] = ResourceHeld{h = h, close = close, site = site, prev = t.last}
	if t.last != 0 do t.held[t.last - 1].next = i32(h.slot) + 1
	t.last = i32(h.slot) + 1
	t.count += 1
	return tok(h)
}

// Close one object. It is out of the table's lists first: a closing fn may
// itself acquire and finish.
@(private)
resource_let_go :: proc(t: ^ResourceTable, i: int) {
	e := t.held[i]
	if e.prev != 0 do t.held[e.prev - 1].next = e.next
	if e.next != 0 { t.held[e.next - 1].prev = e.prev } else { t.last = e.prev }
	if e.finished do t.finishedCount -= 1
	t.held[i].finished = false
	e.close(e.h)
	t.count -= 1
}

// Close finished objects, up to `sweepBatch` of them (0 = all).
@(private)
resource_sweep :: proc(t: ^ResourceTable) {
	left := t.sweepBatch if t.sweepBatch > 0 else len(t.held)
	for i in 0 ..< len(t.held) {
		if left == 0 do break
		if t.held[i].finished {
			resource_let_go(t, i)
			left -= 1
		}
	}
}

// Every copy of `h` is stale from here on, whatever the policy says about when
// the object is closed. A handle finished already is left alone.
finishResource :: proc(t: ^ResourceTable, s: ^$S, h: SlabRef) {
	if !tuckSlabLive(s, h) do return
	tuckSlabCellAt(s, h.slot).gen += 1
	resource_finished(t, int(h.slot))
}

@(private)
resource_finished :: proc(t: ^ResourceTable, i: int) {
	t.held[i].h.gen += 1
	t.held[i].finished = true
	t.finishedCount += 1
	switch t.policy {
	case .Strict:
		resource_let_go(t, i)
	case .Lazy:
		// Swept inline, once ~75% of the cap is finished: no thread, no actor.
		if t.cap > 0 && t.finishedCount * 4 >= t.cap * 3 do resource_sweep(t)
	case .Exit:
	}
}

// The program's end: say what is still open, then close everything, last
// acquired first (a TLS session before the socket under it).
shutdownResources :: proc(t: ^ResourceTable) {
	reportOpenResources(t)
	for t.last != 0 do resource_let_go(t, int(t.last - 1))
	delete(t.held)
	t.held = nil
}
