// std/str on a board: twin of tuckrt/tuck_rt.odin's text procs, in
// tuckrt_c's words (no `core:fmt`, and C's snprintf and strtod are picolibc's).
package tuckrt

import "base:intrinsics"
import "base:runtime"

foreign {
	snprintf :: proc "c" (s: [^]u8, n: uint, fmt: cstring, #c_vararg args: ..any) -> i32 ---
	strtod :: proc "c" (s: cstring, end: ^cstring) -> f64 ---
	atoi :: proc "c" (s: cstring) -> i32 ---
	@(link_name = "sqrt") c_sqrt :: proc "c" (x: f64) -> f64 ---
	@(link_name = "pow") c_pow :: proc "c" (x, y: f64) -> f64 ---
	@(link_name = "sin") c_sin :: proc "c" (x: f64) -> f64 ---
	@(link_name = "cos") c_cos :: proc "c" (x: f64) -> f64 ---
	@(link_name = "log") c_log :: proc "c" (x: f64) -> f64 ---
}

// The two block helpers tuck_values.odin calls (twins in tuck_arena.odin,
// where an arena stands behind them).
@(private)
tuckBlockNew :: proc(n, alignment: int, allocator: runtime.Allocator) -> []u8 {
	if n <= 0 do return nil
	bytes, _ := runtime.mem_alloc_non_zeroed(n, alignment, allocator)
	return bytes
}

@(private)
tuckBlockFree :: proc(p: rawptr, size: int, allocator: runtime.Allocator) {
	runtime.mem_free_with_size(p, size, allocator)
}

tuckConcat :: proc(a, b: string) -> string {
	out := tuckBlockNew(len(a) + len(b), 1, context.allocator)
	copy(out, a)
	copy(out[len(a):], b)
	return string(out)
}

// `s += t` on a str its body owns. A string here does not know its block's
// room, so each append is a new block.
tuckStrAppend :: proc(s: ^string, t: string) {
	if len(t) == 0 do return
	old := s^
	s^ = tuckConcat(old, t)
	if raw_data(old) != nil do delete(old)
}

tuckIntText :: proc(neg: bool, v: u64) -> string {
	buf: [24]u8
	i := len(buf)
	u := v
	for {
		i -= 1
		buf[i] = u8('0' + u % 10)
		u /= 10
		if u == 0 do break
	}
	if neg {
		i -= 1
		buf[i] = '-'
	}
	return tuckStrOwned(string(buf[i:]))
}

// One rule on every backend (A67): the fewest digits that read back as the
// same number, laid out as Python's `repr` lays them out.
tuck_float_text :: proc(x: f64, single: bool) -> string {
	if x != x do return tuckStrOwned("nan")
	if x - x != 0 do return tuckStrOwned("inf" if x > 0 else "-inf")
	neg := transmute(u64)x >> 63 != 0
	if x == 0 do return tuckStrOwned("-0.0" if neg else "0.0")
	buf: [64]u8
	for p in 0 ..< 18 {
		snprintf(&buf[0], len(buf), "%.*e", i32(p), x)
		back := strtod(cstring(&buf[0]), nil)
		if (f32(back) == f32(x)) if single else (back == x) do break
	}
	d: [32]u8
	n, c := 0, 0
	for ; buf[c] != 0 && buf[c] != 'e'; c += 1 {
		if buf[c] >= '0' && buf[c] <= '9' {
			d[n] = buf[c]
			n += 1
		}
	}
	e := int(atoi(cstring(&buf[c + 1]))) if buf[c] != 0 else 0
	for n > 1 && d[n - 1] == '0' do n -= 1
	return floatLayout(neg, d[:n], e)
}

@(private)
floatLayout :: proc(neg: bool, d: []u8, e: int) -> string {
	o: [64]u8
	at := 0
	put :: proc(o: ^[64]u8, at: ^int, ch: u8) {
		o[at^] = ch
		at^ += 1
	}
	if neg do put(&o, &at, '-')
	if e >= 0 && e < 16 {
		for i in 0 ..= e do put(&o, &at, d[i] if i < len(d) else '0')
		put(&o, &at, '.')
		if len(d) <= e + 1 do put(&o, &at, '0')
		for i in e + 1 ..< len(d) do put(&o, &at, d[i])
	} else if e >= -4 && e < 0 {
		put(&o, &at, '0')
		put(&o, &at, '.')
		for _ in 0 ..< -e - 1 do put(&o, &at, '0')
		for c in d do put(&o, &at, c)
	} else {
		put(&o, &at, d[0])
		if len(d) > 1 do put(&o, &at, '.')
		for i in 1 ..< len(d) do put(&o, &at, d[i])
		put(&o, &at, 'e')
		put(&o, &at, '-' if e < 0 else '+')
		a := abs(e)
		if a >= 100 do put(&o, &at, u8('0' + a / 100))
		put(&o, &at, u8('0' + a / 10 % 10))
		put(&o, &at, u8('0' + a % 10))
	}
	return tuckStrOwned(string(o[:at]))
}

toStr :: proc(value: $T) -> string {
	when intrinsics.type_is_boolean(T) {
		return tuckStrOwned("true" if value else "false")
	} else when T == string || T == cstring {
		return tuckStrOwned(string(value))
	} else when intrinsics.type_is_float(T) {
		return tuck_float_text(f64(value), size_of(T) == 4)
	} else when intrinsics.type_is_enum(T) {
		info := runtime.type_info_base(type_info_of(T)).variant.(runtime.Type_Info_Enum)
		for v, i in info.values do if v == runtime.Type_Info_Enum_Value(value) do return tuckStrOwned(info.names[i])
		return tuckStrOwned("?")
	} else when intrinsics.type_is_unsigned(T) {
		return tuckIntText(false, u64(value))
	} else when !intrinsics.type_is_integer(T) {
		return tuckValueText(value)
	} else {
		return tuckIntText(value < 0, 0 - u64(i64(value)) if value < 0 else u64(value))
	}
}

byteCount :: proc(t: string) -> int { return len(t) }

fromBytes :: proc(bytes: [dynamic]u8) -> string { return tuckStrOwned(string(bytes[:])) }

byteAt :: proc(t: string, index: int, loc := #caller_location) -> u8 {
	if index < 0 || index >= len(t) do tuckOutOfBounds(index, len(t), "byteAt", loc)
	return t[index]
}

charAt :: proc(s: string, index: int, loc := #caller_location) -> string {
	if index < 0 || index >= len(s) do tuckOutOfBounds(index, len(s), "charAt", loc)
	return tuckStrOwned(s[index:index + 1])
}

ord :: proc(ch: string, loc := #caller_location) -> int {
	if len(ch) == 0 do tuckOutOfBounds(0, 0, "ord", loc)
	return int(ch[0])
}

containsChar :: proc(s: string, ch: string) -> bool {
	for i := 0; i + len(ch) <= len(s); i += 1 do if s[i:i + len(ch)] == ch do return true
	return false
}

// A line ends at \n, \r or \r\n; a last one with no end still counts.
splitLines :: proc(s: string) -> [dynamic]string {
	r: [dynamic]string
	from := 0
	for i := 0; i < len(s); i += 1 {
		if s[i] != '\n' && s[i] != '\r' do continue
		append(&r, tuckStrOwned(s[from:i]))
		if s[i] == '\r' && i + 1 < len(s) && s[i + 1] == '\n' do i += 1
		from = i + 1
	}
	if from < len(s) do append(&r, tuckStrOwned(s[from:]))
	return r
}

joinStr :: proc(parts: [dynamic]string, sep: string) -> string {
	n := len(sep) * (len(parts) - 1) if len(parts) > 1 else 0
	for p in parts do n += len(p)
	out := make([]u8, n)
	at := 0
	for p, i in parts {
		if i > 0 do at += copy(out[at:], sep)
		at += copy(out[at:], p)
	}
	return string(out)
}

// The whole text must be the number; blanks around it are not.
parseFloat :: proc(t: string) -> TuckResult(f64) {
	if len(t) == 0 do return tnone(f64)
	for i in 0 ..< len(t) {
		switch t[i] {
		case ' ', '\t' ..= '\r', 'x', 'X', 'p', 'P':
			return tnone(f64)
		}
	}
	z := tuckConcat(t, "\x00")
	defer delete(z)
	end: cstring
	v := strtod(cstring(raw_data(z)), &end)
	if rawptr(end) != rawptr(uintptr(raw_data(z)) + uintptr(len(t))) do return tnone(f64)
	return tok(v)
}

// std/math, by picolibc's libm.
sqrt :: proc(value: f64) -> f64 { return c_sqrt(value) }
pow :: proc(base, exp: f64) -> f64 { return c_pow(base, exp) }
sin :: proc(value: f64) -> f64 { return c_sin(value) }
cos :: proc(value: f64) -> f64 { return c_cos(value) }
ln :: proc(value: f64) -> f64 { return c_log(value) }
