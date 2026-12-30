// Odin impl module for stdlib-project std.math: the twin of math_shim.nim, the
// float <-> bits casts. libm itself is declared in math.tuck.
package math_shim

f64ToBits :: proc(value: f64) -> u64 { return transmute(u64)value }
f64FromBits :: proc(bits: u64) -> f64 { return transmute(f64)bits }
f32ToBits :: proc(value: f32) -> u32 { return transmute(u32)value }
f32FromBits :: proc(bits: u32) -> f32 { return transmute(f32)bits }
