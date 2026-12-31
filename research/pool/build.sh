#!/bin/sh
# Builds one spike binary per mode into ${OUT:-/tmp/pool}, with the flags
# `tuck b --release` uses for Nim (clang, -d:release).
OUT=${OUT:-/tmp/pool}; mkdir -p "$OUT"
cd "$(dirname "$0")"
for m in single thread poolA poolB poolBL; do
  nim c --hints:off --warnings:off -d:release --threads:on --threadAnalysis:off \
    --mm:arc --cc:clang -d:Mode=$m "$@" -o:"$OUT/$m" pool_spike.nim || exit 1
done
