#!/usr/bin/env bash
# Source-level debugging on the QEMU target (T16, metal half): build a stage
# freestanding, boot it HALTED under QEMU with a gdbstub, and stop gdb at a
# Tuck source line. Prints the backtrace and exits; a breakpoint never hit is
# exit 1. Needs gdb-multiarch (or arm-none-eabi-gdb) on PATH.
#
# Usage: ./gdb-run.sh STAGE LINE [PORT]
#   STAGE  a stage name (task_await) or a .tuck path
#   LINE   the line in that .tuck file to break at
#   PORT   a gdbstub TCP port, to reach it from elsewhere. By default it is a
#          socket file of this run's own, so parallel runs cannot meet on one.
set -u
STAGE="$1"; LINE="$2"; PORT="${3:-}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BASE="$(basename "$STAGE" .tuck)"
GDB="$(command -v gdb-multiarch || command -v arm-none-eabi-gdb || true)"
if [ -z "$GDB" ]; then echo "SKIP: no ARM-capable gdb (gdb-multiarch / arm-none-eabi-gdb)"; exit 0; fi
OUT="${TUCK_OUT_DIR:-${TMPDIR:-/tmp}/tuck-metal/gdb_${BASE}}"
mkdir -p "$(dirname "$OUT")"
TUCK_OUT_DIR="$OUT" "$ROOT/tools/metal/qemu-run.sh" "$STAGE" >"$OUT.build.log" 2>&1
ELF="$OUT/$BASE"
if [ ! -f "$ELF" ]; then echo "!!! no ELF produced (see $OUT.build.log)"; exit 1; fi
BOARD="${TUCK_BOARD:-lm3s6965evb}"
MACHINE="$(sed -n 's/^qemu[[:space:]]*=[[:space:]]*//p' "$ROOT/boards/$BOARD/board.conf" | head -1)"
SOCK="$(mktemp -d)"   # short: a socket's path has about 100 characters
if [ -n "$PORT" ]; then STUB="tcp::$PORT"; REMOTE=":$PORT"
else STUB="unix:$SOCK/gdb,server=on,wait=off"; REMOTE="$SOCK/gdb"; fi
qemu-system-arm -M "$MACHINE" -semihosting-config enable=on,target=native \
  -nographic -kernel "$ELF" -gdb "$STUB" -S >"$OUT.qemu.log" 2>&1 &
QPID=$!
trap 'kill $QPID 2>/dev/null; rm -rf "$SOCK"' EXIT
sleep 0.5
if ! kill -0 "$QPID" 2>/dev/null; then echo "!!! QEMU did not start:"; cat "$OUT.qemu.log"; exit 1; fi
LOG="$(timeout 30 "$GDB" -q -batch -ex 'set debuginfod enabled off' \
  -ex "target remote $REMOTE" -ex "break $BASE.tuck:$LINE" -ex continue \
  -ex bt -ex 'kill' "$ELF" 2>&1)"
echo "$LOG"
echo "$LOG" | grep -q "^#0 .* at .*$BASE.tuck:$LINE" || exit 1
