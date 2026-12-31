## Guarded buffers for the Nim backend: the binding of
## compiler/tuckrt_c/tuck_region.c, which says how a region is laid out.
## Imported by a module that declares a C fn taking a `BufRead` or a
## `BufWrite` (compiler/extern_bufs.nim); its wrapper is all that calls these.
{.compile: "tuckrt_c/tuck_region.c".}

type
  TuckRegion* {.bycopy.} = object
    base: pointer
    start*: ptr uint8   ## the bytes; the pages around them are unmapped
    size*: int64
    mapped: int64

proc tkRegionIn(p: pointer, n: int64, fn, buf: cstring): TuckRegion {.importc: "tk_region_in", cdecl.}
proc tkRegionOut(n: int64, fn, buf: cstring): TuckRegion {.importc: "tk_region_out", cdecl.}
proc tkRegionFits(r: TuckRegion, length: uint64): cint {.importc: "tk_region_fits", cdecl.}
proc tuckRegionDrop*(r: TuckRegion) {.importc: "tk_region_drop", cdecl.}

proc tuckRegionIn*(bytes: seq[uint8], fn, buf: cstring): TuckRegion =
  ## A copy of `bytes`, in read-only pages: what C reads. `fn` and `buf`
  ## (literals) name it in the message a fault in its pages gives.
  tkRegionIn(if bytes.len > 0: bytes[0].unsafeAddr else: nil, bytes.len.int64, fn, buf)

proc tuckRegionOut*(room: int, fn, buf: cstring): TuckRegion =
  ## Zeroed room for `room` bytes: what C writes.
  tkRegionOut(room.int64, fn, buf)

proc tuckRegionTake*(r: TuckRegion, length: uint64): seq[uint8] =
  ## The `length` bytes C wrote, copied out, or none when that length does
  ## not fit the room it was given.
  if tkRegionFits(r, length) == 0: return @[]
  result = newSeq[uint8](length.int)
  if length > 0: copyMem(result[0].addr, r.start, length.int)
