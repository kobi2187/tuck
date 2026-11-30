// compiler/tuckrt/tuck_rt.odin
//
// The Odin backend's runtime, mirroring compiler/tuck_rt.nim's contract:
// TuckResult (the !T/?T carrier), saturating arithmetic, bump arenas, object
// pools, mailboxes, and the stdlib externs std/*.tuck declares.
//
// Generated Odin imports this as `rt`, so every entry point here is what
// codegen_odin.nim emits as `rt.<name>`.
//
// Actors each get an OS thread (tuck_coro.odin), so the mailbox IS locked —
// see MailboxLock there. Tasks remain coroutines on main's thread.
package tuckrt

import "core:fmt"
import "core:math"
import "core:os"
import "core:c/libc"
import "core:slice"
import "core:strconv"
import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:strings"
import "core:sys/linux"
import "core:time"
import "core:crypto"

// !T is a result, ?T is an option: absence is a first-class state, not a
// reserved error code. !T uses Ok/Err, ?T uses Ok/Absent, !?T may be any.
TuckStatus :: enum u8 {
	Ok,
	Err,
	Absent,
}

// Payload for a fn returning `!void` — Odin has no empty tuple type.
TuckUnit :: struct {}

TuckResult :: struct($T: typeid) {
	status: TuckStatus,
	err:    u16, // app-wide error code; meaningful only when status == .Err
	value:  T,
}

ok :: proc(r: TuckResult($T)) -> bool {
	return r.status == .Ok
}

tok :: proc(v: $T) -> TuckResult(T) {
	return TuckResult(T){status = .Ok, value = v}
}

tokVoid :: proc() -> TuckResult(TuckUnit) {
	return TuckResult(TuckUnit){status = .Ok}
}

terr :: proc($T: typeid, code: u16) -> TuckResult(T) {
	return TuckResult(T){status = .Err, err = code}
}

tnone :: proc($T: typeid) -> TuckResult(T) {
	return TuckResult(T){status = .Absent}
}

// `?` propagation: forward failure OR absence unchanged (status-preserving)
tfwd :: proc($T: typeid, status: TuckStatus, err: u16) -> TuckResult(T) {
	return TuckResult(T){status = status, err = err}
}

tuckReportUnhandled :: proc(code: u16, site: string) {
	fmt.eprintfln("TUCK UNHANDLED: error %d at %s", code, site)
}

// The application's `on unhandled`, registered by its @(init) proc. A partial
// library's shortcut sites reach it through tuckRouteUnhandled: the library cannot
// import the application (ruling 2026-11-22).
tuckUnhandledHook: proc(code: u16, site: string)

tuckRouteUnhandled :: proc(code: u16, site: string) {
	if tuckUnhandledHook != nil {
		tuckUnhandledHook(code, site)
	} else {
		tuckReportUnhandled(code, site)
	}
}

// Same FNV-1a fold as tuck_rt.nim's errCode and the emitter's odinErrCode:
// stable across builds and backends, no tables.
errCode :: proc(name: string) -> u16 {
	h: u32 = 2166136261
	for c in transmute([]u8)name {
		h = (h ~ u32(c)) * 16777619
	}
	return u16((h ~ (h >> 16)) & 0xFFFF)
}

// A heap copy of a str the caller will own. Emitted where the ownership
// pass needs a LITERAL to be freeable: a local that frees its old value at
// each overwrite cannot start from static storage (analysis_ownership, step 5).
tuckStrOwned :: proc(s: string) -> string {
	return strings.clone(s)
}

// The text of a float: ONE rule on every backend (A67), written out the same
// in tuck_rt.nim, which explains it. Digits from C's snprintf and strtod;
// the layout is Python's `repr`.
@(private)
tuck_float_layout :: proc(neg: bool, digits_in: string, exp: int) -> string {
	digits := digits_in
	for len(digits) > 1 && digits[len(digits) - 1] == '0' {
		digits = digits[:len(digits) - 1]
	}
	n := len(digits)
	b := strings.builder_make()
	if neg { strings.write_byte(&b, '-') }
	if exp >= -4 && exp < 16 {
		if exp >= 0 {
			if n <= exp + 1 {
				strings.write_string(&b, digits)
				for _ in 0 ..< exp + 1 - n { strings.write_byte(&b, '0') }
				strings.write_string(&b, ".0")
			} else {
				strings.write_string(&b, digits[:exp + 1])
				strings.write_byte(&b, '.')
				strings.write_string(&b, digits[exp + 1:])
			}
		} else {
			strings.write_string(&b, "0.")
			for _ in 0 ..< -exp - 1 { strings.write_byte(&b, '0') }
			strings.write_string(&b, digits)
		}
	} else {
		strings.write_string(&b, digits[:1])
		if n > 1 {
			strings.write_byte(&b, '.')
			strings.write_string(&b, digits[1:])
		}
		e := exp < 0 ? -exp : exp
		strings.write_string(&b, exp < 0 ? "e-" : "e+")
		if e < 10 { strings.write_byte(&b, '0') }
		strings.write_int(&b, e)
	}
	return strings.to_string(b)
}

tuck_float_text :: proc(x: f64, single: bool) -> string {
	if x != x { return strings.clone("nan") }
	if math.is_inf(x, 1) { return strings.clone("inf") }
	if math.is_inf(x, -1) { return strings.clone("-inf") }
	neg := math.sign_bit(x)
	if x == 0 { return strings.clone(neg ? "-0.0" : "0.0") }
	buf: [64]u8
	for p in 0 ..= 17 {
		libc.snprintf(cast([^]libc.char)&buf[0], 64, "%.*e", i32(p), x)
		back := f64(libc.strtod(cstring(&buf[0]), nil))
		if (single && f32(back) == f32(x)) || (!single && back == x) { break }
	}
	text := string(cstring(&buf[0]))
	digits := strings.builder_make()
	defer strings.builder_destroy(&digits)
	i := 0
	if text[i] == '-' { i += 1 }
	for i < len(text) && text[i] != 'e' {
		if text[i] != '.' { strings.write_byte(&digits, text[i]) }
		i += 1
	}
	exp, _ := strconv.parse_int(text[i + 1:])
	return tuck_float_layout(neg, strings.to_string(digits), exp)
}

toStr :: proc(value: $T) -> string {
	// cstring is a bare char* from C: aprint would format the POINTER, not
	// the text. Odin's string(cstr) walks to the NUL and copies, which is
	// what crossing the FFI boundary into a Tuck string has to mean.
	when T == cstring {
		return strings.clone(string(value))
	} else when T == f64 {
		return tuck_float_text(value, false)
	} else when T == f32 {
		return tuck_float_text(f64(value), true)
	} else when intrinsics.type_is_integer(T) && size_of(T) <= 8 {
		return tuckIntText(i128(value))
	} else {
		return fmt.aprint(value)
	}
}

// An integer as decimal text, without fmt's machinery (a format-spec walk and
// a builder per call: a fifth of a program that builds names from numbers).
// i128 holds every integer width up to 64 bits, signed or not.
tuckIntText :: proc(v: i128) -> string {
	buf: [40]u8
	i := len(buf)
	neg := v < 0
	u := u128(-v if neg else v)
	if u == 0 {
		i -= 1
		buf[i] = '0'
	}
	for u > 0 {
		i -= 1
		buf[i] = u8('0' + u % 10)
		u /= 10
	}
	if neg {
		i -= 1
		buf[i] = '-'
	}
	n := len(buf) - i
	out := make([]u8, n)
	copy(out, buf[i:])
	return string(out)
}

tuckConcat :: proc(a, b: string) -> string {
	return strings.concatenate({a, b})
}

// glibc's answer to "how big is this block really": a string's spare capacity
// is read off its allocation, never remembered beside it, so it cannot go stale.
foreign import tuck_malloc_c "system:c"
@(default_calling_convention = "c")
foreign tuck_malloc_c {
	malloc_usable_size :: proc(ptr: rawptr) -> uint ---
}

// How many bytes the heap block under `s` can hold from `s`'s first byte on,
// or -1 when that cannot be known (not the plain heap allocator, or nothing
// allocated). The heap allocator keeps the block's own start just before the
// bytes it hands out (base:runtime heap_allocator_proc).
@(private)
tuckStrRoom :: proc(s: string) -> int {
	if raw_data(s) == nil || !tuckHeapLike() do return -1
	if inArena(raw_data(s)) do return arenaCapacity(raw_data(s)) // 0 for an interior slice: no room
	base := ([^]rawptr)(raw_data(s))[-1]
	return int(malloc_usable_size(base)) - int(uintptr(raw_data(s)) - uintptr(base))
}

// `s += t` on a str its body owns (the ownership rules decided it): the new
// bytes replace the old. An Odin string has no capacity, so growth gives it
// some: a new block of twice what is needed, sliced to the string's length —
// the heap frees by pointer, so the slack goes with it — and an append that
// fits writes into the slack. A loop of `s = s + x` was quadratic (#93):
// 1.5s for 200k appends where Nim and D took 11ms.
tuckStrAppend :: proc(s: ^string, t: string) {
	if len(t) == 0 do return
	old := s^
	n := len(old)
	need := n + len(t)
	if tuckStrRoom(old) >= need {
		buf := ([^]u8)(raw_data(old))
		copy(buf[n:need], t)
		s^ = string(buf[:need])
		return
	}
	if tuckHeapLike() {
		grown, err := make([]u8, max(2 * need, 32))
		if err == nil {
			copy(grown, old)
			copy(grown[n:], t)
			if raw_data(old) != nil { delete(old) }
			s^ = string(grown[:need])
			return
		}
	}
	s^ = strings.concatenate({old, t})
	if raw_data(old) != nil { delete(old) }
}

// Bit operations. Tuck has no bitwise OPERATORS — `|` is already sum-variant
// syntax and a word operator is refused (TK-PA11) — so these are ordinary
// postfix calls declared in std/bits.tuck, the same shape std/seq.tuck uses
// for at/setAt. Everything that wants bits is written against them.
bitAnd :: proc(a, b: u64) -> u64 { return a & b }
bitOr :: proc(a, b: u64) -> u64 { return a | b }
bitXor :: proc(a, b: u64) -> u64 { return a ~ b }
bitNot :: proc(a: u64) -> u64 { return ~a }

// A shift at or past the width is 0, not undefined — C leaves `x << 64`
// undefined and each backend inherits that, so the guard lives here.
shiftLeft :: proc(a: u64, by: int) -> u64 {
	if by >= 64 || by < 0 { return 0 }
	return a << u64(by)
}

shiftRight :: proc(a: u64, by: int) -> u64 {
	if by >= 64 || by < 0 { return 0 }
	return a >> u64(by)
}

popCount :: proc(a: u64) -> int { return int(intrinsics.count_ones(a)) }
leadingZeros :: proc(a: u64) -> int { return int(intrinsics.count_leading_zeros(a)) }
trailingZeros :: proc(a: u64) -> int { return int(intrinsics.count_trailing_zeros(a)) }
rotateLeft :: proc(a: u64, by: int) -> u64 {
	n := u64(by) & 63
	if n == 0 { return a }
	return (a << n) | (a >> (64 - n))
}
rotateRight :: proc(a: u64, by: int) -> u64 {
	n := u64(by) & 63
	if n == 0 { return a }
	return (a >> n) | (a << (64 - n))
}
byteSwap :: proc(a: u64) -> u64 { return intrinsics.byte_swap(a) }

// seq access. Bounds are a PRECONDITION: violating one is a program error,
// not an error value the caller matches.
// `xs[i]` bracket sugar lowers to tuckAt/tuckSetAt, NOT to std/seq's
// `at` — brackets are grammar, so they must work without `import seq`,
// and the reserved `tuck` prefix keeps them clear of a user's own `at`.
// std/seq.tuck's `at`/`setAt` stay as the explicit spelling, delegating.
// Each comes in a SLICE and a DYNAMIC form, grouped. Tuck's `Seq[T]` emits as
// `[dynamic]T`, and while Odin converts a dynamic array to a slice implicitly
// in an ordinary call, it will NOT do so while inferring `$T` — `xs[0]` on a
// Seq field reported "Cannot determine polymorphic type from parameter:
// '[dynamic]int' to '[]$T'". So reading a Seq by index did not compile on this
// backend at all; nothing in the corpus indexed one.
// A Tuck `Seq` assignment COPIES. Odin's `[dynamic]T` assignment copies the
// HEADER, so both names then view one buffer and `b[0] = 99` writes `a[0]`.
// Verified divergent: the same program exits 1 on Nim and D and 99 here.
// lowering_seqcopy marks the sites; this is what the emitter prints there.
//
// Bulk, not element-by-element. This copied with `reserve` + an `append` per
// element — a call and a capacity check per item, where the whole point is
// one contiguous move.
//
// The win it is worth TODAY is modest, and the reason is worth writing down.
// Measured on 200_000 copies of a 1024-element ladder (the matching engine's
// real shape):
//
//   copies freed, one block reused : append 198ms, bulk 49ms   -> 4.1x
//   copies never freed (EV-12)     : append 245ms, bulk 195ms  -> 1.26x
//
// Nothing here frees, so every copy is a fresh page-faulting allocation and
// the ALLOCATOR dominates, not the copy loop. On the matching engine that
// shows up as roughly 10%, not 4x. The full win is gated behind EV-12: fix
// the leak so memory is reused, and the copy method becomes the cost that
// matters. The two are multiplicative, which is also the order to do them
// in.
// --- allocation tracking, for proving a free is right ------------------------
//
// This backend has no collector, so every heap value it copies is live until
// the process exits (KNOWN-BUGS-EVENTS.md EV-12, issue #77). Inserting frees
// is the fix, and the failure mode of getting one wrong is a use-after-free
// or a double free — silent, and far worse than the leak it replaces.
//
// So the frees get a harness before they get written. `-define:TUCK_TRACK=true`
// routes every allocation through Odin's tracking allocator and prints, at
// exit, what leaked AND what was freed wrongly. Off by default: it costs a
// map insert per allocation, which is exactly the thing being measured.
//
// The report is called EXPLICITLY from the entry point rather than deferred.
// `os.exit` is `_exit` — it runs no defers and no finalizers, which is the
// same reason the resource registry closes its tables by hand there.
TUCK_TRACK :: #config(TUCK_TRACK, false)

when TUCK_TRACK {
	gTrack: mem.Tracking_Allocator
	gTrackReady: bool
}

tuckTrackAllocator :: proc() -> mem.Allocator {
	// RETURNS the allocator rather than installing it, because Odin's
	// `context` is an implicit per-proc copy: assigning `context.allocator`
	// in here would rebind this proc's context and nothing else. The entry
	// point assigns what this hands back, which is the only place the
	// assignment reaches the rest of the program.
	//
	// With tracking off it hands back the context's own allocator, so the
	// emitted line is unconditional and no `when` leaks into generated code.
	when TUCK_TRACK {
		// ONCE. Every actor thread calls this too — it gets a fresh context
		// and would otherwise re-init the tracker, wiping what main and the
		// other threads had recorded. No lock is needed because the entry
		// point calls this on its first line, before any actor exists.
		if !gTrackReady {
			mem.tracking_allocator_init(&gTrack, context.allocator)
			// A bad free PANICS by default, which is the right loudness for
			// the mistake this exists to catch — but the panic would pre-empt
			// the report, so it is downgraded to recording and the exit code
			// carries the verdict instead.
			gTrack.bad_free_callback = nil
			gTrackReady = true
		}
		return mem.tracking_allocator(&gTrack)
	} else {
		tuckArenaInit()
		return mem.Allocator{procedure = tuckArenaProc, data = nil}
	}
}

// The allocator for the runtime's OWN structures that live as long as the
// program: the scheduler's queue, the event loop's table, an actor's slot and
// thread. They are never handed back, because an actor is a daemon nothing
// joins, so under TUCK_TRACK every actor program "leaked" them and a real
// leak hid behind the noise. They come from the allocator tracking wraps,
// and the report names only what the program itself lost. Without tracking
// this is the context's own allocator.
tuckRuntimeAllocator :: proc() -> mem.Allocator {
	when TUCK_TRACK {
		if gTrackReady { return gTrack.backing }
	}
	return context.allocator
}

tuckTrackCheck :: proc() {
	// EXITS here rather than handing a count back for the entry point to act
	// on. The emitted call must not mention `os`: Odin errors on an unused
	// import, so the generated header carries `core:os` only when the program
	// itself needed it — and a `fn main() -> void` does not. Emitting
	// `os.exit(90)` made every such program fail to compile.
	tuckSlReleaseWorkers() // pooled helper stacks are not leaks (#216)
	if tuckTrackReport() > 0 { os.exit(90) }
}

tuckTrackReport :: proc() -> int {
	// Returns the number of faults, so a test can assert on an exit code
	// rather than parse output.
	when TUCK_TRACK {
		faults := 0
		if len(gTrack.allocation_map) > 0 {
			total := 0
			for _, entry in gTrack.allocation_map { total += entry.size }
			fmt.eprintf("TUCK-ALLOC leaked %v allocation(s), %v bytes (peak %v)\n",
			            len(gTrack.allocation_map), total,
			            gTrack.peak_memory_allocated)
			// WHERE, not only how much: a count says a leak exists, and
			// triaging one by bisecting the program is the slow way to learn
			// what the allocator already recorded. Capped, so a loop that
			// leaks a million cells still prints a readable report.
			shown := 0
			for _, entry in gTrack.allocation_map {
				if shown == 20 {
					fmt.eprintf("  ...\n")
					break
				}
				fmt.eprintf("  %v bytes at %v\n", entry.size, entry.location)
				shown += 1
			}
			faults += len(gTrack.allocation_map)
		}
		// A bad free is the failure mode that matters: it means an emitted
		// `delete` reached memory that was not ours, or was already gone.
		if len(gTrack.bad_free_array) > 0 {
			fmt.eprintf("TUCK-ALLOC %v BAD FREE(S) - a delete was wrong\n",
			            len(gTrack.bad_free_array))
			for bf in gTrack.bad_free_array {
				fmt.eprintf("  bad free of %v at %v\n", bf.memory, bf.location)
			}
			faults += len(gTrack.bad_free_array)
		}
		return faults
	} else {
		return 0
	}
}

// A Seq built from its elements: one allocation of exactly their count (a
// compound literal is a make and an append for each element). The elements
// come as a fixed array, so each converts to the element type where it is
// written (a variant to its sum) and none is passed through a variadic.
tuckSeqFrom :: proc(items: [$N]$T) -> [dynamic]T {
	items := items
	bytes, _ := runtime.mem_alloc_non_zeroed(N * size_of(T), align_of(T), context.allocator)
	runtime.mem_copy_non_overlapping(raw_data(bytes), &items, N * size_of(T))
	return transmute([dynamic]T)runtime.Raw_Dynamic_Array{
		data = raw_data(bytes), len = N, cap = N, allocator = context.allocator,
	}
}

tuckSeqCopy :: proc(items: [dynamic]$T) -> [dynamic]T {
	// One allocation of exactly the elements, which are all overwritten at once:
	// `resize` was a realloc and a zero-fill first (11% of fannkuch on Odin).
	n := len(items)
	out: [dynamic]T
	if n == 0 { return out }
	bytes, _ := runtime.mem_alloc_non_zeroed(n * size_of(T), align_of(T), context.allocator)
	runtime.mem_copy_non_overlapping(raw_data(bytes), raw_data(items), n * size_of(T))
	return transmute([dynamic]T)runtime.Raw_Dynamic_Array{
		data = raw_data(bytes), len = n, cap = n, allocator = context.allocator,
	}
}

// RULE G, the glue: what dropping and copying a value of any type means,
// read off Odin's own type info, so one walk serves every type a program
// declares. The compiler prints `delete`/`tuckSeqCopy` for a Seq of plain
// values and calls these for everything else (a Seq whose elements own
// storage, a record, a sum, a `?T`/`!T`, a str inside any of them).
//
// What a value owns: the buffer of each `[dynamic]` and of each `string`
// inside it, at any depth (a recursive sum's box is a one-element
// `[dynamic]`). Nothing else is followed: a pointer, a slice, a `cstring`
// or a proc is never owned. Every `string` an owned value holds is on the
// heap: a literal is copied before it is stored (cpStatic).

tuckHasHeap :: proc(ti: ^runtime.Type_Info) -> bool {
	// Does a value of this type own a buffer anywhere? A `[dynamic]` always
	// does, and is not looked into, so a recursive type ends here.
	base := runtime.type_info_base(ti)
	if base == nil do return false
	#partial switch v in base.variant {
	case runtime.Type_Info_String:
		return !v.is_cstring
	case runtime.Type_Info_Dynamic_Array:
		return true
	case runtime.Type_Info_Array:
		return tuckHasHeap(v.elem)
	case runtime.Type_Info_Enumerated_Array:
		return tuckHasHeap(v.elem)
	case runtime.Type_Info_Struct:
		for i in 0 ..< int(v.field_count) {
			if tuckHasHeap(v.types[i]) do return true
		}
	case runtime.Type_Info_Union:
		for t in v.variants {
			if tuckHasHeap(t) do return true
		}
	}
	return false
}

tuckUnionVariant :: proc(p: rawptr, u: runtime.Type_Info_Union) -> ^runtime.Type_Info {
	// The variant a union value holds, or nil when it holds none.
	if len(u.variants) == 0 || u.tag_type == nil do return nil
	at := rawptr(uintptr(p) + u.tag_offset)
	tag: i64
	switch u.tag_type.size {
	case 1: tag = i64((^u8)(at)^)
	case 2: tag = i64((^u16)(at)^)
	case 4: tag = i64((^u32)(at)^)
	case:   tag = i64((^u64)(at)^)
	}
	if !u.no_nil {
		if tag == 0 do return nil
		tag -= 1
	}
	if tag < 0 || int(tag) >= len(u.variants) do return nil
	return u.variants[tag]
}

tuckDropAt :: proc(p: rawptr, ti: ^runtime.Type_Info) {
	// Frees everything the value at `p` owns, depth first.
	base := runtime.type_info_base(ti)
	if p == nil || base == nil do return
	#partial switch v in base.variant {
	case runtime.Type_Info_String:
		if v.is_cstring do return
		// A `""` literal has no data; an empty string that has some was
		// allocated (`clone_from_bytes` keeps room for a NUL) and is freed.
		s := (^runtime.Raw_String)(p)
		if s.data != nil do runtime.mem_free_with_size(s.data, s.len, context.allocator)
		s^ = {}
	case runtime.Type_Info_Dynamic_Array:
		a := (^runtime.Raw_Dynamic_Array)(p)
		if a.data == nil do return
		if tuckHasHeap(v.elem) {
			for i in 0 ..< a.len {
				tuckDropAt(rawptr(uintptr(a.data) + uintptr(i * v.elem_size)), v.elem)
			}
		}
		runtime.mem_free_with_size(a.data, a.cap * v.elem_size, a.allocator)
		a^ = {}
	case runtime.Type_Info_Array:
		for i in 0 ..< v.count {
			tuckDropAt(rawptr(uintptr(p) + uintptr(i * v.elem_size)), v.elem)
		}
	case runtime.Type_Info_Enumerated_Array:
		for i in 0 ..< v.count {
			tuckDropAt(rawptr(uintptr(p) + uintptr(i * v.elem_size)), v.elem)
		}
	case runtime.Type_Info_Struct:
		for i in 0 ..< int(v.field_count) {
			tuckDropAt(rawptr(uintptr(p) + v.offsets[i]), v.types[i])
		}
	case runtime.Type_Info_Union:
		tuckDropAt(p, tuckUnionVariant(p, v))
	}
}

tuckCopyAt :: proc(p: rawptr, ti: ^runtime.Type_Info) {
	// `p` holds a bitwise copy of a value: gives it its own copy of every
	// buffer it shares with the original, depth first.
	base := runtime.type_info_base(ti)
	if p == nil || base == nil do return
	#partial switch v in base.variant {
	case runtime.Type_Info_String:
		if v.is_cstring do return
		s := (^string)(p)
		if len(s^) == 0 {
			(^runtime.Raw_String)(p)^ = {}
		} else {
			s^ = strings.clone(s^)
		}
	case runtime.Type_Info_Dynamic_Array:
		a := (^runtime.Raw_Dynamic_Array)(p)
		n := a.len
		src := a.data
		a^ = {}
		if n == 0 do return
		bytes, _ := runtime.mem_alloc(n * v.elem_size, v.elem.align, context.allocator)
		runtime.mem_copy_non_overlapping(raw_data(bytes), src, n * v.elem_size)
		a^ = {data = raw_data(bytes), len = n, cap = n, allocator = context.allocator}
		if tuckHasHeap(v.elem) {
			for i in 0 ..< n {
				tuckCopyAt(rawptr(uintptr(a.data) + uintptr(i * v.elem_size)), v.elem)
			}
		}
	case runtime.Type_Info_Array:
		for i in 0 ..< v.count {
			tuckCopyAt(rawptr(uintptr(p) + uintptr(i * v.elem_size)), v.elem)
		}
	case runtime.Type_Info_Enumerated_Array:
		for i in 0 ..< v.count {
			tuckCopyAt(rawptr(uintptr(p) + uintptr(i * v.elem_size)), v.elem)
		}
	case runtime.Type_Info_Struct:
		for i in 0 ..< int(v.field_count) {
			tuckCopyAt(rawptr(uintptr(p) + v.offsets[i]), v.types[i])
		}
	case runtime.Type_Info_Union:
		tuckCopyAt(p, tuckUnionVariant(p, v))
	}
}

// A value of a numeric, boolean, enum, pointer or rune type owns no buffer, so
// dropping or copying one is nothing. Decided where the type is known (compile
// time) rather than by walking its type information at run time: `tuckSetAt`
// dropped the element it replaced, and for a Seq of ints that walk was 42% of
// fannkuch's instructions (1M calls). The test is written out in each, because
// Odin only takes intrinsics directly in a `when` condition.

tuckDrop :: proc(value: $T) {
	// Drops what `value` owns. By value, so a parameter can be dropped too:
	// the copy shares every buffer it frees.
	when !(intrinsics.type_is_numeric(T) || intrinsics.type_is_boolean(T) ||
		intrinsics.type_is_enum(T) || intrinsics.type_is_pointer(T) ||
		intrinsics.type_is_rune(T) || T == rawptr) {
		if !tuckTypeOwns(T) { return }
		v := value
		tuckDropAt(rawptr(&v), type_info_of(T))
	}
}

tuckCopy :: proc(value: $T) -> T {
	// A copy of `value` that shares no buffer with it.
	when intrinsics.type_is_numeric(T) || intrinsics.type_is_boolean(T) ||
		intrinsics.type_is_enum(T) || intrinsics.type_is_pointer(T) ||
		intrinsics.type_is_rune(T) || T == rawptr {
		return value
	} else {
		if !tuckTypeOwns(T) { return value }
		out := value
		tuckCopyAt(rawptr(&out), type_info_of(T))
		return out
	}
}

// Can a value of `T` own a buffer anywhere inside it? Answered once per type:
// the `@(static)` cells are per instantiation of this polymorphic procedure, so
// the first drop of a `T` walks its type information and every later one is two
// loads. A struct of ints (a table's entries, a VM instruction) owns nothing,
// and dropping one used to be the whole type-information walk each time.
tuckTypeOwns :: proc($T: typeid) -> bool {
	@(static) known: bool
	@(static) owns: bool
	if !known {
		owns = tuckHasHeap(type_info_of(T))
		known = true
	}
	return owns
}

// A bounds PRECONDITION broken: the same words as Nim and D, exit 1, and a
// real check — `assert` gave 132 and is gone under -disable-assert (audit Y3).
tuckOutOfBounds :: proc "contextless" (index: int, length: int, op: string) -> ! {
	context = runtime.default_context()
	fmt.eprintln(op, ": index ", index, " out of bounds for seq of length ", length, sep = "")
	os.exit(1)
}

tuckAt_slice :: proc(items: []$T, index: int) -> T {
	if index < 0 || index >= len(items) { tuckOutOfBounds(index, len(items), "at") }
	return items[index]
}

tuckAt_dyn :: proc(items: [dynamic]$T, index: int) -> T {
	return tuckAt_slice(items[:], index)
}

tuckAt :: proc{tuckAt_slice, tuckAt_dyn}

at :: proc{tuckAt_slice, tuckAt_dyn}

tuckSetAt_slice :: proc(items: []$T, index: int, value: T) {
	// The container owns its elements (rule G): the one replaced is dropped.
	// `value` is evaluated before the call, so it may read the old element.
	if index < 0 || index >= len(items) { tuckOutOfBounds(index, len(items), "setAt") }
	old := items[index]
	items[index] = value
	tuckDrop(old)
}

tuckSetAt_dyn :: proc(items: [dynamic]$T, index: int, value: T) {
	tuckSetAt_slice(items[:], index, value)
}

tuckSetAt :: proc{tuckSetAt_slice, tuckSetAt_dyn}

setAt :: proc{tuckSetAt_slice, tuckSetAt_dyn}

// `Array[N, T]` needs its OWN pair, separate from tuckAt/tuckSetAt above.
// core.array's `at`/`setAt` cannot be plain Tuck functions using `items[i]`:
// the bracket-index dispatch routes to whatever `fn at` is in scope, which —
// inside `at`'s OWN body — is `at` itself. A Tuck-body `at` for Array[N, T]
// self-recurses infinitely rather than indexing. std/seq.tuck's `at`/`setAt`
// dodge this because THIS proc, not a Tuck fn, is what the bracket actually
// lowers to; core.array's `at`/`setAt` must be `extern` declarations bound
// to these, with no Tuck body to recurse in — same shape, one container over.
tuckArrayAt :: proc(items: [$N]$T, index: int) -> T {
	if index < 0 || index >= N { tuckOutOfBounds(index, N, "at") }
	return items[index]
}

tuckArraySetAt :: proc(items: ^[$N]$T, index: int, value: T) {
	if index < 0 || index >= N { tuckOutOfBounds(index, N, "setAt") }
	old := items[index]
	items[index] = value
	tuckDrop(old)
}

// Value semantics: allocates its own backing array rather than growing
// `items` in place, so `items`'s own backing store is never shared with
// (and never mutated through) the result — a plain-value append on a
// [dynamic]T copy would still share the source memory below capacity.
getLength :: proc(x: $T) -> int { return len(x) }

// `==` on two Seqs: same length and equal elements. Odin will not compare a
// dynamic array with `==`.
tuckSeqEq :: proc(a, b: [dynamic]$T) -> bool {
	if len(a) != len(b) { return false }
	for i in 0 ..< len(a) {
		if a[i] != b[i] { return false }
	}
	return true
}

count :: proc(items: [dynamic]$T) -> int { return len(items) }

byteCount :: proc(t: string) -> int { return len(t) }

fromBytes :: proc(bytes: [dynamic]u8) -> string {
	return strings.clone_from_bytes(bytes[:])
}

byteAt :: proc(t: string, index: int) -> u8 {
	if index < 0 || index >= len(t) { tuckOutOfBounds(index, len(t), "byteAt") }
	return t[index]
}

parseFloat :: proc(t: string) -> TuckResult(f64) {
	// Absent, not an error: "that text is not a number" has a legitimate no.
	v, ok := strconv.parse_f64(t)
	if !ok { return tnone(f64) }
	return tok(v)
}

joinStr :: proc(parts: [dynamic]string, sep: string) -> string {
	// One pass — `acc = concat(acc, part)` in a loop is O(n^2).
	return strings.join(parts[:], sep)
}

push :: proc(items: [dynamic]$T, value: T) -> [dynamic]T {
	// A new seq that shares nothing with `items`: its elements are copied
	// too (a str or a nested seq element would otherwise be freed twice,
	// once with each seq).
	result := tuckCopy(items)
	append(&result, value)
	return result
}

charAt :: proc(s: string, index: int) -> string {
	if index < 0 || index >= len(s) { tuckOutOfBounds(index, len(s), "charAt") }
	return strings.clone(string([]u8{s[index]}))
}

containsChar :: proc(s: string, ch: string) -> bool {
	return strings.contains(s, ch)
}

splitLines :: proc(s: string) -> [dynamic]string {
	// Every line is its own copy: an extern's result is fresh (it never
	// views an argument it does not declare `[view: x]`), so the caller
	// owns, and frees, each one.
	lines, _ := strings.split_lines(s)
	defer delete(lines)
	result := make([dynamic]string, len(lines))
	for line, i in lines do result[i] = strings.clone(line)
	return result
}

ord :: proc(ch: string) -> int {
	if len(ch) == 0 { tuckOutOfBounds(0, 0, "ord") }
	return int(ch[0])
}

// `[saturating]` (spec 4.1): clamp at the type's bounds instead of wrapping.
// VALUE SEMANTICS, not an assertion — never stripped in release, because
// removing it would change results. Runs on a wider intermediate so a chain
// clamps once against the final value rather than at every operator.
tuckSat :: proc($T: typeid, v: u64) -> T {
	return v > u64(max(T)) ? max(T) : T(v)
}

// Checked arithmetic on a narrow integer (issue #16, step 3): `+ - *` with the
// overflow policy the author's type chose — trap (the default), wrap, or
// saturate. Value semantics, so never stripped in a release build.
OvOp :: enum { Add, Sub, Mul }
OvPolicy :: enum { Trap, Wrap, Sat }

// Contextless, because arithmetic is emitted inside callbacks with a foreign
// calling convention (a `"c"` proc has no Odin `context`); the trap makes the
// context it needs itself.
tuckOverflowTrap :: proc "contextless" (ty: string, op: string) {
	context = runtime.default_context()
	fmt.eprintln("Arithmetic overflow on ", ty, ": ", op, sep = "")
	os.exit(1)
}

// Integer `/i` or `%` by zero stops at the site with exit 1, as an overflow
// trap does, on every backend (audit Y2: Odin died on SIGILL, exit 132).
tuckDivTrap :: proc "contextless" (ty: string, op: string) {
	context = runtime.default_context()
	fmt.eprintln("Division by zero on ", ty, ": ", op, sep = "")
	os.exit(1)
}

// `a /i b`, truncating; the minimum divided by -1 faults on the host, so it
// stops as an overflow.
tuckDivI :: #force_inline proc "contextless" (a, b: $T, tn: string) -> T
	where intrinsics.type_is_integer(T) {
	if b == 0 { tuckDivTrap(tn, "/i") }
	when intrinsics.type_is_unsigned(T) == false {
		if b == -1 && a == min(T) { tuckOverflowTrap(tn, "/i") }
	}
	return a / b
}

// `a % b`; the minimum mod -1 is 0, which the host's divide faults on.
tuckModI :: #force_inline proc "contextless" (a, b: $T, tn: string) -> T
	where intrinsics.type_is_integer(T) {
	if b == 0 { tuckDivTrap(tn, "%") }
	when intrinsics.type_is_unsigned(T) == false {
		if b == -1 { return 0 }
	}
	return a % b
}

tuckArith :: proc "contextless" (a, b: $T, $op: OvOp, $pol: OvPolicy, tn: string) -> T
	where intrinsics.type_is_integer(T) {
	r: T
	over: bool
	when op == .Add {
		r, over = intrinsics.overflow_add(a, b)
	} else when op == .Sub {
		r, over = intrinsics.overflow_sub(a, b)
	} else {
		r, over = intrinsics.overflow_mul(a, b)
	}
	if over {
		when pol == .Trap {
			opname := "*"
			when op == .Add { opname = "+" } else when op == .Sub { opname = "-" }
			tuckOverflowTrap(tn, opname)
		} else when pol == .Sat {
			// Which end the EXACT result is past.
			when intrinsics.type_is_unsigned(T) {
				when op == .Sub { return T(0) }
				return max(T)
			} else {
				toHigh: bool
				when op == .Add { toHigh = b > 0 }
				else when op == .Sub { toHigh = b < 0 }
				else { toHigh = (a < 0) == (b < 0) }
				return toHigh ? max(T) : min(T)
			}
		}
	}
	return r
}

tuckSatI :: proc($T: typeid, v: i64) -> T {
	if v > i64(max(T)) do return max(T)
	if v < i64(min(T)) do return min(T)
	return T(v)
}

// std/math — elementary float functions, direct passthroughs to core:math.
sqrt :: proc(value: f64) -> f64 {
	return math.sqrt(value)
}

pow :: proc(base, exp: f64) -> f64 {
	return math.pow(base, exp)
}

sin :: proc(value: f64) -> f64 {
	return math.sin(value)
}

cos :: proc(value: f64) -> f64 {
	return math.cos(value)
}

ln :: proc(value: f64) -> f64 {
	return math.ln(value)
}

// std/hash — FNV-1a, 64-bit. Same algorithm as errCode above (32-bit,
// compile-time-oriented); this is the runtime, arbitrary-length variant.
hash :: proc(data: string) -> u64 {
	h: u64 = 14695981039346656037
	for c in transmute([]u8)data {
		h = (h ~ u64(c)) * 1099511628211
	}
	return h
}

// Room for `extra` more elements, so the appends of a counted loop that is
// about to make them find it (append_fill).
// A push whose room `tuckReserve` made before the loop: the element is stored and
// the length grows, with no capacity check and no call into the runtime's append.
// If the room is somehow not there, it is the ordinary append.
tuckPushFilled :: #force_inline proc(xs: ^[dynamic]$T, v: T) {
	a := (^runtime.Raw_Dynamic_Array)(xs)
	if a.len < a.cap {
		(^T)(uintptr(a.data) + uintptr(a.len) * size_of(T))^ = v
		a.len += 1
	} else {
		append(xs, v)
	}
}

tuckReserve :: proc(xs: ^[dynamic]$T, extra: int) {
	if extra > 0 { reserve(xs, len(xs^) + extra) }
}

// splitmix64's finalizer: spreads an integer's bits so the low ones, which a
// table indexes by, depend on all of them. The same on every backend.
tuckMix :: proc(x: u64) -> u64 {
	z := x + 0x9e3779b97f4a7c15
	z = (z ~ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ~ (z >> 27)) * 0x94d049bb133111eb
	return z ~ (z >> 31)
}

// The hash of any key a table can hold: a string by its bytes (FNV-1a, as
// `hash`), an integer, bool or enum by value, anything else by its text.
hashKey :: proc(key: $T) -> u64 {
	when T == string {
		return hash(key)
	} else when intrinsics.type_is_integer(T) || intrinsics.type_is_boolean(T) || intrinsics.type_is_enum(T) {
		return tuckMix(u64(key))
	} else {
		text := fmt.aprint(key)
		defer delete(text)
		return hash(text)
	}
}

// spec 7.2: a fixed byte buffer handed out by bumping a cursor. No
// fragmentation, no per-object free — reset reclaims everything at once.
BumpArena :: struct($Size: int) {
	buffer: [Size]u8,
	cursor: int,
}

alloc :: proc(arena: ^BumpArena($Size), bytes: int) -> rawptr {
	assert(arena.cursor + bytes <= Size, "Arena buffer exhausted")
	ptr := rawptr(&arena.buffer[arena.cursor])
	arena.cursor += bytes
	return ptr
}

reset :: proc(arena: ^BumpArena($Size)) {
	arena.cursor = 0
}

// spec 7.2: N slots of an arbitrary T plus an occupancy bitmask. Fixed size,
// no fragmentation, O(1) release. Exhaustion is ABSENCE (?T), not nil and not
// an error — the caller decides what running out means for its situation.
// What `acquire` hands back: WHICH cell, and WHICH TENANCY of it. The value
// used to be the cell's contents, so the cell's identity was gone by the time
// `release` needed it — it matched by equality, every slot held the same zero
// value, and every release freed slot 0. Same shape in all three runtimes.
// ---------------------------------------------------------------------------
// spec 7.4: the resource registry. The Odin twin of tuck_rt.nim's — same
// structure, same policies, same LIFO close-all. See the Nim copy for why
// each piece is shaped the way it is; this file states the Odin spelling.

ResourceHandle :: struct {
	slot: i32,
	gen:  u32,
}

RtResourcePolicy :: enum u8 {
	Strict, // close at the mark. Deterministic; the embedded/debug default
	Lazy,   // mark only; the inline watermark sweep reclaims
	Exit,   // close-all at program end
}

RtOnFull :: enum u8 {
	Absent, // report absence; the caller decides (the default)
	Error,  // abort, naming the kind and its cap
}

// How THIS kind's OS handle is released. A callback because the runtime
// cannot know: an fd, an mmap and a TLS session are three different syscalls.
ResourceCloser :: #type proc(reference: i64)

// spec 7.4's `on_finish` vocabulary, as real syscalls on the reference. The
// declaration PICKS one and the emitted table binds it, so there is one
// mechanism — setResourceHooks overrides the same field, which is the escape
// hatch for a kind whose reference is not an fd at all.
//
// A failed syscall is deliberately not reported: on_finish runs at the MARK,
// where the program has already said it is done with the handle.
tuckResFlush :: proc(reference: i64) {
	linux.fsync(linux.Fd(reference))
}

tuckResShutdown :: proc(reference: i64) {
	linux.shutdown(linux.Fd(reference), .RDWR)
}

ResourceEntry :: struct {
	reference: i64,    // the OS handle: an fd, or a pointer cast to int
	gen:       u32,    // tenancy; bumped at the MARK, so the handle dies there
	live:      bool,   // this slot is occupied at all
	finished:  bool,   // marked; awaiting reclamation. Only these are evicted
	site:      string, // where it was acquired — the report's whole value
}

ResourceTable :: struct {
	kind:          string,
	cap:           int, // 0 = unbounded (dynamic); >0 = the bound
	policy:        RtResourcePolicy,
	onFull:        RtOnFull, // only consulted when `cap` > 0
	sweepBatch:    int, // 0 = evict every finished entry; >0 = that many
	onFinish:      ResourceCloser, // runs at the MARK, always (file: flush)
	onClose:       ResourceCloser, // runs at reclamation
	entries:       [dynamic]ResourceEntry,
	order:         [dynamic]i32, // registration order; close-all walks it back
	finishedCount: int,
}

tuckResourceMisuse :: proc(table: string, what: string) {
	// Aborts rather than returning, for the reason tuckPoolMisuse does: a
	// stale handle that writes to a REUSED slot is the bug 7.4 exists to
	// make impossible.
	fmt.eprintln("TUCK RESOURCE [", table, "]: ", what, sep = "")
	os.exit(1)
}

initResourceTable :: proc(t: ^ResourceTable, kind: string, cap: int,
                          policy: RtResourcePolicy, sweepBatch: int,
                          onFull: RtOnFull = .Absent) {
	t.kind = kind
	t.cap = cap
	t.policy = policy
	t.sweepBatch = sweepBatch
	t.onFull = onFull
	if cap > 0 && len(t.entries) < cap {
		// A capped kind is array-shaped from the start: the cap is a
		// LINK-TIME memory budget, not a limit discovered at runtime.
		resize(&t.entries, cap)
	}
}

setResourceHooks :: proc(t: ^ResourceTable, onFinish, onClose: ResourceCloser) {
	t.onFinish = onFinish
	t.onClose = onClose
}

@(private)
rtReclaim :: proc(t: ^ResourceTable, i: int) {
	// Never called on a LIVE entry: 7.4 has no time-based eviction, and an
	// entry nobody finished is still in use by definition.
	if !t.entries[i].live || !t.entries[i].finished { return }
	if t.onClose != nil { t.onClose(t.entries[i].reference) }
	t.entries[i].live = false
	t.entries[i].site = ""
	t.finishedCount -= 1
	for k in 0 ..< len(t.order) {
		if t.order[k] == i32(i) {
			ordered_remove(&t.order, k)
			break
		}
	}
}

sweep :: proc(t: ^ResourceTable) -> int {
	// Also the `kind::sweep` an explicit scheduled cleanup calls — the inline
	// trigger and the explicit one are one proc, so a program that sweeps by
	// hand and one that lets the marks do it cannot drift apart.
	taken := 0
	limit := t.sweepBatch if t.sweepBatch > 0 else len(t.entries)
	for i in 0 ..< len(t.entries) {
		if taken >= limit { break }
		if t.entries[i].live && t.entries[i].finished {
			rtReclaim(t, i)
			taken += 1
		}
	}
	return taken
}

@(private)
rtWatermarkReached :: proc(t: ^ResourceTable) -> bool {
	// ~75% of cap. An uncapped table has no watermark: its bound is the OS
	// ulimit, and there is no budget to measure against.
	return t.cap > 0 && (t.finishedCount * 4) >= (t.cap * 3)
}

acquireResource :: proc(t: ^ResourceTable, reference: i64,
                        site: string) -> TuckResult(ResourceHandle) {
	// Exhaustion is ABSENCE, not an error — the caller decides what running
	// out means, exactly as 7.2's pool does.
	//
	// Sizes a capped table on first use, so a table built as a plain literal
	// behaves exactly as one built through initResourceTable — which is what
	// lets the backend emit the declaration with no start-up code at all.
	if t.cap > 0 && len(t.entries) < t.cap { resize(&t.entries, t.cap) }
	for i in 0 ..< len(t.entries) {
		if t.entries[i].live { continue }
		t.entries[i].gen += 1
		t.entries[i].reference = reference
		t.entries[i].live = true
		t.entries[i].finished = false
		t.entries[i].site = site
		append(&t.order, i32(i))
		return tok(ResourceHandle{slot = i32(i), gen = t.entries[i].gen})
	}
	if t.cap > 0 {
		// The cap is the leak alarm as much as the budget: a table that FILLS
		// is a bug surfacing early rather than an OOM three days in. Which of
		// those two readings applies is the kind's own `on_full`.
		if t.onFull == .Error {
			tuckResourceMisuse(t.kind, "table is full and the kind declares `on_full: error`")
		}
		return tnone(ResourceHandle)
	}
	append(&t.entries, ResourceEntry{reference = reference, gen = 1,
	                                 live = true, site = site})
	append(&t.order, i32(len(t.entries) - 1))
	return tok(ResourceHandle{slot = i32(len(t.entries) - 1), gen = 1})
}

@(private)
rtEntryFor :: proc(t: ^ResourceTable, h: ResourceHandle, what: string) -> int {
	// Every way of being wrong is caught rather than absorbed: out of range,
	// never handed out, and — the one that matters — a generation that has
	// moved on, which is a handle held past its finish.
	//
	// `what` names the OPERATION, and the message says which slot and which
	// tenancies — that is the whole diagnosis: which handle, and how far the
	// slot has moved on since. Worded exactly as the Nim runtime words it, so
	// one program reports one thing whichever backend built it.
	i := int(h.slot)
	if i < 0 || i >= len(t.entries) {
		tuckResourceMisuse(t.kind,
			fmt.tprintf("%s of a handle that names no slot (%d)", what, i))
	} else if !t.entries[i].live {
		tuckResourceMisuse(t.kind,
			fmt.tprintf("%s of slot %d, which nobody holds", what, i))
	} else if t.entries[i].gen != h.gen {
		tuckResourceMisuse(t.kind,
			fmt.tprintf("%s of a stale handle for slot %d: tenancy %d, slot is on %d",
				what, i, h.gen, t.entries[i].gen))
	}
	return i
}

derefResource :: proc(t: ^ResourceTable, h: ResourceHandle) -> i64 {
	// The only way to reach the OS handle, which is what makes the generation
	// check unavoidable rather than something a caller can forget.
	return t.entries[rtEntryFor(t, h, "use")].reference
}

finishResource :: proc(t: ^ResourceTable, h: ResourceHandle) {
	// 7.4's mark: release INTENT, not necessarily release. on_finish runs,
	// the entry is marked, and the generation bumps — under every policy, so
	// the handle dies AT THE MARK. Only reclamation is policy, which is what
	// makes durability independent of sweep timing.
	i := rtEntryFor(t, h, "finish")
	if t.onFinish != nil { t.onFinish(t.entries[i].reference) }
	t.entries[i].finished = true
	t.entries[i].gen += 1
	t.finishedCount += 1
	switch t.policy {
	case .Strict:
		rtReclaim(t, i)
	case .Lazy:
		// Sweeping is INLINE — no thread, no background actor. The trigger
		// lives in the mark itself, so a loop acquiring ten thousand times
		// against a cap in the thousands never blocks.
		if rtWatermarkReached(t) { sweep(t) }
	case .Exit:
	}
}

closeAllResources :: proc(t: ^ResourceTable) {
	// LIFO in REGISTRATION order: files flush before the directories holding
	// them close, a TLS session shuts down before the socket under it.
	for k := len(t.order) - 1; k >= 0; k -= 1 {
		i := int(t.order[k])
		if !t.entries[i].live { continue }
		if !t.entries[i].finished && t.onFinish != nil {
			t.onFinish(t.entries[i].reference)
		}
		if t.onClose != nil { t.onClose(t.entries[i].reference) }
		t.entries[i].live = false
		t.entries[i].finished = false
		t.entries[i].site = ""
	}
	clear(&t.order)
	t.finishedCount = 0
}

openResourceCount :: proc(t: ^ResourceTable) -> int {
	n := 0
	for k in 0 ..< len(t.order) {
		i := int(t.order[k])
		if t.entries[i].live && !t.entries[i].finished { n += 1 }
	}
	return n
}

reportOpenResources :: proc(t: ^ResourceTable) {
	// 7.4's OPEN RESOURCES report. Debug builds only, and silent when there
	// is nothing to say — a report that prints "0" every run is one people
	// stop reading.
	when ODIN_DEBUG {
		n := openResourceCount(t)
		if n == 0 { return }
		fmt.eprintfln("OPEN RESOURCES [%s] (%d):", t.kind, n)
		for k in 0 ..< len(t.order) {
			i := int(t.order[k])
			if t.entries[i].live && !t.entries[i].finished {
				fmt.eprintfln("  slot %d acquired at %s", i, t.entries[i].site)
			}
		}
	}
}

shutdownResources :: proc(t: ^ResourceTable) {
	// SAY what leaked, then close everything — in that order, since close-all
	// empties the table and a report after it is always silent.
	reportOpenResources(t)
	closeAllResources(t)
}

PoolHandle :: struct {
	slot: i32,
	gen:  u32,
}

// Where one cell stands. A cell STARTS ABSENT (#42): it reads absent until
// something writes it, so zeroed storage is never read as a value of the
// element type. Twin of tuck_rt.nim's CellState.
CellState :: enum u8 {
	Free,    // nobody holds it
	Absent,  // held, nothing written since it was acquired
	Present, // held and written — by write, or handed out by addr
}

ObjectPool :: struct($T: typeid, $Count: int) {
	storage: [Count]T,
	gen:     [Count]u32,       // tenancy counter per cell; 0 = never handed out
	state:   [Count]CellState, // one per cell; was a u64, capping a pool at 64
}

tuckDepthExceeded :: proc(name: string, limit: int) {
	// A `[depth: N]` fn was entered more than N levels deep. Real code, not
	// `assert`: it must survive a release build. Exit status 1, like
	// tuckInvariantFailed.
	fmt.eprintln("Recursion depth exceeded in ", name, ": limit ", limit, sep = "")
	os.exit(1)
}

tuckInvariantFailed :: proc(cond, typeName: string) {
	// An invariant violation (spec 4.7): name the condition and stop — the
	// same message and exit status as Nim's and D's. NOT `assert`, which
	// `-disable-assert` strips: invariants survive a release build (the
	// 2026-08-25 ruling), and `tuckNoInvariants`, guarded at the check, is
	// the only opt-out.
	fmt.eprintln("Invariant violated on ", typeName, ": ", cond, sep = "")
	os.exit(1)
}

tuckPoolMisuse :: proc(what: string) {
	// Aborts rather than returning: the alternative is the silent corruption
	// this replaced.
	fmt.eprintln("TUCK POOL:", what)
	os.exit(1)
}

tuckPoolAcquire :: proc(pool: ^ObjectPool($T, $Count)) -> TuckResult(PoolHandle) {
	for i in 0 ..< Count {
		if pool.state[i] == .Free {
			pool.state[i] = .Absent
			pool.gen[i] += 1
			return tok(PoolHandle{slot = i32(i), gen = pool.gen[i]})
		}
	}
	return tnone(PoolHandle)
}

// The cell a handle names, if its holder still holds it. Every way of being
// wrong is caught rather than absorbed; the messages match the Nim and D
// runtimes word for word.
heldCell :: proc(pool: ^ObjectPool($T, $Count), h: PoolHandle, what: string) -> int {
	i := int(h.slot)
	if i < 0 || i >= Count {
		tuckPoolMisuse(fmt.tprintf("%s of a handle that names no slot (%d)", what, i))
	} else if pool.state[i] == .Free {
		tuckPoolMisuse(fmt.tprintf("%s of slot %d, which nobody holds", what, i))
	} else if pool.gen[i] != h.gen {
		tuckPoolMisuse(fmt.tprintf("%s of a stale handle for slot %d: tenancy %d, slot is on %d",
		                           what, i, h.gen, pool.gen[i]))
	}
	return i
}

tuckPoolRelease :: proc(pool: ^ObjectPool($T, $Count), h: PoolHandle) {
	pool.state[heldCell(pool, h, "release")] = .Free
}

tuckPoolRead :: proc(pool: ^ObjectPool($T, $Count), h: PoolHandle) -> TuckResult(T) {
	i := heldCell(pool, h, "read")
	if pool.state[i] == .Present {
		return tok(pool.storage[i])
	}
	return tnone(T)
}

tuckPoolWrite :: proc(pool: ^ObjectPool($T, $Count), h: PoolHandle, v: T) {
	i := heldCell(pool, h, "write")
	pool.storage[i] = v
	pool.state[i] = .Present
}

// The cell's bytes, for an extern to fill (DMA). Present from here on: it
// was handed out to be filled, and the checker allows addr only on a pool
// whose element carries no invariant (TK-TY31).
tuckPoolAddr :: proc(pool: ^ObjectPool($T, $Count), h: PoolHandle) -> [^]u8 {
	i := heldCell(pool, h, "addr")
	pool.state[i] = .Present
	return cast([^]u8)&pool.storage[i]
}

// Pool.address {h} (owner ruling 2026-11-24): the cell's address as a NUMBER
// for a DMA register, never a pointer. Present from here on, as after addr.
tuckPoolAddress :: proc(pool: ^ObjectPool($T, $Count), h: PoolHandle) -> u32 {
	i := heldCell(pool, h, "address")
	pool.state[i] = .Present
	return u32(uintptr(&pool.storage[i]))
}

// ---------------------------------------------------------------------------
// The slab (thoughts/shared/plans/2026-09-29-slab-proposal.md). The Nim twin
// (compiler/tuck_rt.nim) carries the reasoning; this mirrors it exactly —
// three storages under one set of operations, a cell of {tenancy, link,
// value}, the free list in the dead cells, and every slab ZERO at the start,
// so `SlabChunked(T){name = "..."}` is a package-level constant initialiser.

SlabRef :: struct {
	slot: u32,
	gen:  u32,
}

SlabCell :: struct($T: typeid) {
	gen:   u32,
	link:  i32, // SLAB_LIVE while it holds a value; else next free + 1 (0 = end)
	value: T,
}

SLAB_LIVE :: i32(-1)
SLAB_PAGE_SHIFT :: 10
SLAB_PAGE_N :: 1 << SLAB_PAGE_SHIFT
SLAB_TOP_N :: 64
SLAB_CHUNK_BYTES :: 65536

tuckSlabMisuse :: proc(name: string, what: string) {
	fmt.eprintln("TUCK SLAB [", name, "]: ", what, sep = "")
	os.exit(1)
}

// log2 of the cells per chunk: the most that fit in SLAB_CHUNK_BYTES, >= 1.
slab_chunk_shift :: proc "contextless" ($T: typeid) -> u32 {
	s: u32 = 0
	for (2 << s) * size_of(SlabCell(T)) <= SLAB_CHUNK_BYTES do s += 1
	return s
}

SlabChunked :: struct($T: typeid) {
	name:      string,
	top:       [SLAB_TOP_N]^[SLAB_PAGE_N][^]SlabCell(T),
	len:       u32,
	free_head: i32,
	live:      int,
}

SlabFixed :: struct($T: typeid, $N: int) {
	name:      string,
	cells:     [N]SlabCell(T),
	len:       u32,
	free_head: i32,
	live:      int,
}

SlabSeq :: struct($T: typeid) {
	name:      string,
	cells:     [dynamic]SlabCell(T),
	len:       u32,
	free_head: i32,
	live:      int,
}

@(private)
slab_cell_chunked :: #force_inline proc(s: ^SlabChunked($T), i: u32) -> ^SlabCell(T) #no_bounds_check {
	cs := slab_chunk_shift(T)
	return &s.top[i >> (cs + SLAB_PAGE_SHIFT)][(i >> cs) & (SLAB_PAGE_N - 1)][i & ((1 << cs) - 1)]
}
@(private)
slab_cell_fixed :: #force_inline proc(s: ^SlabFixed($T, $N), i: u32) -> ^SlabCell(T) #no_bounds_check {
	return &s.cells[i]
}
@(private)
slab_cell_seq :: #force_inline proc(s: ^SlabSeq($T), i: u32) -> ^SlabCell(T) #no_bounds_check {
	return &s.cells[i]
}
@(private)
slab_cell_at :: proc{slab_cell_chunked, slab_cell_fixed, slab_cell_seq}

// The cell at `i` (< len), unchecked: a slab's own generated `reset` walks
// these to delete what each live value owns (codegen_odin_decl).
tuckSlabCellAt :: proc{slab_cell_chunked, slab_cell_fixed, slab_cell_seq}

@(private)
slab_grow_chunked :: proc(s: ^SlabChunked($T)) -> u32 {
	cs := slab_chunk_shift(T)
	i := s.len
	if i & ((1 << cs) - 1) == 0 {
		pi := i >> (cs + SLAB_PAGE_SHIFT)
		if pi >= SLAB_TOP_N do tuckSlabMisuse(s.name, fmt.tprintf("full (%d cells)", i))
		if s.top[pi] == nil do s.top[pi] = new([SLAB_PAGE_N][^]SlabCell(T))
		ci := (i >> cs) & (SLAB_PAGE_N - 1)
		if s.top[pi][ci] == nil do s.top[pi][ci] = raw_data(make([]SlabCell(T), 1 << cs))
	}
	s.len += 1
	return i
}
@(private)
slab_grow_seq :: proc(s: ^SlabSeq($T)) -> u32 {
	if int(s.len) == len(s.cells) do append(&s.cells, SlabCell(T){})
	s.len += 1
	return s.len - 1
}
@(private)
slab_grow_fixed :: proc(s: ^SlabFixed($T, $N)) -> u32 {
	s.len += 1
	return s.len - 1
}
@(private)
slab_grow :: proc{slab_grow_chunked, slab_grow_seq, slab_grow_fixed}

@(private)
slab_take :: proc(s: ^$S) -> u32 {
	if s.free_head != 0 {
		i := u32(s.free_head - 1)
		s.free_head = slab_cell_at(s, i).link
		return i
	}
	return slab_grow(s)
}

@(private)
slab_fill :: proc(s: ^$S, i: u32, v: $T) -> SlabRef {
	c := slab_cell_at(s, i)
	c.gen += 1
	c.link = SLAB_LIVE
	c.value = v
	s.live += 1
	return SlabRef{slot = i, gen = c.gen}
}

@(private)
slab_new_chunked :: proc(s: ^SlabChunked($T), v: T) -> SlabRef { return slab_fill(s, slab_take(s), v) }
@(private)
slab_new_seq :: proc(s: ^SlabSeq($T), v: T) -> SlabRef { return slab_fill(s, slab_take(s), v) }
// A growable slab never runs out.
tuckSlabNew :: proc{slab_new_chunked, slab_new_seq}

// `[count: N]`: absent when every cell holds a value.
tuckSlabNewFixed :: proc(s: ^SlabFixed($T, $N), v: T) -> TuckResult(SlabRef) {
	if s.free_head == 0 && int(s.len) >= N do return tnone(SlabRef)
	return tok(slab_fill(s, slab_take(s), v))
}

@(private)
slab_checked :: #force_inline proc(s: ^$S, r: SlabRef) -> u32 {
	// The index a reference names, if it is one this slab handed out; the
	// tenancy is checked by the caller, on the cell it then has in hand.
	if r.slot >= s.len do tuckSlabMisuse(s.name, fmt.tprintf("stale reference to cell %d", r.slot))
	return r.slot
}

@(private)
slab_check_tenancy :: #force_inline proc(name: string, link: i32, gen: u32, r: SlabRef) {
	if link != SLAB_LIVE || gen != r.gen do tuckSlabMisuse(name, fmt.tprintf("stale reference to cell %d", r.slot))
}
@(private)
slab_ref_chunked :: #force_inline proc(s: ^SlabChunked($T), r: SlabRef) -> ^SlabCell(T) {
	c := slab_cell_chunked(s, slab_checked(s, r))
	slab_check_tenancy(s.name, c.link, c.gen, r)
	return c
}
@(private)
slab_ref_fixed :: #force_inline proc(s: ^SlabFixed($T, $N), r: SlabRef) -> ^SlabCell(T) {
	c := slab_cell_fixed(s, slab_checked(s, r))
	slab_check_tenancy(s.name, c.link, c.gen, r)
	return c
}
@(private)
slab_ref_seq :: #force_inline proc(s: ^SlabSeq($T), r: SlabRef) -> ^SlabCell(T) {
	c := slab_cell_seq(s, slab_checked(s, r))
	slab_check_tenancy(s.name, c.link, c.gen, r)
	return c
}
// The cell `r` names, if it still holds the value `r` was made for.
tuckSlabCell :: proc{slab_ref_chunked, slab_ref_fixed, slab_ref_seq}

// Does `r` still name a live cell? The question to ask before using one.
tuckSlabLive :: proc(s: ^$S, r: SlabRef) -> bool {
	if r.slot >= s.len do return false
	c := slab_cell_at(s, r.slot)
	return c.link == SLAB_LIVE && c.gen == r.gen
}

// The cell is free; every reference to it is stale from here on.
tuckSlabFree :: proc(s: ^$S, r: SlabRef) {
	c := tuckSlabCell(s, r)
	c.link = s.free_head
	s.free_head = i32(r.slot) + 1
	s.live -= 1
}

// Every cell free and every reference stale, in O(1).
tuckSlabReset :: proc(s: ^$S) {
	s.len = 0
	s.free_head = 0
	s.live = 0
}

tuckSlabCount :: proc(s: ^$S) -> int { return s.live }

// An arena's `[size: N]` (slab proposal §9): the bytes its slabs may hold
// between resets, charged per `new` by a size the COMPILER computed from the
// Tuck type, so a budget runs out at the same `new` on every backend.
ArenaBudget :: struct {
	size: int,
	used: int,
}

// A cell of an arena's slab holding `v`, or absent when the budget cannot
// cover it. The arena's reset gives the whole budget back.
tuckArenaNew :: proc(s: ^SlabChunked($T), b: ^ArenaBudget, cost: int, v: T) -> TuckResult(SlabRef) {
	if b.used + cost > b.size do return tnone(SlabRef)
	b.used += cost
	return tok(tuckSlabNew(s, v))
}

// At exit: say how many cells were never freed (slab proposal Q3).
tuckSlabReport :: proc(s: ^$S) {
	if s.live > 0 do fmt.eprintln("TUCK SLAB [", s.name, "]: ", s.live, " cell(s) never freed", sep = "")
}

// At exit, under TUCK_TRACK only: hand the slab's own storage back, so the
// tracker reports what the PROGRAM leaked rather than the slab, which lives
// until exit by design. Without tracking there is nothing to gain from
// freeing at exit, and this is a no-op.
@(private)
slab_release_chunked :: proc(s: ^SlabChunked($T)) {
	when TUCK_TRACK {
		for page in s.top {
			if page == nil do continue
			for chunk in page^ {
				if chunk != nil do free(rawptr(chunk))
			}
			free(page)
		}
		s.top = {}
	}
}
@(private)
slab_release_fixed :: proc(s: ^SlabFixed($T, $N)) {}
@(private)
slab_release_seq :: proc(s: ^SlabSeq($T)) {
	when TUCK_TRACK {
		delete(s.cells)
		s.cells = nil
	}
}
tuckSlabRelease :: proc{slab_release_chunked, slab_release_fixed, slab_release_seq}

// A spinlock for the mailbox. NOT decoration: this runtime spawns one OS
// thread per actor (tuck_coro.odin's tuckStartActor), so a send from main and
// a drain on the actor's thread genuinely race. The mailbox carried NO
// synchronisation at all until 2026-09-20, and the comment here still claimed
// "single-threaded and cooperative" — true before thread-per-actor landed,
// false ever since, and nobody updated it (KNOWN-BUGS-EVENTS.md EV-5).
//
// A spinlock rather than a Mutex for the reason the Nim runtime measured: the
// section is a bounds check, one array write and an index bump, and a busy
// actor should find it free without paying a futex round trip.
MailboxLock :: struct {
	flag: bool,
}

mbLock :: proc(l: ^MailboxLock) {
	for intrinsics.atomic_exchange_explicit(&l.flag, true, .Acquire) {
		for intrinsics.atomic_load_explicit(&l.flag, .Relaxed) {
			intrinsics.cpu_relax()
		}
	}
}

mbUnlock :: proc(l: ^MailboxLock) {
	intrinsics.atomic_store_explicit(&l.flag, false, .Release)
}

// Actor mailbox: TWO buffers, not one ring. Senders fill buf[cur]; the actor
// flips `cur` and then owns the buffer it took outright, so the whole drain
// runs with no lock held and nothing copied out. A handover is one integer
// write whatever the batch size.
//
// Mirrors compiler/tuck_rt.nim. `[queue: N]` means "N messages may be waiting
// to be picked up", and an actor may hold up to another N it has taken.
Mailbox :: struct($T: typeid, $Cap: int) {
	buf:  [2][Cap]T,
	_pad: [64]u8,   // keeps the control block off the last cache line of the
	                // buffers: the actor streams one while senders hammer the
	                // lock, and sharing a line makes them invalidate each
	                // other for nothing
	fill: [2]int,
	cur:  int,
	lock: MailboxLock,
	reserved: int, // batch mode: room held by staged runs, so a handover always fits
}

// `--actors:batch` (-define:TUCK_ACTORS_BATCH; tuck_rt.nim's TuckActorsBatch
// explains the trade). A send writes into a run STAGED by the sending thread
// for that one mailbox; the run crosses at once — one lock acquire and one
// wake for the lot — when it reaches TUCK_BATCH_COUNT, when it has been open
// TUCK_BATCH_TIMEOUT_MS (checked every TUCK_BATCH_CHECK_EVERY sends, across
// every mailbox this thread stages for), and at every flush point: before an
// actor parks, a waitUntil, a send that found no room, and exit.
//
// Nim's twin moves batch POINTERS through the mailbox, so a message is never
// copied; this copies a run into the double buffer at handover, which keeps
// the drain the emitted code already has. Order is per sender per actor,
// which is the only order Tuck promises.
TUCK_ACTORS_BATCH :: #config(TUCK_ACTORS_BATCH, false)
TUCK_BATCH_COUNT :: #config(TUCK_BATCH_COUNT, 64)
TUCK_BATCH_TIMEOUT_MS :: #config(TUCK_BATCH_TIMEOUT_MS, 1)
TUCK_BATCH_CHECK_EVERY :: 200

// One thread's outbound run for ONE mailbox. Found through this thread's
// flush hooks (tuck_coro.odin), keyed by the mailbox: nothing here is shared,
// so it needs no lock of its own.
Staging :: struct($T: typeid, $Cap: int) {
	msgs:   [TUCK_BATCH_COUNT]T,
	n:      int,
	room:   int,       // mailbox room this run reserved when it opened
	sends:  int,       // counts up to the next deadline sweep
	opened: time.Tick, // when the run took its first message
	mb:     ^Mailbox(T, Cap),
}

// Open a run: reserve up to a batch of the mailbox's room, under one lock
// acquire. Room is `fill[cur] + reserved <= Cap`, and the actor's swap only
// empties `cur`, so a reserved run always fits when it crosses — the
// property Nim gets from lending batches out of a pool. False: full.
@(private)
openRun :: proc(st: ^Staging($T, $Cap)) -> bool {
	mb := st.mb
	mbLock(&mb.lock)
	st.room = min(TUCK_BATCH_COUNT, Cap - mb.fill[mb.cur] - mb.reserved)
	if st.room > 0 do mb.reserved += st.room
	mbUnlock(&mb.lock)
	if st.room <= 0 {
		st.room = 0
		return false
	}
	st.opened = time.tick_now()
	return true
}

// Hand the staged run over whole, and give back the room it did not use.
// True when anything crossed — whoever flushed then owes a wake.
@(private)
handOver :: proc(st: ^Staging($T, $Cap)) -> bool {
	if st.n == 0 do return false
	mb := st.mb
	mbLock(&mb.lock)
	c := mb.cur
	for i in 0 ..< st.n do mb.buf[c][mb.fill[c] + i] = st.msgs[i]
	mb.fill[c] += st.n
	mb.reserved -= st.room
	mbUnlock(&mb.lock)
	st.n = 0
	st.room = 0
	return true
}

// This thread's run for `mb`, made (and registered for flushing) on first use.
// One per (thread, mailbox), for the thread's life: the runtime's, untracked.
@(private)
stagingFor :: proc(mb: ^Mailbox($T, $Cap)) -> ^Staging(T, Cap) {
	if p := tuckFindStaging(mb); p != nil do return (^Staging(T, Cap))(p)
	flush :: proc(p: rawptr) -> bool { return handOver((^Staging(T, Cap))(p)) }
	flushDue :: proc(p: rawptr) -> bool {
		when TUCK_BATCH_TIMEOUT_MS <= 0 {
			return false
		} else {
			st := (^Staging(T, Cap))(p)
			if st.n == 0 do return false
			if time.duration_milliseconds(time.tick_since(st.opened)) < f64(TUCK_BATCH_TIMEOUT_MS) do return false
			return handOver(st)
		}
	}
	st := new(Staging(T, Cap), tuckRuntimeAllocator())
	st.mb = mb
	tuckRegisterFlush(flush, flushDue, st, mb)
	return st
}

// Hand over what this thread staged for `mb` now: an `[urgent]` send does not
// wait for its run to fill. A no-op outside batch mode.
flushNow :: proc(mb: ^Mailbox($T, $Cap)) {
	when TUCK_ACTORS_BATCH { handOver(stagingFor(mb)) }
}

@(private)
enqueueStaged :: proc(mb: ^Mailbox($T, $Cap), msg: T) -> bool {
	st := stagingFor(mb)
	if st.n == 0 && !openRun(st) do return false // full: the actor's on_full decides
	st.msgs[st.n] = msg
	st.n += 1
	st.sends += 1
	if st.n == st.room {
		handOver(st)
	} else if st.sends >= TUCK_BATCH_CHECK_EVERY {
		st.sends = 0
		tuckFlushDueStaged()
	}
	return true
}

enqueue :: proc(mb: ^Mailbox($T, $Cap), msg: T) -> bool {
	when TUCK_ACTORS_BATCH { return enqueueStaged(mb, msg) }
	mbLock(&mb.lock)
	c := mb.cur
	if mb.fill[c] >= Cap {
		mbUnlock(&mb.lock)
		return false // full: the actor's on_full decides (R6)
	}
	mb.buf[c][mb.fill[c]] = msg
	mb.fill[c] += 1
	mbUnlock(&mb.lock)
	return true
}

// The send that found `actor`'s mailbox full cannot go on (R6): the actor
// declares `on_full: assert`, or it waits and never could. Exit 1, as a
// registry misuse does, on every backend.
tuckMailboxFull :: proc(actor: string, why: string) {
	fmt.eprintln("TUCK ACTOR [", actor, "]: mailbox full — ", why, sep = "")
	os.exit(1)
}

// A send to an actor declaring `on_full: wait`, the default (R6): when the
// mailbox is full, wait for room. `msg` is built once, by the caller.
sendWaiting :: proc(mb: ^Mailbox($T, $Cap), msg: T, handle: rawptr, actor: string) {
	for !enqueue(mb, msg) do tuckAwaitRoom(handle, actor)
}

// A send to an actor declaring `on_full: assert` (R6): a full mailbox stops
// the program.
sendAsserting :: proc(mb: ^Mailbox($T, $Cap), msg: T, actor: string) {
	if !enqueue(mb, msg) {
		tuckMailboxFull(actor, fmt.tprintf("the actor declares `on_full: assert` (queue: %d)", Cap))
	}
}

// Take everything waiting. The swap happens once, under the lock; the caller
// then walks `batch[:n]` with no lock held and nothing copied out. Odin has no
// iterator to hide this behind the way Nim and D do, so the emitted drain
// loops over the returned slice — the one place the three backends differ in
// shape rather than only in syntax.
//
// `fill` is cleared before returning rather than after the walk, so an early
// exit leaves the mailbox consistent instead of re-delivering a batch.
takeBatch :: proc(mb: ^Mailbox($T, $Cap)) -> (batch: []T, n: int) {
	mbLock(&mb.lock)
	c := mb.cur
	n = mb.fill[c]
	if n > 0 {
		mb.cur = 1 - c // THE SWAP: the actor now owns buf[c]
		mb.fill[c] = 0
	}
	mbUnlock(&mb.lock)
	return mb.buf[c][:], n
}

// Is there room for one more message? A full mailbox is handled by the
// actor's `on_full` (R6: sendWaiting, sendAsserting, or a dropped enqueue).
hasRoom :: proc(mb: ^Mailbox($T, $Cap)) -> bool {
	when TUCK_ACTORS_BATCH {
		// Room means this thread's run has space, or the mailbox does.
		if st := stagingFor(mb); st.n > 0 && st.n < st.room do return true
	}
	mbLock(&mb.lock)
	r := mb.fill[mb.cur] + mb.reserved < Cap
	mbUnlock(&mb.lock)
	return r
}

// ---------- stdlib externs (std/*.tuck) ----------
// Odin's core IS Tuck's OS layer here, the way Nim's stdlib is on that side.
// Every fallible fn returns terr(errCode("module/Enum.Variant")) matching the
// error enums the std/*.tuck signatures declare, so failures never escape as
// panics. The code strings are MODULE-QUALIFIED and must stay byte-identical
// to tuck_rt.nim's — both are hashed by the same FNV-1a fold, so a mismatch
// would silently produce different error codes per backend.
//
// Returns are record-shaped ({content: str}, {line: str}, ...) because the
// Tuck signatures declare them that way; the emitter matches these fields to
// params by name.

FsContent :: struct {
	content: string,
}

IoLine :: struct {
	line: string,
}

// std/net payloads
NetFd :: struct {
	fd: int,
}

NetData :: struct {
	data: string,
}

NetSent :: struct {
	sent: int,
}

EnvValue :: struct {
	value: string,
}

ArgCount :: struct {
	total: int,
}

Captured :: struct {
	code:   int,
	output: string,
}

ArgValue :: struct {
	arg: string,
}

// std/sys child processes
ProcHandle :: struct {
	pid:    int,
	input:  int,
	output: int,
	errors: int,
}

ProcCode :: struct {
	code: int,
}

PathValue :: struct {
	path: string,
}

CoresValue :: struct {
	cores: int,
}

NameValue :: struct {
	name: string,
}

NsValue :: struct {
	ns: u64,
}

NowMs :: struct {
	epochMs: u64,
}

// --- std/fs ---

// These all block: a regular file is always "ready" to epoll, so the reactor
// cannot await one. They run on the worker via tuckSubmitBlocking (see
// tuck_coro.odin), which parks the calling coroutine on a completion pipe.
//
// Mirrors tuck_rt.nim, but simpler: Odin has no GC, so the worker may use the
// ordinary allocator and the request can hold Odin strings and slices directly
// — the Nim side has to marshal through C buffers to keep the collector out of
// the worker's reach.

IoStatus :: enum {
	Ok,
	NotFound,
	IoFailed,
	AccessDenied,
	EndOfInput,
}

@(private)
FileOp :: enum {
	Read,
	Write,
	Append,
	Remove,
}

@(private)
FileReq :: struct {
	op:      FileOp,
	path:    string,
	data:    string,
	outData: []u8,
	status:  IoStatus,
}

@(private)
fileWorker :: proc(arg: rawptr) {
	r := (^FileReq)(arg)
	switch r.op {
	case .Read:
		if !os.exists(r.path) {
			r.status = .NotFound
			return
		}
		data, err := os.read_entire_file_from_path(r.path, context.allocator)
		if err != nil {
			r.status = .IoFailed
			return
		}
		r.outData = data
	case .Write:
		if os.write_entire_file(r.path, transmute([]u8)r.data) != nil {
			r.status = .AccessDenied
		}
	case .Append:
		f, err := os.open(r.path, os.O_WRONLY | os.O_APPEND | os.O_CREATE,
			os.Permissions{.Read_User, .Write_User, .Read_Group, .Read_Other})
		if err != nil {
			r.status = .AccessDenied
			return
		}
		defer os.close(f)
		if _, werr := os.write(f, transmute([]u8)r.data); werr != nil {
			r.status = .AccessDenied
		}
	case .Remove:
		if !os.exists(r.path) {
			r.status = .NotFound
			return
		}
		if os.remove(r.path) != nil do r.status = .AccessDenied
	}
}

@(private)
runFileOp :: proc(op: FileOp, path: string, data: string = "") -> FileReq {
	// The request lives on THIS coroutine's stack for the whole call: it cannot
	// proceed until the worker signals, so the worker's view is always valid.
	req := FileReq{op = op, path = path, data = data, status = .Ok}
	tuckSubmitBlocking(fileWorker, &req)
	return req
}

// One place mapping a worker outcome onto the FsError variants declared in
// std/fs.tuck. Exhaustive, so a new IoStatus is a compile error here rather
// than a silently wrong error code at four call sites.
@(private)
fsErrCode :: proc(s: IoStatus) -> u16 {
	switch s {
	case .NotFound:     return errCode("fs/FsError.NotFound")
	case .AccessDenied: return errCode("fs/FsError.AccessDenied")
	case .Ok, .IoFailed, .EndOfInput:
		return errCode("fs/FsError.IoFailed")
	}
	return errCode("fs/FsError.IoFailed")
}

readFile :: proc(path: string) -> TuckResult(FsContent) {
	r := runFileOp(.Read, path)
	if r.status != .Ok do return terr(FsContent, fsErrCode(r.status))
	return tok(FsContent{content = string(r.outData)})
}

writeFile :: proc(path: string, content: string) -> TuckResult(TuckUnit) {
	r := runFileOp(.Write, path, content)
	if r.status != .Ok do return terr(TuckUnit, fsErrCode(r.status))
	return tokVoid()
}

appendFile :: proc(path: string, content: string) -> TuckResult(TuckUnit) {
	r := runFileOp(.Append, path, content)
	if r.status != .Ok do return terr(TuckUnit, fsErrCode(r.status))
	return tokVoid()
}

removeFile :: proc(path: string) -> TuckResult(TuckUnit) {
	r := runFileOp(.Remove, path)
	if r.status != .Ok do return terr(TuckUnit, fsErrCode(r.status))
	return tokVoid()
}

// NOT offloaded: a stat is a metadata lookup, microseconds on any live
// filesystem. Paying a thread handoff and a pipe round-trip would cost more
// than the call. Mirrors the Nim side.
fileExists :: proc(path: string) -> bool {
	return os.exists(path)
}

// The names directly inside `path`, sorted; empty when it is missing or not a
// directory. Each name is a fresh copy: the caller owns, and frees, them.
listDir :: proc(path: string) -> [dynamic]string {
	result := make([dynamic]string)
	fd, err := os.open(path)
	if err != nil do return result
	defer os.close(fd)
	infos, derr := os.read_dir(fd, -1, context.allocator)
	if derr != nil do return result
	defer os.file_info_slice_delete(infos, context.allocator)
	for info in infos do append(&result, strings.clone(info.name))
	slice.sort(result[:])
	return result
}

PathInfo :: struct {
	isFolder:   bool,
	isLink:     bool,
	bytes:      int,
	modifiedMs: int,
}

// errno from a metadata call (stat, rename, rmdir) onto the FsError variants,
// the same buckets in all three runtimes.
@(private)
fsErrnoCode :: proc(e: linux.Errno) -> u16 {
	#partial switch e {
	case .ENOENT, .ENOTDIR: return errCode("fs/FsError.NotFound")
	case .EACCES, .EPERM:   return errCode("fs/FsError.AccessDenied")
	case .ENOTEMPTY, .EEXIST: return errCode("fs/FsError.NotEmpty")
	}
	return errCode("fs/FsError.IoFailed")
}

// lstat: a final symbolic link is reported as a link, not followed. NOT
// offloaded, same rationale as fileExists.
pathInfo :: proc(path: string) -> TuckResult(PathInfo) {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	st: linux.Stat
	if e := linux.lstat(cpath, &st); e != .NONE do return terr(PathInfo, fsErrnoCode(e))
	ms := int(st.mtime.time_sec) * 1000 + int(st.mtime.time_nsec) / 1_000_000
	return tok(PathInfo{
		isFolder = linux.S_ISDIR(st.mode),
		isLink = linux.S_ISLNK(st.mode),
		bytes = int(st.size),
		modifiedMs = ms,
	})
}

renamePath :: proc(path: string, to: string) -> TuckResult(TuckUnit) {
	a := strings.clone_to_cstring(path, context.temp_allocator)
	b := strings.clone_to_cstring(to, context.temp_allocator)
	if e := linux.rename(a, b); e != .NONE do return terr(TuckUnit, fsErrnoCode(e))
	return tokVoid()
}

removeFolder :: proc(path: string) -> TuckResult(TuckUnit) {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	if e := linux.rmdir(cpath); e != .NONE do return terr(TuckUnit, fsErrnoCode(e))
	return tokVoid()
}

// Idempotent by an explicit existence check, same as the Nim runtime, so
// all three backends agree on the same contract rather than relying on
// each platform's own already-exists behavior for mkdir -p.
makeDir :: proc(path: string) -> TuckResult(TuckUnit) {
	if os.exists(path) do return tokVoid()
	err := os.make_directory_all(path)
	if err != nil {
		if err == os.General_Error.Not_Exist {
			return terr(TuckUnit, errCode("fs/FsError.NotFound"))
		}
		return terr(TuckUnit, errCode("fs/FsError.IoFailed"))
	}
	return tokVoid()
}

// --- std/io ---

print :: proc(text: string) {
	fmt.print(text)
}

printLine :: proc(text: string) {
	fmt.println(text)
}

printError :: proc(text: string) {
	fmt.eprintln(text)
}

@(private)
ReadLineReq :: struct {
	buf:    [4096]u8,
	len:    int,
	status: IoStatus,
}

@(private)
readLineWorker :: proc(arg: rawptr) {
	r := (^ReadLineReq)(arg)
	n, err := os.read(os.stdin, r.buf[:])
	// end of input first: os.read reports it as an EOF ERROR with no bytes,
	// which is not a failure
	if n <= 0 && (err == nil || err == .EOF) {
		r.status = .EndOfInput
		return
	}
	if err != nil && n <= 0 {
		r.status = .IoFailed
		return
	}
	r.len = n
}

// Blocks on user input, so it runs on the worker: waiting for it inline would
// stop every timer and actor in the process until someone hits enter.
//
// stdin DOES have real readiness, so this could reach the reactor instead —
// see thoughts/async-endgame-measurements.md. The worker was the fix that
// removed the hang; the reactor is the better implementation of the same
// extern, and applies to both backends equally.
// What was read from stdin past the last line handed out: a pipe delivers many
// lines in one read, and each call returns ONE (A86).
@(private) gStdinPending: [dynamic]u8

@(private)
takePendingLine :: proc(upTo: int) -> string {
	line := strings.trim_right(string(gStdinPending[:upTo]), "\r\n")
	out := strings.clone(line)
	remove_range(&gStdinPending, 0, min(upTo + 1, len(gStdinPending)))
	return out
}

readLine :: proc() -> TuckResult(IoLine) {
	for {
		for b, i in gStdinPending {
			if b == '\n' do return tok(IoLine{line = takePendingLine(i)})
		}
		req := ReadLineReq{status = .Ok}
		tuckSubmitBlocking(readLineWorker, &req)
		switch req.status {
		case .EndOfInput:
			// a last line without a newline is still a line
			if len(gStdinPending) > 0 do return tok(IoLine{line = takePendingLine(len(gStdinPending))})
			return terr(IoLine, errCode("console/IoError.EndOfInput"))
		case .Ok:
			append(&gStdinPending, ..req.buf[:req.len])
		case .IoFailed, .NotFound, .AccessDenied:
			return terr(IoLine, errCode("console/IoError.IoFailed"))
		}
	}
}

// --- std/net: TCP over the reactor ------------------------------------------
//
// Sockets have real readiness, so every one of these SUSPENDS the calling task
// through the reactor rather than blocking the process. None touch the
// blocking worker — that is only for files, path metadata and DNS, which have
// no readiness to await. Mirrors tuck_rt.nim.

NetErrKind :: enum {
	Refused,
	AddressInUse,
	Unreachable,
	Closed,
	IoFailed,
}

@(private)
netErrCode :: proc(e: NetErrKind) -> u16 {
	switch e {
	case .Refused:      return errCode("net/NetError.Refused")
	case .AddressInUse: return errCode("net/NetError.AddressInUse")
	case .Unreachable:  return errCode("net/NetError.Unreachable")
	case .Closed:       return errCode("net/NetError.Closed")
	case .IoFailed:     return errCode("net/NetError.IoFailed")
	}
	return errCode("net/NetError.IoFailed")
}

@(private)
classifyErrno :: proc(e: linux.Errno) -> NetErrKind {
	#partial switch e {
	case .ECONNREFUSED: return .Refused
	case .EADDRINUSE:   return .AddressInUse
	case .ENETUNREACH, .EHOSTUNREACH: return .Unreachable
	case .EPIPE, .ECONNRESET: return .Closed
	}
	return .IoFailed
}

@(private)
parseIPv4 :: proc(host: string) -> (addr: [4]u8, ok: bool) {
	// Dotted quad only. A hostname needs DNS, which blocks and therefore
	// belongs on the worker — not wired yet, so say so rather than connecting
	// somewhere unintended.
	parts := strings.split(host, ".", context.temp_allocator)
	if len(parts) != 4 do return {}, false
	for p, i in parts {
		v := 0
		if len(p) == 0 do return {}, false
		for ch in p {
			if ch < '0' || ch > '9' do return {}, false
			v = v * 10 + int(ch - '0')
		}
		if v > 255 do return {}, false
		addr[i] = u8(v)
	}
	return addr, true
}

listen :: proc(port: int) -> TuckResult(NetFd) {
	fd, err := linux.socket(.INET, .STREAM, {.NONBLOCK}, .TCP)
	if err != .NONE do return terr(NetFd, netErrCode(classifyErrno(err)))
	// SO_REUSEADDR so a restarted server does not trip over its own TIME_WAIT
	// sockets — without it, rebinding within ~60s of a shutdown fails.
	yes: b32 = true
	_ = linux.setsockopt(fd, linux.SOL_SOCKET, linux.Socket_Option.REUSEADDR, &yes)
	sa := linux.Sock_Addr_In{
		sin_family = .INET,
		sin_port   = u16be(u16(port)),
		sin_addr   = {0, 0, 0, 0},
	}
	if berr := linux.bind(fd, &sa); berr != .NONE {
		k := classifyErrno(berr)
		linux.close(fd)
		return terr(NetFd, netErrCode(k))
	}
	if lerr := linux.listen(fd, 64); lerr != .NONE {
		k := classifyErrno(lerr)
		linux.close(fd)
		return terr(NetFd, netErrCode(k))
	}
	return tok(NetFd{fd = int(fd)})
}

accept :: proc(fd: int) -> TuckResult(NetFd) {
	// Suspends on the listening fd until a client arrives. Re-parks on a
	// spurious wake (another coroutine took the connection first).
	for {
		tuckAwaitRead(fd)
		sa: linux.Sock_Addr_In
		c, err := linux.accept(linux.Fd(fd), &sa, {.NONBLOCK})
		if err == .NONE do return tok(NetFd{fd = int(c)})
		if err != .EAGAIN do return terr(NetFd, netErrCode(classifyErrno(err)))
	}
}

connect :: proc(host: string, port: int) -> TuckResult(NetFd) {
	// Non-blocking connect: the syscall returns EINPROGRESS immediately and
	// the fd becomes WRITABLE when the handshake finishes, so the task
	// suspends on write-readiness rather than blocking.
	ip, okIp := parseIPv4(host)
	if !okIp do return terr(NetFd, netErrCode(.Unreachable))
	fd, err := linux.socket(.INET, .STREAM, {.NONBLOCK}, .TCP)
	if err != .NONE do return terr(NetFd, netErrCode(classifyErrno(err)))
	sa := linux.Sock_Addr_In{
		sin_family = .INET,
		sin_port   = u16be(u16(port)),
		sin_addr   = ip,
	}
	cerr := linux.connect(fd, &sa)
	if cerr != .NONE && cerr != .EINPROGRESS {
		k := classifyErrno(cerr)
		linux.close(fd)
		return terr(NetFd, netErrCode(k))
	}
	if cerr == .EINPROGRESS {
		tuckAwaitWrite(int(fd))
		// The handshake's real outcome lands in SO_ERROR, not in connect's
		// return value.
		soErr: i32 = 0
		// getsockopt_base, not the getsockopt group: in Odin dev-2026-07 the
		// getsockopt_sock wrapper passes `cast(int) opt` into a parameter
		// declared `opt: Socket_Option` (core/sys/linux/sys.odin:751), so the
		// group fails to instantiate. Upstream bug, not ours.
		_, gerr := linux.getsockopt_base(fd, int(linux.SOL_SOCKET),
			linux.Socket_Option.ERROR, &soErr)
		if gerr == .NONE && soErr != 0 {
			linux.close(fd)
			return terr(NetFd, netErrCode(classifyErrno(linux.Errno(soErr))))
		}
	}
	return tok(NetFd{fd = int(fd)})
}

recv :: proc(fd: int, max: int) -> TuckResult(NetData) {
	// An EMPTY result means the peer closed cleanly — not an error, so callers
	// test `.data` for emptiness rather than matching a variant.
	if max <= 0 do return tok(NetData{data = ""})
	buf := make([]u8, max, context.allocator)
	for {
		tuckAwaitRead(fd)
		n, err := linux.recv(linux.Fd(fd), buf[:], {})
		if err == .NONE {
			if n == 0 do return tok(NetData{data = ""})
			return tok(NetData{data = strings.clone(string(buf[:n]))})
		}
		if err != .EAGAIN do return terr(NetData, netErrCode(classifyErrno(err)))
	}
}

send :: proc(fd: int, data: string) -> TuckResult(NetSent) {
	// Sends ALL of it, suspending on write-readiness whenever the kernel
	// buffer fills. A partial write is not surfaced: the caller asked to send
	// a value.
	if len(data) == 0 do return tok(NetSent{sent = 0})
	bytes := transmute([]u8)data
	sent := 0
	for sent < len(bytes) {
		n, err := linux.send(linux.Fd(fd), bytes[sent:], {})
		if err == .NONE {
			sent += n
		} else if err == .EAGAIN {
			tuckAwaitWrite(fd)
		} else {
			return terr(NetSent, netErrCode(classifyErrno(err)))
		}
	}
	return tok(NetSent{sent = sent})
}

close :: proc(fd: int) {
	linux.close(linux.Fd(fd))
}

// --- std/sys ---

// Runs `line` through the shell, output going where the program's own goes;
// returns its exit code (128 + signal when it was killed).
runCommand :: proc(line: string) -> int {
	cmd := strings.clone_to_cstring(line)
	defer delete(cmd)
	status := int(libc.system(cmd))
	if status & 0x7f == 0 do return (status >> 8) & 0xff
	return 128 + (status & 0x7f)
}

// popen/pclose are POSIX, not C, so core:c/libc does not declare them.
foreign import tuck_posix_c "system:c"
@(default_calling_convention = "c")
foreign tuck_posix_c {
	popen :: proc(command: cstring, mode: cstring) -> ^libc.FILE ---
	pclose :: proc(stream: ^libc.FILE) -> i32 ---
	gethostname :: proc(name: [^]u8, len: uint) -> i32 ---
	sysconf :: proc(name: i32) -> i64 ---
}

// Runs `line` through the shell (popen) and answers its stdout and exit status:
// the code it exited with, or 128 + N when signal N ended it. stderr is not
// captured. The same in tuck_rt.nim and tuck_rt.d.
captureCommand :: proc(line: string) -> Captured {
	cmd := strings.clone_to_cstring(line)
	defer delete(cmd)
	f := popen(cmd, "r")
	if f == nil do return Captured{code = 127, output = strings.clone("")}
	b := strings.builder_make()
	buf: [4096]u8
	for {
		n := libc.fread(&buf[0], 1, len(buf), f)
		if n == 0 do break
		strings.write_bytes(&b, buf[:n])
	}
	status := int(pclose(f))
	code := status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
	return Captured{code = code, output = strings.to_string(b)}
}

// --- child processes with pipes (std/sys) ---
// posix_spawnp and three pipes. The PARENT ends are plain descriptors
// (non-blocking, close-on-exec) that Tuck holds as ints and reads and writes
// through fdRead / fdWrite, which suspend only the calling task on the reactor,
// as a socket does.
foreign import tuck_spawn_c "system:c"

@(private) SpawnFileActions :: struct #align(8) { _: [80]u8 }
@(private) SpawnPoll :: struct #packed { fd: i32, events: i16, revents: i16 }

@(default_calling_convention = "c", private)
foreign tuck_spawn_c {
	posix_spawnp :: proc(pid: ^i32, file: cstring, fa: ^SpawnFileActions, attr: rawptr, argv: [^]cstring, envp: [^]cstring) -> i32 ---
	posix_spawn_file_actions_init :: proc(fa: ^SpawnFileActions) -> i32 ---
	posix_spawn_file_actions_destroy :: proc(fa: ^SpawnFileActions) -> i32 ---
	posix_spawn_file_actions_adddup2 :: proc(fa: ^SpawnFileActions, fd, newfd: i32) -> i32 ---
	posix_spawn_file_actions_addclose :: proc(fa: ^SpawnFileActions, fd: i32) -> i32 ---
	pipe :: proc(fds: ^[2]i32) -> i32 ---
	fcntl :: proc(fd: i32, cmd: i32, #c_vararg args: ..any) -> i32 ---
	signal :: proc(sig: i32, handler: rawptr) -> rawptr ---
	setenv :: proc(name: cstring, value: cstring, overwrite: i32) -> i32 ---
	unsetenv :: proc(name: cstring) -> i32 ---
	getcwd :: proc(buf: [^]u8, size: uint) -> [^]u8 ---
	chdir :: proc(path: cstring) -> i32 ---
	readlink :: proc(path: cstring, buf: [^]u8, size: uint) -> int ---
	environ: [^]cstring
}

@(private) gSpawnedOnce := false

// Starts the program (searched on PATH) named by the first of the NUL-separated
// `argv`. pid < 0: it could not be started.
spawnProcess :: proc(argv: string) -> ProcHandle {
	failed := ProcHandle{pid = -1, input = -1, output = -1, errors = -1}
	if !gSpawnedOnce {
		signal(13, rawptr(uintptr(1)))   // SIGPIPE ignored: a closed pipe is an error, not a kill
		gSpawnedOnce = true
	}
	parts := strings.split(argv, "\x00", context.temp_allocator)
	if len(parts) == 0 || len(parts[0]) == 0 do return failed
	cargs := make([]cstring, len(parts) + 1, context.temp_allocator)
	for p, i in parts do cargs[i] = strings.clone_to_cstring(p, context.temp_allocator)
	cargs[len(parts)] = nil
	inP, outP, errP: [2]i32
	if pipe(&inP) != 0 || pipe(&outP) != 0 || pipe(&errP) != 0 do return failed
	fa: SpawnFileActions
	posix_spawn_file_actions_init(&fa)
	posix_spawn_file_actions_adddup2(&fa, inP[0], 0)
	posix_spawn_file_actions_adddup2(&fa, outP[1], 1)
	posix_spawn_file_actions_adddup2(&fa, errP[1], 2)
	for fd in ([6]i32{inP[0], inP[1], outP[0], outP[1], errP[0], errP[1]}) {
		posix_spawn_file_actions_addclose(&fa, fd)
	}
	pid: i32
	rc := posix_spawnp(&pid, cargs[0], &fa, nil, raw_data(cargs), environ)
	posix_spawn_file_actions_destroy(&fa)
	linux.close(linux.Fd(inP[0])); linux.close(linux.Fd(outP[1])); linux.close(linux.Fd(errP[1]))
	if rc != 0 {
		linux.close(linux.Fd(inP[1])); linux.close(linux.Fd(outP[0])); linux.close(linux.Fd(errP[0]))
		return failed
	}
	for fd in ([3]i32{inP[1], outP[0], errP[0]}) {
		fcntl(fd, 2, 1)                              // F_SETFD, FD_CLOEXEC
		fl := fcntl(fd, 3)                           // F_GETFL
		fcntl(fd, 4, fl | 0o4000)                    // F_SETFL, O_NONBLOCK
	}
	return ProcHandle{pid = int(pid), input = int(inP[1]), output = int(outP[0]), errors = int(errP[0])}
}

// Up to `max` bytes from a pipe, suspending the calling task until some are
// there. "" is the end of the stream (every writer has closed it).
fdRead :: proc(fd: int, max_: int) -> NetData {
	if max_ <= 0 do return NetData{data = ""}
	buf := make([]u8, max_, context.allocator)
	defer delete(buf)
	for {
		tuckAwaitRead(fd)
		n, err := linux.read(linux.Fd(fd), buf[:])
		if err == .NONE {
			if n == 0 do return NetData{data = ""}
			return NetData{data = strings.clone(string(buf[:n]))}
		}
		if err != .EAGAIN do return NetData{data = ""}
	}
}

// As fdRead, but none when `timeoutMs` passes first. "" is still end of stream.
fdReadWithin :: proc(fd: int, max_: int, timeoutMs: int) -> TuckResult(NetData) {
	if max_ <= 0 do return tok(NetData{data = ""})
	buf := make([]u8, max_, context.allocator)
	defer delete(buf)
	for {
		if !tuckAwaitReadOrTimeout(fd, timeoutMs) do return tnone(NetData)
		n, err := linux.read(linux.Fd(fd), buf[:])
		if err == .NONE {
			if n == 0 do return tok(NetData{data = ""})
			return tok(NetData{data = strings.clone(string(buf[:n]))})
		}
		if err != .EAGAIN do return tok(NetData{data = ""})
	}
}

// Writes ALL of `data`, suspending on write-readiness while the pipe is full.
// Fewer than len(data) is reported when the reader has gone.
fdWrite :: proc(fd: int, data: string) -> NetSent {
	bytes := transmute([]u8)data
	sent := 0
	for sent < len(bytes) {
		n, err := linux.write(linux.Fd(fd), bytes[sent:])
		if err == .NONE {
			sent += n
		} else if err == .EAGAIN {
			tuckAwaitWrite(fd)
		} else {
			break
		}
	}
	return NetSent{sent = sent}
}

fdClose :: proc(fd: int) {
	linux.close(linux.Fd(fd))
}

@(private)
statusCode :: proc(st: u32) -> int {
	if st & 0x7f == 0 do return int((st >> 8) & 0xff)
	return 128 + int(st & 0x7f)
}

// Waits for the child and answers its exit code (128 + N when signal N ended
// it). BLOCKS the caller: read the child's output first.
waitProcess :: proc(pid: int) -> ProcCode {
	for {
		st: u32
		r, err := linux.waitpid(linux.Pid(pid), &st, {}, nil)
		if err == .NONE do return ProcCode{code = statusCode(st)}
		if err != .EINTR do return ProcCode{code = 127}
		_ = r
	}
}

// How the child ended, or none while it still runs.
pollProcess :: proc(pid: int) -> TuckResult(ProcCode) {
	st: u32
	r, err := linux.waitpid(linux.Pid(pid), &st, {.WNOHANG}, nil)
	if err != .NONE do return tok(ProcCode{code = 127})
	if r == 0 do return tnone(ProcCode)
	return tok(ProcCode{code = statusCode(st)})
}

killProcess :: proc(pid: int, sig: int) -> ProcCode {
	err := linux.kill(linux.Pid(pid), linux.Signal(sig))
	return ProcCode{code = err == .NONE ? 0 : -1}
}

setEnv :: proc(name: string, value: string) -> ProcCode {
	n := strings.clone_to_cstring(name, context.temp_allocator)
	v := strings.clone_to_cstring(value, context.temp_allocator)
	return ProcCode{code = int(setenv(n, v, 1))}
}

unsetEnv :: proc(name: string) -> ProcCode {
	n := strings.clone_to_cstring(name, context.temp_allocator)
	return ProcCode{code = int(unsetenv(n))}
}

currentDir :: proc() -> PathValue {
	buf: [4096]u8
	if getcwd(&buf[0], len(buf)) == nil do return PathValue{path = strings.clone("")}
	return PathValue{path = strings.clone(string(cstring(&buf[0])))}
}

changeDir :: proc(path: string) -> ProcCode {
	p := strings.clone_to_cstring(path, context.temp_allocator)
	return ProcCode{code = int(chdir(p))}
}

cpuCount :: proc() -> CoresValue {
	// _SC_NPROCESSORS_ONLN: 84 on Linux, 58 on Darwin and the BSDs.
	when ODIN_OS == .Linux { name :: 84 } else { name :: 58 }
	return CoresValue{cores = max(int(sysconf(name)), 1)}
}

hostName :: proc() -> NameValue {
	buf: [256]u8
	if gethostname(&buf[0], len(buf)) != 0 do return NameValue{name = strings.clone("")}
	return NameValue{name = strings.clone(string(cstring(&buf[0])))}
}

osName :: proc() -> NameValue {
	// The names Nim's hostOS uses, so a program answers the same everywhere.
	when ODIN_OS == .Linux { return NameValue{name = strings.clone("linux")} }
	else when ODIN_OS == .Darwin { return NameValue{name = strings.clone("macosx")} }
	else when ODIN_OS == .Windows { return NameValue{name = strings.clone("windows")} }
	else when ODIN_OS == .FreeBSD { return NameValue{name = strings.clone("freebsd")} }
	else { return NameValue{name = strings.clone("unknown")} }
}

exePath :: proc() -> PathValue {
	buf: [4096]u8
	n := readlink("/proc/self/exe", &buf[0], len(buf))
	if n <= 0 do return PathValue{path = strings.clone("")}
	return PathValue{path = strings.clone(string(buf[:n]))}
}

argCount :: proc() -> ArgCount {
	// Tuck counts arguments the way Nim's paramCount does: excluding argv[0].
	return ArgCount{total = max(len(os.args) - 1, 0)}
}

argAt :: proc(index: int) -> ArgValue {
	// 1-based like Nim's paramStr: 1..argCount are the arguments, 0 the program
	if index < 0 || index >= len(os.args) do return ArgValue{arg = ""}
	return ArgValue{arg = strings.clone(os.args[index])}   // fresh: the caller frees it
}

// --- signals as values (std/sys) ---
// One signalfd for the process: every watched signal is blocked for normal
// delivery and read from it instead, so receiving one is reading a descriptor
// the reactor can await. Raw syscalls with the KERNEL's 8-byte mask:
// linux.rt_sigprocmask passes the 128-byte libc set size, which the kernel
// refuses, and core:sys/linux has no signalfd wrapper.
SignalNumber :: struct {
	number: int,
}

@(private) gSigMask: u64
@(private) gSigFd: int = -1

watchSignal :: proc(number: int) {
	gSigMask |= u64(1) << uint(number - 1)
	linux.syscall(linux.SYS_rt_sigprocmask, 0, &gSigMask, rawptr(nil), 8)   // SIG_BLOCK
	flags := 0o4000 | 0o2000000    // SFD_NONBLOCK | SFD_CLOEXEC
	r := linux.syscall(linux.SYS_signalfd4, gSigFd, &gSigMask, 8, flags)
	if int(r) >= 0 do gSigFd = int(r)
}

// The next watched signal, or none after `timeoutMs`. In a task the wait
// suspends only that task; in `main` it is a plain poll.
nextSignal :: proc(timeoutMs: int) -> TuckResult(SignalNumber) {
	if gSigFd < 0 do return tnone(SignalNumber)
	info: [128]u8
	for {
		n, err := linux.read(linux.Fd(gSigFd), info[:])
		if err == .NONE && n == 128 {
			signo := int(info[0]) | int(info[1]) << 8 | int(info[2]) << 16 | int(info[3]) << 24
			return tok(SignalNumber{number = signo})
		}
		if err != .EAGAIN do return tnone(SignalNumber)
		if !tuckAwaitReadOrTimeout(gSigFd, timeoutMs) do return tnone(SignalNumber)
	}
}

// To the calling thread, which is the one that blocked it.
raiseSignal :: proc(number: int) {
	linux.tgkill(linux.getpid(), linux.gettid(), linux.Signal(number))
}

getEnv :: proc(name: string) -> TuckResult(EnvValue) {
	// Absence is ?T, not an error — the caller decides what unset means.
	value, found := os.lookup_env(name, context.allocator)
	if !found do return tnone(EnvValue)
	return tok(EnvValue{value = value})
}

exit :: proc(code: int) {
	os.exit(code)
}

// --- std/time ---

OsSeed :: struct {
	seed: u64,
}

// std/random's one shim: eight bytes of the operating system's entropy.
osSeed :: proc() -> OsSeed {
	buf: [8]u8
	crypto.rand_bytes(buf[:])
	return OsSeed{seed = (^u64)(&buf[0])^}
}

monoNs :: proc() -> NsValue {
	return NsValue{ns = u64(time.tick_now()._nsec)}
}

nowMs :: proc() -> NowMs {
	return NowMs{epochMs = u64(time.to_unix_nanoseconds(time.now()) / 1_000_000)}
}

// The reactor's timer, NOT the worker and NOT time.sleep. A sleep is the one
// "blocking" op that was never blocking-by-nature: waiting for a deadline is
// exactly what a timerfd does, so tuckSleep suspends only this coroutine while
// everything else keeps running. Offloading it would burn a thread to
// reproduce what the reactor already does for free.
//
// time.sleep here used to halt the process: the scheduler, the reactor, every
// actor and every timer, for the full duration.
sleepMs :: proc(ms: u32) {
	tuckSleep(int(ms))   // from main, the scheduler runs for the duration
}

// `lease.release` (the system layer's affine Lease): the transfer is done and
// the buffer is the CPU's again. A full fence, so what the hardware wrote is
// what the CPU reads next (hosted: there is no DMA, the fence is harmless).
tuckLeaseRelease :: proc "contextless" (lease: u32) {
	intrinsics.atomic_thread_fence(.Seq_Cst)
}

// The system layer's run-time shadow of each part's protocol state: `enter`
// stores a state's code, `x is S` reads it; zero is the protocol's `start`.
tuckPartStates: [64]u8

tuckPartEnter :: proc "contextless" (slot: int, code: int) {
	intrinsics.volatile_store(&tuckPartStates[slot], u8(code))
}

tuckPartIs :: proc "contextless" (slot: int, code: int) -> bool {
	return int(intrinsics.volatile_load(&tuckPartStates[slot])) == code
}

// `lend B to X` / `take B from X`: a buffer changes hands; a full fence.
tuckHandover :: proc "contextless" () {
	intrinsics.atomic_thread_fence(.Seq_Cst)
}

// The system layer's shares: a slot each, typed at use, inside its `lock`.
tuckShares: [64]i64
