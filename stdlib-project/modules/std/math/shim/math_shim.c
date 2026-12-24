/* C impl module for stdlib-project std.math, the twin of math_shim.nim: C's
 * own libm. */
#include "tuck_shim.h"
#include <math.h>

double tuck_fmod(double a, double b) { return fmod(a, b); }
double tuck_floor(double value) { return floor(value); }
double tuck_ceil(double value) { return ceil(value); }
double tuck_trunc(double value) { return trunc(value); }
double tuck_round(double value) { return round(value); }
double tuck_exp(double value) { return exp(value); }
double tuck_log2(double value) { return log2(value); }
double tuck_log10(double value) { return log10(value); }
double tuck_tan(double value) { return tan(value); }
double tuck_asin(double value) { return asin(value); }
double tuck_acos(double value) { return acos(value); }
double tuck_atan(double value) { return atan(value); }
double tuck_atan2(double y, double x) { return atan2(y, x); }
double tuck_sinh(double value) { return sinh(value); }
double tuck_cosh(double value) { return cosh(value); }
double tuck_tanh(double value) { return tanh(value); }
double tuck_hypot(double x, double y) { return hypot(x, y); }
double tuck_cbrt(double value) { return cbrt(value); }
uint64_t tuck_f64ToBits(double value) { uint64_t r; memcpy(&r, &value, sizeof r); return r; }
double tuck_f64FromBits(uint64_t bits) { double r; memcpy(&r, &bits, sizeof r); return r; }
uint32_t tuck_f32ToBits(float value) { uint32_t r; memcpy(&r, &value, sizeof r); return r; }
float tuck_f32FromBits(uint32_t bits) { float r; memcpy(&r, &bits, sizeof r); return r; }
