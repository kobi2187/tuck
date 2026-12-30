# compiler/android_target.nim — `--target:android-arm64 | android-x86_64`:
# the Nim backend's C, compiled by the Android NDK's clang for one ABI
# (docs/android/DESIGN.md §8, step 7).
#
# With `--lib` (the usual case) this is the app's `lib<module>.so`; without
# it, an executable to push and run under `adb shell`. Both are built for
# API level 26 (Android 8.0), the floor the design sets: what `@CriticalNative`
# and AAudio need.
#
# The NDK is found the way the SDK's own tools look for it, first match wins:
#   ANDROID_NDK_HOME, ANDROID_NDK_ROOT, ANDROID_NDK_LATEST_HOME (set on GitHub's
#   runners), then the newest `<sdk>/ndk/<version>`, the SDK being
#   ANDROID_HOME, ANDROID_SDK_ROOT or ~/Android/Sdk.
# `tuck droid doctor` reports the same search, check by check.
#
# Output goes to logcat, tagged with the module's name (`-d:tuckLogTag`,
# tuck_rt's `tuckLog`), so the build links liblog.
import std/[os, strutils, algorithm]

type AndroidAbi* = enum
  aaNone = "",
  aaArm64 = "android-arm64",
  aaX86_64 = "android-x86_64"

const AndroidApi* = 26
  ## The minimum API level a Tuck Android build targets.

proc androidTargetOf*(opts: seq[string]): AndroidAbi =
  ## `--target:android-arm64` or `--target:android-x86_64`; aaNone otherwise.
  for o in opts:
    if not o.startsWith("--target:"): continue
    case o["--target:".len .. ^1]
    of "android-arm64": return aaArm64
    of "android-x86_64": return aaX86_64
    else: discard
  aaNone

proc triple*(abi: AndroidAbi): string =
  ## The NDK's clang prefix for the ABI (without the API level).
  case abi
  of aaArm64: "aarch64-linux-android"
  of aaX86_64: "x86_64-linux-android"
  of aaNone: ""

proc abiDir*(abi: AndroidAbi): string =
  ## The ABI's directory name in an APK's `lib/` (and Gradle's jniLibs).
  case abi
  of aaArm64: "arm64-v8a"
  of aaX86_64: "x86_64"
  of aaNone: ""

proc nimCpu(abi: AndroidAbi): string =
  case abi
  of aaArm64: "arm64"
  of aaX86_64: "amd64"
  of aaNone: ""

proc androidSdk*(): string =
  ## The Android SDK's root, or "" when none of the usual places has one.
  for v in ["ANDROID_HOME", "ANDROID_SDK_ROOT"]:
    let p = getEnv(v)
    if p != "" and dirExists(p): return p
  let home = getHomeDir() / "Android" / "Sdk"
  if dirExists(home): home else: ""

proc versionKey(name: string): seq[int] =
  ## `27.2.12479018` as numbers, so 27.10 sorts after 27.9.
  for part in name.split('.'):
    try: result.add parseInt(part) except ValueError: result.add -1

proc cmpVersions(a, b: seq[int]): int =
  for i in 0 ..< min(a.len, b.len):
    if a[i] != b[i]: return cmp(a[i], b[i])
  cmp(a.len, b.len)

proc newestNdkIn(sdk: string): string =
  ## The highest-versioned `<sdk>/ndk/<version>`, or "".
  if sdk == "" or not dirExists(sdk / "ndk"): return ""
  var versions: seq[string]
  for kind, p in walkDir(sdk / "ndk"):
    if kind in {pcDir, pcLinkToDir}: versions.add p
  versions.sort(proc (a, b: string): int =
    cmpVersions(versionKey(a.extractFilename), versionKey(b.extractFilename)))
  if versions.len > 0: versions[^1] else: ""

proc androidNdk*(): string =
  ## The NDK's root, or "". See the file comment for the order searched.
  for v in ["ANDROID_NDK_HOME", "ANDROID_NDK_ROOT", "ANDROID_NDK_LATEST_HOME"]:
    let p = getEnv(v)
    if p != "" and dirExists(p): return p
  newestNdkIn(androidSdk())

proc ndkHostTag*(): string =
  ## The NDK's prebuilt directory for this machine.
  when defined(macosx): "darwin-x86_64"
  elif defined(windows): "windows-x86_64"
  else: "linux-x86_64"

proc ndkBin*(ndk: string): string =
  ndk / "toolchains" / "llvm" / "prebuilt" / ndkHostTag() / "bin"

proc ndkClang*(ndk: string, abi: AndroidAbi): string =
  ## The NDK's clang wrapper for the ABI at `AndroidApi`.
  ndkBin(ndk) / triple(abi) & $AndroidApi & "-clang"

proc androidToolsMissing*(abi: AndroidAbi): string =
  ## What the target needs that this machine lacks, with the fix, or "".
  let ndk = androidNdk()
  if ndk == "":
    return "the Android NDK (set ANDROID_NDK_HOME, or install it with " &
      "`sdkmanager \"ndk;27.2.12479018\"`; `tuck droid doctor` checks it all)"
  if not fileExists(ndkClang(ndk, abi)):
    return "the NDK's clang for " & $abi & " (" & ndkClang(ndk, abi) & ")"
  ""

proc androidNimFlags*(abi: AndroidAbi, module: string): string =
  ## Nim's flags for the target: OS and CPU, the NDK's clang as compiler and
  ## linker, logcat's tag and library.
  let clang = ndkClang(androidNdk(), abi)
  " --os:android --cpu:" & nimCpu(abi) & " --cc:clang" &
    " --clang.exe:" & quoteShell(clang) & " --clang.linkerexe:" & quoteShell(clang) &
    " -d:tuckLogTag=" & module & " --passL:-llog "

proc androidCFlags*(abi: AndroidAbi, module: string): string =
  ## The C backend's: logcat's tag, and its library.
  if abi == aaNone: ""
  else: " " & quoteShell("-DTUCK_LOG_TAG=\"" & module & "\"") & " -llog"

# --- Odin (docs/android/DESIGN.md step 9) ----------------------------------
# Odin targets Android itself (`-subtarget:android`, shared libraries only),
# finding the NDK through ODIN_ANDROID_NDK. Its runtime links one C archive,
# minicoro.a, which is built for the ABI by the NDK's clang
# (`androidMinicoro`) in place of the host one.

proc odinTarget(abi: AndroidAbi): string =
  case abi
  of aaArm64: "linux_arm64"
  of aaX86_64: "linux_amd64"
  of aaNone: ""

proc androidOdinCmdPrefix*(): string =
  ## The environment `odin build` reads the NDK from.
  "ODIN_ANDROID_NDK=" & quoteShell(androidNdk() & "/") & " "

proc androidOdinFlags*(abi: AndroidAbi, module: string): string =
  ## Odin's flags for the target: the ABI, the Android subtarget at
  ## `AndroidApi`, and logcat's tag (tuck_rt.odin's TUCK_LOG_TAG).
  " -target:" & odinTarget(abi) & " -subtarget:android -minimum-os-version:" &
    $AndroidApi & " " & quoteShell("-define:TUCK_LOG_TAG=\"" & module & "\"")

proc androidMinicoro*(abi: AndroidAbi, vendor, dest: string): bool =
  ## minicoro.a for the ABI at `dest`, from the vendored header; false when
  ## the NDK's clang or llvm-ar fails.
  let ndk = androidNdk()
  let work = dest.parentDir.parentDir / "minicoro-" & $abi
  createDir(work)
  writeFile(work / "minicoro.c", "#define MCO_USE_VMEM_ALLOCATOR\n" &
            "#define MINICORO_IMPL\n#include \"minicoro.h\"\n")
  removeFile(dest)   # llvm-ar adds to an archive that exists
  let obj = work / "minicoro.o"
  # ...and the pages of a guarded buffer, as the host's archive has them
  let region = vendor.parentDir.parentDir / "tuckrt_c" / "tuck_region.c"
  let regionObj = work / "tuck_region.o"
  execShellCmd(quoteShell(ndkClang(ndk, abi)) & " -O2 -fPIC -c -I" & quoteShell(vendor) &
               " " & quoteShell(work / "minicoro.c") & " -o " & quoteShell(obj)) == 0 and
    execShellCmd(quoteShell(ndkClang(ndk, abi)) & " -O2 -fPIC -std=c11 -c " &
                 quoteShell(region) & " -o " & quoteShell(regionObj)) == 0 and
    execShellCmd(quoteShell(ndkBin(ndk) / "llvm-ar") & " rcs " & quoteShell(dest) & " " &
                 quoteShell(obj) & " " & quoteShell(regionObj)) == 0

# --- D (docs/android/DESIGN.md step 9) -------------------------------------
# D reaches Android through LDC alone (dmd has no ARM or Android target).
# LDC's own runtime must be built for the ABI: tuck looks for it beside the
# compiler, in `<ldc>/lib-android-aarch64` or `<ldc>/lib-android-x86_64`
# (LDC's release `ldc2-<v>-android-aarch64.tar.xz` has the arm64 one; for
# x86_64 `ldc-build-runtime` builds it, see `tuck droid doctor`), or in
# TUCK_LDC_ANDROID_LIB. Rather than editing LDC's own ldc2.conf, each build
# writes a config of its own beside its output (`ldcAndroidConf`).

proc ldcArch(abi: AndroidAbi): string =
  case abi
  of aaArm64: "aarch64"
  of aaX86_64: "x86_64"
  of aaNone: ""

proc androidLdc*(): string =
  ## LDC's `ldc2`, or "".
  findExe("ldc2")

proc ldcAndroidLib*(abi: AndroidAbi): string =
  ## The directory holding LDC's runtime (libdruntime-ldc.a) for the ABI,
  ## or "".
  let env = getEnv("TUCK_LDC_ANDROID_LIB")
  if env != "" and fileExists(env / "libdruntime-ldc.a"): return env
  let ldc = androidLdc()
  if ldc == "": return ""
  let dir = ldc.parentDir.parentDir / ("lib-android-" & ldcArch(abi))
  if fileExists(dir / "libdruntime-ldc.a"): dir else: ""

proc androidDMissing*(abi: AndroidAbi): string =
  ## What a D build for the ABI lacks beyond the NDK, with the fix, or "".
  if androidLdc() == "":
    return "LDC (`ldc2` on PATH): dmd has no Android target"
  if ldcAndroidLib(abi) == "":
    return "LDC's runtime built for " & $abi & " (looked in " &
      androidLdc().parentDir.parentDir / ("lib-android-" & ldcArch(abi)) &
      " and TUCK_LDC_ANDROID_LIB; `tuck droid doctor --for:android` says how)"
  ""

proc ldcAndroidConf*(abi: AndroidAbi): string =
  ## An ldc2.conf for the ABI: the Android runtime, statically linked, and
  ## the NDK's clang as the linker driver.
  let ldc = androidLdc().parentDir.parentDir
  "\"default\": {\n" &
    "    switches = [\"-defaultlib=phobos2-ldc,druntime-ldc\", " &
    "\"-link-defaultlib-shared=false\", \"-gcc=" & ndkClang(androidNdk(), abi) & "\"];\n" &
    "    post-switches = [\"-I" & ldc / "import" & "\"];\n" &
    "    lib-dirs = [\"" & ldcAndroidLib(abi) & "\"];\n};\n"

proc androidDFlags*(abi: AndroidAbi, conf: string): string =
  ## ldc2's flags for the target, with the config `ldcAndroidConf` wrote.
  " -conf=" & quoteShell(conf) & " -mtriple=" & triple(abi) & $AndroidApi &
    " -relocation-model=pic -L-llog"

proc tuckLogTagModule*(module: string): string =
  ## tuck_logtag.d: logcat's tag for tuck_rt.d on Android.
  "module tuck_logtag;\nenum tuckLogTag = \"" & module & "\";\n"

proc androidOdinLink*(abi: AndroidAbi, objDir, archive, lib: string): string =
  ## The NDK link of an Odin `-build-mode:object` build into `lib`.
  ##
  ## Odin links an Android library itself only when it is cross-compiling,
  ## which an x86_64 host targeting x86_64 is not: it then links against the
  ## host's glibc with the host's linker and the result is no Android
  ## library at all (observed with Odin dev-2026-09). So Odin compiles, one
  ## object per package, and the NDK's clang links, for both ABIs alike.
  quoteShell(ndkClang(androidNdk(), abi)) & " -shared -o " & quoteShell(lib) & " " &
    quoteShell(objDir) & "/*.o " & quoteShell(archive) & " -llog -landroid -lm"
