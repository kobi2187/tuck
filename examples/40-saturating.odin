#+feature dynamic-literals
package main

import "core:os"

tuckˑtypeˑSafeRPM :: distinct u16

tuckˑfnˑmain :: proc () -> int {
  tuckˑvˑover := tuckˑtypeˑSafeRPM(u16(65535))
  tuckˑvˑok := tuckˑtypeˑSafeRPM(1200)
  if (tuckˑvˑover == tuckˑtypeˑSafeRPM(65535)) {
      if (tuckˑvˑok == tuckˑtypeˑSafeRPM(1200)) {
          return 0
      }
      return 2
  }
  return 1
}

main :: proc() {
	mainRc := tuckˑfnˑmain()
	os.exit(mainRc)
}
