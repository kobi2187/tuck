# compiler/tree_clone.nim
#
# A TREE OF ONE'S OWN. Each backend lowers its own copy of the checked program.
#
# Nim's `deepCopy` made it, and grew with the square of the program: the table
# it keeps of what it has copied hashes an address by its high bits, so nodes
# allocated side by side all land on one slot, and it walks past them for each.
# Copying was two thirds of `tuck c` on a long function.
#
# Same meaning: every `ref` reached is copied once, so two places that shared
# a node share its copy.
import std/[tables, hashes]

type
  Address* = distinct pointer
  Seen* = Table[Address, pointer]
    ## an original's address -> its copy's

proc hash*(a: Address): Hash =
  ## Neighbours land far apart (Fibonacci hashing).
  cast[Hash]((cast[uint64](a) shr 4) * 0x9E3779B97F4A7C15'u64 shr 20)

proc `==`*(a, b: Address): bool {.borrow.}

proc own[T](x: var T, seen: var Seen)

proc ownRef[T](x: var T, seen: var Seen) =
  ## `x` becomes the copy of what it refers to, made here if it is the first
  ## to lead there.
  if x == nil: return
  let was = Address(cast[pointer](x))
  if was in seen:
    x = cast[T](seen[was])
    return
  var fresh: T
  new(fresh)
  fresh[] = x[]
  seen[was] = cast[pointer](fresh)       # first: a tree may lead back to it
  x = fresh
  own(fresh[], seen)

proc own[T](x: var T, seen: var Seen) =
  ## Every `ref` under `x` becomes the copy's own.
  when T is ref: ownRef(x, seen)
  elif T is Table:
    for v in x.mvalues: own(v, seen)
  elif T is seq or T is array:
    for item in x.mitems: own(item, seen)
  elif T is object or T is tuple:
    for part in fields(x):
      when part isnot (enum or SomeNumber or bool or string): own(part, seen)

proc clone*[T](x: T, seen: var Seen): T =
  ## `x` with every node under it copied, `seen` holding what already is: two
  ## trees copied with one `seen` share in the copy what they shared before.
  result = x
  own(result, seen)

proc clone*[T](x: T): T =
  var seen: Seen
  clone(x, seen)
