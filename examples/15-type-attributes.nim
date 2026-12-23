{.experimental: "codeReordering".}
import "../compiler/tuck_rt"

type tuckˑtypeˑEthernetFrame* = object
  dst*: array[6, uint8]
  src*: array[6, uint8]
  ethertype*: uint16

type tuckˑtypeˑTemperature* = object
  celsius*: float32

proc validate*(self: tuckˑtypeˑTemperature) =
  when not defined(tuckNoInvariants):
    if not ((self.celsius >= -273.15'f32)): tuckInvariantFailed("celsius >= -273.15", "Temperature")

type tuckˑactorˑUartDriver* = ref object
  discard

let tuckˑactorˑUartDriverSingleton* = tuckˑactorˑUartDriver()


proc tuckˑfnˑreadSensor*[T0](p0: T0): TuckResult[tuple[value: uint16]] =
  tuckPending("readSensor", false, true)
  result.status = tsErr
  result.err = errCode("NotImplemented")

