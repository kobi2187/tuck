// D twin of isr_shim.nim: the runtime's ISR-safe slot under Tuck-facing
// names, and PRIMASK. A hosted build has no interrupts to mask, so
// irqMasked is false there, and the slot is plain memory.
module isr_shim;

version (TuckMetal)
{
    import tuck_rt : tuckIsrPost, tuckIsrTake, tuckIsrOverruns;

    extern (C) uint tuck_irq_masked();

    void isrPost(long slot, long value) { tuckIsrPost(slot, value); }
    long isrTake(long slot) { return tuckIsrTake(slot); }
    long isrOverruns(long slot) { return tuckIsrOverruns(slot); }
    bool irqMasked() { return tuck_irq_masked() != 0; }
}
else
{
    private __gshared long[16] hostValue;
    private __gshared bool[16] hostPending;
    private __gshared long[16] hostOverrun;

    void isrPost(long slot, long value)
    {
        if (slot < 0 || slot >= 16) return;
        if (hostPending[slot]) { hostOverrun[slot] += 1; return; }
        hostValue[slot] = value;
        hostPending[slot] = true;
    }

    long isrTake(long slot)
    {
        if (slot < 0 || slot >= 16 || !hostPending[slot]) return 0;
        hostPending[slot] = false;
        return hostValue[slot];
    }

    long isrOverruns(long slot) { return slot < 0 || slot >= 16 ? 0 : hostOverrun[slot]; }
    bool irqMasked() { return false; }
}
