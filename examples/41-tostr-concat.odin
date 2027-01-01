#+feature dynamic-literals
package main

import rt "./tuckrt"
import tuckˑmodˑconsole "./mod_console"
import tuckˑmodˑstr "./mod_str"
import tuckˑmodˑsys "./mod_sys"

tuckˑtypeˑJar :: struct {
	count: int,
	label: string,
}

tuckˑtypeˑJar_drop :: proc(x: tuckˑtypeˑJar) {
  rt.tuckStrFree(x.label)
}

tuckˑtypeˑJar_eq :: proc(a, b: tuckˑtypeˑJar) -> bool {
  if !(a.count == b.count) { return false }
  if !(a.label == b.label) { return false }
  return true
}

tuckˑfnˑmain :: proc () {
  tuckˑvˑn := 99
  tuckOwnTmp1 := rt.toStr(tuckˑvˑn)
  defer rt.tuckStrFree(tuckOwnTmp1)
  tuckˑvˑs := rt.tuckConcat(tuckOwnTmp1, " bottles")
  defer rt.tuckStrFree(tuckˑvˑs)
  tuckˑmodˑconsole.printLine(tuckˑvˑs)
  tuckOwnTmp2 := rt.toStr(tuckˑvˑn)
  defer rt.tuckStrFree(tuckOwnTmp2)
  tuckˑvˑt := rt.tuckConcat(tuckOwnTmp2, " more")
  defer rt.tuckStrFree(tuckˑvˑt)
  tuckˑmodˑconsole.printLine(tuckˑvˑt)
  tuckˑvˑj := tuckˑtypeˑJar{count = 7, label = rt.tuckStrOwned("jam")}
  defer rt.tuckStrFree(tuckˑvˑj.label)
  tuckˑvˑc := tuckˑvˑj.count
  tuckOwnTmp3 := rt.tuckConcat(tuckˑvˑj.label, ": ")
  defer rt.tuckStrFree(tuckOwnTmp3)
  tuckOwnTmp4 := rt.toStr(tuckˑvˑc)
  defer rt.tuckStrFree(tuckOwnTmp4)
  tuckˑvˑu := rt.tuckConcat(tuckOwnTmp3, tuckOwnTmp4)
  defer rt.tuckStrFree(tuckˑvˑu)
  tuckˑmodˑconsole.printLine(tuckˑvˑu)
  if (tuckˑvˑs == "99 bottles") {
      if (tuckˑvˑu == "jam: 7") {
          tuckˑmodˑsys.exit(0)
      }
  }
  tuckˑmodˑsys.exit(1)
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	tuckˑfnˑmain()
	rt.tuckTrackCheck()
}
