/* C impl module for stdlib-project std.math, the twin of math_shim.nim: the
 * float <-> bits casts, which C has no fn for. libm itself is declared in
 * math.tuck, `extern [c, header: "math.h"]`. */
#include "tuck_shim.h"

uint64_t tuck_f64ToBits(double value) { uint64_t r; memcpy(&r, &value, sizeof r); return r; }
double tuck_f64FromBits(uint64_t bits) { double r; memcpy(&r, &bits, sizeof r); return r; }
uint32_t tuck_f32ToBits(float value) { uint32_t r; memcpy(&r, &value, sizeof r); return r; }
float tuck_f32FromBits(uint32_t bits) { float r; memcpy(&r, &bits, sizeof r); return r; }
