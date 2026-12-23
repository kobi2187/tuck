module _15_type_attributes;

import rt = tuck_rt;

struct TRec_value(T_value) {
    T_value value;
}

struct tuckˑtypeˑEthernetFrame {
    ubyte[6] dst;
    ubyte[6] src;
    ushort ethertype;
}

struct tuckˑtypeˑTemperature {
    float celsius;
}

void validate_tuckˑtypeˑTemperature(tuckˑtypeˑTemperature self)
{
    version (tuckNoInvariants) {} else
    {
        if (!((self.celsius >= -273.15)))
            rt.tuckInvariantFailed("celsius >= -273.15", "Temperature");
    }
}

tuckˑtypeˑTemperature __validated_tuckˑtypeˑTemperature(tuckˑtypeˑTemperature v)
{
    validate_tuckˑtypeˑTemperature(v);
    return v;
}

struct tuckˑactorˑUartDriver {
    // no state
}

__gshared tuckˑactorˑUartDriver tuckˑactorˑUartDriverSingleton;


rt.TuckResult!(TRec_value!(ushort)) tuckˑfnˑreadSensor(T0)(T0 p0) {
    rt.tuckPending("readSensor", false, true);
    typeof(return) r;
    r.status = rt.TuckStatus.Err;
    r.err = 0x29C502AA /* NotImplemented */;
    return r;
}

