## `tuck droid doctor` (docs/android/DESIGN.md §9, compiler/droid_doctor.nim)
## against SDK trees built here, so each verdict is the same on every
## machine: a complete one, an empty one, an NDK of another version, a
## device not yet authorised. The environment is cleared of every variable
## the search reads, then pointed at the fake tree. Checks that depend on the
## machine itself (Nim, the C compiler, a JDK, Gradle) are not asserted.

import std/[os, strutils, json]
import ../harness

proc touch(path: string, text = "", exe = false) =
  createDir(path.parentDir)
  writeFile(path, text)
  if exe: setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc fakeSdk(root: string, ndkVersion = "27.2.12479018", adbState = "device") =
  ## An SDK tree with everything a `--for:run` build looks at.
  let ndk = root / "ndk" / ndkVersion
  touch(ndk / "source.properties", "Pkg.Desc = Android NDK\nPkg.Revision = " & ndkVersion & "\n")
  let pre = ndk / "toolchains" / "llvm" / "prebuilt" / "linux-x86_64"
  for t in ["aarch64-linux-android", "x86_64-linux-android"]:
    touch(pre / "bin" / (t & "26-clang"), "#!/bin/sh\n", exe = true)
    for lib in ["liblog.so", "libandroid.so"]:
      touch(pre / "sysroot" / "usr" / "lib" / t / "26" / lib)
  createDir(root / "platforms" / "android-36")
  for tool in ["aapt2", "zipalign", "apksigner"]:
    touch(root / "build-tools" / "36.0.0" / tool, "#!/bin/sh\n", exe = true)
  touch(root / "platform-tools" / "adb",
        "#!/bin/sh\necho 'List of devices attached'\nprintf 'emulator-5554\\t" &
        adbState & "\\n'\n", exe = true)

proc doctor(t: var T, name, sdk, scope: string,
            check: proc (rc: int, j: JsonNode): string) =
  ## `tuck droid doctor --for:SCOPE --json` with ANDROID_HOME = `sdk` and
  ## every other Android variable unset; `check` returns "" or why not.
  let argv = @["env", "-u", "ANDROID_NDK_HOME", "-u", "ANDROID_NDK_ROOT",
               "-u", "ANDROID_NDK_LATEST_HOME", "-u", "ANDROID_SDK_ROOT",
               "ANDROID_HOME=" & sdk, "HOME=" & t.curDir / "home",
               t.root / "tuck", "droid", "doctor", "--for:" & scope, "--json"]
  let idx = t.needCmd(argv)
  if t.phase == pCollect: return
  if t.skippedCmd(idx): t.skip name; return
  let (rc, text) = t.resultOf(idx)
  var j: JsonNode
  try: j = parseJson(text)
  except CatchableError:
    t.no name, "not JSON:\n" & text
    return
  let why = check(rc, j)
  if why == "": t.ok name else: t.no name, why & "\n" & text

proc verdictOf(j: JsonNode, name: string): string =
  for c in j["checks"]:
    if c["name"].getStr == name: return c["verdict"].getStr
  "absent"

proc checkNamed(j: JsonNode, name: string): JsonNode =
  for c in j["checks"]:
    if c["name"].getStr == name: return c
  newJNull()

proc run*(t: var T) =
  t.src "fn main():\n  return\n"
  let full = t.curDir / "sdk"
  if t.phase == pCollect: fakeSdk(full)
  t.doctor "doctor: a complete SDK passes every Android check", full, "run",
    proc (rc: int, j: JsonNode): string =
      for n in ["Android SDK", "NDK", "NDK clang, android-arm64", "NDK clang, android-x86_64",
                "NDK system libs, android-arm64", "NDK system libs, android-x86_64",
                "SDK platform 36", "build-tools", "adb", "a device"]:
        if verdictOf(j, n) != "OK": return n & " is " & verdictOf(j, n)
      if "emulator-5554" notin checkNamed(j, "a device")["found"].getStr: return "device name"
      if verdictOf(j, "emulator (optional)") != "WARN": return "emulator should be WARN"
      ""

  t.src "fn main():\n  return\n"
  let empty = t.curDir / "sdk"
  if t.phase == pCollect: createDir(empty)
  t.doctor "doctor: an empty SDK is MISSING the NDK, with the sdkmanager line", empty, "apk",
    proc (rc: int, j: JsonNode): string =
      if rc != 1: return "want exit 1, got " & $rc
      if j["ready"].getBool: return "ready"
      let ndk = checkNamed(j, "NDK")
      if ndk.kind == JNull or ndk["verdict"].getStr != "MISSING": return "NDK not MISSING"
      if "sdkmanager \"ndk;27.2.12479018\"" notin ndk["fix"].getStr: return "NDK fix"
      if verdictOf(j, "SDK platform 36") != "MISSING": return "platform"
      if "build-tools;36.0.0" notin checkNamed(j, "build-tools")["fix"].getStr: return "build-tools fix"
      if verdictOf(j, "adb") != "absent": return "apk scope shows --run checks"
      ""

  t.src "fn main():\n  return\n"
  let empty2 = t.curDir / "no-sdk"   # not created: no SDK at all
  t.doctor "doctor: what a scope only benefits from is WARN there, not MISSING", empty2, "android",
    proc (rc: int, j: JsonNode): string =
      if verdictOf(j, "NDK") != "MISSING": return "the NDK is android's own"
      if verdictOf(j, "Android SDK") != "WARN": return "the SDK is needed from apk"
      if verdictOf(j, "SDK platform 36") != "absent": return "android scope shows apk checks"
      ""

  t.src "fn main():\n  return\n"
  let old = t.curDir / "sdk"
  if t.phase == pCollect: fakeSdk(old, ndkVersion = "26.1.10909125", adbState = "unauthorized")
  t.doctor "doctor: another NDK version WARNs; an unauthorised device is named", old, "run",
    proc (rc: int, j: JsonNode): string =
      let ndk = checkNamed(j, "NDK")
      if ndk["verdict"].getStr != "WARN" or "tested with 27.2.12479018" notin ndk["fix"].getStr:
        return "NDK version WARN"
      let dev = checkNamed(j, "a device")
      if dev["verdict"].getStr != "WARN" or "emulator-5554" notin dev["fix"].getStr:
        return "unauthorized device"
      ""

  let bad = t.needCmd(@[t.root / "tuck", "droid", "doctor", "--for:phone"])
  if t.phase != pCollect:
    let (rc, text) = t.resultOf(bad)
    if rc != 0 and "lib, android, apk, release or run" in text: t.ok "doctor: an unknown --for: is an error naming the scopes"
    else: t.no "doctor: an unknown --for: is an error naming the scopes", text
  t.finish()
