// D impl module for stdlib-project std.math: the twin of math_shim.nim.
// Each fn calls C's libm through core.stdc.math, as D's own std.math does
// for these.
module math_shim;

static import core.stdc.math;

double fmod(double a, double b) { return core.stdc.math.fmod(a, b); }
double floor(double value) { return core.stdc.math.floor(value); }
double ceil(double value) { return core.stdc.math.ceil(value); }
double trunc(double value) { return core.stdc.math.trunc(value); }
double round(double value) { return core.stdc.math.round(value); }   // a half away from zero
double exp(double value) { return core.stdc.math.exp(value); }
double log2(double value) { return core.stdc.math.log2(value); }
double log10(double value) { return core.stdc.math.log10(value); }
double tan(double value) { return core.stdc.math.tan(value); }
double asin(double value) { return core.stdc.math.asin(value); }
double acos(double value) { return core.stdc.math.acos(value); }
double atan(double value) { return core.stdc.math.atan(value); }
double atan2(double y, double x) { return core.stdc.math.atan2(y, x); }
double sinh(double value) { return core.stdc.math.sinh(value); }
double cosh(double value) { return core.stdc.math.cosh(value); }
double tanh(double value) { return core.stdc.math.tanh(value); }
double hypot(double x, double y) { return core.stdc.math.hypot(x, y); }
double cbrt(double value) { return core.stdc.math.cbrt(value); }
ulong f64ToBits(double value) { return *cast(ulong*) &value; }
double f64FromBits(ulong bits) { return *cast(double*) &bits; }
uint f32ToBits(float value) { return *cast(uint*) &value; }
float f32FromBits(uint bits) { return *cast(float*) &bits; }
