# compiler/droid_app.nim — `tuck droid new DIR` and `tuck droid app.tuck`
# (docs/android/DESIGN.md §9, step 8): the Gradle envelope an app lives in,
# and the build that fills it.
#
# `new` renders platforms/android/envelope/ (Mustache, the engine `tuck gen`
# uses) into DIR: an Activity, the manifest, the Gradle files and a starter
# `<module>.tuck`. Every file in it is the user's to edit afterwards; tuck
# never writes there again.
#
# `tuck droid app.tuck` then, from the project root (the folder holding
# app.tuck and settings.gradle.kts):
#   1. per ABI, `tuck b app.tuck --lib --target:android-<abi>`, and the
#      library copied to app/src/main/jniLibs/<abi>/;
#   2. `tuck gen --with:c-header,kotlin-jni` into app/build/tuck/gen/; the
#      Kotlin moved into app/src/main/java/tuck/<module>/, the JNI glue built
#      by the NDK's clang, per ABI, as jniLibs/<abi>/lib<module>_jni.so;
#   3. Gradle `assembleDebug -PtuckPrepared` (the project's preBuild task
#      would otherwise run step 1–2 again);
#   4. with --run: adb install, `am start`, and logcat for that process.
# `--release` (step 11, DESIGN.md §9a) builds the libraries with --release
# and runs `bundleRelease assembleRelease` instead: a signed .aab and .apk.
# It stops first when there is no upload key, which `tuck droid keystore`
# (`makeKeystore`) makes.
# `--prepare` stops after step 2: it is what the envelope's Gradle preBuild
# task calls, so Android Studio's Run button builds the Tuck side too.
# Each step's tools are checked by `tuck droid doctor`'s own checks first,
# so a missing one is named with its fix rather than failing mid-build.
import std/[os, osproc, strutils, json, sysrand]
import mustache, android_target, droid_doctor

type DroidError* = object of CatchableError

proc fail(msg: string) {.noreturn.} =
  raise newException(DroidError, msg)

# --- new -------------------------------------------------------------------

proc validModule*(s: string): bool =
  ## A module name the whole chain accepts: a Tuck identifier, a C symbol
  ## part, a Kotlin package segment and a library file name.
  if s.len == 0 or s[0] notin {'a'..'z', '_'}: return false
  for c in s:
    if c notin {'a'..'z', '0'..'9', '_'}: return false
  true

proc validPackage*(s: string): bool =
  ## An application id: two or more dot-separated Java identifiers.
  let parts = s.split('.')
  if parts.len < 2: return false
  for p in parts:
    if p.len == 0 or p[0] notin {'a'..'z', 'A'..'Z', '_'}: return false
    for c in p:
      if c notin {'a'..'z', 'A'..'Z', '0'..'9', '_'}: return false
  true

proc moduleFromDir*(dir: string): string =
  ## The default module name: DIR's name, lowercased, with every character
  ## a module name may not hold turned into `_`.
  for c in dir.absolutePath.lastPathPart.toLowerAscii:
    result.add(if c in {'a'..'z', '0'..'9'}: c else: '_')
  if result.len == 0 or result[0] in {'0'..'9'}: result = "app_" & result

proc envelopeData*(app, module, pkg, tuckExe: string, backend = ""): JsonNode =
  %*{"app": app, "module": module, "package": pkg, "backend": backend,
     "packagePath": pkg.replace('.', '/'), "source": module & ".tuck",
     "tuckExe": tuckExe, "compileSdk": CompileSdk, "minSdk": AndroidApi}

proc renderedPath(rel: string, data: JsonNode): string =
  ## `gitignore.mustache` is `.gitignore` (a dotfile would hide the
  ## template); every other name is itself, rendered, minus `.mustache`.
  var stem = rel
  if stem.endsWith(".mustache"): stem.setLen(stem.len - ".mustache".len)
  if stem == "gitignore": stem = ".gitignore"
  renderMustache(stem, data, esc = noEscape)

proc droidNew*(envelope, dir: string, data: JsonNode): seq[string] =
  ## Render `envelope` into `dir`, which must not exist or be empty; the
  ## paths written.
  if dirExists(dir):
    for _ in walkDir(dir): fail(dir & " is not empty: tuck droid new makes a new project")
  elif fileExists(dir): fail(dir & " is a file")
  if not dirExists(envelope): fail("no envelope at " & envelope)
  for f in walkDirRec(envelope, relative = true):
    let target = dir / renderedPath(f, data)
    createDir(target.parentDir)
    let text = readFile(envelope / f)
    writeFile(target, if f.endsWith(".mustache"): renderMustache(text, data, esc = noEscape)
                      else: text)
    result.add target

# --- build -----------------------------------------------------------------

type DroidBuild* = object
  root*, source*, module*: string
  tuckExe*: string
  abis*: seq[AndroidAbi]
  extra*: seq[string]   ## passed on to `tuck b` / `tuck gen` (e.g. --root:)
  backend*: string      ## "" (Nim), "--odin" or "--dlang": the libraries' backend
  release*: bool        ## --release: optimised libraries; Gradle's release outputs
  versionCode*, versionName*: string   ## gradle.properties' tuck.version*, overridden; or ""

proc genDir(b: DroidBuild): string = b.root / "app" / "build" / "tuck" / "gen"
proc libDir(b: DroidBuild, abi: AndroidAbi): string =
  b.root / "app" / "src" / "main" / "jniLibs" / abiDir(abi)
proc ktDir(b: DroidBuild): string =
  b.root / "app" / "src" / "main" / "java" / "tuck" / b.module

proc step(what, cmd: string) =
  ## Run `cmd`, its output passed through; a failure names the step.
  stderr.writeLine("tuck droid: " & what)
  if execCmd(cmd) != 0: fail(what & " failed:\n  " & cmd)

proc tuckCmd(b: DroidBuild, verb: string, args: seq[string]): string =
  var parts = @[quoteShell(b.tuckExe), verb, quoteShell(b.source)]
  for a in args & b.extra: parts.add quoteShell(a)
  parts.join(" ")

proc buildLib(b: DroidBuild, abi: AndroidAbi) =
  let dest = b.root / "app" / "build" / "tuck" / abiDir(abi)
  step("lib" & b.module & ".so for " & abiDir(abi),
       b.tuckCmd("b", @["--lib", "--target:" & $abi, "-o:" & dest] &
                 (if b.backend != "": @[b.backend] else: @[]) &
                 (if b.release: @["--release"] else: @[])))
  createDir(b.libDir(abi))
  copyFile(dest / "lib" & b.module & ".so", b.libDir(abi) / "lib" & b.module & ".so")

proc buildGlue(b: DroidBuild, ndk: string, abi: AndroidAbi) =
  let lib = b.libDir(abi)
  step("lib" & b.module & "_jni.so for " & abiDir(abi),
       quoteShell(ndkClang(ndk, abi)) & " -std=c11 -O2 -shared -fPIC -I" &
       quoteShell(b.genDir) & " -o " & quoteShell(lib / "lib" & b.module & "_jni.so") &
       " " & quoteShell(b.genDir / b.module & "_jni.c") & " -L" & quoteShell(lib) &
       " -l" & b.module & " " & AndroidPageSize)

proc checkFor(scope: Scope) =
  let checks = doctorChecks(scope)
  if not healthy(checks):
    fail("this needs what `tuck droid doctor --for:" & $scope & "` reports missing:\n" &
         doctorText(checks, scope))

proc prepare*(b: DroidBuild) =
  ## Steps 1–2: the libraries per ABI, the Kotlin bindings and the JNI glue.
  checkFor(scAndroid)
  let ndk = androidNdk()
  for abi in b.abis: b.buildLib(abi)
  step("Kotlin bindings and JNI glue",
       b.tuckCmd("gen", @["--with:c-header,kotlin-jni", "-o:" & b.genDir]))
  createDir(b.ktDir)
  moveFile(b.genDir / b.module & ".kt", b.ktDir / b.module & ".kt")
  for abi in b.abis: b.buildGlue(ndk, abi)

proc gradleExe(root: string): string =
  if fileExists(root / "gradlew"): root / "gradlew" else: findExe("gradle")

proc writeLocalProperties(root: string) =
  ## Gradle's Android plugin reads the SDK from local.properties (or
  ## ANDROID_HOME); written once, never over the user's.
  let p = root / "local.properties"
  let sdk = androidSdk()
  if not fileExists(p) and sdk != "":
    writeFile(p, "sdk.dir=" & sdk & "\n")

proc assemble*(b: DroidBuild): string =
  ## Step 3; the debug APK's path.
  checkFor(scApk)
  writeLocalProperties(b.root)
  step("Gradle assembleDebug", "cd " & quoteShell(b.root) & " && " &
       quoteShell(gradleExe(b.root)) & " assembleDebug -PtuckPrepared --console=plain")
  result = b.root / "app" / "build" / "outputs" / "apk" / "debug" / "app-debug.apk"
  if not fileExists(result): fail("Gradle succeeded but wrote no " & result)

proc requireUploadKey*(root: string) =
  ## A release build stops here, before any compiling, when it has no key to
  ## sign with (docs/android/DESIGN.md §9a): Gradle would otherwise build an
  ## unsigned bundle Play refuses.
  if signingKey(root) == "":
    fail("a release build is signed with an upload key, and there is none: run " &
         "`tuck droid keystore` in " & root & " (or set TUCK_KEYSTORE_FILE, " &
         "TUCK_KEYSTORE_PASSWORD, TUCK_KEY_ALIAS and TUCK_KEY_PASSWORD)")

proc assembleRelease*(b: DroidBuild): (string, string) =
  ## Step 3 of a release build: the signed bundle Play takes and the signed
  ## release APK (D12), in that order.
  checkFor(scRelease)
  writeLocalProperties(b.root)
  var props = ""
  if b.versionCode != "": props.add " -Ptuck.versionCode=" & quoteShell(b.versionCode)
  if b.versionName != "": props.add " -Ptuck.versionName=" & quoteShell(b.versionName)
  step("Gradle bundleRelease assembleRelease", "cd " & quoteShell(b.root) & " && " &
       quoteShell(gradleExe(b.root)) & " bundleRelease assembleRelease -PtuckPrepared" &
       props & " --console=plain")
  let outs = b.root / "app" / "build" / "outputs"
  result = (outs / "bundle" / "release" / "app-release.aab",
            outs / "apk" / "release" / "app-release.apk")
  for f in [result[0], result[1]]:
    if not fileExists(f): fail("Gradle succeeded but wrote no " & f)

const KeystoreFile* = "upload-keystore.jks"

proc randomPassword(): string =
  ## 32 characters from a 62-letter alphabet (~190 bits), from the OS's
  ## random source.
  const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
  for b in urandom(32): result.add alphabet[int(b) mod alphabet.len]

proc makeKeystore*(root, dname: string): seq[string] =
  ## `tuck droid keystore` (D11): an upload key in `root`/upload-keystore.jks
  ## and its passwords in `root`/keystore.properties, both mode 600 and both
  ## in the envelope's .gitignore. Never overwrites either. The password
  ## reaches keytool through its environment, never its command line.
  let props = root / "keystore.properties"
  let ks = root / KeystoreFile
  for f in [props, ks]:
    if fileExists(f): fail(f & " exists already: tuck never replaces an upload key")
  let keytool = keytoolPath()
  if keytool == "": fail("no keytool: install a JDK 17 or newer, or set JAVA_HOME")
  let pass = randomPassword()
  putEnv("TUCK_NEW_KEY_PASSWORD", pass)
  let rc = execCmd(quoteShell(keytool) & " -genkeypair -keystore " & quoteShell(ks) &
                   " -storetype PKCS12 -alias upload -keyalg RSA -keysize 4096" &
                   " -validity 10000 -dname " & quoteShell(dname) &
                   " -storepass:env TUCK_NEW_KEY_PASSWORD -keypass:env TUCK_NEW_KEY_PASSWORD")
  delEnv("TUCK_NEW_KEY_PASSWORD")
  if rc != 0 or not fileExists(ks): fail("keytool failed to make " & ks)
  writeFile(props, "# The upload key for Google Play (tuck droid keystore). Back up this\n" &
            "# file and " & KeystoreFile & " together, somewhere safe and private:\n" &
            "# losing them means asking Play to reset the upload key.\n" &
            "storeFile=" & KeystoreFile & "\nstorePassword=" & pass &
            "\nkeyAlias=upload\nkeyPassword=" & pass & "\n")
  for f in [ks, props]: setFilePermissions(f, {fpUserRead, fpUserWrite})
  @[ks, props]

proc applicationId*(root: string): string =
  ## `applicationId = "..."` from app/build.gradle.kts.
  let f = root / "app" / "build.gradle.kts"
  if fileExists(f):
    for line in readFile(f).splitLines:
      let s = line.strip
      if s.startsWith("applicationId"):
        let q = s.find('"')
        if q >= 0 and s.rfind('"') > q: return s[q + 1 ..< s.rfind('"')]
  fail("no applicationId in " & f)

proc runApk*(b: DroidBuild, apk: string) =
  ## Step 4: install, start the launcher Activity, follow its logcat.
  checkFor(scRun)
  let adb = quoteShell(adbPath())
  let id = applicationId(b.root)
  step("install", adb & " install -r " & quoteShell(apk))
  step("start " & id, adb & " shell am start -W -n " & quoteShell(id & "/.MainActivity"))
  var pid = ""
  for _ in 1 .. 20:
    pid = execProcess(adbPath(), args = ["shell", "pidof", id],
                      options = {poUsePath}).strip
    if pid != "": break
    sleep(250)
  if pid == "": fail(id & " started but no process is running: see `adb logcat`")
  stderr.writeLine("tuck droid: logcat for " & id & " (pid " & pid & "); Ctrl-C to stop")
  discard execCmd(adb & " logcat --pid=" & pid)

proc droidRoot*(source: string): string =
  ## The folder holding `source`, when it is a `tuck droid new` project.
  result = source.absolutePath.parentDir
  if not fileExists(result / "settings.gradle.kts") or not dirExists(result / "app"):
    fail(source & " is not at the root of an Android project (no settings.gradle.kts " &
         "and app/ beside it): `tuck droid new DIR` makes one")
