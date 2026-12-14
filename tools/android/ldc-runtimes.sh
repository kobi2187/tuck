#!/bin/sh
# tools/android/ldc-runtimes.sh — LDC's D runtime for both Android ABIs, which
# a D build for --target:android-* links (compiler/android_target.nim,
# docs/android/DESIGN.md step 9). CI runs it; so can you.
#
#   tools/android/ldc-runtimes.sh DEST
#
# DEST/aarch64: from LDC's android-aarch64 release, SHA-256 checked.
# DEST/x86_64:  no release ships it, so ldc-build-runtime builds it from
#               LDC's source with the NDK's clang.
# Then each is linked into the LDC tree as lib-android-<arch>, where `tuck`
# looks. Needs ldc2 and ldc-build-runtime on PATH, cmake, ninja, and an NDK
# (ANDROID_NDK_HOME, else ANDROID_NDK_LATEST_HOME). A DEST already holding a
# runtime is kept, so a cached DEST costs nothing.
set -eu
LDC_VERSION=1.43.0
AARCH64_SHA256=89b023abe708e43e8900516ce79751ccec8d76637dc0fe35c434a9ccf5aa4760
API=26
dest=$(mkdir -p "$1" && cd "$1" && pwd)
ndk=${ANDROID_NDK_HOME:-${ANDROID_NDK_LATEST_HOME:?no NDK: set ANDROID_NDK_HOME}}
ldc=$(dirname "$(dirname "$(readlink -f "$(command -v ldc2)")")")
case "$(ldc2 --version | head -1)" in
  *"($LDC_VERSION)"*) ;;
  *) echo "ldc2 is not LDC $LDC_VERSION, whose runtime this fetches: $(ldc2 --version | head -1)" >&2
     exit 1 ;;
esac

if [ ! -f "$dest/aarch64/libdruntime-ldc.a" ]; then
  tmp=$(mktemp -d)
  curl -sSfL -o "$tmp/a.tar.xz" \
    "https://github.com/ldc-developers/ldc/releases/download/v$LDC_VERSION/ldc2-$LDC_VERSION-android-aarch64.tar.xz"
  echo "$AARCH64_SHA256  $tmp/a.tar.xz" | sha256sum -c -
  tar -xJf "$tmp/a.tar.xz" -C "$tmp"
  mkdir -p "$dest/aarch64"
  cp "$tmp/ldc2-$LDC_VERSION-android-aarch64/lib/libdruntime-ldc.a" \
     "$tmp/ldc2-$LDC_VERSION-android-aarch64/lib/libphobos2-ldc.a" "$dest/aarch64/"
  rm -rf "$tmp"
fi

if [ ! -f "$dest/x86_64/libdruntime-ldc.a" ]; then
  tmp=$(mktemp -d)
  CC="$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android$API-clang" \
    ldc-build-runtime --ninja --buildDir="$tmp/build" \
    --dFlags="-mtriple=x86_64-linux-android$API" \
    --targetSystem='Android;Linux;UNIX' BUILD_SHARED_LIBS=OFF >"$tmp/log" 2>&1 \
    || { tail -40 "$tmp/log"; exit 1; }
  mkdir -p "$dest/x86_64"
  cp "$tmp/build/lib/libdruntime-ldc.a" "$tmp/build/lib/libphobos2-ldc.a" "$dest/x86_64/"
  rm -rf "$tmp"
fi

for arch in aarch64 x86_64; do
  if [ "$(readlink -f "$ldc/lib-android-$arch")" != "$dest/$arch" ]; then
    rm -rf "$ldc/lib-android-$arch"
    ln -s "$dest/$arch" "$ldc/lib-android-$arch"
  fi
done
echo "LDC's Android runtimes: $ldc/lib-android-{aarch64,x86_64} -> $dest"
