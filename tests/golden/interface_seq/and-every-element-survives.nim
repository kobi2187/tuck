{.experimental: "codeReordering".}

proc `==`*(a, b: Animal): bool {.noSideEffect.}

proc tuckˑfnˑmakeMany*(): seq[Animal]
proc tuckˑfnˑtotal*(xs: seq[Animal]): int
proc tuckˑfnˑmain*(): int
proc tuckˑobjectˑDogˑnoise*(self: tuckˑobjectˑDog): int
proc tuckˑobjectˑCatˑnoise*(self: tuckˑobjectˑCat): int

type tuckˑobjectˑDog* = object
  name*: string

type tuckˑobjectˑCat* = object
  lives*: int

type AnimalTag* = enum Animal_is_tuckˑobjectˑCat, Animal_is_tuckˑobjectˑDog

type Animal* = object
  case tag*: AnimalTag
  of Animal_is_tuckˑobjectˑCat: tuckˑobjectˑCatVal*: tuckˑobjectˑCat
  of Animal_is_tuckˑobjectˑDog: tuckˑobjectˑDogVal*: tuckˑobjectˑDog

proc tuckDrop*(x: var Animal) =
  case x.tag
  of Animal_is_tuckˑobjectˑCat: tuckDrop(x.tuckˑobjectˑCatVal)
  of Animal_is_tuckˑobjectˑDog: tuckDrop(x.tuckˑobjectˑDogVal)

proc `==`*(a, b: Animal): bool {.noSideEffect.} =
  if a.tag != b.tag: return false
  case a.tag
  of Animal_is_tuckˑobjectˑCat: a.tuckˑobjectˑCatVal == b.tuckˑobjectˑCatVal
  of Animal_is_tuckˑobjectˑDog: a.tuckˑobjectˑDogVal == b.tuckˑobjectˑDogVal

proc tuckˑobjectˑDogˑnoise*(self: tuckˑobjectˑDog): int =
  return 1


proc tuckˑobjectˑCatˑnoise*(self: tuckˑobjectˑCat): int =
  return 41


proc tuckˑfnˑmakeMany*(): seq[Animal] =
  var tuckˑvˑd = tuckˑobjectˑDog(name: tuckCopy("rex"))
  var tuckˑvˑc = tuckˑobjectˑCat(lives: 9)
  return @[Animal(tag: Animal_is_tuckˑobjectˑDog, tuckˑobjectˑDogVal: tuckMove(tuckˑvˑd)), Animal(tag: Animal_is_tuckˑobjectˑCat, tuckˑobjectˑCatVal: tuckˑvˑc)]

proc tuckˑfnˑtotal*(xs: seq[Animal]): int =
  var tuckˑvˑs = 0
  for tuckˑvˑa in tuckItems(xs):
    if true:
      tuckˑvˑs = tuckArith(tuckˑvˑs, (block:
        case tuckˑvˑa.tag
        of Animal_is_tuckˑobjectˑCat:
          template tmp: untyped {.used.} = tuckˑvˑa.tuckˑobjectˑCatVal
          tuckˑobjectˑCatˑnoise(tmp)
        of Animal_is_tuckˑobjectˑDog:
          template tmp: untyped {.used.} = tuckˑvˑa.tuckˑobjectˑDogVal
          tuckˑobjectˑDogˑnoise(tmp)), ovAdd, ovTrap, "int")
  return tuckˑvˑs

proc tuckˑfnˑmain*(): int =
  var tuckOwnTmp1 = tuckˑfnˑmakeMany()
  defer: tuckDrop(tuckOwnTmp1)
  return tuckˑfnˑtotal(tuckOwnTmp1)

