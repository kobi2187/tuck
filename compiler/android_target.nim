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
