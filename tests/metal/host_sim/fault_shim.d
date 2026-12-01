// D twin of fault_shim.nim: fault injection chosen at build time
// (`-d-version=TuckFaultIsrDrop`, which `tuck sim --fault:isr-drop` passes
// on a board), and two faults to decode.
module fault_shim;

bool faultIsrDrop()
{
    version (TuckFaultIsrDrop) return true;
    else return false;
}

bool faultBitFlip()
{
    version (TuckFaultBitFlip) return true;
    else return false;
}

void faultWrite()
{
    void function() p = null;
    p();
}

void preciseFaultStore()
{
    import core.volatile : volatileStore;
    volatileStore(cast(uint*) 0x40000001, 0xdeadbeef);
}
