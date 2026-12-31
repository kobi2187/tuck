# compiler/codegen/c/c_externs.nim
#
# The fns std/ declares `extern:` and the runtime implements. Each gets a
# small C fn per binding, `tk_*` calls where one name fits every type and code
# written for the type where none does (C has no generic to forward to). An
# extern not listed here is refused by name.
import std/[sets, strutils, tables]
import ../../[ast, codegen_common, name_prefix]
from ../../ast_query import BitCasts
import ./c_ctx, ./c_types, ./c_helpers, ./c_text, ./c_instances, ./c_literals, ./c_ops, ./c_lib

const Direct = {
  # str
  "containsChar": "tk_contains", "splitLines": "tk_split_lines", "ord": "tk_ord",
  "joinStr": "tk_join", "byteAt": "tk_byte_at", "fromBytes": "tk_from_bytes",
  "charAt": "tk_char_at",
  # math
  "sqrt": "tk_sqrt", "pow": "tk_pow", "sin": "tk_sin", "cos": "tk_cos", "ln": "tk_ln",
  # bits
  "shiftLeft": "tk_shl", "shiftRight": "tk_shr", "popCount": "tk_popcount",
  "leadingZeros": "tk_clz", "trailingZeros": "tk_ctz", "rotateLeft": "tk_rotl",
  "rotateRight": "tk_rotr", "byteSwap": "tk_bswap",
  "hash": "tk_hash",
  # console, sys, time
  "print": "tk_print", "printLine": "tk_print_line", "printError": "tk_print_error",
  "exit": "tk_exit", "sleepMs": "tk_sleep_ms",
  # fs, sys
  "fileExists": "tk_file_exists", "listDir": "tk_list_dir",
  "runCommand": "tk_run_command", "fdClose": "tk_fd_close",
  "watchSignal": "tk_watch_signal", "raiseSignal": "tk_raise_signal",
  # scheduler, net
  "runTasksUntil": "tk_run_until", "stop": "tk_stop", "close": "tk_net_close",
  "shutdown": "tk_net_shutdown"}.toTable
  ## The externs whose types are the runtime fn's.

const OneField = {
  "argCount": "tk_arg_count()", "argAt": "tk_arg_at($1)", "nowMs": "tk_now_ms()",
  "monoNs": "tk_mono_ns()", "osSeed": "tk_os_seed()",
  "setEnv": "tk_set_env($1, $2)", "unsetEnv": "tk_unset_env($1)",
  "currentDir": "tk_current_dir()", "changeDir": "tk_change_dir($1)",
  "exePath": "tk_exe_path()", "cpuCount": "tk_cpu_count()",
  "hostName": "tk_host_name()", "osName": "TK_LIT(\"linux\")",
  "fdRead": "tk_fd_read($1, $2)", "fdWrite": "tk_fd_write($1, $2)",
  "waitProcess": "tk_wait_process($1)", "killProcess": "tk_kill_process($1, $2)",
  "openSource": "tk_open_source($1)"}.toTable
  ## Those that answer a record of one field.

type Answer = enum
  ## How a runtime fn that fills its results through pointers says how it went.
  anAlways     ## it does not: there is always an answer
  anOrAbsent   ## false is absence
  anOrEnd      ## false is the end of the console's input
  anOrFsError  ## TK_FS_*
  anOrNetError ## TK_NET_*

const Filled = {
  "parseFloat": ("tk_parse_float", anOrAbsent), "getEnv": ("tk_get_env", anOrAbsent),
  "readLine": ("tk_read_line", anOrEnd),
  "readFile": ("tk_read_file", anOrFsError), "writeFile": ("tk_write_file", anOrFsError),
  "appendFile": ("tk_append_file", anOrFsError),
  "removeFile": ("tk_remove_file", anOrFsError), "makeDir": ("tk_make_dir", anOrFsError),
  "pathInfo": ("tk_path_info", anOrFsError), "renamePath": ("tk_rename_path", anOrFsError),
  "removeFolder": ("tk_remove_folder", anOrFsError),
  "captureCommand": ("tk_capture", anAlways), "spawnProcess": ("tk_spawn", anAlways),
  "fdReadWithin": ("tk_fd_read_within", anOrAbsent),
  "pollProcess": ("tk_poll_process", anOrAbsent),
  "nextSignal": ("tk_next_signal", anOrAbsent),
  "listen": ("tk_net_listen", anOrNetError), "accept": ("tk_net_accept", anOrNetError),
  "connect": ("tk_net_connect", anOrNetError), "recv": ("tk_net_recv", anOrNetError),
  "send": ("tk_net_send", anOrNetError), "bindUdp": ("tk_net_bind_udp", anOrNetError),
  "recvFrom": ("tk_net_recv_from", anOrNetError), "peerOf": ("tk_net_peer_of", anOrNetError),
  "sendTo": ("tk_net_send_to", anOrNetError)}.toTable
  ## Those that fill their results, a record's fields in order.

const InSys = toHashSet([
  "readFile", "writeFile", "appendFile", "removeFile", "makeDir", "pathInfo",
  "renamePath", "removeFolder", "fileExists", "listDir", "runCommand",
  "captureCommand", "spawnProcess", "fdRead", "fdReadWithin", "fdWrite",
  "fdClose", "waitProcess", "pollProcess", "killProcess", "setEnv", "unsetEnv",
  "currentDir", "changeDir", "exePath", "cpuCount", "hostName", "watchSignal",
  "nextSignal", "raiseSignal", "openSource"])
  ## Those of tuck_sys.c, which is linked for them alone.

const InNet = toHashSet(["listen", "accept", "connect", "recv", "send", "close",
                      "shutdown", "bindUdp", "recvFrom", "sendTo", "peerOf"])
const InTask = toHashSet(["runTasksUntil", "stop"])

type ExternBody = object
  ## What a body is written from.
  ps: seq[string]
  shapes: seq[Shape]
  ret: Shape

proc bitText(name: string, ps: seq[string]): string =
  case name
  of "bitAnd": ps[0] & " & " & ps[1]
  of "bitOr": ps[0] & " | " & ps[1]
  of "bitXor": ps[0] & " ^ " & ps[1]
  of "bitNot": "~" & ps[0]
  else: ""

const FsErrors = [("TK_FS_NOT_FOUND", "NotFound"), ("TK_FS_DENIED", "AccessDenied"),
                  ("TK_FS_NOT_EMPTY", "NotEmpty")]

const NetErrors = [("TK_NET_REFUSED", "Refused"), ("TK_NET_IN_USE", "AddressInUse"),
                   ("TK_NET_UNREACHABLE", "Unreachable"), ("TK_NET_CLOSED", "Closed")]

proc errText(errors: openArray[(string, string)], sum: string): string =
  ## The error `got` stands for, a TK_FS_* or TK_NET_*, as its code.
  for (tag, name) in errors:
    result.add "got == " & tag & " ? " & errCodeText(sum & name) & " : "
  result.add errCodeText(sum & "IoFailed")

proc filledBody(ctx: var CCodegenCtx, b: ExternBody, call: (string, Answer)): string =
  ## Zeroed results, the call that fills them, then what its answer means.
  let carried = b.ret.kind == skCarrier
  let v = if not carried: b.ret elif b.ret.elem == nil: nil else: ctx.elemShape(b.ret)
  let place = if carried: "r.value" else: "r"
  var args = b.ps
  if v != nil and v.kind == skRecord:
    for f in v.fields: args.add "&" & place & "." & f.c
  elif v != nil: args.add "&" & place
  let text = call[0] & "(" & args.join(", ") & ")"
  let failed = "return (" & b.ret.c & "){.status = "
  result = "  " & b.ret.c & " r = {0};\n" & (case call[1]
    of anAlways: "  " & text & ";\n"
    of anOrAbsent: "  if (!" & text & ") " & failed & "TK_ABSENT};\n"
    of anOrEnd: "  if (!" & text & ") " & failed & "TK_ERR, .err = " &
                errCodeText("console/IoError.EndOfInput") & "};\n"
    of anOrFsError: "  int got = " & text & ";\n  if (got != TK_FS_OK) " & failed &
                    "TK_ERR, .err = " & errText(FsErrors, "fs/FsError.") & "};\n"
    of anOrNetError: "  int got = " & text & ";\n  if (got != TK_NET_OK) " & failed &
                     "TK_ERR, .err = " & errText(NetErrors, "net/NetError.") & "};\n") & "  return r;\n"

proc hashKeyText(ctx: var CCodegenCtx, s: Shape, value: string): string =
  case s.kind
  of skStr: "tk_key_str(" & value & ")"
  of skInt, skBool, skEnum: "tk_key_int((uint64_t)" & value & ")"
  else: cUnsupported("a table key of type " & s.key)

proc seqBody(ctx: var CCodegenCtx, name: string, b: ExternBody): string =
  ## std/seq, which works on a Seq of anything. "" for a name not of it.
  if b.shapes.len == 0 or b.shapes[0].kind notin {skSeq, skArray}: return ""
  let s = b.shapes[0]
  let e = ctx.elemShape(s)
  let p = b.ps
  template at(i, op: string): string = ctx.indexText(s, p[0], i, op)
  case name
  of "at": "  return " & at(p[1], "at") & ";\n"
  of "setAt":
    "  " & e.c & " *at = &" & at(p[1], "setAt") & ";\n  " & ctx.dropStmt(e, "*at") &
      "\n  *at = " & p[2] & ";\n"
  of "takeOut":
    "  " & e.c & " *at = &" & at(p[1], "takeOut") & ";\n  " & e.c & " v = *at;\n" &
      "  *at = (" & e.c & "){.status = TK_ABSENT};\n  return v;\n"
  of "swap":
    "  " & e.c & " *x = &" & at(p[1], "swap") & ", *y = &" & at(p[2], "swap") & ";\n  " &
      e.c & " t = *x;\n  *x = *y;\n  *y = t;\n"
  of "push":
    "  tk_seq r = " & ctx.copyText(s, p[0]) & ";\n  *(" & e.c & " *)tk_push(&r, sizeof(" &
      e.c & ")) = " & p[1] & ";\n  return r;\n"
  of "count", "getLength":
    "  return " & (if s.kind == skArray: $s.count else: p[0] & ".len") & ";\n"
  else: ""

proc externText(ctx: var CCodegenCtx, name: string, b: ExternBody): string =
  ## The one expression an extern answers, or "".
  if name in Direct: return Direct[name] & "(" & b.ps.join(", ") & ")"
  if name in OneField: return "(" & b.ret.c & "){" & (OneField[name] % (b.ps & "")) & "}"
  result = bitText(name, b.ps)
  if result != "": return
  if name in BitCasts:   # a fn reference's body: the same union as a call's
    return "((union { " & b.shapes[0].c & " a; " & b.ret.c & " b; }){ .a = " &
           b.ps[0] & " }).b"
  result = case name
           of "toStr": ctx.valueText(b.shapes[0], b.ps[0])
           of "byteCount", "getLength": b.ps[0] & ".len"
           of "hashKey": ctx.hashKeyText(b.shapes[0], b.ps[0])
           else: ""

proc noteUse(ctx: var CCodegenCtx, name: string) =
  ## The runtime files `name` is in.
  if name in InSys: ctx.prog.usesSys = true
  if name == "watchSignal": ctx.prog.awaitsSignals = true
  if name in InNet: ctx.prog.usesNet = true
  if name in InTask: ctx.prog.usesTask = true

proc genCExtern*(ctx: var CCodegenCtx, f: FnEntry, cname: string) =
  ## The C fn for one binding of a runtime extern.
  let name = if f.d.externEmit != "": f.d.externEmit else: f.d.name
  let host = ctx.hostImport(f.d.name.writtenSpelling)
  if host != nil:
    var ps: seq[string]
    for p in f.d.fnParams: ps.add cName(p.name)
    ctx.prog.helpers.add "static " & ctx.signature(f, cname, false) & " {\n" &
      ctx.hostBody(host, ps) & "}\n"
    return
  ctx.noteUse(name)
  var b = ExternBody(ret: ctx.shapeOf(f.d.fnReturnType))
  for p in f.d.fnParams:
    b.ps.add cName(p.name)
    b.shapes.add ctx.shapeOf(p.typ)
  var body = ctx.seqBody(name, b)
  if body == "" and name in Filled: body = ctx.filledBody(b, Filled[name])
  if body == "":
    let text = ctx.externText(name, b)
    if text == "" or f.d.externImpl.len > 0:
      cUnsupported("the extern '" & f.d.name.writtenSpelling & "'")
    body = "  " & (if b.ret.kind == skVoid: "" else: "return ") & text & ";\n"
  ctx.prog.helpers.add "static " & ctx.signature(f, cname, false) & " {\n" & body & "}\n"
