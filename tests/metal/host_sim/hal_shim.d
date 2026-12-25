// D host shim for the embedded experiment — twin of hal_shim.nim.
// Same contract as the Nim and Odin versions: no real MMIO, the observable
// lines are the assertion surface for a three-target host run.
module hal_shim;

version (TuckMetal)
{
    // On a board: fixed lines through the board's console, as the Nim
    // shim's freestanding branch.
    import tuck_rt : tuckPuts;

    void ledOn() { tuckPuts("LED ON\n"); }
    void ledOff() { tuckPuts("LED OFF\n"); }
    void delayMs(ptrdiff_t ms) {}
    void regWrite(uint a, uint value) {}
    uint regRead(uint a) { return 0; }
    bool buttonPressed() { return false; }
    bool uartHasByte() { return false; }
    ubyte uartReadByte() { return 0; }
    void uartWriteByte(ubyte b) {}
    void ledSet(ubyte id, bool lit) { tuckPuts(lit ? "LED ON\n" : "LED OFF\n"); }
    void applyState(bool l0, bool l1)
    {
        tuckPuts("STATE l0=");
        tuckPuts(l0 ? "true" : "false");
        tuckPuts(" l1=");
        tuckPuts(l1 ? "true\n" : "false\n");
    }
}
else
{
    import std.stdio : write, writeln;

    void ledOn()
    {
        writeln("LED ON");
    }

    void ledOff()
    {
        writeln("LED OFF");
    }

    void delayMs(ptrdiff_t ms)
    {
        // No wall-clock wait: virtual time is the QEMU loop's job.
    }

    void regWrite(uint a, uint value)
    {
        writeln("REG WRITE ", a, " = ", value);
    }

    uint regRead(uint a)
    {
        return 0;
    }

    bool buttonPressed()
    {
        return false;
    }

    bool uartHasByte()
    {
        return false;
    }

    ubyte uartReadByte()
    {
        return 0;
    }

    void uartWriteByte(ubyte b)
    {
        writeln("UART TX ", b);
    }

    void ledSet(ubyte id, bool lit)
    {
        writeln("LED ", id, lit ? " ON" : " OFF");
    }

    void applyState(bool l0, bool l1)
    {
        writeln("STATE l0=", l0, " l1=", l1);
    }
}
