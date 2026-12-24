## A CONSUMED RECORD THAT COMES BACK IS PASSED BY REFERENCE (compiler/by_ref).
##
## `w = {w: w, by: 1} bump` hands a record over and takes the new one back.
## Where the body only threads what it was given, it updates the caller's
## record in place. These programs hold it to value semantics: a copy taken
## before a call never changes, and a body that returns something else on one
## path keeps the ordinary form.

import ../harness

const Types = """
import seq

type W:
  xs: Seq[int]
  ys: Seq[int]
  n: int
  tag: str

type Step:
  w: W
  next: int
  done: bool

fn make({n: int}) -> W:
  return {xs: [n, n], ys: [], n: n, tag: "t"} W

fn bump({w: W, by: int}) -> W:
  var v = w
  v.n = v.n + by
  v.xs = {items: v.xs, value: by} push
  let u = v
  return u

"""

proc run*(t: var T) =
  ## Registers what gets a reference form, what must not, and that every form
  ## computes what the values would.
  t.src Types & """
fn walk({w: W, i: int}) -> Step:
  if i == 0:
    return {w: w, next: w.n, done: true} Step
  let v = {w: w, by: i} bump
  return {w: v, i: i - 1} walk

fn many({w: W}) -> W:
  var v = w
  for i in 0 ..< 3:
    let s = {w: v, i: i} walk
    v = s.w
    if s.done:
      v.n = v.n + s.next % 5
  return v

fn main() -> int:
  var w = {n: 1} make
  w = {w: w, by: 2} bump
  let before = w
  w = {w: w} many
  let t = {w: w, i: 1} walk
  w = t.w
  return before.n * 10 + before.xs.len + t.next * 2 + w.xs.len
"""
  t.hostRuns "a threaded record is updated in place, through renames, a loop and a recursion", 70
  t.odinTracked "...and nothing leaks or is freed twice", 70
  t.emits "Nim: the body takes the record by reference", r"bump_ref\*\(w: var "
  t.emitsOdin "Odin: ...by pointer", r"bump_ref :: proc ?\(w: \^"
  t.emitsD "D: ...by ref", r"bump_ref\(ref "
  t.emits "a result's other fields come back beside it", r"walk_ref\*\(.*next: var int, .*done: var bool\)"

  t.src Types & """
fn maybeFresh({w: W, c: bool}) -> W:
  if c:
    return {n: 7} make
  var v = w
  v.n = v.n + 1
  return v

fn viaFresh({w: W, c: bool}) -> W:
  let v = {w: w, by: 2} bump
  return {w: v, c: c} maybeFresh

fn overwritten({w: W}) -> W:
  var v = {w: w, by: 1} bump
  v = {n: 3} make
  return v

fn main() -> int:
  var w = {n: 1} make
  w = {w: w, c: false} viaFresh
  let kept = w
  w = {w: w, c: true} viaFresh
  let seven = w.n
  w = {w: w} overwritten
  return kept.n * 10 + seven + w.n + kept.xs.len
"""
  t.hostRuns "a fn that returns another record on some path is called by value", 53
  t.odinTracked "...and drops the one it was given", 53
  t.omits "...so it has no reference form", "maybeFresh_ref|viaFresh_ref|overwritten_ref"

  t.src Types & """
fn keeps({w: W}) -> Step:
  let old = w
  var v = w
  v.n = v.n + 100
  v.xs[0] = 9
  return {w: v, next: old.n + old.xs[0], done: false} Step

fn addAll({w: W, items: Seq[int]}) -> W:
  var v = w
  for x in items:
    v.xs = {items: v.xs, value: x} push
  return v

fn whole({s: Step}) -> int:
  return s.next + s.w.xs.len

fn main() -> int:
  var w = {n: 1} make
  let k = {w: w} keeps
  w = {w: w, items: w.xs} addAll
  w = {w: w, items: w.xs} addAll
  return {s: k} whole * 10 + w.xs.len + w.xs[0] + k.w.xs[0]
"""
  t.hostRuns "a copy taken inside the body, or an argument read from the record, is its own", 58
  t.odinTracked "...and each is freed once", 58

  t.finish()
