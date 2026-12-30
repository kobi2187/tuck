// Guarded buffers for the Odin backend: the binding of
// compiler/tuckrt_c/tuck_region.c, which says how a region is laid out. It is
// linked from the runtime's one C archive, with minicoro. Only the wrapper a
// C fn taking a `BufRead` or a `BufWrite` gets (compiler/extern_bufs.nim)
// calls these.
package tuckrt

foreign import tkregion "minicoro.a"

TuckRegion :: struct {
	base:   rawptr,
	start:  [^]u8, // the bytes; the pages around them are unmapped
	size:   i64,
	mapped: i64,
}

@(default_calling_convention = "c", private)
foreign tkregion {
	tk_region_in :: proc(p: [^]u8, n: i64, fn, buf: cstring) -> TuckRegion ---
	tk_region_out :: proc(n: i64, fn, buf: cstring) -> TuckRegion ---
	tk_region_fits :: proc(r: TuckRegion, length: u64) -> i32 ---
	tk_region_drop :: proc(r: TuckRegion) ---
}

// A copy of `bytes`, in read-only pages: what C reads. `fn` and `buf`
// (literals) name it in the message a fault in its pages gives.
tuckRegionIn :: proc(bytes: [dynamic]u8, fn, buf: cstring) -> TuckRegion {
	return tk_region_in(len(bytes) == 0 ? nil : raw_data(bytes), i64(len(bytes)), fn, buf)
}

// Zeroed room for `room` bytes: what C writes.
tuckRegionOut :: proc(room: int, fn, buf: cstring) -> TuckRegion {
	return tk_region_out(i64(room), fn, buf)
}

// The `length` bytes C wrote, copied out, or none when that length does not
// fit the room it was given.
tuckRegionTake :: proc(r: TuckRegion, length: u64) -> [dynamic]u8 {
	if tk_region_fits(r, length) == 0 do return make([dynamic]u8)
	out := make([dynamic]u8, int(length))
	if length > 0 do copy(out[:], r.start[:int(length)])
	return out
}

tuckRegionDrop :: proc(r: TuckRegion) {
	tk_region_drop(r)
}
