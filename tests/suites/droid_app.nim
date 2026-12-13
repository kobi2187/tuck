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
## The APK itself (Gradle, the Android SDK) and `--run` (adb, a device) are
## by hand (DESIGN.md §10): `tuck droid doctor --for:run` says what they need.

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

proc report(t: var T, idx: int, name, codes: string) =
  if t.skippedCmd(idx): t.skip name; return
  let (rc, text) = t.resultOf(idx)
  if rc == 0: t.ok name
  elif rc == 77: t.skip name & " (no kotlinc)"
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
