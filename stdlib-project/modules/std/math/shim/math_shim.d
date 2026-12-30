// D impl module for stdlib-project std.math: the twin of math_shim.nim, the
// float <-> bits casts. libm itself is declared in math.tuck.
module math_shim;

ulong f64ToBits(double value) { return *cast(ulong*) &value; }
double f64FromBits(ulong bits) { return *cast(double*) &bits; }
uint f32ToBits(float value) { return *cast(uint*) &value; }
float f32FromBits(uint bits) { return *cast(float*) &bits; }
