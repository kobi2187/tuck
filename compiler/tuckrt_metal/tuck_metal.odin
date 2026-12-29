// The Odin runtime on a board (bare-metal roadmap Phase 8): the package
// `tuckrt` a `--board:NAME --odin` build compiles in place of the hosted one
// (compiler/tuckrt). Twin of the Nim metal runtime (tuck_sl.nim,
// tuck_actors_metal.nim, tuck_rt.nim's freestanding branches), which explains
// each piece; this file says the Odin spelling.
//
// No OS underneath: output and exit are the board's (`tuck_board_puts`,
// `tuck_board_exit`, boards/common/), a failed check stops through
// `tuck_fatal` (a PANIC line, then a trap the fault recorder reports),
// interrupts are masked by boards/common/startup_cortex_m.c, and memory is
// picolibc's heap. The VALUE half of the runtime (results, Seq access, checked
// arithmetic, pools, slabs) is the hosted runtime's own tuck_values.odin; the
// failures it calls are defined here.
package tuckrt

import "base:intrinsics"
import "base:runtime"

foreign {
	tuck_board_puts :: proc "c" (s: cstring) ---
	tuck_fatal :: proc "c" (msg: cstring) -> ! ---
	tuck_board_exit :: proc "c" (rc: i32) -> ! ---
	tuck_bind_init :: proc "c" () ---
	tuck_irq_save :: proc "c" () -> u32 ---
	tuck_irq_restore :: proc "c" (saved: u32) ---
	tuck_irq_masked :: proc "c" () -> u32 ---
	tuck_basepri_raise :: proc "c" (level: u32) -> u32 ---
	tuck_basepri_restore :: proc "c" (saved: u32) ---
	tuck_dmb :: proc "c" () ---
	tuck_wfi :: proc "c" () ---
	malloc :: proc "c" (n: uint) -> rawptr ---
	aligned_alloc :: proc "c" (align: uint, n: uint) -> rawptr ---
	realloc :: proc "c" (p: rawptr, n: uint) -> rawptr ---
	free :: proc "c" (p: rawptr) ---
	tuck_bind_count: i32
	tuck_prio_bits: i32
}

// --- stopping ---------------------------------------------------------------

@(private)
fatalBuf: [256]u8

// The one way a metal runtime check stops: `PANIC: msg` on the board's
// console, then a trap the fault recorder reports, so `tuck sim` exits 1.
tuckFatal :: proc "contextless" (parts: ..string) -> ! {
	n := 0
	for p in parts {
		for i in 0 ..< len(p) {
			if n >= len(fatalBuf) - 1 do break
			fatalBuf[n] = p[i]
			n += 1
		}
	}
	fatalBuf[n] = 0
	tuck_fatal(cstring(&fatalBuf[0]))
}

// The value code's failures, in the Nim metal runtime's words. Each carries
// its caller's place in the generated code; the PANIC line names it, and with
// --debug-lines `tuck sim` reads the Tuck line the emitter wrote there.
tuckOutOfBounds :: proc "contextless" (index: int, length: int, op: string,
                                       loc := #caller_location) -> ! {
	tuckFatalAt(loc, "index out of bounds")
}

tuckOverflowTrap :: proc "contextless" (ty: string, op: string, loc := #caller_location) {
	tuckFatalAt(loc, "arithmetic overflow on a [trapping] integer")
}

tuckDivTrap :: proc "contextless" (ty: string, op: string, loc := #caller_location) {
	tuckFatalAt(loc, "division by zero")
}

@(private)
lineBuf: [12]u8

// `msg`, then the place it was found on the next line: `  at FILE:LINE`.
tuckFatalAt :: proc "contextless" (loc: runtime.Source_Code_Location, msg: string) -> ! {
	n := len(lineBuf)
	v := int(loc.line)
	for {
		n -= 1
		lineBuf[n] = u8('0' + v % 10)
		v /= 10
		if v == 0 || n == 0 do break
	}
	if loc.file_path == "" do tuckFatal(msg)
	tuckFatal(msg, "\n  at ", loc.file_path, ":", string(lineBuf[n:]))
}

// A heap copy of a str its new owner frees (tuckrt's twin).
tuckStrOwned :: proc(s: string) -> string {
	b := make([]u8, len(s))
	copy(b, s)
	return string(b)
}

tuckPoolMisuse :: proc(what: string) {
	tuckFatal("TUCK POOL: ", what)
}

tuckResourceMisuse :: proc(table: string, what: string) {
	tuckFatal("TUCK RESOURCE [", table, "]: ", what)
}

// Nothing reads a report on a board: its program does not end.
reportOpenResources :: proc(t: ^ResourceTable($T, $N)) {}

tuckSlabMisuse :: proc(name: string, what: string) {
	tuckFatal("TUCK SLAB [", name, "]: ", what)
}

tuckInvariantFailed :: proc(cond, typeName: string) {
	tuckFatal("Invariant violated on ", typeName, ": ", cond)
}

tuckDepthExceeded :: proc(name: string, limit: int) {
	tuckFatal("Recursion depth exceeded in ", name)
}

// A slab on a board is small: a page is 8 pointers and a chunk 256 bytes, as
// on Nim (a host's 64 KiB chunk would not fit in RAM).
SLAB_LIVE :: i32(-1)
SLAB_PAGE_SHIFT :: 3
SLAB_PAGE_N :: 1 << SLAB_PAGE_SHIFT
SLAB_TOP_N :: 64
SLAB_CHUNK_BYTES :: 256
TUCK_TRACK :: false

// Never-freed cells are not reported on a board (no console to spare at exit).
tuckSlabReport :: proc(s: ^$S) {}

// --- memory -----------------------------------------------------------------

// picolibc's heap, over the region each board.ld leaves between .bss and
// the stack reserve. Running out stops the program rather than handing back
// nil for a caller to write through.
@(private)
heapProc :: proc(allocator_data: rawptr, mode: runtime.Allocator_Mode,
                 size, alignment: int, old_memory: rawptr, old_size: int,
                 location := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		p := alignment > 8 ? aligned_alloc(uint(alignment), uint(size)) : malloc(uint(size))
		if p == nil && size > 0 do tuckFatal("tuck heap exhausted")
		if mode == .Alloc do runtime.mem_zero(p, size)
		return ([^]byte)(p)[:size], nil
	case .Free:
		free(old_memory)
		return nil, nil
	case .Resize, .Resize_Non_Zeroed:
		p := realloc(old_memory, uint(size))
		if p == nil && size > 0 do tuckFatal("tuck heap exhausted")
		if mode == .Resize && size > old_size {
			runtime.mem_zero(rawptr(uintptr(p) + uintptr(old_size)), size - old_size)
		}
		return ([^]byte)(p)[:size], nil
	case .Free_All:
		return nil, .Mode_Not_Implemented
	case .Query_Features:
		return nil, nil
	}
	return nil, .Mode_Not_Implemented
}

tuckHeapAllocator :: proc "contextless" () -> runtime.Allocator {
	return runtime.Allocator{procedure = heapProc, data = nil}
}

// The context a board's entry starts with (it is a C-convention proc, which
// has none): picolibc's heap for every allocation, and an assertion that
// stops like any other check. Built from a zeroed Context rather than
// runtime.default_context(), which installs the default random generator
// (ChaCha8, 1 KB of state), logger and temp allocator: about 6 KB of flash and
// 1 KB of RAM an empty program paid for and nothing on a board calls
// (docs/bare-metal/FOOTPRINT.md, F2). The logger is a no-op.
tuckMetalContext :: proc "contextless" () -> runtime.Context {
	c: runtime.Context
	c.logger = runtime.Logger{procedure = metalLog}
	c.allocator = tuckHeapAllocator()
	c.temp_allocator = tuckHeapAllocator()
	c.assertion_failure_proc = metalAssertFailed
	return c
}

@(private)
metalLog :: proc(data: rawptr, level: runtime.Logger_Level, text: string,
                 options: runtime.Logger_Options, location := #caller_location) {}

@(private)
metalAssertFailed :: proc(prefix, message: string, loc: runtime.Source_Code_Location) -> ! {
	tuckFatal(prefix, ": ", message)
}

// The hosted entry installs a tracking allocator; on a board the heap is the
// heap, and nothing is reported at exit.
tuckTrackAllocator :: proc() -> runtime.Allocator { return tuckHeapAllocator() }
tuckTrackCheck :: proc() {}

// --- frames -----------------------------------------------------------------
//
// Task frames come from one fixed block, as Nim's do (tuck_sl.nim): bumped
// once, then reused through a free list per size, so the high-water mark is
// the live frame count. More live frames than the block holds is a PANIC, not
// a frame that silently never runs (tests/metal/panic_frame_heap.tuck).

TUCK_FRAME_HEAP :: #config(TUCK_FRAME_HEAP, 2048)

@(private)
frameHeap: [TUCK_FRAME_HEAP / 8]u64 // words, so the block is 8-byte aligned
@(private)
frameCursor: int
@(private)
frameFree: [16]rawptr // by size in 8-byte steps, up to 128 bytes
@(private)
frameFreeBig: rawptr // larger frames: a list of {next, size} headers

@(private)
FrameBig :: struct {
	next: rawptr,
	size: int,
}

@(private)
frameAlloc :: proc "contextless" (size: int) -> rawptr {
	need := (size + 7) & ~int(7)
	cls := need / 8
	if cls < len(frameFree) && frameFree[cls] != nil {
		p := frameFree[cls]
		frameFree[cls] = (^rawptr)(p)^
		return p
	}
	if cls >= len(frameFree) {
		prev: ^rawptr = &frameFreeBig
		for b := frameFreeBig; b != nil; b = (^FrameBig)(b).next {
			if (^FrameBig)(b).size == need {
				prev^ = (^FrameBig)(b).next
				return b
			}
			prev = &(^FrameBig)(b).next
		}
	}
	at := (frameCursor + 7) & ~int(7)
	if at + need > TUCK_FRAME_HEAP {
		tuckFatal("tuck frame heap exhausted: more live tasks than its ",
		          "TUCK_FRAME_HEAP bytes hold")
	}
	frameCursor = at + need
	return rawptr(uintptr(&frameHeap) + uintptr(at))
}

@(private)
frameRelease :: proc "contextless" (p: rawptr, size: int) {
	need := (size + 7) & ~int(7)
	cls := need / 8
	if cls < len(frameFree) {
		(^rawptr)(p)^ = frameFree[cls]
		frameFree[cls] = p
	} else {
		(^FrameBig)(p)^ = FrameBig{next = frameFreeBig, size = need}
		frameFreeBig = p
	}
}

// A zeroed frame of type T, from the frame block.
tuckNewFrame :: proc "contextless" ($T: typeid) -> ^T {
	p := frameAlloc(size_of(T))
	runtime.mem_zero(p, size_of(T))
	return (^T)(p)
}

tuckFreeFrame :: proc "contextless" (f: ^$T) {
	frameRelease(rawptr(f), size_of(T))
}

// --- interrupts -------------------------------------------------------------

// `critical:`: PRIMASK saved and masked; exit restores what it found, so a
// nested block or an early return never unmasks inside an outer block.
tuckCriticalEnter :: proc "contextless" () -> u32 { return tuck_irq_save() }
tuckCriticalExit :: proc "contextless" (saved: u32) { tuck_irq_restore(saved) }

// `critical:` with a priority ceiling (bare-metal roadmap 2.4): BASEPRI at
// the ceiling, shifted into the bits the chip implements.
tuckCriticalEnterAt :: proc "contextless" (prio: u32) -> u32 {
	return tuck_basepri_raise(prio << u32(8 - tuck_prio_bits))
}
tuckCriticalExitAt :: proc "contextless" (saved: u32) { tuck_basepri_restore(saved) }

// `bind`: each bound line's priority set and the line enabled (vectors.c,
// generated per board build), once the actors are running and before main.
tuckBindInit :: proc "contextless" () { tuck_bind_init() }

tuckBarrierNow :: proc "contextless" () { tuck_dmb() }

// --- the board's console ------------------------------------------------------

@(private)
putsBuf: [512]u8

// Text to the board's console (semihosting under QEMU, a UART on a board).
tuckPuts :: proc "contextless" (s: string) {
	i := 0
	for i < len(s) {
		n := 0
		for n < len(putsBuf) - 1 && i < len(s) {
			putsBuf[n] = s[i]
			n += 1
			i += 1
		}
		putsBuf[n] = 0
		tuck_board_puts(cstring(&putsBuf[0]))
	}
}

print :: proc(text: string) { tuckPuts(text) }
printLine :: proc(text: string) {
	tuckPuts(text)
	tuckPuts("\n")
}
printError :: proc(text: string) { printLine(text) } // a board has one log

tuckEcho :: proc(x: $T) {
	text := toStr(x)
	printLine(text)
	delete(text)
}

exit :: proc(code: int) -> ! { tuck_board_exit(i32(code & 0xFF)) }

// --- the error policy and stubs (twins of tuck_rt.odin's) ---------------------

tuckReportUnhandled :: proc(code: u32, site: string) {
	digits: [10]u8
	n := len(digits)
	v := code
	for {
		n -= 1
		digits[n] = u8('0' + v % 10)
		v /= 10
		if v == 0 do break
	}
	tuckPuts("TUCK UNHANDLED: error ")
	tuckPuts(string(digits[n:]))
	tuckPuts(" at ")
	tuckPuts(site)
	tuckPuts("\n")
}

tuckUnhandledHook: proc(code: u32, site: string)

tuckRouteUnhandled :: proc(code: u32, site: string) {
	if tuckUnhandledHook != nil {
		tuckUnhandledHook(code, site)
	} else {
		tuckReportUnhandled(code, site)
	}
}

// A stub (`pending:` or `...`) was reached: tuck_rt.nim's tuckPending.
tuckPending :: proc(name: string, route, stop: bool) {
	tuckPuts("TUCK PENDING: ")
	tuckPuts(name)
	tuckPuts(" invoked (not implemented)\n")
	if route do tuckRouteUnhandled(0x29C502AA /* NotImplemented */, name)
	if stop do tuckFatal("TUCK PENDING: stopped at ", name)
}

// --- the system layer (twin of the hosted runtime's) --------------------------

// `lease.release`: the transfer is done and the buffer is the CPU's again. A
// barrier, so what the DMA wrote is what the CPU reads next.
tuckLeaseRelease :: proc "contextless" (lease: u32) { tuck_dmb() }

// The run-time shadow of each part's protocol state: `enter` stores a
// state's code, `x is S` reads it; zero is the protocol's `start`.
tuckPartStates: [64]u8

tuckPartEnter :: proc "contextless" (slot: int, code: int) {
	intrinsics.volatile_store(&tuckPartStates[slot], u8(code))
}

tuckPartIs :: proc "contextless" (slot: int, code: int) -> bool {
	return int(intrinsics.volatile_load(&tuckPartStates[slot])) == code
}

// `lend B to X` / `take B from X`: a buffer changes hands; a barrier.
tuckHandover :: proc "contextless" () { tuck_dmb() }

// The system layer's shares: a slot each, typed at use, inside its `lock`.
tuckShares: [64]i64
