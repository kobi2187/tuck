package tuckrt

// THE SEQ ARENA — small blocks without the general heap's bookkeeping.
//
// Every Seq, str and sum payload the ownership rules allocate and drop goes
// through the context allocator, which is `malloc`/`free` behind Odin's
// heap_allocator_proc: ~60% of a tree-building program's instructions (callgrind).
// This is the same design as the D runtime's tuck_arena.d: one reserved
// address range cut into a segment per size class, so a block's class is
// `(p - base) / SEG` and no block carries a header; a thread-local free list
// per class, so the hot path takes no lock. A thread holds two short lists of a
// class at most: a full one goes to the depot, where any thread finds it, so
// what an actor frees is what the sender allocates next (issue #334), and a
// thread that ends leaves its lists there. Anything the arena does not own
// (big blocks, over-aligned requests, a pointer from before it existed) goes
// to the heap allocator it wraps, and a free is routed by address.
import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:sys/linux"

@(private="file") ARENA_SEG :: 256 * 1024 * 1024
@(private="file") ARENA_MAX :: 4096
@(private="file") ARENA_CLASSES :: 24
@(private="file") arenaClassBytes := [ARENA_CLASSES]int{
	16, 32, 48, 64, 80, 96, 112, 128, 160, 192, 224, 256,
	320, 384, 448, 512, 640, 768, 896, 1024, 1536, 2048, 3072, 4096}

@(private="file") gArenaBase: uintptr
@(private="file") gArenaBump: [ARENA_CLASSES]uintptr
@(private="file") gArenaLock: [ARENA_CLASSES]i32
@(private="file") gArenaClassOf: [ARENA_MAX / 16 + 1]u8
@(private="file") ARENA_HELD :: 64 * 1024   // bytes in a full list, at least 2 blocks

// Lists link their blocks by the first word; the depot links lists by the second
// word of each one's first block.
@(private="file") ArenaHeld :: struct {
	list, spare: rawptr,
	room:        int, // blocks until `list` is full
}
@(private="file") gArenaDepot: [ARENA_CLASSES]rawptr
@(private="file") gArenaEnding: u32
@(private="file", thread_local) tArenaHeld: [ARENA_CLASSES]ArenaHeld
@(private="file", thread_local) tArenaKnown: bool // its lists go to the depot when it ends

foreign import tuck_thread_end_c "system:c"
@(private="file", default_calling_convention = "c")
foreign tuck_thread_end_c {
	pthread_key_create :: proc(key: ^u32, at_end: proc "c" (value: rawptr)) -> i32 ---
	pthread_setspecific :: proc(key: u32, value: rawptr) -> i32 ---
}

@(private="file")
arenaFull :: #force_inline proc "contextless" (c: int) -> int {
	return max(2, ARENA_HELD / arenaClassBytes[c])
}

@(private="file")
arenaAcquire :: proc "contextless" (c: int) {
	for {
		_, ok := intrinsics.atomic_compare_exchange_weak_explicit(&gArenaLock[c], 0, 1, .Acquire, .Relaxed)
		if ok do break
	}
}

@(private="file")
arenaRelease :: proc "contextless" (c: int) {
	intrinsics.atomic_store_explicit(&gArenaLock[c], 0, .Release)
}

@(private="file")
arenaHandIn :: proc "contextless" (c: int, list: rawptr) {
	if list == nil do return
	arenaAcquire(c)
	([^]rawptr)(list)[1] = gArenaDepot[c]
	gArenaDepot[c] = list
	arenaRelease(c)
}

@(private="file")
arenaAtEnd :: proc "c" (value: rawptr) {
	tArenaKnown = false
	for &m, c in tArenaHeld {
		arenaHandIn(c, m.list)
		arenaHandIn(c, m.spare)
		m = {}
	}
}

@(private="file")
arenaMeet :: proc "contextless" () {
	if tArenaKnown do return
	tArenaKnown = true
	pthread_setspecific(gArenaEnding, &tArenaKnown)
}

// The list is empty: the spare one, a list of the depot's, or a new block.
@(private="file")
arenaRefill :: #force_no_inline proc "contextless" (c: int) -> rawptr {
	m := &tArenaHeld[c]
	p := m.spare
	arenaMeet()
	m.spare = nil
	m.room = arenaFull(c)
	arenaAcquire(c)
	if p == nil && gArenaDepot[c] != nil {
		p = gArenaDepot[c]
		gArenaDepot[c] = ([^]rawptr)(p)[1]
	}
	if p != nil {
		m.list = ([^]rawptr)(p)[0]
		m.room = 1
	} else if gArenaBump[c] + uintptr(arenaClassBytes[c]) <= gArenaBase + uintptr((c + 1) * ARENA_SEG) {
		p = rawptr(gArenaBump[c])
		gArenaBump[c] += uintptr(arenaClassBytes[c])
	}
	arenaRelease(c)
	return p
}

// The list is full (or this thread's first): it becomes the spare one, and that goes to the depot.
@(private="file")
arenaSpill :: #force_no_inline proc "contextless" (c: int) {
	m := &tArenaHeld[c]
	arenaMeet()
	arenaHandIn(c, m.spare)
	m^ = ArenaHeld{spare = m.list, room = arenaFull(c)}
}

// Reserve the range and fill the class table. A failed reservation leaves the
// arena off: every request then goes to the heap.
tuckArenaInit :: proc "contextless" () {
	when ODIN_OS == .Linux {
		if gArenaBase != 0 do return
		c := 0
		for i in 0 ..< len(gArenaClassOf) {
			for arenaClassBytes[c] < i * 16 do c += 1
			gArenaClassOf[i] = u8(c)
		}
		p, err := linux.mmap(0, uint(ARENA_SEG) * ARENA_CLASSES, {.READ, .WRITE},
			{.PRIVATE, .ANONYMOUS, .NORESERVE})
		if err != .NONE do return
		for i in 0 ..< ARENA_CLASSES {
			gArenaBump[i] = uintptr(p) + uintptr(i * ARENA_SEG)
		}
		pthread_key_create(&gArenaEnding, arenaAtEnd)
		gArenaBase = uintptr(p)
	}
}

@(private)
inArena :: #force_inline proc "contextless" (p: rawptr) -> bool {
	return gArenaBase != 0 && uintptr(p) - gArenaBase < uintptr(ARENA_SEG * ARENA_CLASSES)
}

// Does offset `off` of class `c`'s segment start a block? A power-of-two class
// is a mask; the others need the remainder.
@(private)
arenaIsStart :: #force_inline proc "contextless" (off, c: int) -> bool {
	cb := arenaClassBytes[c]
	in_seg := off & (ARENA_SEG - 1)
	if cb & (cb - 1) == 0 do return in_seg & (cb - 1) == 0
	return in_seg % cb == 0
}

// How many bytes the arena block starting at `p` holds, or 0 when `p` is not
// the start of one.
@(private)
arenaCapacity :: #force_inline proc "contextless" (p: rawptr) -> int {
	if !inArena(p) do return 0
	off := int(uintptr(p) - gArenaBase)
	c := off / ARENA_SEG
	if !arenaIsStart(off, c) do return 0
	return arenaClassBytes[c]
}

@(private)
arenaTake :: proc "contextless" (size: int) -> rawptr {
	c := int(gArenaClassOf[(size + 15) >> 4])
	m := &tArenaHeld[c]
	p := m.list
	if p == nil do return arenaRefill(c)
	m.list = ([^]rawptr)(p)[0]
	m.room += 1
	return p
}

@(private)
arenaGive :: proc "contextless" (p: rawptr) {
	off := int(uintptr(p) - gArenaBase)
	c := off / ARENA_SEG
	if !arenaIsStart(off, c) do return   // an interior slice: its block's business
	m := &tArenaHeld[c]
	if m.room == 0 do arenaSpill(c)
	([^]rawptr)(p)[0] = m.list
	m.list = p
	m.room -= 1
}

tuckArenaProc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                      old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if size > 0 && size <= ARENA_MAX && alignment <= 16 && gArenaBase != 0 {
			if p := arenaTake(size); p != nil {
				if mode == .Alloc do intrinsics.mem_zero(p, size)
				return ([^]byte)(p)[:size], nil
			}
		}
		return runtime.heap_allocator_proc(nil, mode, size, alignment, old, old_size, loc)
	case .Free:
		if inArena(old) {
			arenaGive(old)
			return nil, nil
		}
		return runtime.heap_allocator_proc(nil, mode, size, alignment, old, old_size, loc)
	case .Resize, .Resize_Non_Zeroed:
		if old == nil || !inArena(old) {
			if old == nil && size > 0 && size <= ARENA_MAX && alignment <= 16 && gArenaBase != 0 {
				return tuckArenaProc(data, .Alloc if mode == .Resize else .Alloc_Non_Zeroed, size, alignment, nil, 0, loc)
			}
			return runtime.heap_allocator_proc(nil, mode, size, alignment, old, old_size, loc)
		}
		capacity := arenaCapacity(old)
		if capacity > 0 && size > 0 && size <= capacity {
			if mode == .Resize && size > old_size do mem.zero(rawptr(uintptr(old) + uintptr(old_size)), size - old_size)
			return ([^]byte)(old)[:size], nil
		}
		fresh, err := tuckArenaProc(data, .Alloc_Non_Zeroed if mode == .Resize_Non_Zeroed else .Alloc, size, alignment, nil, 0, loc)
		if err != nil do return nil, err
		mem.copy(raw_data(fresh), old, min(old_size, size))
		if capacity > 0 do arenaGive(old)
		return fresh, nil
	case .Free_All, .Query_Info:
		return nil, .Mode_Not_Implemented
	case .Query_Features:
		set := (^mem.Allocator_Mode_Set)(old)
		if set != nil do set^ = {.Alloc, .Alloc_Non_Zeroed, .Free, .Resize, .Resize_Non_Zeroed, .Query_Features}
		return nil, nil
	}
	return nil, nil
}

// The context's allocator, when it is the heap or this arena over it: the
// two runtime helpers that look inside heap blocks (str append) ask this.
@(private)
tuckHeapLike :: proc() -> bool {
	p := context.allocator.procedure
	return p == runtime.heap_allocator_proc || p == tuckArenaProc
}

// A block of `n` bytes, NOT zeroed: every caller writes what it reads. The
// arena is called directly when it is the allocator; `make` and `append` go
// through the allocator interface, two calls and a switch per block.
@(private)
tuckBlockNew :: proc(n, alignment: int, allocator: runtime.Allocator) -> []u8 {
	if n <= 0 do return nil
	if n <= ARENA_MAX && alignment <= 16 && gArenaBase != 0 && allocator.procedure == tuckArenaProc {
		if p := arenaTake(n); p != nil do return ([^]u8)(p)[:n]
	}
	bytes, _ := runtime.mem_alloc_non_zeroed(n, alignment, allocator)
	return bytes
}

// Frees a block `allocator` handed out: `mem_free_with_size`, short of the
// allocator interface when the block is the arena's.
@(private)
tuckBlockFree :: proc(p: rawptr, size: int, allocator: runtime.Allocator) {
	if allocator.procedure == tuckArenaProc && inArena(p) {
		arenaGive(p)
		return
	}
	runtime.mem_free_with_size(p, size, allocator)
}
