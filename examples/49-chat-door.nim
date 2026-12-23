{.experimental: "codeReordering".}
import "../compiler/tuck_rt"
import seq as tuckˑmodˑseq

proc `==`*(a, b: tuckˑtypeˑLogin): bool {.noSideEffect.}
proc tuckDrop*(x: var tuckˑtypeˑLogin)
proc `==`*(a, b: tuckˑtypeˑConn): bool {.noSideEffect.}
proc tuckDrop*(x: var tuckˑtypeˑConn)

proc tuckˑfnˑcheckKey*(l: tuckˑtypeˑLogin, key: int): tuckˑtypeˑLogin
proc tuckˑfnˑfinishLogin*(c: tuckˑtypeˑConn, l: tuckˑtypeˑLogin): tuckˑtypeˑConn
proc tuckˑfnˑlogin*(c: tuckˑtypeˑConn, key: int): tuckˑtypeˑConn
proc tuckˑfnˑsay*(c: tuckˑtypeˑConn, text: string): int
proc tuckˑfnˑmain*(): int
proc tuckˑobjectˑServerˑadmit*(self: var tuckˑobjectˑServer, i: int, key: int): bool

type
  tuckˑtypeˑLoginKind* = enum Asked, Accepted, Refused
  tuckˑtypeˑLogin_Asked* = object
    link*: int
    name*: string
  tuckˑtypeˑLogin_Accepted* = object
    link*: int
    name*: string
    user*: int
  tuckˑtypeˑLogin_Refused* = object
    link*: int
  tuckˑtypeˑLogin* = object
    case kind*: tuckˑtypeˑLoginKind
    of Asked: tuckˑvariantˑasked*: tuckˑtypeˑLogin_Asked
    of Accepted: tuckˑvariantˑaccepted*: tuckˑtypeˑLogin_Accepted
    of Refused: tuckˑvariantˑrefused*: tuckˑtypeˑLogin_Refused

proc `==`*(a, b: tuckˑtypeˑLogin): bool {.noSideEffect.} =
  if a.kind != b.kind: return false
  case a.kind
  of Asked: a.tuckˑvariantˑasked == b.tuckˑvariantˑasked
  of Accepted: a.tuckˑvariantˑaccepted == b.tuckˑvariantˑaccepted
  of Refused: a.tuckˑvariantˑrefused == b.tuckˑvariantˑrefused

proc tuckDrop*(x: var tuckˑtypeˑLogin) =
  case x.kind
  of Asked: tuckDrop(x.tuckˑvariantˑasked)
  of Accepted: tuckDrop(x.tuckˑvariantˑaccepted)
  of Refused: tuckDrop(x.tuckˑvariantˑrefused)

proc tuckˑtypeˑLoginˑlinkˑAsked*(x: tuckˑtypeˑLogin): lent int {.inline.} =
  case x.kind
  of Asked: result = x.tuckˑvariantˑasked.link
  of Accepted: result = x.tuckˑvariantˑaccepted.link
  of Refused: result = x.tuckˑvariantˑrefused.link

proc tuckˑtypeˑLoginˑlinkˑAsked*(x: var tuckˑtypeˑLogin): var int {.inline.} =
  case x.kind
  of Asked: result = x.tuckˑvariantˑasked.link
  of Accepted: result = x.tuckˑvariantˑaccepted.link
  of Refused: result = x.tuckˑvariantˑrefused.link

proc tuckˑtypeˑLoginˑnameˑAsked*(x: tuckˑtypeˑLogin): lent string {.inline.} =
  case x.kind
  of Asked: result = x.tuckˑvariantˑasked.name
  of Accepted: result = x.tuckˑvariantˑaccepted.name
  else: result = x.tuckˑvariantˑasked.name

proc tuckˑtypeˑLoginˑnameˑAsked*(x: var tuckˑtypeˑLogin): var string {.inline.} =
  case x.kind
  of Asked: result = x.tuckˑvariantˑasked.name
  of Accepted: result = x.tuckˑvariantˑaccepted.name
  else: result = x.tuckˑvariantˑasked.name
proc canTransition*(frm, to: tuckˑtypeˑLoginKind): bool =
  case frm
  of Asked: to in {Accepted, Refused}
  of Accepted: false
  of Refused: false
proc transitionTo*(self: var tuckˑtypeˑLogin, target: tuckˑtypeˑLogin) =
  if not canTransition(self.kind, target.kind):
    raise newException(ValueError, "Invalid transition " & $self.kind & " -> " & $target.kind)
  self = target

type
  tuckˑtypeˑConnKind* = enum Open, Authed, Closed
  tuckˑtypeˑConn_Open* = object
    link*: int
  tuckˑtypeˑConn_Authed* = object
    link*: int
    user*: int
  tuckˑtypeˑConn* = object
    case kind*: tuckˑtypeˑConnKind
    of Open: tuckˑvariantˑopen*: tuckˑtypeˑConn_Open
    of Authed: tuckˑvariantˑauthed*: tuckˑtypeˑConn_Authed
    of Closed: discard

proc `==`*(a, b: tuckˑtypeˑConn): bool {.noSideEffect.} =
  if a.kind != b.kind: return false
  case a.kind
  of Open: a.tuckˑvariantˑopen == b.tuckˑvariantˑopen
  of Authed: a.tuckˑvariantˑauthed == b.tuckˑvariantˑauthed
  of Closed: true

proc tuckDrop*(x: var tuckˑtypeˑConn) =
  case x.kind
  of Open: tuckDrop(x.tuckˑvariantˑopen)
  of Authed: tuckDrop(x.tuckˑvariantˑauthed)
  of Closed: discard

proc tuckˑtypeˑConnˑlinkˑOpen*(x: tuckˑtypeˑConn): lent int {.inline.} =
  case x.kind
  of Open: result = x.tuckˑvariantˑopen.link
  of Authed: result = x.tuckˑvariantˑauthed.link
  else: result = x.tuckˑvariantˑopen.link

proc tuckˑtypeˑConnˑlinkˑOpen*(x: var tuckˑtypeˑConn): var int {.inline.} =
  case x.kind
  of Open: result = x.tuckˑvariantˑopen.link
  of Authed: result = x.tuckˑvariantˑauthed.link
  else: result = x.tuckˑvariantˑopen.link
proc canTransition*(frm, to: tuckˑtypeˑConnKind): bool =
  case frm
  of Open: to in {Authed, Closed}
  of Authed: to in {Closed}
  of Closed: false
proc transitionTo*(self: var tuckˑtypeˑConn, target: tuckˑtypeˑConn) =
  if not canTransition(self.kind, target.kind):
    raise newException(ValueError, "Invalid transition " & $self.kind & " -> " & $target.kind)
  self = target

type tuckˑtypeˑSession* = object
  conn*: tuckˑtypeˑConn
  said*: int

type tuckˑobjectˑServer* = object
  waiting*: seq[TuckResult[tuckˑtypeˑSession]]
  active*: seq[tuckˑtypeˑSession]

proc tuckˑfnˑcheckKey*(l: tuckˑtypeˑLogin, key: int): tuckˑtypeˑLogin =
  var l = tuckBits(l)
  defer: tuckDrop(l)
  if (key != 42):
    if true:
      return tuckˑtypeˑLogin(kind: Refused, tuckˑvariantˑrefused: tuckˑtypeˑLogin_Refused(link: l.tuckˑvariantˑasked.link))
  var tuckOwnTmp1 = tuckˑtypeˑLogin(kind: Accepted, tuckˑvariantˑaccepted: tuckˑtypeˑLogin_Accepted(link: l.tuckˑvariantˑasked.link, name: tuckMove(l.tuckˑvariantˑasked.name), user: 7))
  tuckReset(l.tuckˑvariantˑasked.name)
  return tuckMove(tuckOwnTmp1)

proc tuckˑfnˑfinishLogin*(c: tuckˑtypeˑConn, l: tuckˑtypeˑLogin): tuckˑtypeˑConn =
  (case l.kind
  of Accepted:
    if true:
      if (l.tuckˑvariantˑaccepted.link != c.tuckˑvariantˑopen.link):
        if true:
          return tuckˑtypeˑConn(kind: Closed)
      return tuckˑtypeˑConn(kind: Authed, tuckˑvariantˑauthed: tuckˑtypeˑConn_Authed(link: c.tuckˑvariantˑopen.link, user: l.tuckˑvariantˑaccepted.user))
  else:
    return tuckˑtypeˑConn(kind: Closed))

proc tuckˑfnˑlogin*(c: tuckˑtypeˑConn, key: int): tuckˑtypeˑConn =
  (case c.kind
  of Open:
    if true:
      var tuckˑvˑasked = tuckˑtypeˑLogin(kind: Asked, tuckˑvariantˑasked: tuckˑtypeˑLogin_Asked(link: c.tuckˑvariantˑopen.link, name: tuckCopy("ann")))
      var tuckˑvˑverdict = tuckˑfnˑcheckKey(tuckMove(tuckˑvˑasked), key)
      defer: tuckDrop(tuckˑvˑverdict)
      return tuckˑfnˑfinishLogin(c, tuckˑvˑverdict)
  else:
    return c)

proc tuckˑfnˑsay*(c: tuckˑtypeˑConn, text: string): int =
  return tuckArith(c.tuckˑvariantˑauthed.user, getLength(text), ovAdd, ovTrap, "int")

proc tuckˑobjectˑServerˑadmit*(self: var tuckˑobjectˑServer, i: int, key: int): bool =
  var tuckˑvˑs = tuck_rt.takeOut(self.waiting, i)
  if not tuckˑvˑs.ok:
    if true:
      return false
  tuckˑvˑs.value.conn = tuckˑfnˑlogin(tuckˑvˑs.value.conn, key)
  (case tuckˑvˑs.value.conn.kind
  of Authed:
    if true:
      tuckStore(self.active, tuck_rt.push(self.active, tuckˑvˑs.value))
      return true
  else:
    if true:
      discard tuckˑvˑs
      return false)


proc tuckˑfnˑmain*(): int =
  var tuckˑvˑa = tuckˑtypeˑConn(kind: Open, tuckˑvariantˑopen: tuckˑtypeˑConn_Open(link: 1))
  var tuckˑvˑb = tuckˑtypeˑConn(kind: Open, tuckˑvariantˑopen: tuckˑtypeˑConn_Open(link: 2))
  var tuckˑvˑsa = tuckˑtypeˑSession(conn: tuckˑvˑa, said: 0)
  var tuckˑvˑsb = tuckˑtypeˑSession(conn: tuckˑvˑb, said: 0)
  var tuckˑvˑs = tuckˑobjectˑServer(waiting: @[TuckResult[tuckˑtypeˑSession](status: tsOk, value: tuckˑvˑsa), TuckResult[tuckˑtypeˑSession](status: tsOk, value: tuckˑvˑsb)], active: @[])
  defer: tuckDrop(tuckˑvˑs)
  var tuckˑvˑwrong = tuckˑobjectˑServerˑadmit(tuckˑvˑs, 0, 9)
  var tuckˑvˑright = tuckˑobjectˑServerˑadmit(tuckˑvˑs, 1, 42)
  var tuckˑvˑagain = tuckˑobjectˑServerˑadmit(tuckˑvˑs, 1, 42)
  var tuckˑvˑscore = 0
  if (tuckˑvˑright and (not tuckˑvˑwrong and not tuckˑvˑagain)):
    if true:
      tuckˑvˑscore = 10
  var tuckˑvˑwho = tuck_rt.tuckAt(tuckˑvˑs.active, 0)
  (case tuckˑvˑwho.conn.kind
  of Authed:
    tuckˑvˑscore = tuckArith(tuckˑvˑscore, tuckˑfnˑsay(tuckˑvˑwho.conn, "hi!"), ovAdd, ovTrap, "int")
  else:
    tuckˑvˑscore = 1)
  return tuckArith(tuckˑvˑscore, tuckˑvˑs.waiting.len, ovAdd, ovTrap, "int")

