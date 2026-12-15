# Tuck on Android — design

Status: **design, owner-approved 2026-12-13.** Built: step 1 (`tuck iface`,
TK-LB01/LB02; suite `lib_iface`), step 2 (`tuck b --lib`, Nim backend; suite
`lib_build`), step 3 (`tuck gen`, `templates/c-header`, the Mustache renderer;
suites `lib_iface`, `mustache_spec`), step 4 (`tuck h2tuck`,
`templates/tuck-extern`; suite `h2tuck`), step 5 (`templates/kotlin-jni`;
suites `lib_jvm`, `lib_iface`), step 6 (TuckHost, TK-LB03; suites
`lib_build`, `lib_jvm`, `lib_iface`), step 7 (`--target:android-*`,
`tuck droid doctor`; suites `android_build`, `droid_doctor`), step 8 up to
Gradle (`tuck droid new`, `tuck droid app.tuck --prepare`; suite `droid_app`),
and the APK built by hand against the real SDK (2026-12-14); `--run` on a
device or emulator is not yet run, see "As built (step 8)").
Step 9 (Odin and D: `--lib`, TuckHost, `--target:android-*`, `tuck droid
--odin|--dlang`; suites `lib_build`, `lib_jvm`, `android_build` run on all
three backends) is built, see "As built (step 9)".
Each later
step's exit test is a
`featureMissing` marker in `tests/suites/roadmap.nim` until it lands.

`tuck droid` builds an Android app whose logic is a Tuck library. The model is
the NDK's, the way Flutter splits engine from embedder: Android owns the
process and `main`; Tuck is a `.so` that a thin, **generated** Kotlin layer
loads and calls. The app author writes Tuck and their UI; nobody hand-writes
JNI.

The Android work is the last consumer of something more general, and is built
in that order: a Tuck library with a **C interface**, described by the
compiler as **data**, turned into bindings by **templates**. Steps 1–6 below
need no Android at all and serve every C-interop use (a C header, a Python
module, a Swift wrapper later).

---

## 1. Why a compiler target, not a library

Nim reaches Java through `jnim`, whose macros resolve classes and methods
by name through JNI at run time. Tuck has no macros, and we do not want
reflection on the call path. But Tuck does not need either: the compiler
already knows every exported signature, its types and its **effects**, so it
can write the glue itself — for the C side and for the Kotlin side, from one
declaration. The "macro" is the compiler's own report, rendered by templates.

The repo already treats platforms as targets: `--board:NAME` (Cortex-M) and
`--target:linux-kmod | windows-kmd` (`compiler/kernel_target.nim`,
`platforms/<target>/`). Android is the same shape — target flags, one glue C
file under `platforms/android/` that alone touches the OS, entry points the
glue calls — with a library instead of a kernel module.

What stays **out** of the compiler: the Kotlin envelope, the Gradle project
and the manifest. Those are template files under `platforms/android/`; when
Google changes Gradle, a template changes, not the compiler.

---

## 2. Decisions (owner, 2026-12-13)

**D1 — the `.so`'s C interface is the root module's `public:` surface**
(spec §2.3c). No new keyword.
- Only the module being built is exported; an imported module's names are
  not, unless the root module re-exports them through its own functions.
- No `public:` block means everything is exported (as the spec already says
  for importers).
- A name that cannot be a C function — a generic fn, a generic actor
  template `Box[T]`, a type with no fixed C layout, a type the boundary does
  not carry yet (§6) — is an **error** when listed explicitly in `public:`
  (new `TK-` diagnostic), and **skipped** when exported only implicitly:
  the report lists it under `skipped` with the reason, and the build prints
  one warning naming them.
- A public **non-callable** (a type, a const, a `fnsig`) is skipped without
  an error or warning: `public:` is also the module's Tuck interface, so
  listing a type there is normal, and schema 0 carries no records.
- C symbols are `tuck_<module>_<name>`. Generated bindings use the plain
  name (`Tuck.onTap`).

**D2 — Android owns `main`; Tuck is the library.**
- No `fn main` is required. If present it is an ordinary function.
- The runtime starts in `JNI_OnLoad`, which Android runs when the library is
  loaded: module initialisers, then the scheduler thread that runs actors and
  tasks.
- The Java side is minimal and generated: a Kotlin `object Tuck` that loads
  the library and forwards each call to its C function. An Activity just
  calls `Tuck.onTap(x, y)`.
- No unload hook: Android never unloads a native library.

**D3 — first release: library + stock envelope.** Kotlin draws the UI, Tuck
is the logic. A no-Java `NativeActivity` mode (Tuck draws its own surface)
is later.

**D4 — this work goes ahead of the queue.** An owner override of ROADMAP's
"features completely missing leave for later", recorded in ROADMAP.md.

**D5 — `TuckHost` (Tuck calling Java-only APIs) is in the first release.**
An `extern` with no body and no `lib:` is provided by the host app. It
appears in the report as `provider: "host"`. The generator writes a Kotlin
`interface TuckHost` for the app to implement, and C glue that resolves the
method handles **once, at load**. A missing method fails at load, never at
the call. No new syntax.

**D6 — `h2tuck` is its own tool** (built as the verb `tuck h2tuck`, so it
ships with the compiler and finds its template beside it): it reads
`clang -Xclang -ast-dump=json`, converts to the same report format, and a
template prints Tuck `extern` declarations. No C parser of our own.

**D7 — templates are Mustache (logic-less).** Every decision — type
spelling, annotation choice, conversion — is made in the report or in a
per-template `types.json`; templates only print. This is the owner's
"decide once, print three times" applied to bindings: a template that gets
awkward is the signal that a decision belongs in the report. The Nim
Mustache package is vetted, pinned in CI with the other three packages, and
run against the official Mustache spec tests; if it fails them, a small
renderer of our own (the spec is short) replaces it.
*Outcome (step 3):* the fallback. The package's own tests could not be run
in the build environment to vet it, so `compiler/mustache.nim` (~200 lines)
implements the spec's required modules and passes all 136 official cases
(`tests/mustache/spec/`, vendored, MIT). No dependency was added. Lambdas and
inheritance (optional modules) are not implemented.

**D8 — the report is versioned and documented, `schema: 0` (unstable).**
Golden tests pin it. It becomes `schema: 1` — a contract user-written
templates may rely on — once the C-header and Kotlin templates have both
used it in practice.

### Decisions (owner, 2026-12-15): compound types and release builds

**D9 — records and lists cross.** A record whose fields are numbers, `bool`,
`str`, `Seq[u8]`, another crossing record, an enum, a sum or a list crosses,
and so does `Seq[T]` of any crossing `T`. Generic records, `object`s,
tuples and recursive types do not (TK-LB01/02 name the reason).

**D10 — sums cross, payloads included.** A sum whose variants carry no
payload is an enum; a sum with payloads is a tagged struct in C and a
sealed class in Kotlin. A recursive sum (an `Expr` tree) does not cross.

**D11 — `tuck droid keystore` makes the upload key.** Its path and passwords
live in `keystore.properties` (gitignored), or in environment variables for
CI; nothing secret is ever written into `build.gradle.kts`. Google Play holds
the app-signing key (Play App Signing); this is the upload key.

**D12 — a release build makes both** a signed `.aab` (what Play takes) and a
signed release `.apk` (sideloading, other stores), every time.

### Defaults that follow

| Topic | Default |
|---|---|
| Types across the boundary | integers, floats, `bool`, `str`, byte sequences; records, enums, sums and lists (D9, D10, §4b). Callbacks, actors later; anything else is a `TK-` diagnostic. |
| Strings | copied at the boundary, both directions. No Tuck memory is ever owned by Java. |
| Failure | a Tuck fn that can fail makes the Kotlin call throw `TuckException`. |
| Annotation | pure + non-blocking + numbers only → `@CriticalNative`; other exports → `@FastNative`. |
| Blocking fns | a Kotlin `suspend fun` on `Dispatchers.IO`, so it cannot freeze the UI thread (ANR). |
| Threads | any exported fn may be called from any thread. |
| Android | `minSdk 26` (Android 8.0, required by `@CriticalNative`). |
| ABIs (v1) | `arm64-v8a`, `x86_64` (emulator). `armeabi-v7a` later. |
| Backends | Nim first; Odin and D in step 9 (built: same ABI, same bindings). |
| Toolchain | NDK version pinned in CI. Suites needing it SKIP when absent; host-JVM tests run wherever Java does. |

---

## 3. The pipeline

```
 app.tuck ──tuck iface──┐                         ┌─> app.h            (C header)
                        ├─> interface report ─────┼─> jni.c + Tuck.kt + TuckHost.kt
 foo.h ───h2tuck────────┘    (JSON, schema 0)     ├─> Tuck.swift       (iOS, later)
   (clang -ast-dump=json)         +               ├─> foo.tuck         (externs, h2tuck)
                              types.json          └─> any template folder
                                  │
                          tuck gen --with:NAME
                          (templates/NAME/*.mustache)
```

One data format, two producers (the compiler, from `.tuck`; `h2tuck`, from
`.h`), many consumers. A new binding language is a template folder, not a
compiler change. `tuck droid` is the general tools run in sequence: Android
adds target flags and an envelope, not special cases.

---

## 4. The interface report (`schema: 0`)

`tuck iface app.tuck --json` (human-readable without `--json`). Written by
`compiler/report_format.nim`'s JSON writer, like the other reports.

```json
{ "schema": 0, "module": "app",
  "exports": [
    { "name": "onTap", "symbol": "tuck_app_onTap",
      "params": [ {"name": "x", "type": {"kind": "int", "bits": 64, "signed": true}},
                  {"name": "y", "type": {"kind": "int", "bits": 64, "signed": true}} ],
      "result": {"kind": "void"},
      "effects": ["io"], "blocking": false, "pure": false, "fails": false } ],
  "imports": [
    { "name": "requestCamera", "provider": "host", "params": [], "result": {"kind": "bool"} },
    { "name": "AAudio_createStreamBuilder", "provider": "c", "lib": "aaudio", "...": "..." } ],
  "types": [
    { "name": "Point", "kind": "record", "size": 16, "align": 8,
      "fields": [ {"name": "x", "offset": 0, "type": {"kind": "int", "bits": 64}} ] } ],
  "skipped": [ {"name": "mapAll", "reason": "generic"} ],
  "lifecycle": { "init": "tuck_app_init" } }
```

- `exports` — the root module's `public:` surface (D1), in declaration order.
- `imports` — the program's reachable externs with no Tuck body (the set
  `tuck mock` already computes), with their provider: `c` (a `lib:` or a
  system library) or `host` (D5).
- `types` — every type a signature above mentions, with its C layout.
- `effects`, `blocking`, `pure`, `fails` — read from the checker, never
  re-derived. These are what let the Kotlin templates choose annotations and
  `suspend` (§7) without logic.
- Order is deterministic, so the report diffs cleanly and is goldened.

---

## 4a. The C ABI of a `--lib` build

What `tuck b app.tuck --lib` puts in `libapp.so` (`compiler/lib_target.nim`),
and so what every generated binding calls:

| Tuck | C |
|---|---|
| `int`, `i8`…`i64`, `u8`…`u64` | `int64_t`, `int8_t`…`int64_t`, `uint8_t`…`uint64_t` |
| `f32`, `f64` | `float`, `double` |
| `bool` | `bool` |
| `str` | `TuckStr { const char* data; int64_t len; }` |
| `Seq[u8]` | `TuckBytes { const uint8_t* data; int64_t len; }` |
| `-> !T` | returns `int32_t`: 0 = a value, written through a last `T* out` (none when `T` is void); otherwise the error's code |

- **Ownership never crosses.** A `str` or `Seq[u8]` argument is copied in
  and the copy is freed after the call; the caller keeps its own buffer. A
  returned one is a fresh `malloc` block (a `str` is NUL-terminated too) that
  the caller frees with `tuck_app_free`. Checked under valgrind: nothing in
  use at exit.
- **`tuck_app_init()` first**, once; later calls do nothing. It runs Nim's
  module initialisers (Nim's `NimMain`, renamed `tuck_app_NimMain` so two
  Tuck libraries can share a process), then what a hosted `main` runs first
  (registry hand-over, actor registration). On Android `JNI_OnLoad` calls it.
- **A panic does not cross a C frame:** an error nobody handled inside an
  export prints its message and aborts.
- `int` is 64 bits; 32-bit Android (`armeabi-v7a`) is later.
- On all three backends (`--odin`, `--dlang`; step 9): the same symbols,
  types and ownership, so the header and bindings do not change.

## 4b. Compound types across the boundary (D9, D10; step 10)

The report names each compound type once, in `types`, and a signature
refers to it by name:

| Tuck | report kind | C |
|---|---|---|
| `type Point:` fields | `{"kind": "record", "name": "Point"}` | `typedef struct tuck_app_Point { double x; double y; } tuck_app_Point;` |
| `type Door: \| Closed \| Open` | `{"kind": "enum", "name": "Door"}` | `typedef int32_t tuck_app_Door;` and `tuck_app_Door_Closed = 0`, `tuck_app_Door_Open = 1` |
| `type Shape: \| Circle({...}) \| Empty` | `{"kind": "sum", "name": "Shape"}` | `typedef struct tuck_app_Shape { int32_t tag; union { tuck_app_Shape_Circle Circle; } as; } tuck_app_Shape;` with tags `tuck_app_Shape_tag_Circle = 0`, ... |
| `Seq[T]`, `T` not `u8` | `{"kind": "list", "of": T, "name": "Seq_T"}` | `typedef struct tuck_app_Seq_T { const T* data; int64_t len; } tuck_app_Seq_T;` |

- **`types`** lists every compound type an export mentions, each after the
  types it uses (a C header can print it in order): a record's `fields`, an
  enum's `variants` (`name`, `value`), a sum's `variants` with each one's
  payload `fields` (a variant without a payload has none), a list's `of`.
  The report carries no sizes or offsets: the C compiler lays the structs
  out, and every binding goes through C.
- **Values** are an enum variant's and a sum tag's position in the
  declaration. The library and its bindings are generated from one report
  and ship together, so the numbering cannot drift between them.
- **Ownership never crosses** (as for `str`): an argument is read and deep-
  copied into Tuck values; a result is a fresh deep `malloc`'d value the
  caller owns, and `tuck_app_release_T(tuck_app_T*)` frees everything it
  holds (not the struct itself, which is the caller's). Every compound type
  has one, even when it holds nothing (a binding calls it blindly).
- `!T` with a compound `T` writes it through the out pointer, as today.
- TuckHost functions keep taking scalars, `str` and `Seq[u8]` only (TK-LB03);
  compound types there come later.

**JNI.** A compound value crosses JNI as one `ByteArray` in a fixed format
(UniFFI's approach): Kotlin encodes an argument with a generated writer and
the glue decodes it into the C struct; the glue encodes a result and Kotlin
decodes it. One JNI call per argument, never one per field. The format,
little-endian: integers and floats at their width, `bool` 1 byte, `str` and
`Seq[u8]` an `int32` length then the bytes (UTF-8 for `str`), a record its
fields in order, an enum an `int32`, a sum an `int32` tag then the variant's
fields, a list an `int32` count then the elements. In Kotlin a record is a
`data class`, an enum an `enum class`, a sum a `sealed class` (a payloadless
variant a `data object`), a list a `List<T>`, all in the generated file's
package. A function with a compound parameter or result is never
`@CriticalNative`.

## 5. Templates and type maps (`tuck gen`)

```sh
tuck gen app.tuck --with:c-header          # templates/c-header/  -> out/app.h
tuck gen app.tuck --with:kotlin-jni        # jni.c, Tuck.kt, TuckHost.kt
tuck gen app.tuck --with:DIR               # a user's own template folder
```

A template folder holds `*.mustache` files (each renders to the file of the
same name without the suffix, with `{{module}}` allowed in the file name),
optional partials (`_name.mustache`) and a `types.json`:

```json
{ "int64": { "kotlin": "Long", "jni": "jlong", "c": "int64_t", "critical": true },
  "str":   { "kotlin": "String", "jni": "jstring", "c": "TuckStr",
             "toC": "_str_in", "fromC": "_str_out", "critical": false } }
```

`tuck gen` joins report + type map before rendering, so templates read
`{{kotlinType}}`, `{{jniType}}`, `{{#critical}}@CriticalNative{{/critical}}`
and never branch on a kind. Conversion code lives in the partials the type
map names. A boundary type missing from the type map is an error from
`tuck gen`, naming the type and the template.

Built-in template folders live in `templates/` at the repo root and ship
with the compiler.

---

## 6. `h2tuck`

```sh
tuck h2tuck aaudio.h [-I:DIR] [--lib:L] [--header:H] [--pure] [-o:FILE | --json]
```

Runs `clang -Xclang -ast-dump=json -fsyntax-only` (any real-world header:
macros, includes, `#ifdef`), converts the function, record, enum, callback
and opaque declarations into the report format (`imports`, `provider: "c"`),
and renders `templates/tuck-extern/`. `--json` prints that report instead.
What it cannot express is listed under `# Not bound:` with its reason, never
guessed: variadics, a returned `char*` (its lifetime is C's), a pointer that
is not to an opaque handle, `long double`, and anything that needs one of
those.

Decisions taken while building it (owner to confirm):
- **Effects default to `[io]`.** A C function can do anything, and Tuck's
  effect check is only as good as what an extern claims. `--pure` drops the
  default for a header known to be pure (examples/cffi/point.h is).
- **A header `tuck gen --with:c-header` wrote carries its own effects.** Each
  function's doc comment ends `tuck-sig: [fails] effects=a,b`; h2tuck reads
  that instead of defaulting, and with `fails` takes the last `out` pointer's
  target as the `!T`'s value. Such functions (and `str` / `bytes` ones) are
  in the `--json` report, but not in the `.tuck`: a Tuck caller imports the
  Tuck module itself.
- **A callback typedef's parameters are named `p0, p1, ...`.** clang's JSON
  keeps no names inside a function-pointer type; Tuck does not need them.

Found on the way, pinned in `tests/suites/known_bugs.nim`: an imported
extern enum's tags cannot be named (A207), and `mod::T` does not reach an
imported extern's type (A208). A209 — `:fn` handed to an imported C
function took no C calling convention, on all three backends — is fixed.

**Round trip**, the strongest test in the design, needs no device and no
NDK:

```
app.tuck → report → c-header template → app.h → h2tuck → report′
```

`report′` must equal `report` (exports become imports; everything else
identical), compared on symbol, parameter names, kinds, result, `fails`
and effects. It checks the compiler's export, the header template and
`h2tuck` against each other.

---

## 7. Kotlin ↔ Tuck (`templates/kotlin-jni/`)

**Kotlin calls Tuck.** For each export:
- a C JNI wrapper with a plain signature, bound in `JNI_OnLoad` through a
  static `RegisterNatives` table — a function-pointer table, not a name
  lookup at call time; a mismatch fails at load;
- a line in a generated Kotlin `object Tuck { init { System.loadLibrary("app") } ... }`;
- `@CriticalNative` when the fn is pure, non-blocking and numbers-only
  (no `JNIEnv`, close to a direct C call); `@FastNative` otherwise;
- a blocking fn is wrapped as `suspend fun` running on `Dispatchers.IO`;
- a failing fn throws `TuckException` with the Tuck error's text.

*As built (step 5):* `tuck gen app.tuck --with:c-header,kotlin-jni` writes
`app.h`, `app.kt` (package `tuck.app`, `object Tuck`, `class
TuckException`) and `app_jni.c`.
- **The glue is its own library**, `libapp_jni.so`, linked against
  `libapp.so`; Kotlin loads the glue and the dynamic linker loads the Tuck
  library. `libapp.so` stays free of JNI, so the same build serves C,
  Kotlin and later Swift.
- **Strings cross as UTF-8 byte arrays.** Kotlin encodes and decodes
  (`encodeToByteArray` / `decodeToString`); the glue never meets JNI's
  modified UTF-8. Bytes are `ByteArray`. Unsigned integers are Kotlin's
  `UByte`..`ULong` on the public function and the same-width signed type
  on the `external` one.
- **Which call**: the report's facts decide it in `tuck gen`, once for every
  binding language — `critical` (pure, never blocks, cannot fail, numbers
  only), `slow` (`[may_block]`), else `fast`. A `critical` fn's C wrapper
  takes no `JNIEnv`/class on Android and both on a desktop JVM
  (`TUCK_CRIT_HEAD`).
- **Errors**: the report lists each failing export's errors with their codes
  (`errors: [{name, code}]`, the runtime's own hash), so
  `TuckException(code)` carries the Tuck name (`ParseError.Empty`) as its
  message.
- `--flag:host` leaves out the `dalvik.annotation.optimization` imports, for
  the desktop-JVM test; the Android variant is compiled there against
  stand-ins for the two annotations.
- Calls from many threads at once (eight JVM threads, allocating) are
  tested; the runtime needs no per-thread attach for a `--lib` call.

**Tuck calls Java (`TuckHost`, D5).** Host-provided externs become a
generated `interface TuckHost`. The app passes its implementation once
(`Tuck.install(host)`); the glue caches the `jmethodID`s then. Calling a host
fn before `install` is a Tuck panic naming the fn.

*As built (step 6):* a host import is a slot in the library's table,
`tuck_app_Host` (one C function pointer per fn, in report order), which the
app fills and hands to `tuck_app_install`; the library copies it. Each
host fn is a Nim proc of the extern's own name calling through its slot, so
the Tuck call site is unchanged. Arguments are lent for the call; a
returned `str` / `Seq[u8]` is the app's `malloc`'d block, which the library
frees. Calling an empty slot is a panic naming the fn and `tuck_app_install`.
On the JVM, `Tuck.install(host)` wraps the app's `TuckHost` in a generated
`TuckHostBridge` (JVM-level types, as for the exports) and the glue fills
the table with trampolines: a thread the JVM has not seen is attached on its
first call (`AttachCurrentThreadAsDaemon`; not yet exercised by a test,
since nothing in a `--lib` build starts a thread of its own there), and an
exception thrown by the app's function is printed and aborts, since a host
fn cannot fail. TK-LB03 refuses a host fn that is not `[io]` (a pure export
reaching it could be `@CriticalNative`, which may not call Java), is outside
the root module (for now), returns `!T`, or takes a type the boundary does
not carry.

**Tuck calls Android's C APIs** directly through `extern [c]`: windows,
input, looper, AAudio, sensors, camera, media, assets, Vulkan/GLES, log.
`h2tuck` generates those declarations from the NDK headers.

Later: a shared ring buffer (direct `ByteBuffer`) between Kotlin and an
actor's mailbox for event streams (touch, sensors, frames), so a burst costs
one JNI call, not one per event.

---

## 8. The Android target

```sh
tuck b app.tuck --lib                          # host .so + .h (steps 2-3)
tuck b app.tuck --lib --target:android-arm64   # NDK .so for arm64-v8a
tuck b app.tuck --lib --target:android-x86_64  # ... for the emulator
```

- A new compiler module, `android_target`, modelled on `kernel_target.nim`: parses the
  target, locates the NDK, and gives Nim
  `--os:android --cpu:arm64 --app:lib --noMain` with the NDK's clang for
  `aarch64-linux-android26` (resp. `x86_64-linux-android26`).
- `platforms/android/tuck_jglue.c` implements `platforms/tuck_platform.h`
  (allocation, printing, panics) for Android, holds `JNI_OnLoad`, starts the
  runtime and the scheduler thread.
- `console::printLine` writes to logcat (`__android_log_print`, tag = the
  module name). A panic is logged with its Tuck file and line
  (`--debug-lines`), then aborts.
- `--target:android-*` also selects `when target: android` blocks.

---

*As built (step 7):* `compiler/android_target.nim` finds the NDK
(`ANDROID_NDK_HOME`, `ANDROID_NDK_ROOT`, `ANDROID_NDK_LATEST_HOME`, then the
newest `<sdk>/ndk/<version>`) and gives Nim `--os:android --cpu:arm64|amd64`
with the NDK's `<triple>26-clang` as compiler and linker. Without `--lib` the
same flag builds an executable for `adb shell`. An Android build never shares
the Nim cache (`TUCK_NIMCACHE`): its objects are another machine's. The
runtime's output (`print`, `printLine`, `printError`, its own diagnostics and
a library panic) goes to logcat through `__android_log_write`, tagged with
the module's name; `print` gathers a line until `printLine` ends it.
`android_build` checks both ABIs with the NDK's `llvm-readelf` (machine,
Android note, Bionic and liblog, every export, `__android_log_write`) and
builds the Android variant of the JNI glue against the NDK's `jni.h`, which
caught a real difference from OpenJDK's (`AttachCurrentThreadAsDaemon` takes
`JNIEnv**` there, `void**` in OpenJDK). The doctor is
`compiler/droid_doctor.nim`; `droid_doctor` runs it against SDK trees built
by the suite.

Not done, for the owner: `when TARGET == "android"` does not match
`--target:android-arm64` (a `when` matches its target exactly; matching a
family is a language change, so the decision is yours), and the doctor's
`--json` is its own small shape rather than `report_format.nim`'s, whose
findings carry diagnostic codes a check does not have. A panic is not yet
logged with its Tuck file and line.

## 9. `tuck droid`

```sh
tuck droid new myapp          # a project that builds and runs as created
tuck droid app.tuck           # every ABI's .so + generated Kotlin + envelope -> .apk
tuck droid app.tuck --run     # install, launch, stream logcat filtered to the app
tuck droid doctor             # what is installed, what is missing, how to fix it
```

- `new` copies `platforms/android/envelope/` (an Activity, the manifest,
  `build.gradle.kts`, `settings.gradle.kts`) and a starter `.tuck`.
- The envelope's Gradle build has a task that runs `tuck` before Kotlin
  compiles, so **Run** in Android Studio just works; the generated Kotlin
  lands in a source set the IDE indexes (autocomplete on `Tuck.`).
- `--run` uses `adb install`, `adb shell am start`, then `adb logcat` with
  the app's pid filter.
- No hot reload: Android does not reliably unload a `.so`. A fast rebuild
  and reinstall is the substitute.

### `tuck droid doctor`

Tells the user, before a build fails halfway, what a droid build needs and
which of it is missing — with the exact command or setting that fixes each.
It never downloads or installs anything itself.

Each check reports **OK**, **WARN** (optional, or a version other than the
pinned one) or **MISSING**, with what was found and where, and is grouped by
what it is needed for, so a user who only wants `--lib` is not told to
install an emulator:

| Needed for | Check | How it is found |
|---|---|---|
| everything | Nim (the backend) | `nim` on PATH, version |
| `--lib` / bindings | a C compiler | `TUCK_CC`, else `clang` / `gcc` |
| `h2tuck` | clang with `-ast-dump=json` | `clang --version` |
| bindings tests | JDK ≥ 17 | `JAVA_HOME`, else `java` / `javac` on PATH; version |
| `--target:android-*` | Android SDK | `ANDROID_HOME`, else `ANDROID_SDK_ROOT`, else `~/Android/Sdk` |
| | NDK | `ANDROID_NDK_HOME`, else `<sdk>/ndk/<newest>`; version vs the pin |
| | NDK clang per ABI | `<ndk>/toolchains/llvm/prebuilt/<host>/bin/aarch64-linux-android26-clang` (and x86_64) |
| | NDK system libs | `liblog.so`, `libandroid.so` in the sysroot for API 26 |
| `tuck droid` (apk) | SDK platform | `<sdk>/platforms/android-<compileSdk>` |
| | build-tools | `<sdk>/build-tools/<v>/` with `aapt2`, `zipalign`, `apksigner` |
| | Gradle | the project's `gradlew`, else `gradle` on PATH; version |
| | Kotlin | supplied by the Gradle plugin (WARN only if Gradle cannot resolve it offline) |
| | debug keystore | `~/.android/debug.keystore` (WARN: created on first build) |
| `--run` | `adb` | `<sdk>/platform-tools/adb`, else PATH |
| | a device | `adb devices`: at least one in state `device` (WARN if none; names an `unauthorized` one) |
| | emulator (optional) | `<sdk>/emulator/emulator` and at least one AVD (`emulator -list-avds`) |
| `--odin` / `--dlang` (optional, WARN only) | Odin; LDC and its runtime per ABI | `odin` / `ldc2` on PATH; `<ldc>/lib-android-<arch>` or `TUCK_LDC_ANDROID_LIB` |

- A fix is printed for every non-OK line — the `sdkmanager` package to
  install (`sdkmanager "ndk;<pinned>"`, `"platform-tools"`, `"build-tools;<v>"`,
  `"platforms;android-<n>"`), or the variable to set and the path doctor
  would have expected.
- Exit status: 0 when everything needed for the **requested scope** is
  present (`tuck droid doctor --for:lib | android | apk | run`, default
  `apk`), 1 otherwise — so CI and the Gradle task can call it first.
- `--json` writes the same checks through `report_format.nim` for tools.
- `tuck droid` and `tuck b --target:android-*` run the relevant subset of
  doctor's checks before they start, and on a miss print doctor's line for
  it instead of a toolchain's raw error.

*As built (step 8):* `compiler/droid_app.nim`. `tuck droid new DIR
[--package:ID] [--module:NAME]` renders `platforms/android/envelope/` through
the same Mustache engine as `tuck gen` (`{{packagePath}}` in a folder name
becomes the package's folders; `gitignore.mustache` is `.gitignore`) and
refuses a folder that is not empty. The envelope is a plain `Activity` (no
AndroidX, so no dependency beyond kotlinx-coroutines for `suspend` exports),
AGP 8.7 and Kotlin 2.0, `compileSdk` 35, `minSdk` 26, ABIs arm64-v8a and
x86_64. Its `app/build.gradle.kts` registers `tuckPrepare`, an `Exec` task
that `preBuild` depends on, running `tuck droid <module>.tuck --prepare`
with the tuck recorded in `gradle.properties` (`tuck.exe`).

`tuck droid app.tuck` runs at the project root: per ABI `tuck b --lib
--target:android-<abi>` into `app/build/tuck/<abi>/`, copied to
`app/src/main/jniLibs/<abi>/`; `tuck gen --with:c-header,kotlin-jni` into
`app/build/tuck/gen/`, the `.kt` moved to `app/src/main/java/tuck/<module>/`
and the glue built per ABI by the NDK's clang as `lib<module>_jni.so` beside
the library. `--prepare` stops there; otherwise Gradle `assembleDebug
-PtuckPrepared` (so the preBuild task does not build the Tuck side twice),
writing `local.properties` with the SDK found if there is none, then with
`--run`: `adb install -r`, `am start -W -n <applicationId>/.MainActivity`,
`pidof`, and `adb logcat --pid`. Each stage runs doctor's checks for its
scope first (`android`, `apk`, `run`) and on a miss prints them instead of
starting. `--abi:` narrows the ABIs. The generated directories are in the
envelope's `.gitignore`.

`droid_app` proves `new` (every file, no unrendered tag, the starter
checks, the refusals) and `--prepare` (both libraries in jniLibs, the glue
linked to the library, and the generated Kotlin compiled together with the
envelope's Activity by kotlinc, against stubs of the four Android classes it
uses).

Run by hand on 2026-12-14 (SDK platform 35, build-tools 35.0.0, NDK r27c,
Gradle 8.14.3, JDK 21): `tuck droid new Hello` then `tuck droid hello.tuck`
built `app-debug.apk`, signed with the debug key (`apksigner verify`),
package `com.example.hello`, launchable `MainActivity`, native code
arm64-v8a and x86_64, each with `libhello.so` and `libhello_jni.so`, and
`tuck.hello.Tuck` in its dex. Plain `gradle assembleDebug` in the project
(Android Studio's route) runs `tuckPrepare` and rebuilds the Tuck side.
The suite does not run Gradle: the first build downloads the Android
Gradle plugin and its dependencies, so it needs the network (Maven Central
answered 429 once and a retry passed). **Not yet run:** `--run`, which needs
a device or an emulator (an emulator also needs a system image and KVM).

---

### As built (step 9): Odin and D

Each backend meets the same C ABI (§4a), so the header, the Kotlin and the
JNI glue are unchanged; only the library's own entry differs:

- **Odin** (`compiler/lib_odin.nim`): a second file of the package,
  `<m>_lib.odin`: an `@(export) proc "c"` per export that first sets up an
  Odin `context` (a C caller brings none) with the allocator the emitted
  `main` installs, `_init` / `_free`, and the TuckHost table. Built with
  `-build-mode:shared`.
- **D** (`compiler/lib_d.nim`): appended to the entry module, as Nim's is:
  `extern(C) export` functions, each catching what would otherwise unwind
  into C; `_init` runs `rt_init` (the runtime's constructor turns the
  collector off). Built `-shared`; under LDC with its runtime linked
  statically, so the library needs no D install.
- Both: a host import has no runtime forwarder in a `--lib` build
  (`codegen_common.libHostImports`); the entry defines it over its slot.
- **Android, Odin:** `-target:linux_arm64|linux_amd64 -subtarget:android`,
  `ODIN_ANDROID_NDK` pointing at the NDK. Odin compiles to objects and the
  NDK's clang links them (`android_target.androidOdinLink`): Odin links an
  Android library itself only when it thinks it is cross-compiling, and an
  x86_64 host targeting x86_64 is not, so it produced a glibc library with
  no Android note (`android_build` now checks the note, which caught it).
- **Android, D:** LDC only (dmd has no Android target), with LDC's runtime
  built for the ABI beside it: `<ldc>/lib-android-aarch64` from LDC's
  release, `<ldc>/lib-android-x86_64` built by `ldc-build-runtime` (no
  release ships it). `tools/android/ldc-runtimes.sh DIR` installs both
  (CI runs it, cached, so `android_build`'s D cases run there too), and
  `tuck droid doctor` names it. Each build writes its own
  `ldc-android.conf` rather than editing LDC's.
- **D library size:** druntime and Phobos are linked statically, and every
  one of their symbols used to be exported, so the linker could drop none
  of them: about 7 MB a library. A D `--lib` build now links with
  `--exclude-libs=ALL` and a version script exporting only `tuck_<m>_*`
  (`lib_target.libExportsMap`): about 1.3 MB on LDC, 1.7 MB on dmd, against
  ~0.2 MB on Odin and ~0.06 MB on Nim. It also keeps two D libraries in one
  process from binding each other's runtime. `android_build` checks that a
  D library exports nothing but its interface and stays under 3 MB.
- Both runtimes route `print*` to logcat on Android, tagged with the
  module, as Nim's does: `tuck_rt.odin` under `ODIN_PLATFORM_SUBTARGET ==
  .Android` (`TUCK_LOG_TAG` via `-define`), `tuck_rt.d` under
  `version (Android)` (the tag from a generated `tuck_logtag.d`).
- `tuck droid new --odin|--dlang` records the backend in `gradle.properties`
  (`tuck.backend`), which the preBuild task passes on.
- Every stop the runtimes make says why through one diagnostics line:
  `tuckSay` (`tuck_say.nim`), `tuckErrln` / `tuckErrf` in `tuck_rt.odin`,
  and `tuck_say.d`, which is logcat (ANDROID_LOG_ERROR) on Android and
  stderr elsewhere (Nim's also the board's console on metal). Nim's lives
  in its own module so `tuck_coro`, `tuck_async` and `tuck_sl` use it too:
  their mailbox-full, coroutine-error and stackless stops wrote stderr. That covers Tuck's checks (bounds, overflow, division,
  invariant, depth, pool, slab, resource, mailbox), a library's own panic
  ("tuck: unhandled error in FN: ...", now Nim's words on all three), and on
  Odin its own `panic` / `assert` / `unreachable`, through the context's
  `assertion_failure_proc` (`tuckAssertionFailure`, installed by each export
  and each runtime thread). D's `assert` and range errors are `Throwable`s,
  which each export catches into that panic. `lib_build` checks the panic
  and a bounds stop on stderr on all three backends; `android_build` reads
  all three runtimes' sources for a stderr write that bypasses the line. Odin's
  native bounds trap (inside the runtime itself; Tuck's own index checks
  are the runtime's) writes to fd 2 with no hook, and still goes nowhere on
  Android. A thread druntime did not start is not attached (nothing per-thread needs it, and with the
  collector off nothing scans it).

Checked: `lib_build` (C caller, every boundary kind and TuckHost), `lib_jvm`
(Kotlin on a JVM, 8 threads, TuckHost) and `android_build` (both ABIs,
readelf and the JNI glue) on all three backends; valgrind on the C caller
(Odin: nothing in use at exit; D: only druntime's own startup state, which
a library never tears down); peak memory flat from 100k to 1M calls on
both; and a debug APK built with `tuck droid --odin` and `--dlang`.

---

## 9a. Release builds (D11, D12; step 11)

Google Play's rules, checked 2026-12-15: new apps and updates must target
**API 36** (Android 16) since 2026-08-31, and from **2027-02-01** an update
whose native libraries are not aligned for **16 KB pages** is refused.

- **Target:** the envelope compiles and targets API 36 (minSdk stays 26),
  with an Android Gradle Plugin that supports it.
- **16 KB pages:** every Android link (Nim, Odin and D libraries and the
  JNI glue) passes `-z max-page-size=16384`; `android_build` checks each
  `LOAD` segment's alignment with `llvm-readelf -l`. The plugin stores the
  libraries uncompressed and aligned in the APK and bundle.
- **`tuck droid keystore`** runs the JDK's `keytool -genkeypair` (RSA 4096,
  alias `upload`, valid ~27 years) into `upload-keystore.jks`, with a random
  password, and writes `keystore.properties` beside it, mode 600. Both are in
  the envelope's `.gitignore`. It never overwrites a keystore, and it says
  to back both up. CI uses `TUCK_KEYSTORE_FILE`, `TUCK_KEYSTORE_PASSWORD`,
  `TUCK_KEY_ALIAS` and `TUCK_KEY_PASSWORD` instead.
- **`tuck droid app.tuck --release`** builds the Tuck libraries with
  `--release`, then runs `bundleRelease assembleRelease`, and prints both
  outputs. Without a signing key it stops before Gradle, naming
  `tuck droid keystore`. `--version-code N` / `--version-name X` override
  `tuck.versionCode` / `tuck.versionName` in `gradle.properties`.
- **The release build type** shrinks with R8 (`isMinifyEnabled`), keeping
  what the JNI glue reaches by name (`proguard-rules.pro`: the `tuck.**`
  natives and `TuckHostBridge`), and records native symbol tables for Play's
  crash reports (`debugSymbolLevel = "SYMBOL_TABLE"`).
- **Doctor:** `--for:release` adds `keytool`, a signing key, and platform 36.

*As built (step 11):* the envelope is on API 36 (compile and target), the
Android Gradle Plugin 8.13.2 and Kotlin 2.2.21 (whose Gradle DSL replaces
`kotlinOptions` with `compilerOptions`), and reads its version from
`tuck.versionCode` / `tuck.versionName`. Its preBuild task passes `--release`
on when a release task was asked for, so Android Studio's release builds get
optimised libraries too. `-z max-page-size=16384` is
`android_target.AndroidPageSize`, on the Nim, Odin (its NDK link) and D
(`-L-z -Lmax-page-size=16384`) links and the glue's; `android_build` reads
every `LOAD` segment's alignment (it failed with 0x1000 segments when the
flag was removed). `keystore` passes the password to `keytool` through its
environment (`-storepass:env`), never its command line, and the doctor's
`upload key` check reads `keystore.properties` from the folder it runs in.
Run here against the real SDK: `tuck droid new Shop`, `tuck droid keystore`,
`tuck droid shop.tuck --release --version-code:7 --version-name:1.2` built
`app-release.aab` and `app-release.apk`, both signed `CN=Shop` (apksigner,
jarsigner), versionCode 7, targetSdk 36, both ABIs, every library
16 KB-aligned in the APK (`zipalign -c -P 16`), and R8 kept `tuck.shop.Tuck`
and `TuckException`; the release `libshop.so` is half the debug one's size.
Odin and D release libraries build too. Not done: an upload to Play, and a
run of the release APK on a device.

## 10. Testing

| Layer | Where it runs | What it proves |
|---|---|---|
| `emits` / `omits` / `frozen` on reports and generated files | always | the report and every template's output |
| host `.so` + C caller (`hostRuns`) | wherever Nim + a C compiler are | C symbols, runtime start, values across the boundary |
| round trip through `h2tuck` | wherever clang is | compiler export ≡ header ≡ `h2tuck` |
| host JVM + generated JNI | wherever a JDK is | Kotlin/Java → Tuck → Java (`TuckHost`), strings, exceptions |
| NDK link + `readelf` | NDK present, else SKIP | the Android `.so`: ABI, `JNI_OnLoad`, exported symbols, `liblog` dependency |
| doctor | always (with a fake SDK tree built in the suite) | each check's OK / MISSING verdict and fix line |
| `tuck droid --run` on an emulator | by hand | the whole app |

The host-JVM tests compile the generated sources with a `host` flag in the
type map that leaves out the Android-only annotations
(`dalvik.annotation.optimization.*`); everything else is the same file.

---

## 11. Implementation order

| # | Step | Done when |
|---|---|---|
| 0 | This document, the ROADMAP entry, `featureMissing` markers | suite green, each new item TODO |
| 1 | `tuck iface [--json]`; the D1 diagnostics | goldened reports; explicit-unexportable is an error, implicit is skipped + warned |
| 2 | `tuck b --lib`: host `.so`, C symbols, `tuck_<module>_init` | a C program links it, calls in, checks results |
| 3 | `tuck gen` + Mustache + type maps; `templates/c-header/` | the generated `.h` replaces step 2's hand-written one |
| 4 | `h2tuck` | round trip equal; one real system header imports |
| 5 | `templates/kotlin-jni/` | host JVM calls the generated bindings: values, strings, `TuckException` |
| 6 | `TuckHost` | host JVM test where Tuck calls back into Java |
| 7 | `--target:android-arm64/-x86_64`, `platforms/android/`, logcat; `tuck droid doctor` | NDK link + `readelf` (SKIP without NDK); doctor's fake-SDK test |
| 8 | `tuck droid` build / `new` / `--run`, envelope, Gradle task | `.apk` builds; manual run on an emulator |
| 9 | Odin and D | steps 2, 5, 6 pass on all three, or each remaining gap pinned |
| 10 | records, enums, sums and lists across the boundary (§4b) | a C caller and Kotlin on a JVM round-trip each kind, nested, in lists and through `!T`, on all three backends |
| 11 | release builds (§9a) | a signed `.aab` and `.apk` built here; 16 KB alignment checked by `readelf`; keystore and refusal tested |

Doctor's core (the table above, minus the Android rows) lands with step 2,
because `--lib` already benefits from it; the Android rows land with step 7.

**Later:** event ring buffer · `NativeActivity` mode · `armeabi-v7a` ·
callbacks and compound TuckHost types across the boundary · Swift/iOS templates
(`--target:ios-arm64`, `.xcframework`; needs macOS) · `schema: 1`.
