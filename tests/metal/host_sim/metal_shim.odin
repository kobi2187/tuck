#+build freestanding
// The Odin shims on a board (bare-metal roadmap Phase 8): twin of the Nim
// shims' `when defined(freestanding)` branches. Output goes to the board's
// console (semihosting under QEMU) in the same words, so the three backends'
// runs print the same lines. The hosted twins are print_shim.odin,
// hal_shim.odin and isr_shim_host.odin.
package host_sim

import "base:intrinsics"

foreign {
	tuck_board_puts :: proc "c" (s: cstring) ---
	tuck_irq_masked :: proc "c" () -> u32 ---
	tuck_dmb :: proc "c" () ---
}

@(private)
sayBuf: [512]u8

say :: proc(text: string) {
	i := 0
	for i < len(text) {
		n := 0
		for n < len(sayBuf) - 1 && i < len(text) {
			sayBuf[n] = text[i]
			n += 1
			i += 1
		}
		sayBuf[n] = 0
		tuck_board_puts(cstring(&sayBuf[0]))
	}
}

ledOn :: proc() { tuck_board_puts("LED ON\n") }
ledOff :: proc() { tuck_board_puts("LED OFF\n") }
delayMs :: proc(ms: int) {}
regWrite :: proc(a: u32, value: u32) {}
regRead :: proc(a: u32) -> u32 { return 0 }
buttonPressed :: proc() -> bool { return false }
uartHasByte :: proc() -> bool { return false }
uartReadByte :: proc() -> u8 { return 0 }
uartWriteByte :: proc(b: u8) {}
ledSet :: proc(id: u8, lit: bool) { tuck_board_puts(lit ? "LED ON\n" : "LED OFF\n") }
applyState :: proc(l0: bool, l1: bool) {
	tuck_board_puts("STATE l0=")
	tuck_board_puts(l0 ? "true" : "false")
	tuck_board_puts(" l1=")
	tuck_board_puts(l1 ? "true\n" : "false\n")
}

// PRIMASK: true while interrupts are masked.
irqMasked :: proc() -> bool { return tuck_irq_masked() != 0 }

// The ISR-safe single-word handoff (twin of tuck_sl.nim's slots). Kept here
// rather than reached in the runtime package: a shim package cannot import
// the program's ./tuckrt.
@(private) ISR_SLOTS :: 16
@(private) isrValue: [ISR_SLOTS]int
@(private) isrPending: [ISR_SLOTS]bool
@(private) isrOverrun: [ISR_SLOTS]u32

isrPost :: proc(slot: int, value: int) {
	if slot < 0 || slot >= ISR_SLOTS do return
	if intrinsics.volatile_load(&isrPending[slot]) {
		isrOverrun[slot] += 1
		return
	}
	intrinsics.volatile_store(&isrValue[slot], value)
	tuck_dmb()
	intrinsics.volatile_store(&isrPending[slot], true)
}

isrTake :: proc(slot: int) -> int {
	if slot < 0 || slot >= ISR_SLOTS do return 0
	if !intrinsics.volatile_load(&isrPending[slot]) do return 0
	v := intrinsics.volatile_load(&isrValue[slot])
	tuck_dmb()
	intrinsics.volatile_store(&isrPending[slot], false)
	return v
}

isrOverruns :: proc(slot: int) -> int {
	if slot < 0 || slot >= ISR_SLOTS do return 0
	return int(intrinsics.volatile_load(&isrOverrun[slot]))
}

// Fault injection, chosen at build time (`-define:TuckFaultIsrDrop=true`, which
// `tuck sim --fault:isr-drop` passes; Nim's -d:TuckFaultIsrDrop).
TuckFaultIsrDrop :: #config(TuckFaultIsrDrop, false)
TuckFaultBitFlip :: #config(TuckFaultBitFlip, false)
faultIsrDrop :: proc() -> bool { return TuckFaultIsrDrop }
faultBitFlip :: proc() -> bool { return TuckFaultBitFlip }

faultWrite :: proc() {
	p := (proc())(nil)
	p()
}

// A precise fault: an unaligned 32-bit store, which the startup's
// CCR.UNALIGN_TRP makes trap AT this instruction.
preciseFaultStore :: proc() {
	p := (^u32)(uintptr(0x40000001))
	intrinsics.volatile_store(p, 0xdeadbeef)
}
