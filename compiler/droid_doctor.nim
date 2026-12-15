# compiler/droid_doctor.nim — `tuck droid doctor`: what a droid build needs,
# what is installed, and the exact fix for what is not (docs/android/DESIGN.md
# §9). It never downloads or installs anything.
#
# Each check is OK, WARN (optional, or not the pinned version) or MISSING, is
# grouped by what it is needed for, and belongs to a SCOPE, the least of
#   lib      `tuck b --lib` and the bindings (a host library)
#   android  `--target:android-*` (the NDK)
#   apk      `tuck droid app.tuck` (SDK, build-tools, Gradle, a JDK)
#   run      `tuck droid app.tuck --run` (adb, a device)
# that needs it. `--for:SCOPE` (default apk) shows the checks of that scope
# and the ones below it; the exit status is 0 when none of them is MISSING,
# 1 otherwise, so a script or the Gradle task can call it first. A check a
# scope only benefits from (clang for h2tuck, a JDK for the bindings tests)
# is WARN there, never MISSING.
#
# The NDK and SDK are found exactly as compiler/android_target finds them.
import std/[os, osproc, strutils, json, algorithm]
import android_target

type
  Scope* = enum
    scLib = "lib", scAndroid = "android", scApk = "apk", scRelease = "release",
    scRun = "run"
  Verdict* = enum
    vOk = "OK", vWarn = "WARN", vMissing = "MISSING"
  Check* = object
    group*, name*: string
    verdict*: Verdict
    found*: string     ## what was found and where, or where it looked
    fix*: string       ## for a non-OK verdict: the command or setting

const PinnedNdk* = "27.2.12479018"
  ## The NDK version the Android suites are kept green on (r27c, LTS).
const PinnedNdkPkg = "sdkmanager \"ndk;" & PinnedNdk & "\""
const CompileSdk* = 36
  ## The SDK platform a `tuck droid` app compiles against and targets: Google
  ## Play requires API 36 of new apps and updates since 2026-08-31
  ## (docs/android/DESIGN.md §9a).
const BuildTools* = "36.0.0"

proc parseScope*(s: string): Scope =
  for sc in Scope:
    if $sc == s: return sc
  raise newException(ValueError, "--for: takes lib, android, apk, release or run, not `" & s & "`")

proc run(cmd: string): (string, int) =
  try:
    let (o, rc) = execCmdEx(cmd, options = {poUsePath, poStdErrToStdOut})
    (o.strip, rc)
  except OSError: ("", 127)

proc firstLine(s: string): string =
  let ls = s.splitLines
  if ls.len > 0: ls[0] else: ""

proc need(sc, scope: Scope, optional = false): Verdict =
  ## MISSING when `scope` (what was asked for) includes `sc` and the check is
  ## required there; WARN when it is only useful.
  if optional or scope < sc: vWarn else: vMissing

proc add(cs: var seq[Check], group, name: string, ok: bool, found: string,
         miss: Verdict, fix: string) =
  cs.add Check(group: group, name: name, verdict: (if ok: vOk else: miss),
               found: found, fix: (if ok: "" else: fix))

# --- everything / lib ------------------------------------------------------

proc nimCheck(cs: var seq[Check]) =
  let nim = findExe("nim")
  let ver = if nim != "": run(quoteShell(nim) & " --version")[0].firstLine else: ""
  cs.add("everything", "Nim (the backend)", nim != "",
         (if nim != "": ver & " at " & nim else: "no `nim` on PATH"), vMissing,
         "install Nim 2.2.4 (https://nim-lang.org/install.html) and put its bin/ on PATH")

proc cCompiler*(): string =
  ## The C compiler a host build uses: TUCK_CC, else clang, else gcc, else cc.
  let want = getEnv("TUCK_CC")
  if want != "": return findExe(want)
  for c in ["clang", "gcc", "cc"]:
    if findExe(c) != "": return findExe(c)
  ""

proc libChecks(cs: var seq[Check], scope: Scope) =
  let cc = cCompiler()
  cs.add("--lib / bindings", "C compiler", cc != "",
         (if cc != "": cc else: "TUCK_CC unset; no clang, gcc or cc on PATH"),
         vMissing, "install clang (apt install clang), or set TUCK_CC")
  let clang = findExe("clang")
  let clangOk = clang != "" and run(quoteShell(clang) & " --version")[1] == 0
  cs.add("h2tuck", "clang (-ast-dump=json)", clangOk,
         (if clangOk: run(quoteShell(clang) & " --version")[0].firstLine & " at " & clang
          else: "no `clang` on PATH"),
         vWarn, "install clang (apt install clang); only `tuck h2tuck` needs it")

proc javaVersion(java: string): int =
  ## The major version `java -version` reports, or 0.
  let o = run(quoteShell(java) & " -version")[0]
  for ln in o.splitLines:
    let q = ln.find('"')
    if q < 0: continue
    var v = ln[q + 1 .. ^1]
    v = v[0 ..< max(v.find('"'), 0)]
    if v.startsWith("1."): v = v[2 .. ^1]
    try: return parseInt(v.split('.')[0]) except ValueError: return 0
  0

proc jdkCheck(cs: var seq[Check], scope: Scope) =
  let home = getEnv("JAVA_HOME")
  let javac = if home != "" and fileExists(home / "bin" / "javac"): home / "bin" / "javac"
              else: findExe("javac")
  let java = if javac != "": javac.parentDir / "java" else: ""
  let v = if java != "" and fileExists(java): javaVersion(java) else: 0
  let found = if javac == "": "no JAVA_HOME, no `javac` on PATH"
              else: "JDK " & $v & " at " & javac.parentDir.parentDir
  cs.add("JDK", "JDK >= 17", javac != "" and v >= 17, found,
         need(scApk, scope),
         "install a JDK 17 or newer (apt install openjdk-21-jdk-headless), or set JAVA_HOME")

# --- android ---------------------------------------------------------------

proc ndkVersion(ndk: string): string =
  ## `Pkg.Revision` from the NDK's source.properties.
  let p = ndk / "source.properties"
  if not fileExists(p): return ""
  for ln in readFile(p).splitLines:
    if ln.startsWith("Pkg.Revision"):
      return ln.split('=')[^1].strip
  ""

proc androidChecks(cs: var seq[Check], scope: Scope) =
  let sdk = androidSdk()
  cs.add("--target:android-*", "Android SDK", sdk != "",
         (if sdk != "": sdk else: "looked in ANDROID_HOME, ANDROID_SDK_ROOT, ~/Android/Sdk"),
         need(scApk, scope),
         "install Android Studio or the command-line tools, and set ANDROID_HOME")
  let ndk = androidNdk()
  let ver = if ndk != "": ndkVersion(ndk) else: ""
  if ndk == "":
    cs.add("--target:android-*", "NDK", false,
           "looked in ANDROID_NDK_HOME, ANDROID_NDK_ROOT, ANDROID_NDK_LATEST_HOME, <sdk>/ndk/",
           need(scAndroid, scope), PinnedNdkPkg & ", or set ANDROID_NDK_HOME")
    return
  if ver == PinnedNdk:
    cs.add("--target:android-*", "NDK", true, ver & " at " & ndk, vOk, "")
  else:
    cs.add Check(group: "--target:android-*", name: "NDK", verdict: vWarn,
                 found: (if ver == "": "unknown version" else: ver) & " at " & ndk,
                 fix: "tested with " & PinnedNdk & ": " & PinnedNdkPkg)
  for abi in [aaArm64, aaX86_64]:
    let clang = ndkClang(ndk, abi)
    cs.add("--target:android-*", "NDK clang, " & $abi, fileExists(clang), clang,
           need(scAndroid, scope), "the NDK at " & ndk & " is incomplete: reinstall it, " & PinnedNdkPkg)
  let sysroot = ndk / "toolchains" / "llvm" / "prebuilt" / ndkHostTag() / "sysroot" /
                "usr" / "lib"
  for abi in [aaArm64, aaX86_64]:
    let dir = sysroot / triple(abi) / $AndroidApi
    var missing: seq[string]
    for lib in ["liblog.so", "libandroid.so"]:
      if not fileExists(dir / lib): missing.add lib
    cs.add("--target:android-*", "NDK system libs, " & $abi, missing.len == 0,
           (if missing.len == 0: dir else: "no " & missing.join(", ") & " in " & dir),
           need(scAndroid, scope), "the NDK at " & ndk & " is incomplete: reinstall it, " & PinnedNdkPkg)

proc otherBackendChecks(cs: var seq[Check], scope: Scope) =
  ## Odin and D for `--lib` and Android (DESIGN.md step 9): optional, as Nim
  ## is the default backend, so never MISSING.
  if scope < scAndroid: return
  let odin = findExe("odin")
  cs.add("--odin / --dlang (optional)", "Odin", odin != "",
         (if odin != "": odin else: "no `odin` on PATH"), vWarn,
         "only for --odin: build Odin (https://odin-lang.org/docs/install/) " &
         "and put it on PATH; its Android target needs nothing else")
  let ldc = androidLdc()
  cs.add("--odin / --dlang (optional)", "LDC", ldc != "",
         (if ldc != "": ldc else: "no `ldc2` on PATH (dmd has no Android target)"), vWarn,
         "only for --dlang on Android: install LDC (https://github.com/ldc-developers/ldc/releases)")
  if ldc == "": return
  for abi in [aaArm64, aaX86_64]:
    let lib = ldcAndroidLib(abi)
    let fix = (getAppDir() / "tools" / "android" / "ldc-runtimes.sh") & " DIR" &
              " (both ABIs into DIR, linked into LDC's tree; LDC 1.43.0). By hand: " &
              (if abi == aaArm64:
                 "unpack LDC's ldc2-<version>-android-aarch64.tar.xz and copy its lib/ to " &
                 ldc.parentDir.parentDir / "lib-android-aarch64"
               else:
                 "CC=" & ndkClang(androidNdk(), abi) & " ldc-build-runtime --ninja " &
                 "--dFlags=-mtriple=x86_64-linux-android" & $AndroidApi &
                 " --targetSystem='Android;Linux;UNIX' BUILD_SHARED_LIBS=OFF, then copy " &
                 "ldc-build-runtime.tmp/lib/*.a to " & ldc.parentDir.parentDir / "lib-android-x86_64")
    cs.add("--odin / --dlang (optional)", "LDC runtime, " & $abi, lib != "",
           (if lib != "": lib else: "none (or set TUCK_LDC_ANDROID_LIB)"), vWarn, fix)

# --- apk -------------------------------------------------------------------

proc newestDir(dir: string): string =
  var found: seq[string]
  if dirExists(dir):
    for kind, p in walkDir(dir):
      if kind in {pcDir, pcLinkToDir}: found.add p
  found.sort()
  if found.len > 0: found[^1] else: ""

proc apkChecks(cs: var seq[Check], scope: Scope) =
  let sdk = androidSdk()
  let plat = sdk / "platforms" / ("android-" & $CompileSdk)
  cs.add("tuck droid (apk)", "SDK platform " & $CompileSdk, sdk != "" and dirExists(plat),
         (if sdk == "": "no SDK" else: plat), need(scApk, scope),
         "sdkmanager \"platforms;android-" & $CompileSdk & "\"")
  let bt = if sdk != "": newestDir(sdk / "build-tools") else: ""
  var btMissing: seq[string]
  for tool in ["aapt2", "zipalign", "apksigner"]:
    if bt == "" or not fileExists(bt / tool): btMissing.add tool
  cs.add("tuck droid (apk)", "build-tools", sdk != "" and btMissing.len == 0,
         (if bt == "": "no " & sdk / "build-tools" / "<version>"
          elif btMissing.len > 0: "no " & btMissing.join(", ") & " in " & bt
          else: bt), need(scApk, scope), "sdkmanager \"build-tools;" & BuildTools & "\"")
  let gradlew = getCurrentDir() / "gradlew"
  let gradle = if fileExists(gradlew): gradlew else: findExe("gradle")
  cs.add("tuck droid (apk)", "Gradle", gradle != "",
         (if gradle != "": gradle else: "no ./gradlew here, no `gradle` on PATH"),
         need(scApk, scope), "install Gradle 8 (https://gradle.org/install/), " &
         "or run from a project with ./gradlew (tuck droid new makes one)")
  let ks = getHomeDir() / ".android" / "debug.keystore"
  cs.add("tuck droid (apk)", "debug keystore", fileExists(ks), ks, vWarn,
         "none needed now: the first debug build creates it")

# --- release ---------------------------------------------------------------

proc keytoolPath*(): string =
  ## The JDK's keytool: JAVA_HOME's, else on PATH, else "".
  let home = getEnv("JAVA_HOME")
  if home != "" and fileExists(home / "bin" / "keytool"): home / "bin" / "keytool"
  else: findExe("keytool")

proc propsOf*(path: string): seq[(string, string)] =
  ## A `key=value` .properties file's entries (no escapes, # comments).
  for line in readFile(path).splitLines:
    let l = line.strip
    if l == "" or l.startsWith("#"): continue
    let eq = l.find('=')
    if eq > 0: result.add (l[0 ..< eq].strip, l[eq + 1 .. ^1].strip)

proc signingKey*(root: string): string =
  ## Where a release build's upload key is, or "": TUCK_KEYSTORE_FILE, else
  ## `storeFile` in `root`/keystore.properties (relative to `root`), when
  ## that file exists (docs/android/DESIGN.md §9a, D11).
  let env = getEnv("TUCK_KEYSTORE_FILE")
  if env != "": return (if fileExists(env): env else: "")
  let props = root / "keystore.properties"
  if not fileExists(props): return ""
  for (k, v) in propsOf(props):
    if k == "storeFile":
      let f = if v.isAbsolute: v else: root / v
      return (if fileExists(f): f else: "")
  ""

proc releaseChecks(cs: var seq[Check], scope: Scope) =
  ## Needed by a release build (`--for:release`); shown, as optional, under
  ## `--for:run`, whose debug build needs neither.
  let miss = if scope == scRelease: vMissing else: vWarn
  let kt = keytoolPath()
  cs.add("tuck droid --release", "keytool (the JDK's)", kt != "",
         (if kt != "": kt else: "no JAVA_HOME/bin/keytool, no `keytool` on PATH"), miss,
         "install a JDK 17 or newer, or set JAVA_HOME")
  let key = signingKey(getCurrentDir())
  cs.add("tuck droid --release", "upload key", key != "",
         (if key != "": key
          else: "no keystore.properties here (run doctor from the project), no TUCK_KEYSTORE_FILE"),
         miss, "tuck droid keystore (in the project), or set TUCK_KEYSTORE_FILE and its passwords")

# --- run -------------------------------------------------------------------

proc adbPath*(): string =
  ## `<sdk>/platform-tools/adb`, else `adb` on PATH, else "".
  let sdk = androidSdk()
  if sdk != "" and fileExists(sdk / "platform-tools" / "adb"): sdk / "platform-tools" / "adb"
  else: findExe("adb")

proc deviceCheck(adb: string): Check =
  ## `adb devices`: OK with one in state `device`; WARN otherwise, naming an
  ## `unauthorized` one (the prompt on the phone is the fix).
  var devices, unauthorized: seq[string]
  for ln in run(quoteShell(adb) & " devices")[0].splitLines:
    let f = ln.splitWhitespace
    if f.len != 2: continue
    if f[1] == "device": devices.add f[0]
    elif f[1] == "unauthorized": unauthorized.add f[0]
  result = Check(group: "--run", name: "a device", verdict: vWarn)
  if devices.len > 0:
    result.verdict = vOk
    result.found = devices.join(", ")
  elif unauthorized.len > 0:
    result.found = "unauthorized: " & unauthorized.join(", ")
    result.fix = "accept the USB-debugging prompt on " & unauthorized.join(", ")
  else:
    result.found = "`adb devices` lists none"
    result.fix = "plug in a phone with USB debugging on, or start an emulator"

proc emulatorCheck(): Check =
  ## The SDK's emulator and its AVDs; optional, so WARN at worst.
  let sdk = androidSdk()
  let emu = if sdk != "": sdk / "emulator" / "emulator" else: ""
  var avds: seq[string]
  if emu != "" and fileExists(emu):
    for ln in run(quoteShell(emu) & " -list-avds")[0].splitLines:
      if ln.strip != "" and not ln.startsWith("INFO"): avds.add ln.strip
  result = Check(group: "--run", name: "emulator (optional)",
                 verdict: (if avds.len > 0: vOk else: vWarn))
  result.found = if emu == "" or not fileExists(emu): "no <sdk>/emulator/emulator"
                 elif avds.len == 0: "no AVD (`emulator -list-avds` is empty)"
                 else: avds.join(", ")
  if avds.len == 0:
    result.fix = "sdkmanager \"emulator\" \"system-images;android-" & $CompileSdk &
                 ";google_apis;x86_64\", then avdmanager create avd"

proc runChecks(cs: var seq[Check], scope: Scope) =
  let adb = adbPath()
  cs.add("--run", "adb", adb != "", (if adb != "": adb else: "no <sdk>/platform-tools/adb, no `adb` on PATH"),
         need(scRun, scope), "sdkmanager \"platform-tools\"")
  if adb != "": cs.add deviceCheck(adb)
  cs.add emulatorCheck()

proc doctorChecks*(scope: Scope): seq[Check] =
  ## Every check `scope` shows, in the order printed.
  result.nimCheck()
  result.libChecks(scope)
  result.jdkCheck(scope)
  if scope >= scAndroid:
    result.androidChecks(scope)
    result.otherBackendChecks(scope)
  if scope >= scApk: result.apkChecks(scope)
  if scope >= scRelease: result.releaseChecks(scope)
  if scope >= scRun: result.runChecks(scope)

proc healthy*(cs: seq[Check]): bool =
  for c in cs:
    if c.verdict == vMissing: return false
  true

proc doctorText*(cs: seq[Check], scope: Scope): string =
  result = "tuck droid doctor (for: " & $scope & ")\n"
  var group = ""
  for c in cs:
    if c.group != group:
      group = c.group
      result.add "\n" & group & "\n"
    result.add "  " & alignLeft($c.verdict, 8) & " " & alignLeft(c.name, 32) & " " &
               c.found & "\n"
    if c.fix != "": result.add "  " & repeat(' ', 8) & " " & repeat(' ', 32) &
                               " fix: " & c.fix & "\n"
  var missing = 0
  for c in cs:
    if c.verdict == vMissing: inc missing
  result.add "\n" & (if missing == 0: "ready for " & $scope
                     else: $missing & " missing for " & $scope) & "\n"

proc doctorJson*(cs: seq[Check], scope: Scope): string =
  var arr = newJArray()
  for c in cs:
    arr.add %*{"group": c.group, "name": c.name, "verdict": $c.verdict,
               "found": c.found, "fix": c.fix}
  pretty(%*{"scope": $scope, "ready": healthy(cs), "checks": arr})
