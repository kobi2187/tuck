#+feature dynamic-literals
package main

import "core:os"
import rt "./tuckrt"
import tuckˑmodˑseq "./mod_seq"

tuckˑtypeˑLogin_Asked :: struct {
	link: int,
	name: string,
}
tuckˑtypeˑLogin_Accepted :: struct {
	link: int,
	name: string,
	user: int,
}
tuckˑtypeˑLogin_Refused :: struct {
	link: int,
}
tuckˑtypeˑLogin :: union {tuckˑtypeˑLogin_Asked, tuckˑtypeˑLogin_Accepted, tuckˑtypeˑLogin_Refused}
tuckˑtypeˑLoginKind :: enum { Asked, Accepted, Refused }
tag_tuckˑtypeˑLogin :: proc(v: tuckˑtypeˑLogin) -> tuckˑtypeˑLoginKind {
	switch _ in v {
	case tuckˑtypeˑLogin_Asked: return .Asked
	case tuckˑtypeˑLogin_Accepted: return .Accepted
	case tuckˑtypeˑLogin_Refused: return .Refused
	}
	return .Asked
}

tuckˑtypeˑLogin_eq :: proc(a, b: tuckˑtypeˑLogin) -> bool {
  if av, aok := a.(tuckˑtypeˑLogin_Asked); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑLogin_Asked)
    _ = bv
    if !bok { return false }
    if !(av.link == bv.link) { return false }
    if !(av.name == bv.name) { return false }
    return true
  }
  if av, aok := a.(tuckˑtypeˑLogin_Accepted); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑLogin_Accepted)
    _ = bv
    if !bok { return false }
    if !(av.link == bv.link) { return false }
    if !(av.name == bv.name) { return false }
    if !(av.user == bv.user) { return false }
    return true
  }
  if av, aok := a.(tuckˑtypeˑLogin_Refused); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑLogin_Refused)
    _ = bv
    if !bok { return false }
    if !(av.link == bv.link) { return false }
    return true
  }
  return false
}

tuckˑtypeˑLogin_is_Asked :: proc(x: tuckˑtypeˑLogin) -> bool {
  _, ok := x.(tuckˑtypeˑLogin_Asked)
  return ok
}

tuckˑtypeˑLogin_is_Accepted :: proc(x: tuckˑtypeˑLogin) -> bool {
  _, ok := x.(tuckˑtypeˑLogin_Accepted)
  return ok
}

tuckˑtypeˑLogin_is_Refused :: proc(x: tuckˑtypeˑLogin) -> bool {
  _, ok := x.(tuckˑtypeˑLogin_Refused)
  return ok
}

tuckˑtypeˑLoginˑlinkˑAsked :: proc(x: tuckˑtypeˑLogin) -> int {
  #partial switch v in x {
  case tuckˑtypeˑLogin_Asked: return v.link
  case tuckˑtypeˑLogin_Accepted: return v.link
  case tuckˑtypeˑLogin_Refused: return v.link
  }
  unreachable()
}

tuckˑtypeˑLoginˑlinkˑAsked_at :: proc(x: ^tuckˑtypeˑLogin) -> ^int {
  #partial switch &v in x^ {
  case tuckˑtypeˑLogin_Asked: return &v.link
  case tuckˑtypeˑLogin_Accepted: return &v.link
  case tuckˑtypeˑLogin_Refused: return &v.link
  }
  unreachable()
}

tuckˑtypeˑLoginˑnameˑAsked :: proc(x: tuckˑtypeˑLogin) -> string {
  #partial switch v in x {
  case tuckˑtypeˑLogin_Asked: return v.name
  case tuckˑtypeˑLogin_Accepted: return v.name
  }
  unreachable()
}

tuckˑtypeˑLoginˑnameˑAsked_at :: proc(x: ^tuckˑtypeˑLogin) -> ^string {
  #partial switch &v in x^ {
  case tuckˑtypeˑLogin_Asked: return &v.name
  case tuckˑtypeˑLogin_Accepted: return &v.name
  }
  unreachable()
}

tuckˑtypeˑLogin_drop :: proc(x: tuckˑtypeˑLogin) {
  #partial switch v in x {
  case tuckˑtypeˑLogin_Asked:
    rt.tuckDrop(v.name)
  case tuckˑtypeˑLogin_Accepted:
    rt.tuckDrop(v.name)
  }
}
canTransition_tuckˑtypeˑLogin :: proc(frm: tuckˑtypeˑLoginKind, to: tuckˑtypeˑLoginKind) -> bool {
	switch frm {
	case .Asked: return to == .Accepted || to == .Refused
	case .Accepted: return false
	case .Refused: return false
	}
	return false
}
transitionTo_tuckˑtypeˑLogin :: proc(self: ^tuckˑtypeˑLogin, target: tuckˑtypeˑLogin) {
	assert(canTransition_tuckˑtypeˑLogin(tag_tuckˑtypeˑLogin(self^), tag_tuckˑtypeˑLogin(target)), "Invalid transition")
	self^ = target
}

tuckˑtypeˑConn_Open :: struct {
	link: int,
}
tuckˑtypeˑConn_Authed :: struct {
	link: int,
	user: int,
}
tuckˑtypeˑConn_Closed :: struct {}
tuckˑtypeˑConn :: union {tuckˑtypeˑConn_Open, tuckˑtypeˑConn_Authed, tuckˑtypeˑConn_Closed}
tuckˑtypeˑConnKind :: enum { Open, Authed, Closed }
tag_tuckˑtypeˑConn :: proc(v: tuckˑtypeˑConn) -> tuckˑtypeˑConnKind {
	switch _ in v {
	case tuckˑtypeˑConn_Open: return .Open
	case tuckˑtypeˑConn_Authed: return .Authed
	case tuckˑtypeˑConn_Closed: return .Closed
	}
	return .Open
}

tuckˑtypeˑConn_eq :: proc(a, b: tuckˑtypeˑConn) -> bool {
  if av, aok := a.(tuckˑtypeˑConn_Open); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑConn_Open)
    _ = bv
    if !bok { return false }
    if !(av.link == bv.link) { return false }
    return true
  }
  if av, aok := a.(tuckˑtypeˑConn_Authed); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑConn_Authed)
    _ = bv
    if !bok { return false }
    if !(av.link == bv.link) { return false }
    if !(av.user == bv.user) { return false }
    return true
  }
  if av, aok := a.(tuckˑtypeˑConn_Closed); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑConn_Closed)
    _ = bv
    if !bok { return false }
    return true
  }
  return false
}

tuckˑtypeˑConn_is_Open :: proc(x: tuckˑtypeˑConn) -> bool {
  _, ok := x.(tuckˑtypeˑConn_Open)
  return ok
}

tuckˑtypeˑConn_is_Authed :: proc(x: tuckˑtypeˑConn) -> bool {
  _, ok := x.(tuckˑtypeˑConn_Authed)
  return ok
}

tuckˑtypeˑConn_is_Closed :: proc(x: tuckˑtypeˑConn) -> bool {
  _, ok := x.(tuckˑtypeˑConn_Closed)
  return ok
}

tuckˑtypeˑConnˑlinkˑOpen :: proc(x: tuckˑtypeˑConn) -> int {
  #partial switch v in x {
  case tuckˑtypeˑConn_Open: return v.link
  case tuckˑtypeˑConn_Authed: return v.link
  }
  unreachable()
}

tuckˑtypeˑConnˑlinkˑOpen_at :: proc(x: ^tuckˑtypeˑConn) -> ^int {
  #partial switch &v in x^ {
  case tuckˑtypeˑConn_Open: return &v.link
  case tuckˑtypeˑConn_Authed: return &v.link
  }
  unreachable()
}

tuckˑtypeˑConn_drop :: proc(x: tuckˑtypeˑConn) {
  #partial switch v in x {
  }
}
canTransition_tuckˑtypeˑConn :: proc(frm: tuckˑtypeˑConnKind, to: tuckˑtypeˑConnKind) -> bool {
	switch frm {
	case .Open: return to == .Authed || to == .Closed
	case .Authed: return to == .Closed
	case .Closed: return false
	}
	return false
}
transitionTo_tuckˑtypeˑConn :: proc(self: ^tuckˑtypeˑConn, target: tuckˑtypeˑConn) {
	assert(canTransition_tuckˑtypeˑConn(tag_tuckˑtypeˑConn(self^), tag_tuckˑtypeˑConn(target)), "Invalid transition")
	self^ = target
}

tuckˑtypeˑSession :: struct {
	conn: tuckˑtypeˑConn,
	said: int,
}

tuckˑfnˑcheckKey :: proc (l: tuckˑtypeˑLogin, key: int) -> tuckˑtypeˑLogin {
  l := l
  defer tuckˑtypeˑLogin_drop(l)
  if (key != 42) {
      return tuckˑtypeˑLogin_Refused{link = l.(tuckˑtypeˑLogin_Asked).link}
  }
  tuckOwnTmp1: tuckˑtypeˑLogin = tuckˑtypeˑLogin_Accepted{link = l.(tuckˑtypeˑLogin_Asked).link, name = l.(tuckˑtypeˑLogin_Asked).name, user = 7}
  (&l.(tuckˑtypeˑLogin_Asked)).name = {}
  return tuckOwnTmp1
}

tuckˑfnˑfinishLogin :: proc (c: tuckˑtypeˑConn, l: tuckˑtypeˑLogin) -> tuckˑtypeˑConn {
  #partial switch tuckˑm0 in l
  {
  case tuckˑtypeˑLogin_Accepted:
      if (tuckˑm0.link != c.(tuckˑtypeˑConn_Open).link) {
          return tuckˑtypeˑConn_Closed{}
      }
      return tuckˑtypeˑConn_Authed{link = c.(tuckˑtypeˑConn_Open).link, user = tuckˑm0.user}
  case: return tuckˑtypeˑConn_Closed{};
  }
  return {}
}

tuckˑfnˑlogin :: proc (c: tuckˑtypeˑConn, key: int) -> tuckˑtypeˑConn {
  #partial switch tuckˑm0 in c
  {
  case tuckˑtypeˑConn_Open:
      tuckˑvˑasked: tuckˑtypeˑLogin = tuckˑtypeˑLogin_Asked{link = tuckˑm0.link, name = rt.tuckStrOwned("ann")}
      tuckˑvˑverdict: tuckˑtypeˑLogin = tuckˑfnˑcheckKey(tuckˑvˑasked, key)
      defer tuckˑtypeˑLogin_drop(tuckˑvˑverdict)
      return tuckˑfnˑfinishLogin(c, tuckˑvˑverdict)
  case: return c;
  }
  return {}
}

tuckˑfnˑsay :: proc (c: tuckˑtypeˑConn, text: string) -> int {
  return rt.tuckArith(c.(tuckˑtypeˑConn_Authed).user, tuckˑmodˑseq.len(text), .Add, .Trap, "int")
}

tuckˑobjectˑServer :: struct {
	waiting: [dynamic]rt.TuckResult(tuckˑtypeˑSession),
	active: [dynamic]tuckˑtypeˑSession,
}

tuckˑobjectˑServerˑadmit :: proc (self: ^tuckˑobjectˑServer, i: int, key: int) -> bool {
  tuckˑvˑs := tuckˑmodˑseq.takeOut(self^.waiting, i)
  if !(tuckˑvˑs.status == .Ok) {
      return false
  }
  tuckˑvˑs.value.conn = tuckˑfnˑlogin(tuckˑvˑs.value.conn, key)
  #partial switch tuckˑm0 in tuckˑvˑs.value.conn
  {
  case tuckˑtypeˑConn_Authed:
      rt.tuckPush(&self^.active, tuckˑvˑs.value)
      return true
  case:
      _ = tuckˑvˑs
      return false
  }
  return {}
}


tuckˑfnˑmain :: proc () -> int {
  tuckˑvˑa: tuckˑtypeˑConn = tuckˑtypeˑConn_Open{link = 1}
  tuckˑvˑb: tuckˑtypeˑConn = tuckˑtypeˑConn_Open{link = 2}
  tuckˑvˑsa := tuckˑtypeˑSession{conn = tuckˑvˑa, said = 0}
  tuckˑvˑsb := tuckˑtypeˑSession{conn = tuckˑvˑb, said = 0}
  tuckˑvˑs := tuckˑobjectˑServer{waiting = rt.tuckSeqFrom([2]rt.TuckResult(tuckˑtypeˑSession){rt.TuckResult(tuckˑtypeˑSession){status = .Ok, value = tuckˑvˑsa}, rt.TuckResult(tuckˑtypeˑSession){status = .Ok, value = tuckˑvˑsb}}), active = [dynamic]tuckˑtypeˑSession{}}
  defer rt.tuckDrop(tuckˑvˑs)
  tuckˑvˑwrong := tuckˑobjectˑServerˑadmit(&tuckˑvˑs, 0, 9)
  tuckˑvˑright := tuckˑobjectˑServerˑadmit(&tuckˑvˑs, 1, 42)
  tuckˑvˑagain := tuckˑobjectˑServerˑadmit(&tuckˑvˑs, 1, 42)
  tuckˑvˑscore := 0
  if (tuckˑvˑright && (!tuckˑvˑwrong && !tuckˑvˑagain)) {
      tuckˑvˑscore = 10
  }
  tuckˑvˑwho := rt.tuckAt(tuckˑvˑs.active, 0)
  #partial switch tuckˑm0 in tuckˑvˑwho.conn
  {
  case tuckˑtypeˑConn_Authed: tuckˑvˑscore = rt.tuckArith(tuckˑvˑscore, tuckˑfnˑsay(tuckˑvˑwho.conn, "hi!"), .Add, .Trap, "int");
  case: tuckˑvˑscore = 1;
  }
  return rt.tuckArith(tuckˑvˑscore, len(tuckˑvˑs.waiting), .Add, .Trap, "int")
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	mainRc := tuckˑfnˑmain()
	rt.tuckTrackCheck()
	os.exit(mainRc)
}
