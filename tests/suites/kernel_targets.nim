## Tuck as an operating-system kernel module (docs/kernel/README.md):
## `--target:linux-kmod` builds a .ko, `--target:windows-kmd` a .sys.
##
## Three layers, each SKIPping when its tools are absent:
##   * the kernel rules (TK-KN01..03), which need nothing but `tuck`;
##     (`--target:NAME` also selects `when target:` blocks; any other NAME
##     keeps only that meaning, so there is no "unknown target" to refuse)
##   * Linux: build with kbuild against the installed headers, then load the
##     module under QEMU (the distribution kernel, a busybox initramfs) and
##     read what it printed and what its device answered;
##   * Windows: build with mingw-w64 against its DDK headers and check the
##     image is a native-subsystem driver entered at DriverEntry. Loading it
##     needs Windows, which this suite cannot have.

import std/[os, strutils]
import ../harness

const Kdir = currentSourcePath().parentDir / ".." / "kernel"

proc kernelSays(t: var T, name, target, pattern: string) =
  ## `tuck ch --target:T` refuses the snippet with `pattern`.
  let idx = t.needCmd(@["./tuck", "ch", t.curDir / "t.tuck", "--target:" & target])
  if t.phase == pCollect: return
  let (rc, text) = resultOf(t, idx)
  if rc != 0 and text.contains(pattern): t.ok name
  else: t.no name, "wanted " & pattern & ", got rc=" & $rc & ": " & text

proc loadableKernel(): string =
  ## The kernel to build for and boot: one with both a build tree and a
  ## readable image. A CI runner carries its own (`7.0.0-1020-azure`, made
  ## for its VM) beside the distribution kernel the workflow installs; the
  ## `-generic` one is the kernel QEMU can boot with its drivers, so it is
  ## preferred, then the newest. "" when there is none.
  var found: seq[string]
  for kind, p in walkDir("/lib/modules"):
    let v = p.extractFilename
    if not fileExists(p / "build" / "Makefile"): continue
    try:
      var f: File
      if open(f, "/boot/vmlinuz-" & v):
        f.close()
        found.add v
    except IOError: discard
  for v in found:
    if v.endsWith("-generic") and (result == "" or v > result): result = v
  if result == "":
    for v in found:
      if v > result: result = v

proc linuxReady(): bool =
  loadableKernel() != "" and findExe("qemu-system-x86_64") != "" and
    findExe("busybox") != "" and findExe("cpio") != ""

proc loads(t: var T, name, src, slot, exercise: string, wants: seq[string],
           backend = "") =
  ## Build `src` for Linux and load it under QEMU; every text in `wants`
  ## must appear (`KLOG:` kernel log, `OUT:` the exercise's output).
  let outDir = getTempDir() / ("tuck-kmod-" & slot)
  let ko = outDir / (src.extractFilename.changeFileExt("") & ".ko")
  # Built against the kernel it is booted into (the loader reads vermagic).
  let kdir = "/lib/modules" / loadableKernel() / "build"
  let cmd = "TUCK_KDIR=" & quoteShell(kdir) & " ./tuck b " & quoteShell(src) &
            " --target:linux-kmod " & backend & " -o:" &
            quoteShell(outDir) & " >" & quoteShell(outDir & ".log") & " 2>&1 || " &
            "{ echo BUILD_FAILED; tail -40 " & quoteShell(outDir & ".log") & "; exit 3; }; " &
            "TUCK_KMOD_EXERCISE=" & quoteShell(exercise) &
            " tools/kernel/linux-run.sh " & quoteShell(ko)
  let idx = t.needCmd(@["sh", "-c", cmd], vRun)
  if t.phase == pCollect:
    if not linuxReady(): t.work[idx].skipped = true
    return
  if t.skippedCmd(idx): t.skip name; return
  let (rc, text) = resultOf(t, idx)
  var missing: seq[string]
  for w in wants:
    if not text.contains(w): missing.add w
  if rc == 0 and missing.len == 0: t.ok name
  else: t.no name, "rc=" & $rc & ", missing " & $missing & ": " & text

proc windowsBuilds(t: var T, name, src, slot: string, imports: seq[string],
                   backend = "") =
  ## Build `src` as a Windows driver and check its PE header and imports.
  let outDir = getTempDir() / ("tuck-kmd-" & slot)
  let sys = outDir / (src.extractFilename.changeFileExt("") & ".sys")
  let cmd = "./tuck b " & quoteShell(src) & " --target:windows-kmd " & backend & " -o:" &
            quoteShell(outDir) & " >" & quoteShell(outDir & ".log") & " 2>&1 || " &
            "{ echo BUILD_FAILED; tail -40 " & quoteShell(outDir & ".log") & "; exit 3; }; " &
            "x86_64-w64-mingw32-objdump -p " & quoteShell(sys) & "; " &
            "x86_64-w64-mingw32-nm " & quoteShell(sys) & " | grep -w DriverEntry"
  let idx = t.needCmd(@["sh", "-c", cmd], vBuild)
  if t.phase == pCollect:
    if findExe("x86_64-w64-mingw32-gcc") == "": t.work[idx].skipped = true
    return
  if t.skippedCmd(idx): t.skip name; return
  let (rc, text) = resultOf(t, idx)
  var missing: seq[string]
  for w in @["(NT native)", "DLL Name: ntoskrnl.exe", "T DriverEntry"] & imports:
    if not text.contains(w): missing.add w
  if text.contains("There is an export table"):
    missing.add "no export table (a driver exports nothing)"
  if rc == 0 and missing.len == 0: t.ok name
  else: t.no name, "rc=" & $rc & ", missing " & $missing & ": " & text

proc run*(t: var T) =
  # --- what a kernel module may not contain (no toolchain) -----------------
  t.src "fn half({x: f64}) -> f64:\n  return x /f 2.0\n\nfn main() -> int:\n  return 0\n"
  t.kernelSays "floating point is refused in a kernel module", "linux-kmod",
               "TK-KN01"
  t.okCheck "...and is fine anywhere else"
  t.src "buffer B: Array[4, u32]\n\nfn main() -> int:\n  return 0\n"
  t.kernelSays "a buffer's physical address is refused", "windows-kmd", "TK-KN02"
  t.src "register R at 0x40000000:\n  X: bit 0 [read]\n\nfn main() -> int:\n  return 0\n"
  t.kernelSays "a register at a fixed address is refused", "linux-kmod",
               "TK-KN02"
  t.src "fn onX() [irq, irq_safe, no_alloc]:\n  return\n\nbind GPIOA -> onX\n\n" &
        "fn main() -> int:\n  return 0\n"
  t.kernelSays "bind is refused: a kernel has no vector table", "linux-kmod",
               "TK-KN03"
  # A348: the default mode reached a kernel build, so TUCK_CONCURRENCY=stackful
  # emitted tasks for a scheduler no kernel has.
  let stackful = t.needCmd(@["./tuck", "c", Kdir / "async" / "kasync.tuck",
                             "--target:linux-kmod", "--concurrency:stackful",
                             "-o:" & getTempDir() / "tuck-kmod-stackful"])
  if t.phase != pCollect:
    let (rc, text) = resultOf(t, stackful)
    if rc == 1 and "a kernel module is stackless" in text:
      t.ok "a kernel module refuses --concurrency:stackful"
    else: t.no "a kernel module refuses --concurrency:stackful", "rc=" & $rc & ": " & text
  # --- Linux: built with kbuild, loaded under QEMU ----------------------------
  for (b, on) in [("", ""), ("--c", " (C)")]:
    t.loads("a Tuck module loads, prints from main, and unload runs at rmmod" & on,
          Kdir / "hello" / "hello_kmod.tuck", "hello" & b, "",
          @["insmod rc: 0", "KLOG: hello from Tuck, sum 55", "rmmod rc: 0",
            "KLOG: goodbye from Tuck"], b)
    t.loads("a character device answers each read from Tuck code (1, 4, 9)" & on,
          Kdir / "chardev" / "tuckcount.tuck", "chardev" & b,
          "cat /dev/tuckcount; cat /dev/tuckcount; cat /dev/tuckcount",
          @["insmod rc: 0", "OUT: 1", "OUT: 4", "OUT: 9",
            "KLOG: tuckcount: /dev/tuckcount is up", "KLOG: tuckcount: removed"], b)
    t.loads("the runtime works in the kernel on two CPUs: Seq, nested critical:, pool, slab, errors" & on,
          Kdir / "runtime" / "kruntime.tuck", "runtime" & b, "",
          @["insmod rc: 0", "KLOG: KRUNTIME_OK"], b)
    t.loads("tasks and a bounded actor run in the thread that loads the module" & on,
          Kdir / "async" / "kasync.tuck", "async" & b, "",
          @["insmod rc: 0", "KLOG: KASYNC_OK", "rmmod rc: 0"], b)
    t.loads("resource tables work in the kernel, and unload cleanly" & on,
          Kdir / "resources" / "kresources.tuck", "resources" & b, "",
          @["insmod rc: 0", "KLOG: KRESOURCES_OK", "rmmod rc: 0"], b)

  # --- Windows: built with mingw-w64, inspected ------------------------------
  for (b, on) in [("", ""), ("--c", " (C)")]:
    t.windowsBuilds("the same hello builds as a Windows driver" & on,
                  Kdir / "hello" / "hello_kmod.tuck", "hello" & b,
                  @["DbgPrint", "ExAllocatePoolWithTag"], b)
    t.windowsBuilds("a WDM device driver links with its C half" & on,
                  Kdir / "wincount" / "wincount.tuck", "wincount" & b,
                  @["IoCreateDevice", "IoCreateSymbolicLink"], b)
  t.finish()
