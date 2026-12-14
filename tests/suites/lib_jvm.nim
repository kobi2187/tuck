## Kotlin calls Tuck on a desktop JVM (docs/android/DESIGN.md step 5,
## templates/kotlin-jni). The Android path differs only in what this cannot
## run without a device: the `@CriticalNative` / `@FastNative` annotations
## (`--flag:host` leaves them out) and the NDK's compiler.
##
## The script builds the library (`tuck b --lib`), generates the C header,
## the Kotlin bindings and their JNI glue (`tuck gen --with:c-header,
## kotlin-jni`), builds the glue as lib<module>_jni.so with every warning an
## error, compiles a Kotlin program against the bindings and runs it. It
## checks every boundary kind, a UTF-8 string both ways, a `!T` that throws
## TuckException with the error's Tuck name, unsigned conversions at their
## top values, a `[may_block]` export called as a `suspend fun`, and calls
## from eight JVM threads at once; then Tuck calls the program's own TuckHost
## (strings, an unsigned value, a bool, bytes back and forth). Then the
## Android variant of the same bindings is compiled against stand-ins for
## the two annotations, so a template change that breaks it fails here.
##
## Needs a JDK (`javac`, for jni.h) and `kotlinc`; SKIPs without them.

import std/[os, strutils]
import ../harness

const Library = """
public:
  onTap
  greet
  parse
  total
  scale
  isEven
  touch
  slowSquare
  greetUser
  mix
  echoBytes

extern:
  fn userName({id: int}) -> str [io]
  fn hostMix({x: u32, flag: bool}) -> u32 [io]
  fn hostBytes({b: Seq[u8]}) -> Seq[u8] [io]

type ParseError:
  | Empty

fn onTap({x: int, y: int}) -> int:
  return x + y

fn greet({name: str}) -> str:
  return "hello " + name

fn parse({s: str}) -> !int [io, error: ParseError]:
  if s == "":
    err Empty
  return 42

fn total({b: Seq[u8]}) -> u32:
  var sum: u32 = 0
  for x in b:
    sum = sum + x ^u32
  return sum

fn scale({v: f64, k: i32}) -> f64:
  return v * k ^f64

fn isEven({n: int}) -> bool:
  return n % 2 == 0

fn touch():
  return

fn slowSquare({val: u16}) -> u32 [may_block]:
  return val ^u32 * val ^u32

fn greetUser({id: int}) -> str [io]:
  return "hi " + ({id: id} userName)

fn mix({x: u32}) -> u32 [io]:
  return ({x: x, flag: true} hostMix) + 1

fn echoBytes({b: Seq[u8]}) -> Seq[u8] [io]:
  return {b: b} hostBytes
"""

const MainKt = """
import tuck.t.Tuck
import tuck.t.TuckException
import tuck.t.TuckHost
import kotlin.system.exitProcess
import kotlinx.coroutines.runBlocking

class App : TuckHost {
    override fun userName(id: Long): String = if (id == 7L) "שרה" else "?"
    override fun hostMix(x: UInt, flag: Boolean): UInt = if (flag) x - 1u else 0u
    override fun hostBytes(b: ByteArray): ByteArray = b.reversedArray()
}

fun check(n: Int, ok: Boolean) { if (!ok) { println("check $n failed"); exitProcess(n) } }

fun main() {
    check(1, Tuck.onTap(2, 3) == 5L)
    check(2, Tuck.greet("bob") == "hello bob")
    check(3, Tuck.greet("שלום ✓") == "hello שלום ✓")
    check(4, Tuck.parse("7") == 42L)
    try {
        Tuck.parse("")
        check(5, false)
    } catch (e: TuckException) {
        check(6, e.name == "ParseError.Empty" && e.message == "ParseError.Empty")
    }
    check(7, Tuck.total(byteArrayOf(1, 2, 250.toByte())) == 253u)
    check(8, Tuck.scale(1.5, 4) == 6.0)
    check(9, Tuck.isEven(4) && !Tuck.isEven(5))
    Tuck.touch()
    check(10, runBlocking { Tuck.slowSquare(65535u) } == 4294836225u)
    // Android calls in from any thread (Dispatchers.IO for a suspend fun):
    // threads the Tuck runtime did not start, allocating at once.
    var bad = false
    val ts = (1..8).map { k -> Thread { repeat(500) { i ->
        if (Tuck.greet("w$k-$i") != "hello w$k-$i") bad = true } } }
    ts.forEach { it.start() }
    ts.forEach { it.join() }
    check(11, !bad)
    // Tuck calls Kotlin: the app's TuckHost, through the library's table.
    Tuck.install(App())
    check(12, Tuck.greetUser(7) == "hi שרה")
    check(13, Tuck.mix(4294967295u) == 4294967295u)
    check(14, Tuck.echoBytes(byteArrayOf(1, 2, 3)).contentEquals(byteArrayOf(3, 2, 1)))
    println("ok")
}
"""

const AndroidStubs = """
package dalvik.annotation.optimization
annotation class CriticalNative
annotation class FastNative
"""

const Script = """
command -v kotlinc >/dev/null && command -v javac >/dev/null || exit 77
JH=${JAVA_HOME:-$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")")}
KL=$(dirname "$(readlink -f "$(command -v kotlinc)")")/../lib
CP="$KL/kotlin-stdlib.jar:$KL/kotlinx-coroutines-core-jvm.jar"
$TUCK b t.tuck --lib -o:out --root:$ROOT >build.log 2>&1 || { cat build.log; exit 90; }
$TUCK gen t.tuck --with:c-header,kotlin-jni --flag:host -o:out --root:$ROOT >gen.log 2>&1 || { cat gen.log; exit 91; }
cc -std=c11 -Wall -Wextra -Werror -shared -fPIC -I"$JH/include" -I"$JH/include/linux" -Iout \
  -o out/libt_jni.so out/t_jni.c -Lout -lt -Wl,-rpath,'$ORIGIN' || exit 92
kotlinc -cp "$CP" out/t.kt Main.kt -d classes >kt.log 2>&1 || { cat kt.log; exit 93; }
java -Djava.library.path=out -cp "classes:$CP" MainKt 2>&1 | grep -v '^Picked up' > run.log
grep -qx ok run.log || { cat run.log; exit 94; }
$TUCK gen t.tuck --with:kotlin-jni -o:android --root:$ROOT >/dev/null 2>&1 || exit 95
kotlinc -cp "$CP" android/t.kt Stubs.kt -d android-classes >akt.log 2>&1 || { cat akt.log; exit 96; }
"""

proc run*(t: var T) =
  t.src Library
  let dir = t.curDir
  writeFile(dir / "Main.kt", MainKt)
  writeFile(dir / "Stubs.kt", AndroidStubs)
  for b in libBackends():
    let name = "kotlin-jni: Kotlin on a JVM calls every boundary kind of lib<module>.so [" &
               b.label & "]"
    if b.missing != "":
      if t.phase != pCollect: t.skipBackend(b, name)
      continue
    # Each backend in its own folder: the library, the glue and the classes.
    let sub = dir / ("jvm" & b.flag.replace("-", "_"))
    createDir(sub)
    for f in ["t.tuck", "Main.kt", "Stubs.kt"]: copyFile(dir / f, sub / f)
    let script = "set -e; cd " & quoteShell(sub) & "; TUCK=" & quoteShell(t.root / "tuck") &
      "; ROOT=" & quoteShell(t.root) &
      (if b.pathDir != "": "; PATH=" & quoteShell(b.pathDir) & ":$PATH" else: "") & "\n" &
      Script.replace("set -e; ", "").replace("$TUCK b t.tuck --lib", "$TUCK b t.tuck --lib " & b.flag)
    let idx = t.needCmd(@["bash", "-c", script], vRun)
    if t.phase != pCollect:
      let (rc, text) = t.resultOf(idx)
      if t.skippedCmd(idx): t.skip name
      elif rc == 77: t.skip name & " (no JDK or kotlinc)"
      elif rc == 0: t.ok name
      else: t.no name, "exit " & $rc & " (90 lib build, 91 gen, 92 glue compile, " &
                       "93 kotlinc, 94 the program's checks, 95 gen android, " &
                       "96 kotlinc android)\n" & text
  t.finish()
