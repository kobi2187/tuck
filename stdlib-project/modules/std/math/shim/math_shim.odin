// Odin impl module for stdlib-project std.math: the twin of math_shim.nim.
// Each fn calls C's libm through core:c/libc, as the Nim and D twins do, so
// the three backends agree (core:math's own `round` is `floor(x + 0.5)`,
// which is not C's).
package math_shim

import "core:c/libc"

fmod :: proc(a: f64, b: f64) -> f64 { return libc.fmod(a, b) }   // C's fmod
floor :: proc(value: f64) -> f64 { return libc.floor(value) }
ceil :: proc(value: f64) -> f64 { return libc.ceil(value) }
trunc :: proc(value: f64) -> f64 { return libc.trunc(value) }
round :: proc(value: f64) -> f64 { return libc.round(value) }   // a half away from zero
exp :: proc(value: f64) -> f64 { return libc.exp(value) }
log2 :: proc(value: f64) -> f64 { return libc.log2(value) }
log10 :: proc(value: f64) -> f64 { return libc.log10(value) }
tan :: proc(value: f64) -> f64 { return libc.tan(value) }
asin :: proc(value: f64) -> f64 { return libc.asin(value) }
acos :: proc(value: f64) -> f64 { return libc.acos(value) }
atan :: proc(value: f64) -> f64 { return libc.atan(value) }
atan2 :: proc(y: f64, x: f64) -> f64 { return libc.atan2(y, x) }
sinh :: proc(value: f64) -> f64 { return libc.sinh(value) }
cosh :: proc(value: f64) -> f64 { return libc.cosh(value) }
tanh :: proc(value: f64) -> f64 { return libc.tanh(value) }
hypot :: proc(x: f64, y: f64) -> f64 { return libc.hypot(x, y) }
cbrt :: proc(value: f64) -> f64 { return libc.cbrt(value) }
f64ToBits :: proc(value: f64) -> u64 { return transmute(u64)value }
f64FromBits :: proc(bits: u64) -> f64 { return transmute(f64)bits }
f32ToBits :: proc(value: f32) -> u32 { return transmute(u32)value }
f32FromBits :: proc(bits: u32) -> f32 { return transmute(f32)bits }
