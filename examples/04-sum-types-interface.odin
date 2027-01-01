#+feature dynamic-literals
package main

import rt "./tuckrt"

tuckˑtypeˑConfig :: struct {
	url: string,
}

tuckˑtypeˑConfig_drop :: proc(x: tuckˑtypeˑConfig) {
  rt.tuckStrFree(x.url)
}

tuckˑtypeˑConfig_eq :: proc(a, b: tuckˑtypeˑConfig) -> bool {
  if !(a.url == b.url) { return false }
  return true
}

tuckˑtypeˑFeed :: struct {
	title: string,
}

tuckˑtypeˑFeed_drop :: proc(x: tuckˑtypeˑFeed) {
  rt.tuckStrFree(x.title)
}

tuckˑtypeˑFeed_eq :: proc(a, b: tuckˑtypeˑFeed) -> bool {
  if !(a.title == b.title) { return false }
  return true
}

tuckˑtypeˑAudioPlayer :: struct {
	volume: int,
}

tuckˑtypeˑNetworkClient :: struct {
	timeout: u32,
}

tuckˑtypeˑEpisode :: struct {
	name: string,
}

tuckˑtypeˑEpisode_drop :: proc(x: tuckˑtypeˑEpisode) {
  rt.tuckStrFree(x.name)
}

tuckˑtypeˑEpisode_eq :: proc(a, b: tuckˑtypeˑEpisode) -> bool {
  if !(a.name == b.name) { return false }
  return true
}

tuckˑtypeˑPair :: struct {
	key: string,
	val: string,
}

tuckˑtypeˑPair_drop :: proc(x: tuckˑtypeˑPair) {
  rt.tuckStrFree(x.key)
  rt.tuckStrFree(x.val)
}

tuckˑtypeˑPair_eq :: proc(a, b: tuckˑtypeˑPair) -> bool {
  if !(a.key == b.key) { return false }
  if !(a.val == b.val) { return false }
  return true
}

tuckˑtypeˑPodcastPlayerLifecycle_Unloaded :: struct {
	config: tuckˑtypeˑConfig,
}
tuckˑtypeˑPodcastPlayerLifecycle_Loading :: struct {
	config: tuckˑtypeˑConfig,
	progress: int,
}
tuckˑtypeˑPodcastPlayerLifecycle_Ready :: struct {
	config: tuckˑtypeˑConfig,
	feed: tuckˑtypeˑFeed,
	audio: tuckˑtypeˑAudioPlayer,
}
tuckˑtypeˑPodcastPlayerLifecycle_Error :: struct {
	config: tuckˑtypeˑConfig,
	reason: string,
}
tuckˑtypeˑPodcastPlayerLifecycle :: union {tuckˑtypeˑPodcastPlayerLifecycle_Unloaded, tuckˑtypeˑPodcastPlayerLifecycle_Loading, tuckˑtypeˑPodcastPlayerLifecycle_Ready, tuckˑtypeˑPodcastPlayerLifecycle_Error}

tuckˑtypeˑPodcastPlayerLifecycle_eq :: proc(a, b: tuckˑtypeˑPodcastPlayerLifecycle) -> bool {
  if av, aok := a.(tuckˑtypeˑPodcastPlayerLifecycle_Unloaded); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑPodcastPlayerLifecycle_Unloaded)
    _ = bv
    if !bok { return false }
    if !tuckˑtypeˑConfig_eq(av.config, bv.config) { return false }
    return true
  }
  if av, aok := a.(tuckˑtypeˑPodcastPlayerLifecycle_Loading); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑPodcastPlayerLifecycle_Loading)
    _ = bv
    if !bok { return false }
    if !tuckˑtypeˑConfig_eq(av.config, bv.config) { return false }
    if !(av.progress == bv.progress) { return false }
    return true
  }
  if av, aok := a.(tuckˑtypeˑPodcastPlayerLifecycle_Ready); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑPodcastPlayerLifecycle_Ready)
    _ = bv
    if !bok { return false }
    if !tuckˑtypeˑConfig_eq(av.config, bv.config) { return false }
    if !tuckˑtypeˑFeed_eq(av.feed, bv.feed) { return false }
    if !(av.audio == bv.audio) { return false }
    return true
  }
  if av, aok := a.(tuckˑtypeˑPodcastPlayerLifecycle_Error); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑPodcastPlayerLifecycle_Error)
    _ = bv
    if !bok { return false }
    if !tuckˑtypeˑConfig_eq(av.config, bv.config) { return false }
    if !(av.reason == bv.reason) { return false }
    return true
  }
  return false
}

tuckˑtypeˑPodcastPlayerLifecycle_is_Unloaded :: proc(x: tuckˑtypeˑPodcastPlayerLifecycle) -> bool {
  _, ok := x.(tuckˑtypeˑPodcastPlayerLifecycle_Unloaded)
  return ok
}

tuckˑtypeˑPodcastPlayerLifecycle_is_Loading :: proc(x: tuckˑtypeˑPodcastPlayerLifecycle) -> bool {
  _, ok := x.(tuckˑtypeˑPodcastPlayerLifecycle_Loading)
  return ok
}

tuckˑtypeˑPodcastPlayerLifecycle_is_Ready :: proc(x: tuckˑtypeˑPodcastPlayerLifecycle) -> bool {
  _, ok := x.(tuckˑtypeˑPodcastPlayerLifecycle_Ready)
  return ok
}

tuckˑtypeˑPodcastPlayerLifecycle_is_Error :: proc(x: tuckˑtypeˑPodcastPlayerLifecycle) -> bool {
  _, ok := x.(tuckˑtypeˑPodcastPlayerLifecycle_Error)
  return ok
}

tuckˑtypeˑPodcastPlayerLifecycleˑconfigˑUnloaded :: proc(x: tuckˑtypeˑPodcastPlayerLifecycle) -> tuckˑtypeˑConfig {
  #partial switch v in x {
  case tuckˑtypeˑPodcastPlayerLifecycle_Unloaded: return v.config
  case tuckˑtypeˑPodcastPlayerLifecycle_Loading: return v.config
  case tuckˑtypeˑPodcastPlayerLifecycle_Ready: return v.config
  case tuckˑtypeˑPodcastPlayerLifecycle_Error: return v.config
  }
  unreachable()
}

tuckˑtypeˑPodcastPlayerLifecycleˑconfigˑUnloaded_at :: proc(x: ^tuckˑtypeˑPodcastPlayerLifecycle) -> ^tuckˑtypeˑConfig {
  #partial switch &v in x^ {
  case tuckˑtypeˑPodcastPlayerLifecycle_Unloaded: return &v.config
  case tuckˑtypeˑPodcastPlayerLifecycle_Loading: return &v.config
  case tuckˑtypeˑPodcastPlayerLifecycle_Ready: return &v.config
  case tuckˑtypeˑPodcastPlayerLifecycle_Error: return &v.config
  }
  unreachable()
}

tuckˑtypeˑPodcastPlayerLifecycle_drop :: proc(x: tuckˑtypeˑPodcastPlayerLifecycle) {
  #partial switch v in x {
  case tuckˑtypeˑPodcastPlayerLifecycle_Unloaded:
    tuckˑtypeˑConfig_drop(v.config)
  case tuckˑtypeˑPodcastPlayerLifecycle_Loading:
    tuckˑtypeˑConfig_drop(v.config)
  case tuckˑtypeˑPodcastPlayerLifecycle_Ready:
    tuckˑtypeˑConfig_drop(v.config)
    tuckˑtypeˑFeed_drop(v.feed)
  case tuckˑtypeˑPodcastPlayerLifecycle_Error:
    tuckˑtypeˑConfig_drop(v.config)
    rt.tuckStrFree(v.reason)
  }
}

// interface Storable: no satisfying types

tuckˑfnˑloadEpisode :: proc (self: tuckˑobjectˑPodcastApp, episode: tuckˑtypeˑEpisode) -> tuckˑobjectˑPodcastApp {
  return self
}

tuckˑfnˑstartAudio :: proc (self: tuckˑobjectˑPodcastApp) {
  return
}

tuckˑobjectˑPodcastApp :: struct {
	volume: int,
	timeout: u32,
}

tuckˑobjectˑPodcastAppˑsetMany :: proc (self: tuckˑobjectˑPodcastApp, pairs: [dynamic]tuckˑtypeˑPair) -> rt.TuckResult(rt.TuckUnit) {
  rt.tuckPending("setMany", false, true)
  return rt.terr(rt.TuckUnit, 0x29C502AA /* NotImplemented */)
}

tuckˑobjectˑPodcastAppˑplay :: proc (self: ^tuckˑobjectˑPodcastApp, episode: tuckˑtypeˑEpisode) {
  tuckChain1 := self^
  tuckChain1 = tuckˑfnˑloadEpisode(tuckChain1, episode)
  tuckˑfnˑstartAudio(tuckChain1)
}


main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	rt.tuckTrackCheck()
}
