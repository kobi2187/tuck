# Nim impl module for stdlib-project std.math: the float <-> bits casts, which
# C has no fn for. The twins are math_shim.odin, .d and .c, beside this file.
# libm itself is declared in math.tuck, `extern [c, header: "math.h"]`.

proc f64ToBits*(value: float64): uint64 = cast[uint64](value)
proc f64FromBits*(bits: uint64): float64 = cast[float64](bits)
proc f32ToBits*(value: float32): uint32 = cast[uint32](value)
proc f32FromBits*(bits: uint32): float32 = cast[float32](bits)
