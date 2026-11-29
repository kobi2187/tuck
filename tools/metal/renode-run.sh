#!/usr/bin/env bash
# Boot a Tuck ELF on a Renode-simulated board and report what it printed.
# Usage: tools/metal/renode-run.sh ELF BOARD_DIR [SECONDS]
#   BOARD_DIR/board.conf names the Renode platform (`renode = ...repl`). The
#   board's console is a UART (boards/common/uart_*.c); its last line is
#   `TUCK_EXIT <rc>`, which ends the run with that status. Still running when
#   the window closes: 124, never a pass. RENODE overrides the executable
#   (default: `renode` on PATH, else /opt/renode/renode).
#   TUCK_RENODE_EXTRA: monitor commands run after loading, before start
#   (fault injection, a sensor model, a GPIO toggle).
set -u
ELF="$1"
BOARD_DIR="$2"
SECS="${3:-20}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RENODE="${RENODE:-$(command -v renode || echo /opt/renode/renode)}"
[ -x "$RENODE" ] || { echo "!!! renode not found (set RENODE, or install it to /opt/renode)"; exit 2; }
[ -r "$ELF" ] || { echo "!!! no ELF $ELF"; exit 2; }
REPL_REL="$(grep -E '^renode *=' "$BOARD_DIR/board.conf" | cut -d= -f2 | tr -d ' ')"
[ -n "$REPL_REL" ] || { echo "!!! $BOARD_DIR/board.conf names no renode platform"; exit 2; }
WORK="$(mktemp -d)"
RPID=
trap 'exec 3>&- 2>/dev/null; [ -n "$RPID" ] && { kill "$RPID" 2>/dev/null; wait "$RPID" 2>/dev/null; }; rm -rf "$WORK"' EXIT
sed "s#TUCK_ROOT#$ROOT#g" "$ROOT/$REPL_REL" > "$WORK/board.repl"
# The vector table is the ELF's first loaded section: flash's start.
VTOR="$(arm-none-eabi-readelf -lW "$ELF" | awk '/LOAD/ {print $4; exit}')"
: > "$WORK/uart.txt"
cat > "$WORK/run.resc" <<RESC
mach create "tuck"
machine LoadPlatformDescription @$WORK/board.repl
sysbus LoadELF @$ELF
sysbus.cpu VectorTableOffset $VTOR
sysbus.usart1 CreateFileBackend @$WORK/uart.txt true
${TUCK_RENODE_EXTRA:-}
start
RESC
# The monitor reads stdin and quits at its end: give it one that stays open.
mkfifo "$WORK/stdin"
"$RENODE" --disable-xwt --console --plain -e "include @$WORK/run.resc" \
  < "$WORK/stdin" > "$WORK/renode.log" 2>&1 &
RPID=$!
exec 3> "$WORK/stdin"
RC=124
for _ in $(seq 1 $((SECS * 10))); do
  if grep -aq "TUCK_EXIT" "$WORK/uart.txt"; then
    RC=$(grep -a -o "TUCK_EXIT -*[0-9]*" "$WORK/uart.txt" | head -1 | awk '{print $2}')
    break
  fi
  kill -0 "$RPID" 2>/dev/null || { RC=1; break; }
  sleep 0.1
done
cat "$WORK/uart.txt"
grep -a -i -E "error|exception|fault" "$WORK/renode.log" | grep -v -i "unhandled (read|write)" | head -5
echo "renode exit: $RC   (main's return value; 124 = timeout, still running)"
exit "$RC"
