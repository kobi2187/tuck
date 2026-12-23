## docs/safer-logic.md: each mistake the guide speaks of, made in its program
## (examples/49-chat-door.tuck), is refused.
import std/strutils
import ../harness

proc run*(t: var T) =
  let program = readFile("examples/49-chat-door.tuck")

  proc edited(old, new: string): string =
    doAssert program.count(old) == 1, "not once in the program: " & old
    program.replace(old, new)

  proc refused(t: var T, name, code, old, new: string) =
    t.src edited(old, new)
    t.badCheck name, code & "\\]"

  const
    Before = "# A connection and the key it gave"
    Method = "  # From the waiting list"
    Store = "        self.active = {items: self.active, value: @s.value} push\n"

  t.src program
  t.okCheck "the program as it is"
  t.refused "talking before the login", "TK-SC02", Before,
    "fn sneak({c: Conn}) -> int:\n  return {c: c, text: \"hi\"} say\n\n" & Before
  t.refused "reading a user that may not be there", "TK-SC01", Before,
    "fn who({c: Conn}) -> int:\n  return c.user\n\n" & Before
  t.refused "making a logged-in connection", "TK-TR02",
    "      return {c: c, l: verdict} finishLogin",
    "      return {link: c.link, user: verdict.link} Conn.Authed"
  t.refused "making the verdict", "TK-TR02", "{l: asked, key: key} checkKey",
    "{link: c.link, name: \"ann\", user: key} Login.Accepted"
  t.refused "back from Closed", "TK-TR01", "    match s.value.conn:\n",
    "    s.value.conn = Conn.Closed\n    s.value.conn = {link: 1} Conn.Open\n" &
    "    match s.value.conn:\n"
  t.refused "becoming another connection", "TK-TR04",
    "{link: c.link, user: l.user}", "{link: 99, user: l.user}"
  t.refused "another session's connection", "TK-TR03", Method,
    "  fn steal({self: Self, i: int, j: int}) -> void:\n" &
    "    self.active[i].conn = self.active[j].conn\n\n" & Method
  t.refused "a session taken out and lost", "TK-TR06",
    "        discard @s                       # wrong key: it goes no further\n", ""
  t.refused "a session in two places", "TK-TR06", Store, Store & Store
  t.refused "a session stored without the mark", "TK-TR06", "value: @s.value}",
    "value: s.value}"

  # The guide's own blocks are whole programs: each one checks.
  var n = 0
  for part in readFile("docs/safer-logic.md").split("```tuck\n")[1 .. ^1]:
    inc n
    t.src part.split("\n```")[0] & "\n"
    t.okCheck "the guide's block " & $n
