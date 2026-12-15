## `tuck droid new DIR` and `tuck droid app.tuck --prepare` (docs/android/
## DESIGN.md step 8, compiler/droid_app.nim): the Gradle envelope, and the
## build that fills it before Gradle runs.
##
##   - `new` renders the envelope: the package path, the module, the starter
##     that checks; it refuses a non-empty folder and a bad module name;
##   - `--prepare` (needs the NDK) puts lib<m>.so and lib<m>_jni.so in
##     jniLibs/<abi>/ and the Kotlin in java/tuck/<m>/; with kotlinc, the
##     envelope's Activity and those bindings compile together against
##     stubs of the four Android classes they use.
##
##   - release builds (step 11, DESIGN.md §9a): the envelope targets API 36,
##     shrinks with R8, signs from keystore.properties (gitignored);
##     `--release` with no upload key stops before building anything;
##     `tuck droid keystore` (needs keytool) makes a 4096-bit RSA key whose
##     random password only keystore.properties holds, both mode 600, and
##     never replaces one.
##
## The APK and bundle themselves (Gradle, the Android SDK) and `--run` (adb,
## a device) are by hand (DESIGN.md §10): `tuck droid doctor --for:run` and
## `--for:release` say what they need.

import std/os
import ../harness
import ../../compiler/android_target

const NewScript = """
$TUCK droid new Proj --package:org.demo.proj >new.log 2>&1 || { cat new.log; exit 80; }
for f in settings.gradle.kts build.gradle.kts gradle.properties .gitignore proj.tuck \
         app/build.gradle.kts app/src/main/AndroidManifest.xml \
         app/src/main/res/values/strings.xml \
         app/src/main/java/org/demo/proj/MainActivity.kt; do
  [ -f "Proj/$f" ] || { echo "missing $f"; exit 81; }
done
grep -q 'applicationId = "org.demo.proj"' Proj/app/build.gradle.kts || exit 82
grep -q '^package org.demo.proj$' Proj/app/src/main/java/org/demo/proj/MainActivity.kt || exit 83
grep -q 'import tuck.proj.Tuck' Proj/app/src/main/java/org/demo/proj/MainActivity.kt || exit 84
grep -q '"droid", "proj.tuck", "--prepare"' Proj/app/build.gradle.kts || exit 85
grep -q '{{' -r Proj && { grep -rn '{{' Proj; exit 86; }
$TUCK ch Proj/proj.tuck --root:$ROOT >ch.log 2>&1 || { cat ch.log; exit 87; }
$TUCK droid new Proj >again.log 2>&1 && exit 88
grep -q 'not empty' again.log || { cat again.log; exit 88; }
$TUCK droid new 9lives --module:Bad-Name >bad.log 2>&1 && exit 89
grep -q 'not a module name' bad.log || { cat bad.log; exit 89; }
exit 0
"""

const ReleaseScript = """
$TUCK droid new Rel >new.log 2>&1 || { cat new.log; exit 60; }
cd Rel
G=app/build.gradle.kts
for want in 'targetSdk = 36' 'isMinifyEnabled = true' 'rootProject.file("keystore.properties")' \
            'signingConfig = signingConfigs.getByName("release")' 'debugSymbolLevel = "SYMBOL_TABLE"'; do
  grep -qF "$want" $G || { echo "no: $want"; exit 61; }
done
grep -q 'Password' $G && grep -n 'Password *= *"' $G && exit 61
grep -q '^-keep class tuck\.\*\* { \*; }$' app/proguard-rules.pro || exit 62
for p in keystore.properties '*.jks'; do grep -qxF "$p" .gitignore || exit 63; done
grep -q '^tuck.versionCode=1$' gradle.properties || exit 64
$TUCK droid rel.tuck --release --root:$ROOT >nokey.log 2>&1 && exit 65
grep -q 'run `tuck droid keystore`' nokey.log || { cat nokey.log; exit 65; }
[ -d app/src/main/jniLibs ] && exit 65
$TUCK droid rel.tuck --release --version-code:x >badv.log 2>&1 && exit 66
command -v keytool >/dev/null || exit 77
$TUCK droid keystore --dname:CN=Test >ks.log 2>&1 || { cat ks.log; exit 67; }
[ "$(stat -c %a keystore.properties)" = 600 ] && [ "$(stat -c %a upload-keystore.jks)" = 600 ] || exit 68
P=$(sed -n 's/^storePassword=//p' keystore.properties)
[ ${#P} -ge 32 ] || exit 68
grep -q -- "$P" ks.log && exit 68
keytool -list -v -keystore upload-keystore.jks -storepass "$P" -alias upload >list.log 2>&1 || { cat list.log; exit 69; }
grep -q 'CN=Test' list.log && grep -q '4096-bit RSA' list.log || { cat list.log; exit 69; }
$TUCK droid keystore >again.log 2>&1 && exit 70
grep -q 'never replaces' again.log || { cat again.log; exit 70; }
$TUCK droid doctor --for:release >doc.log 2>&1
grep -q 'OK  *upload key' doc.log || { cat doc.log; exit 71; }
exit 0
"""

const AndroidStubs = """
package android.os
class Bundle
"""

const ViewStubs = """
package android.app
open class Activity {
    open fun onCreate(savedInstanceState: android.os.Bundle?) {}
    fun setContentView(v: android.widget.TextView) {}
}
"""

const WidgetStubs = """
package android.widget
class TextView(c: android.app.Activity) {
    var textSize: Float = 0f
    var text: CharSequence = ""
    fun setPadding(l: Int, t: Int, r: Int, b: Int) {}
}
"""

const DalvikStubs = """
package dalvik.annotation.optimization
annotation class CriticalNative
annotation class FastNative
"""

const PrepareScript = """
$TUCK droid new App >new.log 2>&1 || { cat new.log; exit 90; }
cd App
$TUCK droid app.tuck --prepare --abi:x86_64 --root:$ROOT >prep.log 2>&1 || { cat prep.log; exit 91; }
L=app/src/main/jniLibs/x86_64
[ -f $L/libapp.so ] && [ -f $L/libapp_jni.so ] || { ls -R app/src/main; exit 92; }
[ -d app/src/main/jniLibs/arm64-v8a ] && exit 93
$R -d $L/libapp_jni.so | grep -q 'NEEDED.*libapp.so' || exit 94
$R --dyn-syms $L/libapp.so | grep -q ' tuck_app_greet$' || exit 95
[ -f app/src/main/java/tuck/app/app.kt ] || exit 96
command -v kotlinc >/dev/null || exit 77
KL=$(dirname "$(readlink -f "$(command -v kotlinc)")")/../lib
CP="$KL/kotlin-stdlib.jar:$KL/kotlinx-coroutines-core-jvm.jar"
kotlinc -cp "$CP" app/src/main/java/tuck/app/app.kt \
  app/src/main/java/com/example/app/MainActivity.kt ../stubs/*.kt \
  -d ../classes >kt.log 2>&1 || { cat kt.log; exit 97; }
exit 0
"""

proc report(t: var T, idx: int, name, codes: string, absent = "kotlinc") =
  if t.skippedCmd(idx): t.skip name; return
  let (rc, text) = t.resultOf(idx)
  if rc == 0: t.ok name
  elif rc == 77: t.skip name & " (no " & absent & ")"
  else: t.no name, "exit " & $rc & " (" & codes & ")\n" & text

proc run*(t: var T) =
  t.src "fn main():\n  pass\n"
  let tuck = quoteShell(t.root / "tuck")
  let root = quoteShell(t.root)
  let head = "cd " & quoteShell(t.curDir) & "; TUCK=" & tuck & "; ROOT=" & root & "\n"
  let newName = "tuck droid new: the envelope, rendered and checked"
  let i1 = t.needCmd(@["bash", "-c", head & NewScript], vCheck)
  if t.phase != pCollect:
    t.report(i1, newName, "80 new, 81 a file, 82 applicationId, 83 package, " &
             "84 the bindings' import, 85 preBuild calls tuck, 86 an unrendered tag, " &
             "87 the starter checks, 88 a non-empty folder, 89 a bad module name")

  t.src "fn main():\n  pass\n"
  let relName = "tuck droid --release: signing, R8, API 36; keystore makes the upload key"
  let iRel = t.needCmd(@["bash", "-c", "cd " & quoteShell(t.curDir) & "; TUCK=" & tuck &
                       "; ROOT=" & root & "\n" & ReleaseScript], vCheck)
  if t.phase != pCollect:
    t.report(iRel, relName, "60 new, 61 build.gradle.kts, 62 proguard-rules.pro, " &
             "63 .gitignore, 64 gradle.properties, 65 --release without a key, " &
             "66 a bad --version-code, 67 keystore, 68 modes or the password, " &
             "69 the key itself, 70 a second keystore, 71 doctor --for:release", "keytool")

  t.src "fn main():\n  pass\n"
  let name = "tuck droid --prepare: jniLibs and Kotlin, compiled with the Activity"
  let ndk = androidNdk()
  if ndk == "":
    if t.phase != pCollect: t.skip name & " (no Android NDK)"
    t.finish()
    return
  let dir = t.curDir
  createDir(dir / "stubs")
  writeFile(dir / "stubs" / "Bundle.kt", AndroidStubs)
  writeFile(dir / "stubs" / "Activity.kt", ViewStubs)
  writeFile(dir / "stubs" / "TextView.kt", WidgetStubs)
  writeFile(dir / "stubs" / "Dalvik.kt", DalvikStubs)
  let script = "cd " & quoteShell(dir) & "; TUCK=" & tuck & "; ROOT=" & root &
    "; R=" & quoteShell(ndkBin(ndk) / "llvm-readelf") & "\n" & PrepareScript
  let i2 = t.needCmd(@["bash", "-c", script], vBuild)
  if t.phase != pCollect:
    t.report(i2, name, "90 new, 91 prepare, 92 the libraries, 93 an ABI not asked for, " &
             "94 glue links the library, 95 an export, 96 the Kotlin, 97 kotlinc")
  t.finish()
