// D twin of isr_shim.nim: the runtime's ISR-safe slot under Tuck-facing
// names, and PRIMASK. A hosted build has no interrupts to mask, so
// irqMasked is false there, and the slot is plain memory.
module isr_shim;

version (TuckMetal)
{
    import tuck_rt : tuckIsrPost, tuckIsrTake, tuckIsrOverruns;

    extern (C) uint tuck_irq_masked();

    void isrPost(ptrdiff_t slot, ptrdiff_t value) { tuckIsrPost(slot, value); }
    ptrdiff_t isrTake(ptrdiff_t slot) { return tuckIsrTake(slot); }
    ptrdiff_t isrOverruns(ptrdiff_t slot) { return tuckIsrOverruns(slot); }
    bool irqMasked() { return tuck_irq_masked() != 0; }
}
else
{
    private __gshared ptrdiff_t[16] hostValue;
    private __gshared bool[16] hostPending;
    private __gshared ptrdiff_t[16] hostOverrun;

    void isrPost(ptrdiff_t slot, ptrdiff_t value)
    {
        if (slot < 0 || slot >= 16) return;
        if (hostPending[slot]) { hostOverrun[slot] += 1; return; }
        hostValue[slot] = value;
        hostPending[slot] = true;
    }

    ptrdiff_t isrTake(ptrdiff_t slot)
    {
        if (slot < 0 || slot >= 16 || !hostPending[slot]) return 0;
        hostPending[slot] = false;
        return hostValue[slot];
    }

    ptrdiff_t isrOverruns(ptrdiff_t slot) { return slot < 0 || slot >= 16 ? 0 : hostOverrun[slot]; }
    bool irqMasked() { return false; }
}
