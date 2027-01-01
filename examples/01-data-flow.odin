#+feature dynamic-literals
package main

import rt "./tuckrt"
import tuckˑmodˑshapes_01_data_flow "./mod_shapes_01_data_flow"
import tuckˑmodˑtime "./mod_time"

tuck_unhandled :: proc(code: u32, site: string) {
	rt.tuckReportUnhandled(code, site)
}
@(init)
tuck_register_unhandled :: proc "contextless" () {
	rt.tuckUnhandledHook = tuck_unhandled
}

tuckˑfnˑfetch :: proc(p0: $T0) -> tuckˑmodˑshapes_01_data_flow.TRec_hasNew_episodes_metadata(bool, int, string) {
	rt.tuckPending("fetch", true, false)
	return {}
}

tuckˑfnˑparse :: proc(p0: $T0, p1: $T1, p2: $T2) -> tuckˑmodˑshapes_01_data_flow.TRec_episodes(int) {
	rt.tuckPending("parse", true, false)
	return {}
}

tuckˑfnˑselectEpisodes :: proc(p0: $T0) -> tuckˑmodˑshapes_01_data_flow.TRec_episodes(int) {
	rt.tuckPending("selectEpisodes", true, false)
	return {}
}

tuckˑfnˑprocess :: proc(p0: $T0) {
	rt.tuckPending("process", true, false)
}

tuckˑfnˑlog :: proc(p0: $T0) {
	rt.tuckPending("log", true, false)
}

tuckˑfnˑplayTrack :: proc(p0: $T0, p1: $T1, p2: $T2) {
	rt.tuckPending("playTrack", true, false)
}


tuckˑfnˑmain :: proc () {
  tuckˑvˑrequest := tuckˑmodˑshapes_01_data_flow.TRec_url_timeout(string, tuckˑmodˑtime.tuckˑtypeˑMilliseconds){url = rt.tuckStrOwned("example.com"), timeout = tuckˑmodˑtime.tuckˑfnˑms(u32(5))}
  defer rt.tuckStrFree(tuckˑvˑrequest.url)
  tuckOwnTmp1 := tuckˑfnˑfetch(tuckˑvˑrequest.url)
  defer rt.tuckStrFree(tuckOwnTmp1.metadata)
  tuckˑvˑresponse := tuckˑfnˑselectEpisodes(tuckˑfnˑparse(tuckOwnTmp1.hasNew, tuckOwnTmp1.episodes, tuckOwnTmp1.metadata))
  _ = tuckˑvˑresponse
  tuckˑvˑfeed := tuckˑfnˑfetch("https://example.com/feed")
  defer rt.tuckStrFree(tuckˑvˑfeed.metadata)
  if tuckˑvˑfeed.hasNew {
      tuckˑfnˑprocess(tuckˑvˑfeed.episodes)
  } else {
      tuckˑfnˑlog(tuckˑvˑfeed.metadata)
  }
  tuckˑvˑexternalTrack := tuckˑmodˑshapes_01_data_flow.TRec_trackId_title_durationMs(int, string, int){trackId = 101, title = rt.tuckStrOwned("Deep Dive"), durationMs = 212000}
  tuckˑvˑnormalizedTrack := tuckˑmodˑshapes_01_data_flow.TRec_id_name_length(int, string, int){id = tuckˑvˑexternalTrack.trackId, name = tuckˑvˑexternalTrack.title, length = tuckˑvˑexternalTrack.durationMs}
  defer rt.tuckStrFree(tuckˑvˑnormalizedTrack.name)
  tuckˑfnˑplayTrack(tuckˑvˑnormalizedTrack.id, tuckˑvˑnormalizedTrack.name, tuckˑvˑnormalizedTrack.length)
  return
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	tuckˑfnˑmain()
	rt.tuckTrackCheck()
}
