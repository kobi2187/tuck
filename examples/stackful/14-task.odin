#+feature dynamic-literals
package main

import rt "./tuckrt"
import tuckˑmodˑhttp "./mod_http"
import tuckˑmodˑshapes_14_task "./mod_shapes_14_task"

tuckˑtypeˑFeed :: struct {
	episodes: int,
}

tuckˑfnˑparse :: proc(p0: $T0) -> tuckˑmodˑshapes_14_task.TRec_feed(tuckˑtypeˑFeed) {
	rt.tuckPending("parse", false, true)
	return {}
}


tuckˑtaskˑfetchFeed :: proc(url: string) -> rt.TuckResult(tuckˑmodˑshapes_14_task.TRec_feed(tuckˑtypeˑFeed)) {
  defer rt.tuckStrFree(url)
  rt.tuckTurn()
  tuckˑvˑresp := tuckˑmodˑhttp.tuckˑfnˑget(url)
  defer { rt.tuckStrFree(tuckˑvˑresp.value.body) }
  if (tuckˑvˑresp.status == .Ok) {
      return rt.tok(tuckˑfnˑparse(tuckˑvˑresp.value.body))
  }
  return rt.terr(tuckˑmodˑshapes_14_task.TRec_feed(tuckˑtypeˑFeed), u32(tuckˑvˑresp.err))
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	rt.tuckAsyncInit()
	rt.tuckRun()
	rt.tuckTrackCheck()
}
