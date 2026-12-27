#!/usr/bin/env bash
# Build a Tuck program for a bare-metal Cortex-M board and boot it under QEMU.
# Usage: tools/metal/qemu-run.sh [program]        (what `tuck sim` runs)
#   Builds tuck, compiles the program freestanding (ARM/Thumb, no OS), links
#   it with boards/ startup + linker script + picolibc, and boots it under
#   qemu-system-arm. The exit status is the program's: main's return value
#   through semihosting, 1 after a fault, 124 when it was still running when
#   the window closed.
# A program is a name under tests/metal/ (task_await) or a .tuck path.
# Needs qemu-system-arm, arm-none-eabi-gcc and picolibc (boards/picolibc/build.sh).
set -u
STAGE="${1:-boot_led}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
# Accept either a stage name (boot_led) or a file path (foo/bar.tuck).
if [[ "$STAGE" == *.tuck || "$STAGE" == */* ]]; then
  SRC="$STAGE"
  BASE="$(basename "$STAGE" .tuck)"
else
  BASE="$STAGE"
  SRC="tests/metal/${BASE}.tuck"
fi
# Extra flags for `tuck ch/b`, e.g. an SVD-generated module used as the stdlib:
#   TUCK_STDLIB=tools/svd2tuck/generated ./qemu-run.sh boot_led_svd
TUCK_FLAGS=""
if [ -n "${TUCK_STDLIB:-}" ]; then
  TUCK_FLAGS="--stdlib:$TUCK_STDLIB"
fi

# Board: a directory under boards/ with board.ld (memory map, _estack) and
# board.conf (machine, CPU, console). Add a board by adding a directory.
BOARD="${TUCK_BOARD:-lm3s6965evb}"
BOARD_DIR="$ROOT/boards/$BOARD"
if [ ! -f "$BOARD_DIR/board.conf" ]; then
  echo "!!! unknown board '$BOARD': no boards/$BOARD/board.conf (have: $(ls -d "$ROOT"/boards/*/board.conf 2>/dev/null | xargs -n1 dirname | xargs -n1 basename | tr '\n' ' '))"
  exit 1
fi
MACHINE="$(sed -n 's/^qemu[[:space:]]*=[[:space:]]*//p' "$BOARD_DIR/board.conf" | head -1)"

if [ "${TUCK_SKIP_TUCK_BUILD:-}" = "1" ]; then
  echo "=== build tuck (skipped: TUCK_SKIP_TUCK_BUILD=1) ==="
else
  echo "=== build tuck ==="
  nim c --hints:off -o:tuck tuck.nim 2>&1 | tail -2 || exit 1
fi

# A distinct scratch dir per concurrent caller (the test pool runs scenarios
# in parallel). Default keeps the historical path for human invocations.
OUT="${TUCK_OUT_DIR:-${TMPDIR:-/tmp}/tuck-metal/qemu_${BASE}}"
rm -rf "$OUT"; mkdir -p "$OUT"
echo "=== tuck check ==="
./tuck ch "$SRC" $TUCK_FLAGS 2>&1 | tail -3

# The board build is the compiler's (`tuck build --board:NAME`): it compiles
# the board objects, links picolibc and the board's linker script, and sets
# the metal profile (stackless, one thread, Tuck lines in DWARF). This script
# only adds QEMU.
# TUCK_BACKEND: nim (the default), odin, d or c (bare-metal roadmap Phase 8).
# Each takes a fault-injection switch its own way.
BACKEND="${TUCK_BACKEND:-nim}"
EXTRA=""
case "$BACKEND" in
  nim) EXTRA="--nim" ;;
  odin) EXTRA="--odin" ;;
  d) EXTRA="--dlang" ;;
  c) EXTRA="--c" ;;
  *) echo "!!! TUCK_BACKEND must be nim, odin, d or c, got '$BACKEND'"; exit 1 ;;
esac
if [ "${TUCK_FAULT_ISR_DROP:-}" = "1" ]; then
  case "$BACKEND" in
    nim) EXTRA="$EXTRA --nim:-d:TuckFaultIsrDrop" ;;
    odin) export TUCK_ODIN_EXTRA="${TUCK_ODIN_EXTRA:-} -define:TuckFaultIsrDrop=true" ;;
    d) export TUCK_LDC_EXTRA="${TUCK_LDC_EXTRA:-} -d-version=TuckFaultIsrDrop" ;;
    c) export TUCK_C_EXTRA="${TUCK_C_EXTRA:-} -DTuckFaultIsrDrop" ;;
  esac
fi
echo "=== board build (--board:$BOARD, $BACKEND) ==="
# TUCK_BUILD_FLAGS: extra `tuck b` flags (`tuck sim --release` sets the
# size-optimised build here).
./tuck b "$SRC" $TUCK_FLAGS --board:"$BOARD" $EXTRA ${TUCK_BUILD_FLAGS:-} -o:"$OUT" 2>&1 | tail -20

ELF="$OUT/${BASE}"
# `tuck b` names a binary whose file starts with a digit `m_<name>` (a Nim
# module name cannot start with one): examples/48-*.tuck builds m_48_*.
if [ ! -f "$ELF" ] && [[ "$BASE" == [0-9]* ]]; then
  ELF="$OUT/m_$(echo "$BASE" | tr '-' '_')"
fi
if [ ! -f "$ELF" ]; then
  echo "!!! no ELF produced"
  exit 1
fi
# A board simulated by Renode instead (`renode = ...` in its board.conf):
# hand the ELF over; its console is a UART and its exit a `TUCK_EXIT` line.
if grep -qE '^renode *=' "$BOARD_DIR/board.conf"; then
  echo "=== renode run (board=$BOARD) ==="
  exec "$ROOT/tools/metal/renode-run.sh" "$ELF" "$BOARD_DIR"
fi
# Machine-readable handle for `tuck decode-crash --log:FILE`: one captured
# log then carries both the fault record and the ELF it refers to.
echo "ELF=$ELF"
# QEMU tick length. `-icount shift=N` makes virtual time advance 2^N ns per
# translated instruction; N=0 is the finest (1 ns), N=10 the fastest.
# `--time:fast` uses 10; `--tick:N` overrides it. Without either, QEMU runs
# in real time and these options are absent.
QEMU_EXTRA=""
if [ -n "${TUCK_ICOUNT_SHIFT:-}" ]; then
  case "$TUCK_ICOUNT_SHIFT" in
    0|1|2|3|4|5|6|7|8|9|10)
      QEMU_EXTRA="-icount shift=$TUCK_ICOUNT_SHIFT,sleep=off"
      ;;
    *)
      echo "!!! TUCK_ICOUNT_SHIFT must be 0..10, got '$TUCK_ICOUNT_SHIFT'"
      exit 1
      ;;
  esac
elif [ "${TUCK_VIRTUAL_TIME:-}" = "1" ]; then
  QEMU_EXTRA="-icount shift=auto,sleep=off"
fi

echo "=== qemu run (${TUCK_SIM_SECONDS:-10}s, board=$BOARD, ${QEMU_EXTRA:-realtime}) ==="
# TUCK_SIM_INPUT: bytes typed on the board's first serial port (printf %b
# escapes, so "hello\\n"). QEMU reads them only as fast as the UART takes
# them, so none is lost before the program enables its receive interrupt.
printf '%b' "${TUCK_SIM_INPUT:-}" | timeout "${TUCK_SIM_SECONDS:-10}" qemu-system-arm -M "$MACHINE" \
  $QEMU_EXTRA \
  -semihosting-config enable=on,target=native \
  -nographic -kernel "$ELF" 2>&1 |
  awk 'NR <= 1000; NR == 1001 { print "(tuck sim: the rest of the output is not shown)"; exit }'
QEMU_RC=${PIPESTATUS[1]}   # [0] is the printf feeding the serial port
# The board exits QEMU through semihosting with main's return value (0 = the
# program returned 0). A fault exits 1 after printing its FAULT line. 124 is
# `timeout`: still running after the window — never a pass for a test.
echo "qemu exit: $QEMU_RC   (main's return value; 124 = timeout, still running)"
exit $QEMU_RC
