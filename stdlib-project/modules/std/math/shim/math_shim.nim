# Nim impl module for stdlib-project std.math: the rest of C's <math.h> and
# the float <-> bits casts. The twins are math_shim.odin and math_shim.d,
# beside this file. Each calls its own platform's libm, as sqrt and the other
# runtime externs do.
import std/math

proc fmod*(a, b: float64): float64 = a mod b   # Nim's float `mod` is C's fmod
proc floor*(value: float64): float64 = math.floor(value)
proc ceil*(value: float64): float64 = math.ceil(value)
proc trunc*(value: float64): float64 = math.trunc(value)
proc round*(value: float64): float64 = math.round(value)   # a half away from zero
proc exp*(value: float64): float64 = math.exp(value)
proc log2*(value: float64): float64 = math.log2(value)
proc log10*(value: float64): float64 = math.log10(value)
proc tan*(value: float64): float64 = math.tan(value)
proc asin*(value: float64): float64 = math.arcsin(value)
proc acos*(value: float64): float64 = math.arccos(value)
proc atan*(value: float64): float64 = math.arctan(value)
proc atan2*(y, x: float64): float64 = math.arctan2(y, x)
proc sinh*(value: float64): float64 = math.sinh(value)
proc cosh*(value: float64): float64 = math.cosh(value)
proc tanh*(value: float64): float64 = math.tanh(value)
proc hypot*(x, y: float64): float64 = math.hypot(x, y)
proc cbrt*(value: float64): float64 = math.cbrt(value)
proc f64ToBits*(value: float64): uint64 = cast[uint64](value)
proc f64FromBits*(bits: uint64): float64 = cast[float64](bits)
proc f32ToBits*(value: float32): uint32 = cast[uint32](value)
proc f32FromBits*(bits: uint32): float32 = cast[float32](bits)
