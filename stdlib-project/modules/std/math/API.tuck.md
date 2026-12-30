# std.math — Tuck translation

## Shape decision
Freeform `pending:` over plain records. **Compiler-verified**, `./tuck ch`:
`OK`.

## The API

```tuck
type Decimal = {units: i64, scale: u8}
type Rounding:
  | HalfUp
  | HalfEven
  | Down
  | Up

type Stats = {count: int, mean: f64, variance: f64, stddev: f64, min: f64, max: f64}

pending:
  fn decimal({units: i64, scale: u8}) -> Decimal
  fn parseDecimal({t: str}) -> Decimal?
  fn addDec({a: Decimal, b: Decimal}) -> Decimal
  fn subDec({a: Decimal, b: Decimal}) -> Decimal
  fn mulDec({a: Decimal, b: Decimal}) -> Decimal
  fn divDec({a: Decimal, b: Decimal, scale: u8, mode: Rounding}) -> Decimal?
  fn decToStr({d: Decimal}) -> str

  fn describe({samples: Seq[f64]}) -> Stats
  fn percentile({samples: Seq[f64], p: f64}) -> f64?
  fn sqrtOf({x: f64}) -> f64
  fn powOf({base: f64, exp: f64}) -> f64
  fn lnOf({x: f64}) -> f64?
  fn sinOf({x: f64}) -> f64
  fn cosOf({x: f64}) -> f64

  # the rest of C's <math.h> every language ships, from the platform's libm, declared from <math.h>
  fn fmodOf({a: f64, b: f64}) -> f64?        # truncated, the sign of `a`; none for b == 0
  fn floorOf({x: f64}) -> f64
  fn ceilOf({x: f64}) -> f64
  fn truncOf({x: f64}) -> f64
  fn roundOf({x: f64}) -> f64                # a half away from zero
  fn expOf({x: f64}) -> f64
  fn log2Of({x: f64}) -> f64?                # none for x <= 0, as lnOf
  fn log10Of({x: f64}) -> f64?
  fn tanOf({x: f64}) -> f64
  fn asinOf({x: f64}) -> f64?                # none outside [-1, 1]
  fn acosOf({x: f64}) -> f64?
  fn atanOf({x: f64}) -> f64
  fn atan2Of({y: f64, x: f64}) -> f64
  fn sinhOf({x: f64}) -> f64
  fn coshOf({x: f64}) -> f64
  fn tanhOf({x: f64}) -> f64
  fn hypotOf({x: f64, y: f64}) -> f64
  fn cbrtOf({x: f64}) -> f64
  fn isNaN({x: f64}) -> bool
  fn isInfinite({x: f64}) -> bool

  # a float's bits and back (Go's math.Float64bits, Java's
  # Double.doubleToRawLongBits, Rust's to_bits): std/bits' own, built in
  fn f64ToBits({value: f64}) -> u64
  fn f64FromBits({bits: u64}) -> f64
  fn f32ToBits({value: f32}) -> u32
  fn f32FromBits({bits: u32}) -> f32
```

## Notes
- **`Decimal` stays a record, not a `distinct`** — it carries two fields
  (units + scale), so there's nothing to make distinct *from*. Exact money
  math was `math-toolkit-cli`'s driving requirement and the design is
  unchanged.
- **`divDec` keeps its explicit `(scale, mode)`**, which was round-1's
  finding: division is the one operation that can be non-terminating, so
  the caller must say where to stop. Returns `?` for divide-by-zero.
- **`describe` (Welford, single pass) is the right call and gets *more*
  right here.** Round-1 reshaped the stats API around one `describe()`
  because per-function `mean()`/`variance()`/`stddev()` each consumed the
  iterator separately — a real bug for a streaming source. Under Tuck's
  value semantics that argument is stronger still: three passes over a
  `Seq` is three traversals of a copied value.
- **`TDigest` (online quantile estimation) is not translated.** It's a
  stateful accumulator — every `add` returns a new digest under value
  semantics — and it has the same "should this be an `object` with `self`
  mutation" question as `std.random`'s `Dice`. Deferred with that one so
  both get the same answer. `load-tester` needs it.
- **Trig/log names take an `Of` suffix** (`sqrtOf`, `lnOf`, `sinOf`)
  because free functions can't overload and bare `sin`/`cos` risk
  colliding with user code in a flat namespace. Not ideal — worth
  revisiting if module-qualified calls (`math::sin`) are the expected
  spelling, in which case the plain names are fine.
- **`lnOf` returns `?float`** — `ln(0)` and `ln(negative)` have no answer,
  and absence says so better than NaN. `log2Of`, `log10Of`, `asinOf`,
  `acosOf` and `fmodOf` follow it.
- **The libm functions are declared from `<math.h>`** (2026-12-30; a shim
  per backend before): every backend calls C's libm itself, not its own
  library (Odin's `core:math` `round` is `floor(x + 0.5)`), so they agree and
  the result is the platform's. A libm need not round correctly: glibc's
  `cbrt(27)` is `3.0000000000000004`.
- **No bigint**, consistent with `COMPARISON.md`'s finding that it's a
  softer gap (Java/.NET ship one, Python's is language-level, Tuck's
  target domain rarely needs it).
