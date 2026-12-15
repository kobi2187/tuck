## `--target:android-arm64 | android-x86_64` (docs/android/DESIGN.md step 7,
## compiler/android_target.nim): the library built by the NDK's clang, with
## its Kotlin bindings' JNI glue built beside it, checked by the NDK's
## llvm-readelf. Running it needs a device or an emulator, which is by hand
## (DESIGN.md §10); what can be proved without one is proved here:
##
##   - the .so is an Android ELF for the ABI (machine, `.note.android.ident`),
##     linked against Bionic and liblog (output is logcat's), its LOAD
##     segments aligned for 16 KB pages (Google Play, from 2027-02-01), and so
##     is the glue's;
##   - it exports every C function of the interface, and `printLine` reaches
##     `__android_log_write`;
##   - the generated glue (`tuck gen --with:c-header,kotlin-jni`, the Android
##     variant: @CriticalNative fns take no JNIEnv) compiles against the NDK's
##     jni.h with every warning an error, and links the library into
##     lib<module>_jni.so, which exports JNI_OnLoad.
##   - every stop the three runtimes make says why through their one
##     diagnostics line (tuck_say.nim, tuckErrln / tuckErrf, tuck_say.d),
##     the line that is logcat on Android: a stray `stderr.write*` or
##     `fmt.eprint` would print to the stderr Android drops (a read of the
##     runtime sources: it needs no NDK).
##
## SKIPs without an NDK (compiler/android_target.androidNdk: the same search
## `tuck droid doctor` reports).

import std/[os, strutils]
import ../harness
import ../../compiler/android_target

const Library = """
import console

public:
  onTap
  greet
  hello
  ask

extern:
  fn userName({id: int}) -> str [io]

fn onTap({x: int, y: int}) -> int:
  return x + y

fn greet({name: str}) -> str:
  return "hello " + name

fn hello() [io]:
  "logged" console::printLine

fn ask({id: int}) -> str [io]:
  return {id: id} userName
"""

proc backendMissing(b: LibBackend, abi: AndroidAbi): string =
  ## Why `b` cannot build for `abi` here, or "". D on Android is LDC's
  ## alone, with LDC's runtime built for the ABI (android_target).
  if b.label == "D": androidDMissing(abi) else: b.missing

proc strayStderr(pattern: string, allowed: openArray[string],
                 writes: openArray[string]): seq[string] =
  ## The lines of the runtime files matching `pattern` that write stderr
  ## themselves: every line holding one of `writes`, outside the files in
  ## `allowed` and the host branches marked "host only".
  for f in walkFiles(pattern):
    if extractFilename(f) in allowed: continue
    var n = 0
    for line in lines(f):
      inc n
      if "host only" in line: continue
      for w in writes:
        if w in line: result.add extractFilename(f) & ":" & $n & ": " & line.strip

proc runtimeSaysWhy(t: var T) =
  let name = "Nim, Odin and D runtimes: every stop says why through the logcat line"
  if t.phase == pCollect: return
  let c = t.root / "compiler"
  let stray = strayStderr(c / "tuck_*.nim", ["tuck_say.nim"], ["stderr.write"]) &
    strayStderr(c / "tuckrt" / "*.odin", [], ["fmt.eprint"]) &
    strayStderr(c / "tuckrt_d" / "*.d", ["tuck_say.d"], ["stderr.write", "fprintf(stderr"])
  if stray.len == 0: t.ok name
  else: t.no name, "these write stderr, which Android drops; use tuckSay (Nim, D) " &
                   "or tuckErrln/tuckErrf (Odin):\n  " & stray.join("\n  ")

proc run*(t: var T) =
  t.runtimeSaysWhy()
  let ndk = androidNdk()
  for b in libBackends():
   for abi in [aaArm64, aaX86_64]:
    t.src Library
    let name = "--target:" & $abi & ": an NDK library and its JNI glue [" & b.label & "]"
    if ndk == "":
      if t.phase != pCollect: t.skip name & " (no Android NDK)"
      continue
    let missing = backendMissing(b, abi)
    if missing != "":
      if t.phase != pCollect:
        if b.label == "Odin": t.skipBackend(b, name) else: t.skip name & " (" & missing & ")"
      continue
    let bin = ndkBin(ndk)
    let clang = ndkClang(ndk, abi)
    let readelf = bin / "llvm-readelf"
    let machine = if abi == aaArm64: "AArch64" else: "X86-64"
    let tuck = quoteShell(t.root / "tuck")
    let script = "set -e; cd " & quoteShell(t.curDir) & "\n" &
      (if b.pathDir != "" and b.label != "D": "PATH=" & quoteShell(b.pathDir) & ":$PATH\n" else: "") &
      tuck & " b t.tuck --lib " & b.flag & " --target:" & $abi & " -o:out --root:" & quoteShell(t.root) &
      " >build.log 2>&1 || { cat build.log; exit 90; }\n" &
      tuck & " gen t.tuck --with:c-header,kotlin-jni -o:out --root:" & quoteShell(t.root) &
      " >gen.log 2>&1 || { cat gen.log; exit 91; }\n" &
      quoteShell(clang) & " -std=c11 -Wall -Wextra -Werror -shared -fPIC -Iout " &
      "-o out/libt_jni.so out/t_jni.c -Lout -lt " & AndroidPageSize & " || exit 92\n" &
      "R=" & quoteShell(readelf) & "\n" &
      "$R -h out/libt.so | grep -q 'Machine:.*" & machine & "' || exit 93\n" &
      "$R -n out/libt.so | grep -q NT_ANDROID_TYPE_IDENT || exit 94\n" &
      "$R -d out/libt.so | grep -q 'NEEDED.*liblog.so' || exit 95\n" &
      "SYMS=$($R --dyn-syms out/libt.so)\n" &
      "for s in tuck_t_init tuck_t_free tuck_t_onTap tuck_t_greet tuck_t_hello " &
      "tuck_t_ask tuck_t_install; do echo \"$SYMS\" | grep -q \" $s$\" || { echo missing $s; exit 96; }; done\n" &
      "echo \"$SYMS\" | grep -q 'UND __android_log_write' || exit 97\n" &
      # D: only the C interface is exported (lib_target.libExportsMap), so the
      # static druntime and Phobos the library does not reach are dropped.
      (if b.label == "D":
         "if echo \"$SYMS\" | awk '$1 ~ /^[0-9]+:$/ && $7 != \"UND\" && $8 != \"\" && $8 !~ /^tuck_t_/' | grep .; " &
         "then exit 89; fi\n" &
         "test $(wc -c < out/libt.so) -lt 3000000 || { ls -l out/libt.so; exit 88; }\n"
       else: "") &
      "$R --dyn-syms out/libt_jni.so | grep -q ' JNI_OnLoad$' || exit 98\n" &
      "$R -d out/libt_jni.so | grep -q 'NEEDED.*libt.so' || exit 99\n" &
      # Google Play, from 2027-02-01: every LOAD segment aligned for 16 KB pages.
      "for so in out/libt.so out/libt_jni.so; do " &
      "$R -lW $so | awk '$1 == \"LOAD\" && $NF != \"0x4000\" { bad = 1 } END { exit bad }' " &
      "|| { $R -lW $so | grep LOAD; exit 87; }; done\n"
    let idx = t.needCmd(@["sh", "-c", script], vBuild)
    if t.phase == pCollect: continue
    if t.skippedCmd(idx): t.skip name; continue
    let (rc, text) = t.resultOf(idx)
    if rc == 0: t.ok name
    else: t.no name, "exit " & $rc & " (90 build, 91 gen, 92 glue compile, 93 machine, " &
                     "94 Android note, 95 liblog, 96 an export, 97 logcat, " &
                     "89 D exports more than its interface, 88 D library over 3 MB, " &
                     "87 a LOAD segment not 16 KB aligned, " &
                     "98 JNI_OnLoad, 99 glue links libt)\n" & text
  t.finish()
