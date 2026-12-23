{.experimental: "codeReordering".}
import "../../compiler/tuck_rt"

type tuckˑtypeˑHttpError* = enum Unreachable, BadStatus

proc tuckˑfnˑget*[T0](p0: T0): TuckResult[tuple[body: string]] =
  tuckPending("get", false, true)
  result.status = tsErr
  result.err = errCode("NotImplemented")


