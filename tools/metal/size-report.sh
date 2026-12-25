#!/usr/bin/env bash
# Flash and RAM footprint of bare-metal programs, per backend.
#
#   tools/metal/size-report.sh [PROGRAM.tuck ...]
#
# Builds each program for a board (`tuck b --board:`) on Nim, Odin, D and C and
# prints, from `arm-none-eabi-size -A`:
#   flash   .text (code + rodata + vector table + unwind tables) + .data's
#           load image: what the part's flash must hold
#   static  .data + .bss: RAM taken before main runs (the frame heap, the
#           mailboxes, the event rings and every global are in .bss)
#   ram     static + the board's stack reserve (_stack_reserve in board.ld):
#           the least RAM the program can boot in
# With no arguments: every tests/metal/*.tuck program on lm3s6965evb, and the
# device programs on stm32vldiscovery (the same boards metal_runtime uses).
#
# Env: TUCK_BOARD overrides the board for every program; SIZE_BACKENDS picks
# the backends (default "nim odin d c"); SIZE_TOP=N also lists the N biggest
# symbols of each build (arm-none-eabi-nm --size-sort); SIZE_OPT=1 measures
# the `--release` build, which on a board is optimised for size (Nim -Os,
# Odin -o:size, LDC -Oz) — the default build is unoptimised (Nim -O0, D -O1).
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
OUT_BASE="${TMPDIR:-/tmp}/tuck-size"
BACKENDS="${SIZE_BACKENDS:-nim odin d c}"
TOP="${SIZE_TOP:-0}"
OPT=""
# The function-size budget is a style gate --release also enforces; it says
# nothing about bytes, so it is lifted here.
[ "${SIZE_OPT:-}" = "1" ] && OPT="--release --max-fn-lines:0 --max-complexity:0"

for tool in arm-none-eabi-size arm-none-eabi-gcc; do
  command -v "$tool" >/dev/null || { echo "size-report: $tool not found"; exit 2; }
done

if [ $# -gt 0 ]; then
  PROGRAMS=("$@")
else
  PROGRAMS=(tests/metal/*.tuck
            tests/metal/devices/irrigation/irrigation.tuck
            tests/metal/devices/recorder/recorder.tuck)
fi

boardFor() {
  if [ -n "${TUCK_BOARD:-}" ]; then echo "$TUCK_BOARD"
  elif [[ "$1" == */devices/* ]]; then echo stm32vldiscovery
  else echo lm3s6965evb; fi
}

reserve() {
  # _stack_reserve = 0x800; -> 2048
  local v
  v=$(sed -n 's/^_stack_reserve *= *\(0x[0-9a-fA-F]*\|[0-9]*\);.*/\1/p' "boards/$1/board.ld" | head -1)
  echo $(( ${v:-0} ))
}

printf "%-34s %-17s %-5s %8s %8s %8s\n" program board back flash static ram
for src in "${PROGRAMS[@]}"; do
  base="$(basename "$src" .tuck)"
  board="$(boardFor "$src")"
  res=$(reserve "$board")
  for be in $BACKENDS; do
    case "$be" in nim) flag="" ;; odin) flag="--odin" ;; d) flag="--dlang" ;; c) flag="--c" ;; esac
    out="$OUT_BASE/${base}_${be}"
    rm -rf "$out"; mkdir -p "$out"
    if ! ./tuck b "$src" --board:"$board" $flag $OPT -o:"$out" >"$out/build.log" 2>&1; then
      printf "%-34s %-17s %-5s %8s\n" "$base" "$board" "$be" "BUILD-FAILED"
      continue
    fi
    elf="$out/$base"
    [ -f "$elf" ] || elf="$out/m_$(echo "$base" | tr '-' '_')"
    [ -f "$elf" ] || { printf "%-34s %-17s %-5s %8s\n" "$base" "$board" "$be" "NO-ELF"; continue; }
    read -r text data bss < <(arm-none-eabi-size -A "$elf" |
      awk '$1==".text"{t=$2} $1==".data"{d=$2} $1==".bss"{b=$2} END{print t+0, d+0, b+0}')
    printf "%-34s %-17s %-5s %8d %8d %8d\n" "$base" "$board" "$be" \
      $((text + data)) $((data + bss)) $((data + bss + res))
    if [ "$TOP" -gt 0 ]; then
      arm-none-eabi-nm --size-sort -S -C -t d "$elf" | tail -n "$TOP" |
        awk '{printf "      %6d %s %s\n", $2, $3, $4}' | sort -rn
    fi
  done
done
