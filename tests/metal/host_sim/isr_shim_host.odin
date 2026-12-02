#+build !freestanding
// The hosted Odin twins of isr_shim.nim and fault_shim.nim: a hosted build
// has no interrupts to mask and no fault to inject, so the answers are the
// Nim host shim's. The board versions are in metal_shim.odin.
package host_sim

@(private) HOST_ISR_SLOTS :: 16
@(private) hostIsrValue: [HOST_ISR_SLOTS]int
@(private) hostIsrPending: [HOST_ISR_SLOTS]bool
@(private) hostIsrOverrun: [HOST_ISR_SLOTS]u32

irqMasked :: proc() -> bool { return false }

isrPost :: proc(slot: int, value: int) {
	if slot < 0 || slot >= HOST_ISR_SLOTS do return
	if hostIsrPending[slot] {
		hostIsrOverrun[slot] += 1
		return
	}
	hostIsrValue[slot] = value
	hostIsrPending[slot] = true
}

isrTake :: proc(slot: int) -> int {
	if slot < 0 || slot >= HOST_ISR_SLOTS || !hostIsrPending[slot] do return 0
	hostIsrPending[slot] = false
	return hostIsrValue[slot]
}

isrOverruns :: proc(slot: int) -> int {
	if slot < 0 || slot >= HOST_ISR_SLOTS do return 0
	return int(hostIsrOverrun[slot])
}

TuckFaultIsrDrop :: #config(TuckFaultIsrDrop, false)
TuckFaultBitFlip :: #config(TuckFaultBitFlip, false)
faultIsrDrop :: proc() -> bool { return TuckFaultIsrDrop }
faultBitFlip :: proc() -> bool { return TuckFaultBitFlip }
faultWrite :: proc() {
	p := (proc())(nil)
	p()
}
preciseFaultStore :: proc() {}
