// The VALUE half of the Odin runtime: results, drop and copy, Seq and Array
// access, checked arithmetic, arenas, pools and slabs. Pure: no OS, so the
// hosted runtime (tuck_rt.odin) and the metal one (compiler/tuckrt_metal,
// bare-metal roadmap Phase 8) compile this same file. What a failure DOES is
// each runtime's own: tuckOutOfBounds, tuckOverflowTrap, tuckDivTrap,
// tuckPoolMisuse and tuckSlabMisuse print and exit on a host and stop with a
// PANIC on a board, with the same words.
package tuckrt

import "base:intrinsics"
import "base:runtime"
import "core:strings"

// A message of words and integers, built without fmt (a board has none).
tuckWords :: proc(parts: ..any) -> string {
	b := strings.builder_make()
	for p in parts {
		switch v in p {
		case string: strings.write_string(&b, v)
		case int:    strings.write_int(&b, v)
		case i32:    strings.write_int(&b, int(v))
		case u32:    strings.write_u64(&b, u64(v))
		case u64:    strings.write_u64(&b, v)
		}
	}
	return strings.to_string(b)
}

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
	err:    u32, // app-wide error code; meaningful only when status == .Err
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

terr :: proc($T: typeid, code: u32) -> TuckResult(T) {
	return TuckResult(T){status = .Err, err = code}
}

tnone :: proc($T: typeid) -> TuckResult(T) {
	return TuckResult(T){status = .Absent}
}

// `?` propagation: forward failure OR absence unchanged (status-preserving)
tfwd :: proc($T: typeid, status: TuckStatus, err: u32) -> TuckResult(T) {
	return TuckResult(T){status = status, err = err}
}

// Same FNV-1a fold as tuck_rt.nim's errCode and the emitter's odinErrCode:
// stable across builds and backends, no tables.
errCode :: proc(name: string) -> u32 {
	h: u32 = 2166136261
	for c in transmute([]u8)name {
		h = (h ~ u32(c)) * 16777619
	}
	return max(h & 0x7FFF_FFFF, 1)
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
	bytes := tuckBlockNew(n * size_of(T), align_of(T), context.allocator)
	runtime.mem_copy_non_overlapping(raw_data(bytes), raw_data(items), n * size_of(T))
	return transmute([dynamic]T)runtime.Raw_Dynamic_Array{
		data = raw_data(bytes), len = n, cap = n, allocator = context.allocator,
	}
}

// RULE G, the glue: what dropping and copying a value of any type means,
// read off Odin's own type info, so one walk serves every type a program
// declares. The compiler prints `tuckFree`/`tuckSeqCopy` for a Seq of plain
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
		if edgeElem(v) != nil do return true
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
		if s.data != nil do tuckBlockFree(s.data, s.len, context.allocator)
		s^ = {}
	case runtime.Type_Info_Dynamic_Array:
		a := (^runtime.Raw_Dynamic_Array)(p)
		if a.data == nil do return
		if tuckHasHeap(v.elem) {
			for i in 0 ..< a.len {
				tuckDropAt(rawptr(uintptr(a.data) + uintptr(i * v.elem_size)), v.elem)
			}
		}
		tuckBlockFree(a.data, a.cap * v.elem_size, a.allocator)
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
		if elem := edgeElem(v); elem != nil {
			at := (^rawptr)(p)
			if at^ == nil do return
			tuckDropAt(at^, elem)
			tuckBlockFree(at^, elem.size, context.allocator)
			at^ = nil
			return
		}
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
			s^ = tuckStrClone(s^)
		}
	case runtime.Type_Info_Dynamic_Array:
		a := (^runtime.Raw_Dynamic_Array)(p)
		n := a.len
		src := a.data
		a^ = {}
		if n == 0 do return
		bytes := tuckBlockNew(n * v.elem_size, v.elem.align, context.allocator)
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
		if elem := edgeElem(v); elem != nil {
			at := (^rawptr)(p)
			if at^ == nil do return
			bytes := tuckBlockNew(elem.size, elem.align, context.allocator)
			runtime.mem_copy_non_overlapping(raw_data(bytes), at^, elem.size)
			at^ = raw_data(bytes)
			tuckCopyAt(at^, elem)
			return
		}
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
	// A str and a Seq are most of what is dropped, and their type is known
	// here: only the rest walks type information.
	when T == string {
		if raw_data(value) != nil do tuckBlockFree(raw_data(value), len(value), context.allocator)
	} else when intrinsics.type_is_dynamic_array(T) {
		if raw_data(value) == nil do return
		if tuckTypeOwns(intrinsics.type_elem_type(T)) {
			for e in value do tuckDrop(e)
		}
		tuckFree(value)
	} else when intrinsics.type_is_specialization_of(T, TuckResult) {
		tuckDrop(value.value)   // none and an error hold a zero value
	} else when !(intrinsics.type_is_numeric(T) || intrinsics.type_is_boolean(T) ||
		intrinsics.type_is_enum(T) || intrinsics.type_is_pointer(T) ||
		intrinsics.type_is_rune(T) || T == rawptr) {
		if !tuckTypeOwns(T) { return }
		v := value
		tuckDropAt(rawptr(&v), type_info_of(T))
	}
}

// A str of its own; an empty one owns no block.
tuckStrFree :: #force_inline proc(s: string) {
	// A str's bytes, freed straight (drop_plan's dsText): `tuckDrop`'s branch
	// for a string, without the call through its `when` chain.
	if raw_data(s) != nil do tuckBlockFree(raw_data(s), len(s), context.allocator)
}

tuckStrClone :: proc(s: string) -> string {
	bytes := tuckBlockNew(len(s), 1, context.allocator)
	copy(bytes, s)
	return string(bytes)
}

tuckCopy :: proc(value: $T) -> T {
	// A copy of `value` that shares no buffer with it.
	when intrinsics.type_is_numeric(T) || intrinsics.type_is_boolean(T) ||
		intrinsics.type_is_enum(T) || intrinsics.type_is_pointer(T) ||
		intrinsics.type_is_rune(T) || T == rawptr {
		return value
	} else when T == string {
		return tuckStrClone(value)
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

tuckAt_slice :: proc(items: []$T, index: int, loc := #caller_location) -> T {
	if index < 0 || index >= len(items) { tuckOutOfBounds(index, len(items), "at", loc) }
	return items[index]
}

tuckAt_dyn :: proc(items: [dynamic]$T, index: int, loc := #caller_location) -> T {
	return tuckAt_slice(items[:], index, loc)
}

// A recursive sum's edge (`| Node({left: Tree})`): the subtree, in a block of
// its own. It owns that block, as a Seq of one would, in a pointer's room.
// `owned` takes none; it tells the walks below from a struct with a pointer,
// which nothing follows.
TuckOwned :: struct {}
TuckEdge :: struct($T: typeid) {
	at:    ^T,
	owned: TuckOwned,
}

// The box is the arena's when it is the allocator: short of the allocator
// interface, whose two calls and a switch were half of binary-trees (#206).
tuckEdge :: proc($T: typeid, value: T) -> TuckEdge(T) {
	at := (^T)(raw_data(tuckBlockNew(size_of(T), align_of(T), context.allocator)))
	at^ = value
	return TuckEdge(T){at = at}
}

// Gives an edge's box back, as it was taken (tuckEdge).
tuckEdgeFree :: #force_inline proc(at: ^$T) {
	tuckBlockFree(at, size_of(T), context.allocator)
}

// What an edge points at, or nil when `v` is any other struct.
@(private)
edgeElem :: #force_inline proc(v: runtime.Type_Info_Struct) -> ^runtime.Type_Info {
	if v.field_count != 2 || v.types[1].id != typeid_of(TuckOwned) do return nil
	return v.types[0].variant.(runtime.Type_Info_Pointer).elem
}

tuckAt_edge :: #force_inline proc(edge: TuckEdge($T), index: int, loc := #caller_location) -> T {
	return edge.at^
}

tuckAt :: proc{tuckAt_slice, tuckAt_dyn, tuckAt_edge}

at :: proc{tuckAt_slice, tuckAt_dyn}

tuckSetAt_slice :: proc(items: []$T, index: int, value: T, loc := #caller_location) {
	// The container owns its elements (rule G): the one replaced is dropped.
	// `value` is evaluated before the call, so it may read the old element.
	if index < 0 || index >= len(items) { tuckOutOfBounds(index, len(items), "setAt", loc) }
	old := items[index]
	items[index] = value
	tuckDrop(old)
}

tuckSetAt_dyn :: proc(items: [dynamic]$T, index: int, value: T, loc := #caller_location) {
	tuckSetAt_slice(items[:], index, value, loc)
}

tuckSetAt_edge :: proc(edge: TuckEdge($T), index: int, value: T, loc := #caller_location) {
	old := edge.at^
	edge.at^ = value
	tuckDrop(old)
}

tuckSetAt :: proc{tuckSetAt_slice, tuckSetAt_dyn, tuckSetAt_edge}

setAt :: proc{tuckSetAt_slice, tuckSetAt_dyn}

// `xs[i] = v` over elements that own: the element it replaces, handed back for
// the caller to drop by its type's plan (drop_plan).
tuckSwapAt :: #force_inline proc(items: [dynamic]$T, index: int, value: T, loc := #caller_location) -> T {
	if index < 0 || index >= len(items) { tuckOutOfBounds(index, len(items), "setAt", loc) }
	old := items[index]
	items[index] = value
	return old
}

// `xs[i] = v` where the compiler knows an element owns nothing: a store.
tuckPutAt :: proc(items: [dynamic]$T, index: int, value: T, loc := #caller_location) {
	if index < 0 || index >= len(items) { tuckOutOfBounds(index, len(items), "setAt", loc) }
	items[index] = value
}

// std/seq's `takeOut`: the element at `index`, moved out; `none` is left. By
// value, as `setAt`: the length does not change.
takeOut :: proc(items: [dynamic]TuckResult($T), index: int, loc := #caller_location) -> TuckResult(T) {
	if index < 0 || index >= len(items) { tuckOutOfBounds(index, len(items), "takeOut", loc) }
	value := items[index]
	items[index] = TuckResult(T){status = .Absent}
	return value
}

// std/seq's `swap`: two elements trade places; nothing is copied.
swap :: proc(items: [dynamic]$T, a, b: int, loc := #caller_location) {
	if a < 0 || a >= len(items) { tuckOutOfBounds(a, len(items), "swap", loc) }
	if b < 0 || b >= len(items) { tuckOutOfBounds(b, len(items), "swap", loc) }
	items[a], items[b] = items[b], items[a]
}

// `Array[N, T]` needs its OWN pair, separate from tuckAt/tuckSetAt above.
// core.array's `at`/`setAt` cannot be plain Tuck functions using `items[i]`:
// the bracket-index dispatch routes to whatever `fn at` is in scope, which —
// inside `at`'s OWN body — is `at` itself. A Tuck-body `at` for Array[N, T]
// self-recurses infinitely rather than indexing. std/seq.tuck's `at`/`setAt`
// dodge this because THIS proc, not a Tuck fn, is what the bracket actually
// lowers to; core.array's `at`/`setAt` must be `extern` declarations bound
// to these, with no Tuck body to recurse in — same shape, one container over.
tuckArrayAt :: proc(items: [$N]$T, index: int, loc := #caller_location) -> T {
	if index < 0 || index >= N { tuckOutOfBounds(index, N, "at", loc) }
	return items[index]
}

tuckArraySetAt :: proc(items: ^[$N]$T, index: int, value: T, loc := #caller_location) {
	if index < 0 || index >= N { tuckOutOfBounds(index, N, "setAt", loc) }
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
		if !tuckEqual(a[i], b[i]) { return false }
	}
	return true
}

// ...whose elements have a comparison generated from their type.
tuckSeqEqBy :: proc(a, b: [dynamic]$T, $same: proc(a, b: T) -> bool) -> bool {
	if len(a) != len(b) { return false }
	for i in 0 ..< len(a) {
		if !same(a[i], b[i]) { return false }
	}
	return true
}

tuckEqualAt :: proc(a, b: rawptr, ti: ^runtime.Type_Info) -> bool {
	// Do two values of one type hold the same thing, at any depth? The walk
	// tuckDropAt and tuckCopyAt make, asking instead of changing.
	base := runtime.type_info_base(ti)
	if base == nil do return true
	#partial switch v in base.variant {
	case runtime.Type_Info_String:
		if v.is_cstring do return (^cstring)(a)^ == (^cstring)(b)^
		return (^string)(a)^ == (^string)(b)^
	case runtime.Type_Info_Float:
		// Not by its bytes: -0.0 equals 0.0, and a NaN equals nothing.
		if base.size == 4 do return (^f32)(a)^ == (^f32)(b)^
		if base.size == 8 do return (^f64)(a)^ == (^f64)(b)^
	case runtime.Type_Info_Dynamic_Array:
		x, y := (^runtime.Raw_Dynamic_Array)(a), (^runtime.Raw_Dynamic_Array)(b)
		return x.len == y.len && tuckEqualRun(x.data, y.data, x.len, v.elem)
	case runtime.Type_Info_Array:
		return tuckEqualRun(a, b, v.count, v.elem)
	case runtime.Type_Info_Enumerated_Array:
		return tuckEqualRun(a, b, v.count, v.elem)
	case runtime.Type_Info_Struct:
		if elem := edgeElem(v); elem != nil {
			return tuckEqualAt((^rawptr)(a)^, (^rawptr)(b)^, elem)
		}
		for i in 0 ..< int(v.field_count) {
			at := v.offsets[i]
			if !tuckEqualAt(rawptr(uintptr(a) + at), rawptr(uintptr(b) + at), v.types[i]) do return false
		}
		return true
	case runtime.Type_Info_Union:
		held := tuckUnionVariant(a, v)
		return held == tuckUnionVariant(b, v) && tuckEqualAt(a, b, held)
	}
	return runtime.memory_compare(a, b, base.size) == 0
}

tuckEqualRun :: proc(a, b: rawptr, n: int, elem: ^runtime.Type_Info) -> bool {
	// `n` elements in a row, each equal to its twin.
	for i in 0 ..< n {
		at := uintptr(i * elem.size)
		if !tuckEqualAt(rawptr(uintptr(a) + at), rawptr(uintptr(b) + at), elem) do return false
	}
	return true
}

tuckEqual :: proc(a, b: $T) -> bool {
	// `==` for a type Odin will not compare: a sum, or a record that holds a
	// Seq or a sum, at any depth.
	when intrinsics.type_is_comparable(T) && !intrinsics.type_is_union(T) && !intrinsics.type_is_struct(T) {
		return a == b
	} else {
		a, b := a, b
		return tuckEqualAt(rawptr(&a), rawptr(&b), type_info_of(T))
	}
}

count :: proc(items: [dynamic]$T) -> int { return len(items) }

push :: proc(items: [dynamic]$T, value: T) -> [dynamic]T {
	// A new seq that shares nothing with `items`: its elements are copied
	// too (a str or a nested seq element would otherwise be freed twice,
	// once with each seq).
	result := tuckCopy(items)
	append(&result, value)
	return result
}

// Checked arithmetic on a narrow integer (issue #16, step 3): `+ - *` with the
// overflow policy the author's type chose — trap (the default), wrap, or
// saturate. Value semantics, so never stripped in a release build.
OvOp :: enum { Add, Sub, Mul }
OvPolicy :: enum { Trap, Wrap, Sat }

// `a /f b` where `b` may be a constant zero: Odin refuses that division when it
// can fold it, and IEEE's answer (Inf, NaN) is the one Tuck gives (#250).
tuckDivF :: #force_inline proc "contextless" (a, b: $T) -> T { return a / b }

// The way to the traps. Only a board reports where it stopped
// (`tuck_metal.odin`); passing the place on a host made each check too big for
// LLVM to inline the function around it.
@(private)
stopOver :: #force_inline proc "contextless" (ty, op: string, loc: runtime.Source_Code_Location) {
	when ODIN_OS == .Freestanding { tuckOverflowTrap(ty, op, loc) } else { tuckOverflowTrap(ty, op) }
}

@(private)
stopDiv :: #force_inline proc "contextless" (ty, op: string, loc: runtime.Source_Code_Location) {
	when ODIN_OS == .Freestanding { tuckDivTrap(ty, op, loc) } else { tuckDivTrap(ty, op) }
}

// `a /i b`, truncating; the minimum divided by -1 faults on the host, so it
// stops as an overflow.
tuckDivI :: #force_inline proc "contextless" (a, b: $T, tn: string, loc := #caller_location) -> T
	where intrinsics.type_is_integer(T) {
	if b == 0 { stopDiv(tn, "/i", loc) }
	when intrinsics.type_is_unsigned(T) == false {
		if b == -1 && a == min(T) { stopOver(tn, "/i", loc) }
	}
	return a / b
}

// `a % b`; the minimum mod -1 is 0, which the host's divide faults on.
tuckModI :: #force_inline proc "contextless" (a, b: $T, tn: string, loc := #caller_location) -> T
	where intrinsics.type_is_integer(T) {
	if b == 0 { stopDiv(tn, "%", loc) }
	when intrinsics.type_is_unsigned(T) == false {
		if b == -1 { return 0 }
	}
	return a % b
}

tuckArith :: #force_inline proc "contextless" (a, b: $T, $op: OvOp, $pol: OvPolicy, tn: string, loc := #caller_location) -> T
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
	if intrinsics.expect(over, false) {
		when pol == .Trap {
			opname := "*"
			when op == .Add { opname = "+" } else when op == .Sub { opname = "-" }
			stopOver(tn, opname, loc)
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

// A number on its way into a type that may not hold it
// (compiler/lowering_conversions). Has `T` this one, a float's fraction dropped?
@(private)
holds :: #force_inline proc "contextless" ($T: typeid, v: $S) -> bool {
	when intrinsics.type_is_float(S) {
		f, lo, hi := f64(v), f64(min(T)), f64(max(T))
		return (f > lo - 1 || f == lo) && f < hi + 1
	} else when !intrinsics.type_is_numeric(S) {
		return true
	} else when intrinsics.type_is_unsigned(S) {
		return u64(v) <= u64(max(T))
	} else when intrinsics.type_is_unsigned(T) {
		return v >= 0 && u64(v) <= u64(max(T))
	} else {
		return i64(v) >= i64(min(T)) && i64(v) <= i64(max(T))
	}
}

// One it does not hold stops the program,
tuckFit :: #force_inline proc "contextless" ($T: typeid, v: $S, tn: string, loc := #caller_location) -> T {
	if !intrinsics.expect(holds(T, v), true) { stopOver(tn, "conversion", loc) }
	return T(v)
}

// ...or becomes the nearest one: `[saturating]`.
tuckClamp :: #force_inline proc "contextless" ($T: typeid, v: $S, tn: string, loc := #caller_location) -> T {
	if holds(T, v) { return T(v) }
	when intrinsics.type_is_float(S) {
		if v != v { stopOver(tn, "conversion", loc) }     // no number is near NaN
	}
	return min(T) if v < 0 else max(T)
}

// A type parameter's value: an integer's low bits, a float that must fit.
tuckLow :: #force_inline proc "contextless" ($T: typeid, v: $S, tn: string, loc := #caller_location) -> T {
	when intrinsics.type_is_float(S) { return tuckFit(T, v, tn, loc) } else { return T(v) }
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
		tuckPush(xs, v)
	}
}

// `xs += v`: Odin's `append` with its growth rule, but the element is stored
// here and the block comes straight from the arena.
tuckPush :: #force_inline proc(xs: ^[dynamic]$T, v: T) {
	a := (^runtime.Raw_Dynamic_Array)(xs)
	if a.len >= a.cap do tuckRoom(a, max(2 * a.cap, 8), size_of(T), align_of(T))
	(^T)(uintptr(a.data) + uintptr(a.len) * size_of(T))^ = v
	a.len += 1
}

// Room for `room` elements, more than there is. The new part is not zeroed: a
// push writes it before anything reads it.
@(private)
tuckRoom :: proc(a: ^runtime.Raw_Dynamic_Array, room, size, alignment: int) {
	if a.allocator.procedure == nil do a.allocator = context.allocator
	if room * size > 4096 {   // past the arena: `realloc` may grow in place
		bytes, _ := runtime.non_zero_mem_resize(a.data, a.cap * size, room * size, alignment, a.allocator)
		assert(raw_data(bytes) != nil, "out of memory")
		a.data = raw_data(bytes)
	} else if size > 0 {
		bytes := tuckBlockNew(room * size, alignment, a.allocator)
		assert(raw_data(bytes) != nil, "out of memory")
		if a.data != nil {
			runtime.mem_copy_non_overlapping(raw_data(bytes), a.data, a.len * size)
			tuckBlockFree(a.data, a.cap * size, a.allocator)
		}
		a.data = raw_data(bytes)
	}
	a.cap = room
}

// Frees a Seq's one buffer: `delete`, straight to the arena.
tuckFree :: #force_inline proc(xs: [dynamic]$T) {
	a := transmute(runtime.Raw_Dynamic_Array)xs
	if a.data != nil do tuckBlockFree(a.data, a.cap * size_of(T), a.allocator)
}

tuckReserve :: proc(xs: ^[dynamic]$T, extra: int) {
	if extra <= 0 do return
	a := (^runtime.Raw_Dynamic_Array)(xs)
	if a.len + extra > a.cap do tuckRoom(a, a.len + extra, size_of(T), align_of(T))
}

// splitmix64's finalizer: spreads an integer's bits so the low ones, which a
// table indexes by, depend on all of them. The same on every backend.
tuckMix :: proc(x: u64) -> u64 {
	z := x + 0x9e3779b97f4a7c15
	z = (z ~ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ~ (z >> 27)) * 0x94d049bb133111eb
	return z ~ (z >> 31)
}

// What table keys are hashed under. A host makes it of this run alone
// (tuckSeedKeys), so nobody outside can choose keys that collide (#395); a
// board has no entropy to ask for.
tuckKeySeed := [2]u64{0x736f6d6570736575, 0x646f72616e646f6d}

// SipHash-1-3 of `data` under the run's seed.
tuckSip :: proc(data: string) -> u64 {
	round :: #force_inline proc "contextless" (v: ^[4]u64) {
		v[0] += v[1]; v[2] += v[3]
		v[1] = (v[1] << 13 | v[1] >> 51) ~ v[0]
		v[3] = (v[3] << 16 | v[3] >> 48) ~ v[2]
		v[0] = v[0] << 32 | v[0] >> 32
		v[2] += v[1]; v[0] += v[3]
		v[1] = (v[1] << 17 | v[1] >> 47) ~ v[2]
		v[3] = (v[3] << 21 | v[3] >> 43) ~ v[0]
		v[2] = v[2] << 32 | v[2] >> 32
	}
	v := [4]u64 {
		tuckKeySeed[0] ~ 0x736f6d6570736575, tuckKeySeed[1] ~ 0x646f72616e646f6d,
		tuckKeySeed[0] ~ 0x6c7967656e657261, tuckKeySeed[1] ~ 0x7465646279746573,
	}
	word: u64
	for i in 0 ..< len(data) {
		word |= u64(data[i]) << (u64(i & 7) * 8)
		if i & 7 == 7 {
			v[3] ~= word
			round(&v)
			v[0] ~= word
			word = 0
		}
	}
	word |= u64(len(data)) << 56
	v[3] ~= word
	round(&v)
	v[0] ~= word
	v[2] ~= 0xff
	round(&v)
	round(&v)
	round(&v)
	return v[0] ~ v[1] ~ v[2] ~ v[3]
}

// The hash of any key a table can hold, under the run's seed: a string by its
// bytes, an integer, bool or enum by value, anything else by its text.
hashKey :: proc(key: $T) -> u64 {
	when T == string {
		return tuckSip(key)
	} else when intrinsics.type_is_integer(T) || intrinsics.type_is_boolean(T) || intrinsics.type_is_enum(T) {
		return tuckMix(u64(key) ~ tuckKeySeed[0])
	} else {
		text := toStr(key)
		defer delete(text)
		return tuckSip(text)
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
		tuckPoolMisuse(tuckWords(what, " of a handle that names no slot (", i, ")"))
	} else if pool.state[i] == .Free {
		tuckPoolMisuse(tuckWords(what, " of slot ", i, ", which nobody holds"))
	} else if pool.gen[i] != h.gen {
		tuckPoolMisuse(tuckWords(what, " of a stale handle for slot ", i, ": tenancy ", h.gen,
		                         ", slot is on ", pool.gen[i]))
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

// log2 of the cells per chunk: the most that fit in SLAB_CHUNK_BYTES, >= 1.
// Every access asks, and LLVM does not fold a loop that counts it: a leading-zero
// count of a constant is one.
slab_chunk_shift :: #force_inline proc "contextless" ($T: typeid) -> u32 {
	FIT :: SLAB_CHUNK_BYTES / size_of(SlabCell(T))
	return 63 - u32(intrinsics.count_leading_zeros(u64(max(FIT, 1))))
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
		if pi >= SLAB_TOP_N do tuckSlabMisuse(s.name, tuckWords("full (", i, " cells)"))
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
	if r.slot >= s.len do tuckSlabMisuse(s.name, tuckWords("stale reference to cell ", r.slot))
	return r.slot
}

@(private)
slab_check_tenancy :: #force_inline proc(name: string, link: i32, gen: u32, r: SlabRef) {
	if link != SLAB_LIVE || gen != r.gen do tuckSlabMisuse(name, tuckWords("stale reference to cell ", r.slot))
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

// Which variant a sum that carries data holds, counted from 0 in declaration
// order. Odin keeps the tag beside the union's storage and offers no operator
// for it; a decision table keys on it. A nil union reads as the first variant,
// as the transition checks' `tag_<T>` does.
union_ordinal :: proc "contextless" (v: $T) -> int where intrinsics.type_is_union(T) {
	u := v
	Tag :: intrinsics.type_union_tag_type(T)
	tag := (^Tag)(uintptr(&u) + intrinsics.type_union_tag_offset(T))^
	return max(int(tag) - int(intrinsics.type_union_base_tag_value(T)), 0)
}

// --- the text of a value made of parts ---------------------------------------
//
// The way Tuck writes it (#365): a list is `[1, 2]`, a record
// `{x: 1, name: "a"} P`, a variant `{r: 2} Shape.Circle`, an option its value or
// `none`. What Tuck has no literal for is marked: `<err 7>`, `<ref 0.1>` (its
// cell and that cell's tenancy), `<fn>`. The twins are in tuck_rt.nim,
// tuckrt_d/tuck_text.d and c_text.nim; tests/contract/ holds the four to one answer.

@(private)
putText :: proc(o: ^[dynamic]u8, s: string) { append(o, ..transmute([]u8)s) }

@(private)
putQuoted :: proc(o: ^[dynamic]u8, s: string) {
	putText(o, `"`)
	for i in 0 ..< len(s) {
		switch s[i] {
		case '\\': putText(o, `\\`)
		case '"':  putText(o, `\"`)
		case '\n': putText(o, `\n`)
		case '\t': putText(o, `\t`)
		case '\r': putText(o, `\r`)
		case 0:    putText(o, `\0`)
		case:      append(o, s[i])
		}
	}
	putText(o, `"`)
}

// A leaf, by its own `toStr`.
@(private)
putPlain :: proc(o: ^[dynamic]u8, v: $T) {
	t := toStr(v)
	putText(o, t)
	delete(t)
}

// A type's own name: `tuckˑtypeˑP` is `P`, `tuckˑtypeˑBox($T=int)` is `Box`.
@(private)
shownName :: proc(name: string) -> string {
	from := 0
	for i in 0 ..< len(name) {
		if name[i] == '(' do return name[from:i]
		if i > 0 && name[i - 1] == 0xCB && name[i] == 0x91 do from = i + 1
	}
	return name[from:]
}

@(private)
startsWith :: proc(s, prefix: string) -> bool {
	return len(s) >= len(prefix) && s[:len(prefix)] == prefix
}

@(private)
tagName :: proc(p: rawptr, e: runtime.Type_Info_Enum) -> string {
	v: i64
	switch runtime.type_info_base(e.base).size {
	case 1: v = i64((^i8)(p)^)
	case 2: v = i64((^i16)(p)^)
	case 4: v = i64((^i32)(p)^)
	case:   v = (^i64)(p)^
	}
	for x, i in e.values do if i64(x) == v do return e.names[i]
	return "?"
}

@(private)
putInteger :: proc(o: ^[dynamic]u8, p: rawptr, size: int, signed: bool) {
	switch size {
	case 1: if signed { putPlain(o, (^i8)(p)^) } else { putPlain(o, (^u8)(p)^) }
	case 2: if signed { putPlain(o, (^i16)(p)^) } else { putPlain(o, (^u16)(p)^) }
	case 4: if signed { putPlain(o, (^i32)(p)^) } else { putPlain(o, (^u32)(p)^) }
	case:   if signed { putPlain(o, (^i64)(p)^) } else { putPlain(o, (^u64)(p)^) }
	}
}

@(private)
putItems :: proc(o: ^[dynamic]u8, data: rawptr, n: int, elem: ^runtime.Type_Info, size: int) {
	putText(o, "[")
	for i in 0 ..< n {
		if i > 0 do putText(o, ", ")
		putValue(o, rawptr(uintptr(data) + uintptr(i * size)), elem)
	}
	putText(o, "]")
}

@(private)
putFields :: proc(o: ^[dynamic]u8, p: rawptr, s: runtime.Type_Info_Struct) {
	putText(o, "{")
	for i in 0 ..< int(s.field_count) {
		if s.names[i] == "_" do continue // what Odin gives an empty struct
		if i > 0 do putText(o, ", ")
		putText(o, s.names[i])
		putText(o, ": ")
		putValue(o, rawptr(uintptr(p) + s.offsets[i]), s.types[i])
	}
	putText(o, "}")
}

@(private)
hasFields :: proc(s: runtime.Type_Info_Struct) -> bool {
	return s.field_count > 0 && s.names[0] != "_"
}

@(private)
putCarrier :: proc(o: ^[dynamic]u8, p: rawptr, s: runtime.Type_Info_Struct) {
	switch (^TuckStatus)(p)^ {
	case .Absent: putText(o, "none")
	case .Err:
		putText(o, "<err ")
		putPlain(o, (^u32)(rawptr(uintptr(p) + s.offsets[1]))^)
		putText(o, ">")
	case .Ok:
		if s.types[2].id == typeid_of(TuckUnit) {
			putText(o, "ok")
		} else {
			putValue(o, rawptr(uintptr(p) + s.offsets[2]), s.types[2])
		}
	}
}

// Every interface's value is a tag, `<Name>Tag`, then a place for each satisfier.
@(private)
isAnyOf :: proc(name: string, s: runtime.Type_Info_Struct) -> bool {
	if s.field_count < 2 || s.names[0] != "tag" do return false
	tag, named := s.types[0].variant.(runtime.Type_Info_Named)
	return named && len(tag.name) == len(name) + 3 && startsWith(tag.name, name) && tag.name[len(name):] == "Tag"
}

@(private)
putStruct :: proc(o: ^[dynamic]u8, p: rawptr, id: typeid, name: string, s: runtime.Type_Info_Struct) {
	if elem := edgeElem(s); elem != nil {
		putValue(o, (^rawptr)(p)^, elem)
	} else if id == typeid_of(SlabRef) || id == typeid_of(PoolHandle) {
		putText(o, "<ref ")
		putPlain(o, (^u32)(p)^)
		putText(o, ".")
		putPlain(o, (^u32)(rawptr(uintptr(p) + s.offsets[1]))^)
		putText(o, ">")
	} else if startsWith(name, "TuckResult(") {
		putCarrier(o, p, s)
	} else if isAnyOf(name, s) {
		tag := runtime.type_info_base(s.types[0]).variant.(runtime.Type_Info_Enum)
		live := tagName(p, tag)
		for n, i in tag.names do if n == live {
			putValue(o, rawptr(uintptr(p) + s.offsets[i + 1]), s.types[i + 1])
		}
	} else {
		putFields(o, p, s)
		if name != "" && !startsWith(name, "TRec_") {
			putText(o, " ")
			putText(o, shownName(name))
		}
	}
}

@(private)
putUnion :: proc(o: ^[dynamic]u8, p: rawptr, name: string, u: runtime.Type_Info_Union) {
	live := tuckUnionVariant(p, u)
	if live == nil do return
	if s, ok := runtime.type_info_base(live).variant.(runtime.Type_Info_Struct); ok && hasFields(s) {
		putFields(o, p, s)
		putText(o, " ")
	}
	putText(o, shownName(name))
	putText(o, ".")
	// The variant's struct is `<sum>_<variant>`.
	putText(o, live.variant.(runtime.Type_Info_Named).name[len(name) + 1:])
}

// The value at `p` as it is written inside another value: a text in quotes, a
// tag with its type's name.
@(private)
putValue :: proc(o: ^[dynamic]u8, p: rawptr, ti: ^runtime.Type_Info) {
	name := ""
	if n, ok := ti.variant.(runtime.Type_Info_Named); ok do name = n.name
	base := runtime.type_info_base(ti)
	#partial switch v in base.variant {
	case runtime.Type_Info_Integer: putInteger(o, p, base.size, v.signed)
	case runtime.Type_Info_Float:
		if base.size == 4 { putPlain(o, (^f32)(p)^) } else { putPlain(o, (^f64)(p)^) }
	case runtime.Type_Info_Boolean: putText(o, "true" if (^bool)(p)^ else "false")
	case runtime.Type_Info_String:
		if v.is_cstring { putText(o, "<raw>") } else { putQuoted(o, (^string)(p)^) }
	case runtime.Type_Info_Enum:
		putText(o, shownName(name))
		putText(o, ".")
		putText(o, tagName(p, v))
	case runtime.Type_Info_Dynamic_Array:
		a := (^runtime.Raw_Dynamic_Array)(p)
		putItems(o, a.data, a.len, v.elem, v.elem_size)
	case runtime.Type_Info_Slice:
		a := (^runtime.Raw_Slice)(p)
		putItems(o, a.data, a.len, v.elem, v.elem_size)
	case runtime.Type_Info_Array: putItems(o, p, v.count, v.elem, v.elem_size)
	case runtime.Type_Info_Enumerated_Array: putItems(o, p, v.count, v.elem, v.elem_size)
	case runtime.Type_Info_Struct: putStruct(o, p, ti.id, name, v)
	case runtime.Type_Info_Union: putUnion(o, p, name, v)
	case runtime.Type_Info_Procedure: putText(o, "<fn>")
	case: putText(o, "<raw>")
	}
}

tuckValueText :: proc(value: $T) -> string {
	value := value
	o: [dynamic]u8
	putValue(&o, &value, type_info_of(T))
	r := tuckStrOwned(string(o[:]))
	delete(o)
	return r
}
