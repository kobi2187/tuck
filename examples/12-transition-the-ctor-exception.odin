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

tuckˑtypeˑSocket :: struct {
	fd: int,
}

tuckˑtypeˑPlayerState_Unloaded :: struct {
	config: tuckˑtypeˑConfig,
}
tuckˑtypeˑPlayerState_Loading :: struct {
	config: tuckˑtypeˑConfig,
	progress: int,
}
tuckˑtypeˑPlayerState_Ready :: struct {
	config: tuckˑtypeˑConfig,
	feed: tuckˑtypeˑFeed,
}
tuckˑtypeˑPlayerState :: union {tuckˑtypeˑPlayerState_Unloaded, tuckˑtypeˑPlayerState_Loading, tuckˑtypeˑPlayerState_Ready}
tuckˑtypeˑPlayerStateKind :: enum { Unloaded, Loading, Ready }
tag_tuckˑtypeˑPlayerState :: proc(v: tuckˑtypeˑPlayerState) -> tuckˑtypeˑPlayerStateKind {
	switch _ in v {
	case tuckˑtypeˑPlayerState_Unloaded: return .Unloaded
	case tuckˑtypeˑPlayerState_Loading: return .Loading
	case tuckˑtypeˑPlayerState_Ready: return .Ready
	}
	return .Unloaded
}

tuckˑtypeˑPlayerState_eq :: proc(a, b: tuckˑtypeˑPlayerState) -> bool {
  if av, aok := a.(tuckˑtypeˑPlayerState_Unloaded); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑPlayerState_Unloaded)
    _ = bv
    if !bok { return false }
    if !tuckˑtypeˑConfig_eq(av.config, bv.config) { return false }
    return true
  }
  if av, aok := a.(tuckˑtypeˑPlayerState_Loading); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑPlayerState_Loading)
    _ = bv
    if !bok { return false }
    if !tuckˑtypeˑConfig_eq(av.config, bv.config) { return false }
    if !(av.progress == bv.progress) { return false }
    return true
  }
  if av, aok := a.(tuckˑtypeˑPlayerState_Ready); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑPlayerState_Ready)
    _ = bv
    if !bok { return false }
    if !tuckˑtypeˑConfig_eq(av.config, bv.config) { return false }
    if !tuckˑtypeˑFeed_eq(av.feed, bv.feed) { return false }
    return true
  }
  return false
}

tuckˑtypeˑPlayerState_is_Unloaded :: proc(x: tuckˑtypeˑPlayerState) -> bool {
  _, ok := x.(tuckˑtypeˑPlayerState_Unloaded)
  return ok
}

tuckˑtypeˑPlayerState_is_Loading :: proc(x: tuckˑtypeˑPlayerState) -> bool {
  _, ok := x.(tuckˑtypeˑPlayerState_Loading)
  return ok
}

tuckˑtypeˑPlayerState_is_Ready :: proc(x: tuckˑtypeˑPlayerState) -> bool {
  _, ok := x.(tuckˑtypeˑPlayerState_Ready)
  return ok
}

tuckˑtypeˑPlayerStateˑconfigˑUnloaded :: proc(x: tuckˑtypeˑPlayerState) -> tuckˑtypeˑConfig {
  #partial switch v in x {
  case tuckˑtypeˑPlayerState_Unloaded: return v.config
  case tuckˑtypeˑPlayerState_Loading: return v.config
  case tuckˑtypeˑPlayerState_Ready: return v.config
  }
  unreachable()
}

tuckˑtypeˑPlayerStateˑconfigˑUnloaded_at :: proc(x: ^tuckˑtypeˑPlayerState) -> ^tuckˑtypeˑConfig {
  #partial switch &v in x^ {
  case tuckˑtypeˑPlayerState_Unloaded: return &v.config
  case tuckˑtypeˑPlayerState_Loading: return &v.config
  case tuckˑtypeˑPlayerState_Ready: return &v.config
  }
  unreachable()
}

tuckˑtypeˑPlayerState_drop :: proc(x: tuckˑtypeˑPlayerState) {
  #partial switch v in x {
  case tuckˑtypeˑPlayerState_Unloaded:
    tuckˑtypeˑConfig_drop(v.config)
  case tuckˑtypeˑPlayerState_Loading:
    tuckˑtypeˑConfig_drop(v.config)
  case tuckˑtypeˑPlayerState_Ready:
    tuckˑtypeˑConfig_drop(v.config)
    tuckˑtypeˑFeed_drop(v.feed)
  }
}
canTransition_tuckˑtypeˑPlayerState :: proc(frm: tuckˑtypeˑPlayerStateKind, to: tuckˑtypeˑPlayerStateKind) -> bool {
	switch frm {
	case .Unloaded: return to == .Loading
	case .Loading: return to == .Ready || to == .Unloaded
	case .Ready: return false
	}
	return false
}
transitionTo_tuckˑtypeˑPlayerState :: proc(self: ^tuckˑtypeˑPlayerState, target: tuckˑtypeˑPlayerState) {
	assert(canTransition_tuckˑtypeˑPlayerState(tag_tuckˑtypeˑPlayerState(self^), tag_tuckˑtypeˑPlayerState(target)), "Invalid transition")
	self^ = target
}

tuckˑtypeˑMqttSession_Disconnected :: struct {}
tuckˑtypeˑMqttSession_Connecting :: struct {
	host: string,
	port: u16,
}
tuckˑtypeˑMqttSession_Connected :: struct {
	socket: tuckˑtypeˑSocket,
	keepalive: u16,
}
tuckˑtypeˑMqttSession_Subscribing :: struct {
	socket: tuckˑtypeˑSocket,
	topic: string,
}
tuckˑtypeˑMqttSession :: union {tuckˑtypeˑMqttSession_Disconnected, tuckˑtypeˑMqttSession_Connecting, tuckˑtypeˑMqttSession_Connected, tuckˑtypeˑMqttSession_Subscribing}
tuckˑtypeˑMqttSessionKind :: enum { Disconnected, Connecting, Connected, Subscribing }
tag_tuckˑtypeˑMqttSession :: proc(v: tuckˑtypeˑMqttSession) -> tuckˑtypeˑMqttSessionKind {
	switch _ in v {
	case tuckˑtypeˑMqttSession_Disconnected: return .Disconnected
	case tuckˑtypeˑMqttSession_Connecting: return .Connecting
	case tuckˑtypeˑMqttSession_Connected: return .Connected
	case tuckˑtypeˑMqttSession_Subscribing: return .Subscribing
	}
	return .Disconnected
}

tuckˑtypeˑMqttSession_eq :: proc(a, b: tuckˑtypeˑMqttSession) -> bool {
  if av, aok := a.(tuckˑtypeˑMqttSession_Disconnected); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑMqttSession_Disconnected)
    _ = bv
    if !bok { return false }
    return true
  }
  if av, aok := a.(tuckˑtypeˑMqttSession_Connecting); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑMqttSession_Connecting)
    _ = bv
    if !bok { return false }
    if !(av.host == bv.host) { return false }
    if !(av.port == bv.port) { return false }
    return true
  }
  if av, aok := a.(tuckˑtypeˑMqttSession_Connected); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑMqttSession_Connected)
    _ = bv
    if !bok { return false }
    if !(av.socket == bv.socket) { return false }
    if !(av.keepalive == bv.keepalive) { return false }
    return true
  }
  if av, aok := a.(tuckˑtypeˑMqttSession_Subscribing); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑMqttSession_Subscribing)
    _ = bv
    if !bok { return false }
    if !(av.socket == bv.socket) { return false }
    if !(av.topic == bv.topic) { return false }
    return true
  }
  return false
}

tuckˑtypeˑMqttSession_is_Disconnected :: proc(x: tuckˑtypeˑMqttSession) -> bool {
  _, ok := x.(tuckˑtypeˑMqttSession_Disconnected)
  return ok
}

tuckˑtypeˑMqttSession_is_Connecting :: proc(x: tuckˑtypeˑMqttSession) -> bool {
  _, ok := x.(tuckˑtypeˑMqttSession_Connecting)
  return ok
}

tuckˑtypeˑMqttSession_is_Connected :: proc(x: tuckˑtypeˑMqttSession) -> bool {
  _, ok := x.(tuckˑtypeˑMqttSession_Connected)
  return ok
}

tuckˑtypeˑMqttSession_is_Subscribing :: proc(x: tuckˑtypeˑMqttSession) -> bool {
  _, ok := x.(tuckˑtypeˑMqttSession_Subscribing)
  return ok
}

tuckˑtypeˑMqttSessionˑsocketˑConnected :: proc(x: tuckˑtypeˑMqttSession) -> tuckˑtypeˑSocket {
  #partial switch v in x {
  case tuckˑtypeˑMqttSession_Connected: return v.socket
  case tuckˑtypeˑMqttSession_Subscribing: return v.socket
  }
  unreachable()
}

tuckˑtypeˑMqttSessionˑsocketˑConnected_at :: proc(x: ^tuckˑtypeˑMqttSession) -> ^tuckˑtypeˑSocket {
  #partial switch &v in x^ {
  case tuckˑtypeˑMqttSession_Connected: return &v.socket
  case tuckˑtypeˑMqttSession_Subscribing: return &v.socket
  }
  unreachable()
}

tuckˑtypeˑMqttSession_drop :: proc(x: tuckˑtypeˑMqttSession) {
  #partial switch v in x {
  case tuckˑtypeˑMqttSession_Connecting:
    rt.tuckStrFree(v.host)
  case tuckˑtypeˑMqttSession_Subscribing:
    rt.tuckStrFree(v.topic)
  }
}
canTransition_tuckˑtypeˑMqttSession :: proc(frm: tuckˑtypeˑMqttSessionKind, to: tuckˑtypeˑMqttSessionKind) -> bool {
	switch frm {
	case .Disconnected: return to == .Connecting
	case .Connecting: return to == .Connected || to == .Disconnected
	case .Connected: return to == .Subscribing
	case .Subscribing: return to == .Connected
	}
	return false
}
transitionTo_tuckˑtypeˑMqttSession :: proc(self: ^tuckˑtypeˑMqttSession, target: tuckˑtypeˑMqttSession) {
	assert(canTransition_tuckˑtypeˑMqttSession(tag_tuckˑtypeˑMqttSession(self^), tag_tuckˑtypeˑMqttSession(target)), "Invalid transition")
	self^ = target
}

tuckˑfnˑmain :: proc () {
  tuckˑvˑconfig := tuckˑtypeˑConfig{url = rt.tuckStrOwned("https://example.com")}
  tuckˑvˑfeed := tuckˑtypeˑFeed{title = rt.tuckStrOwned("Deep Dive")}
  tuckˑvˑp: tuckˑtypeˑPlayerState = tuckˑtypeˑPlayerState_Ready{config = tuckˑvˑconfig, feed = tuckˑvˑfeed}
  defer tuckˑtypeˑPlayerState_drop(tuckˑvˑp)
  tuckˑvˑfresh: tuckˑtypeˑMqttSession = tuckˑtypeˑMqttSession_Disconnected{}
  defer tuckˑtypeˑMqttSession_drop(tuckˑvˑfresh)
  tuckˑvˑsocket := tuckˑtypeˑSocket{fd = 3}
  tuckˑvˑsession: tuckˑtypeˑMqttSession = tuckˑtypeˑMqttSession_Connected{socket = tuckˑvˑsocket, keepalive = u16(60)}
  defer tuckˑtypeˑMqttSession_drop(tuckˑvˑsession)
  return
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	tuckˑfnˑmain()
	rt.tuckTrackCheck()
}
