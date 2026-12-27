#!/bin/bash
# tools/dev-setup.sh: every compiler and tool Tuck's suites use, and the usual
# ones for looking into a program (gdb, valgrind, perf, rr), on Ubuntu 24.04.
#
#   sudo tools/dev-setup.sh          # about 7 minutes on 4 cores, 17 GB
#
# Versions are CI's (.github/workflows/tests.yml): move both together. Needs a
# JDK 17 for the Android part, and accepts the Android SDK's licences. A part
# that fails is reported, with its log, and the rest goes on; the exit code is
# always 0, because a cloud environment that runs this must still start.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
export DEBIAN_FRONTEND=noninteractive
SDK=$HOME/Android/Sdk     # where tuck and Android Studio look
LOGS=/var/log/tuck-setup; mkdir -p $LOGS /opt/dl
GH=https://github.com
get() { # URL FILE SHA256
  curl -sSfL --retry 3 -o "/opt/dl/$2" "$1" && echo "$3  /opt/dl/$2" | sha256sum -c --quiet
}
at() { # URL DIR COMMIT-OR-TAG
  git init -q "$2" && git -C "$2" fetch -q --depth 1 "$1" "$3" && git -C "$2" checkout -q FETCH_HEAD
}
packages() {
  apt-get update -q && apt-get install -y -q --no-install-recommends \
    llvm-18-dev clang-18 lldb-18 clang tcc cmake meson ninja-build unzip xvfb \
    libpcre3 libsqlite3-dev libssl-dev openssl libasound2-dev libbluetooth-dev libx11-dev \
    zlib1g-dev libzstd-dev qemu-system-arm qemu-system-x86 gcc-arm-none-eabi \
    libnewlib-arm-none-eabi gdb-multiarch linux-image-generic linux-headers-generic \
    busybox-static cpio kmod gcc-mingw-w64-x86-64 \
    valgrind rr gdb strace ltrace heaptrack hyperfine linux-tools-generic &&
    chmod a+r /boot/vmlinuz-* && ln -sf /usr/lib/linux-tools/*/perf /usr/local/bin/perf
}
nim_() {
  [ -x /opt/nim/bin/nim ] || { at $GH/nim-lang/Nim /opt/nim 198eb026e1dc693ff65416137447d57ddd102426 &&
    (cd /opt/nim && . ci/funs.sh && nimBuildCsourcesIfNeeded && bin/nim c --skipUserCfg --hints:off koch &&
      ./koch boot -d:release --skipUserCfg --hints:off); } || return 1   # not nimble and the other tools
  ln -sf /opt/nim/bin/* /usr/local/bin/
  at $GH/treeform/jsony /opt/nim-pkgs/jsony 1.1.6 &&
  at $GH/jangko/msgpack4nim /opt/nim-pkgs/msgpack4nim v0.4.4 &&
  at $GH/zevv/npeg /opt/nim-pkgs/npeg 1.3.0 || return 1
  mkdir -p ~/.config/nim
  for p in jsony msgpack4nim npeg; do echo "path=\"/opt/nim-pkgs/$p/src\""; done > ~/.config/nim/nim.cfg
}
odin() { # after packages: LLVM 18
  [ -x /opt/odin/odin ] || { at $GH/odin-lang/Odin /opt/odin b2354a04b98cd1fe9aa592fc4396373f33bcdf2b &&
    (cd /opt/odin && LLVM_CONFIG=llvm-config-18 CXX=clang++-18 ./build_odin.sh release); } || return 1
  ln -sf /opt/odin/odin /usr/local/bin/
}
d() {
  get https://downloads.dlang.org/releases/2.x/2.112.0/dmd.2.112.0.linux.tar.xz dmd.txz \
    4556ecde412c6c43662cd1c6e7cec5c6d567b7e74508287a8a0c3c6c506a7e94 &&
  get $GH/ldc-developers/ldc/releases/download/v1.43.0/ldc2-1.43.0-linux-x86_64.tar.xz ldc.txz \
    35805db60f47fd1a162b2035da84d96beec37e6d1e7b1edf60498a90acfaedce &&
  tar xf /opt/dl/dmd.txz -C /opt && tar xf /opt/dl/ldc.txz -C /opt &&
  ln -sf /opt/dmd2/linux/bin64/dmd /opt/ldc2-1.43.0-linux-x86_64/bin/{ldc2,ldmd2,ldc-build-runtime} /usr/local/bin/
}
renode() {
  get $GH/renode/renode/releases/download/v1.15.3/renode-1.15.3.linux-portable.tar.gz renode.tgz \
    1d313e2bca5d066b4b084c581c933b26a665be45e71b18145c1570490a0e439d &&
  mkdir -p /opt/renode && tar xf /opt/dl/renode.tgz -C /opt/renode --strip-components=1
}
kotlin() {
  get $GH/JetBrains/kotlin/releases/download/v2.0.21/kotlin-compiler-2.0.21.zip kotlin.zip \
    0352c0a45bd22f80f6b26e485cd04da8047baa5de54865281fb9f89a4a7bcf2a &&
  unzip -qo /opt/dl/kotlin.zip -d /opt && ln -sf /opt/kotlinc/bin/kotlinc /usr/local/bin/
}
android() {
  get https://dl.google.com/android/repository/commandlinetools-linux-13114758_latest.zip ct.zip \
    7ec965280a073311c339e571cd5de778b9975026cfcbe79f2b1cdcb1e15317ee &&
  mkdir -p $SDK/cmdline-tools && unzip -qo /opt/dl/ct.zip -d /opt/dl/ct && rm -rf $SDK/cmdline-tools/latest &&
  mv /opt/dl/ct/cmdline-tools $SDK/cmdline-tools/latest || return 1
  local bin=$SDK/cmdline-tools/latest/bin
  yes | $bin/sdkmanager --licenses >/dev/null
  $bin/sdkmanager platform-tools emulator "platforms;android-35" "build-tools;34.0.0" "build-tools;35.0.0" \
    "ndk;27.2.12479018" "system-images;android-34;aosp_atd;x86_64" >/dev/null || return 1
  ln -sf $SDK/platform-tools/adb $SDK/emulator/emulator $bin/sdkmanager $bin/avdmanager /usr/local/bin/
}
android_d() { ANDROID_NDK_HOME=$SDK/ndk/27.2.12479018 "$ROOT/tools/android/ldc-runtimes.sh" /opt/ldc-android; }
run() { # NAME: one part, its output in a file
  "$1" > $LOGS/$1.log 2>&1 && echo "ok      $1" || { echo "FAILED  $1 ($LOGS/$1.log)"; return 1; }
}
(run nim_) & N=$!
(run d) & D=$!
(run android) & A=$!
(run renode) &
(run kotlin) &
run packages
(run odin) &
picolibc() { "$ROOT/boards/picolibc/build.sh"; }
compiler() { cd "$ROOT" && nim c --hints:off --warnings:off -o:tuck tuck.nim; }
wait $N && (run compiler)
(run picolibc)
wait $D && wait $A && (run android_d)
wait
rm -rf /opt/dl
exit 0
