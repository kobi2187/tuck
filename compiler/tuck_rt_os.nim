# compiler/tuck_rt_os.nim — included by tuck_rt_stdlib_externs.nim.
#
# THE OS HALF OF THE STANDARD LIBRARY: files, sockets, processes, environment,
# signals, entropy. Reading the Nim modules it needs (os, osproc) took a third
# of every default build, of programs that open no file too, so `tuck` passes
# `-d:tuckNoOs` when the code it emitted names nothing declared here
# (codegen/nim/nim_os.nim). What a program without them needs — the console,
# clocks, math, hashing — belongs in tuck_rt_stdlib_externs.
import std/[os, sysrand, algorithm, osproc]
from system/ansi_c import c_realloc
from std/nativesockets import getHostname

# --- file externs, offloaded ------------------------------------------------
#
# All of these block: a regular file is always "ready" to epoll, so the reactor
# cannot await one. They run on the worker via tuckSubmitBlocking, under the
# contract in tuck_async — no GC memory crosses the boundary.
#
# That is why these use raw open/read/write rather than syncio: the argument
# is a caller-owned C buffer, the result is a malloc'd buffer the worker fills
# and the SCHEDULER thread copies into a Nim string and frees. Nothing on the
# worker allocates through Nim, and nothing the worker wrote outlives the copy.

type
  FileOp = enum
    ## Which file operation a request to the blocking worker performs.
    fopRead, fopWrite, fopAppend, fopRemove

  NetErrKind = enum
    ## The errno classes a Tuck program can act on differently, mirroring the
    ## NetError variants in std/net.tuck.
    nekRefused
    nekAddressInUse
    nekUnreachable
    nekClosed
    nekIoFailed

  FileReq = object
    ## One file operation for the blocking worker. Every pointer is C memory the
    ## caller owns, so no GC memory crosses to the worker thread.
    op: FileOp
    path: cstring          ## caller-owned, alive for the whole call
    data: cstring          ## write/append payload; caller-owned
    dataLen: int
    outBuf: pointer        ## fopRead: malloc'd by the worker, freed by caller
    outLen: int
    status: IoStatus

proc fileWorker(arg: pointer) {.nimcall, gcsafe.} =
  ## Runs on the blocking thread. Raw syscalls only.
  let r = cast[ptr FileReq](arg)
  case r.op
  of fopRemove:
    if posix.unlink(r.path) != 0:
      r.status = if posix.errno == posix.ENOENT: iosNotFound
                 else: iosAccessDenied
  of fopWrite, fopAppend:
    let flags = posix.O_WRONLY or posix.O_CREAT or
                (if r.op == fopAppend: posix.O_APPEND else: posix.O_TRUNC)
    let fd = posix.open(r.path, flags, posix.Mode(0o644))
    if fd < 0:
      r.status = iosAccessDenied
      return
    var off = 0
    while off < r.dataLen:
      let n = posix.write(fd, cast[pointer](cast[uint](r.data) + uint(off)),
                          r.dataLen - off)
      if n <= 0:
        r.status = iosAccessDenied
        break
      off += n
    discard posix.close(fd)
  of fopRead:
    let fd = posix.open(r.path, posix.O_RDONLY)
    if fd < 0:
      r.status = if posix.errno == posix.ENOENT: iosNotFound
                 else: iosIoFailed
      return
    # Grow-on-demand with malloc, not seq: the worker may not allocate through
    # Nim. Starts at 64K and doubles, so an ordinary file is one allocation.
    var cap = 65536
    var buf = cMalloc(cap.csize_t)
    var len = 0
    while true:
      if len == cap:
        cap *= 2
        let bigger = cRealloc(buf, cap.csize_t)
        if bigger == nil:
          cFree(buf); r.status = iosIoFailed; return
        buf = bigger
      let n = posix.read(fd, cast[pointer](cast[uint](buf) + uint(len)),
                         cap - len)
      if n < 0:
        cFree(buf); discard posix.close(fd)
        r.status = iosIoFailed; return
      if n == 0: break
      len += n
    discard posix.close(fd)
    r.outBuf = buf
    r.outLen = len

proc runFileOp(op: FileOp, path: string, data: string = ""): FileReq =
  ## Set up the request on the SCHEDULER thread, hand it to the worker, park.
  ## `path`/`data` stay alive here for the whole call — the coroutine cannot
  ## proceed until the worker signals, so the worker's view is always valid.
  result = FileReq(op: op, path: path.cstring, data: data.cstring,
                   dataLen: data.len, outBuf: nil, outLen: 0, status: iosOk)
  tuckSubmitBlocking(fileWorker, addr result)

proc fsErr[T](s: IoStatus): TuckResult[T] =
  ## One place mapping a worker outcome onto the FsError variants declared in
  ## std/fs.tuck. Exhaustive, so a new IoStatus is a compile error here rather
  ## than a silently-wrong error code at four call sites.
  case s
  of iosNotFound: terr[T](errCode("fs/FsError.NotFound"))
  of iosAccessDenied: terr[T](errCode("fs/FsError.AccessDenied"))
  of iosOk, iosIoFailed, iosEndOfInput: terr[T](errCode("fs/FsError.IoFailed"))

proc readFile*(path: string): TuckResult[tuple[content: string]] =
  ## The whole file at `path`, read on the blocking worker so other coroutines
  ## keep running. Fails with an fs error code.
  var r = runFileOp(fopRead, path)
  if r.status != iosOk: return fsErr[tuple[content: string]](r.status)
  var content = newString(r.outLen)
  if r.outLen > 0:
    copyMem(addr content[0], r.outBuf, r.outLen)
  if r.outBuf != nil: cFree(r.outBuf)
  tok((content: tuckMove(content)))

proc writeFile*(path: string, content: string): TuckResult[tuple[]] =
  ## Replaces the file at `path` with `content`, on the blocking worker.
  let r = runFileOp(fopWrite, path, content)
  if r.status == iosOk: tokVoid() else: fsErr[tuple[]](r.status)

proc appendFile*(path: string, content: string): TuckResult[tuple[]] =
  ## Appends `content` to the file at `path`, creating it if needed, on the
  ## blocking worker.
  let r = runFileOp(fopAppend, path, content)
  if r.status == iosOk: tokVoid() else: fsErr[tuple[]](r.status)

proc removeFile*(path: string): TuckResult[tuple[]] =
  ## Deletes the file at `path`, on the blocking worker.
  let r = runFileOp(fopRemove, path)
  if r.status == iosOk: tokVoid() else: fsErr[tuple[]](r.status)

proc fileExists*(path: string): bool =
  ## NOT offloaded: a stat is a metadata lookup, microseconds on any live
  ## filesystem. Paying a thread handoff and a pipe round-trip for it would
  ## cost more than the call.
  os.fileExists(path) or os.dirExists(path)

proc listDir*(path: string): seq[string] =
  ## The names (not paths) of what is directly inside `path`, sorted; empty
  ## when `path` is missing or not a directory. Like fileExists, a metadata
  ## lookup: not offloaded.
  if not os.dirExists(path): return @[]
  for _, p in os.walkDir(path, relative = true): result.add p
  algorithm.sort(result)

proc fsErrno[T](e: cint): TuckResult[T] =
  ## errno from a metadata call (stat, rename, rmdir) onto the FsError
  ## variants, the same buckets in all three runtimes.
  if e == posix.ENOENT or e == posix.ENOTDIR: terr[T](errCode("fs/FsError.NotFound"))
  elif e == posix.EACCES or e == posix.EPERM: terr[T](errCode("fs/FsError.AccessDenied"))
  elif e == posix.ENOTEMPTY or e == posix.EEXIST: terr[T](errCode("fs/FsError.NotEmpty"))
  else: terr[T](errCode("fs/FsError.IoFailed"))

proc pathInfo*(path: string): TuckResult[tuple[isFolder: bool, isLink: bool,
                                                bytes: int, modifiedMs: int]] =
  ## lstat: a final symbolic link is reported as a link, not followed. NOT
  ## offloaded, same rationale as fileExists.
  var st: posix.Stat
  if posix.lstat(path.cstring, st) != 0:
    return fsErrno[tuple[isFolder: bool, isLink: bool, bytes: int,
                         modifiedMs: int]](posix.errno)
  let ms = int(st.st_mtim.tv_sec) * 1000 + int(st.st_mtim.tv_nsec) div 1_000_000
  tok((isFolder: posix.S_ISDIR(st.st_mode), isLink: posix.S_ISLNK(st.st_mode),
       bytes: int(st.st_size), modifiedMs: ms))

proc cRename(a, b: cstring): cint {.importc: "rename", header: "<stdio.h>".}

proc renamePath*(path, to: string): TuckResult[tuple[]] =
  ## rename(2): atomic within one filesystem, replacing a file at `to`.
  if cRename(path.cstring, to.cstring) != 0: return fsErrno[tuple[]](posix.errno)
  tokVoid()

proc removeFolder*(path: string): TuckResult[tuple[]] =
  ## rmdir(2): an empty folder only.
  if posix.rmdir(path.cstring) != 0: return fsErrno[tuple[]](posix.errno)
  tokVoid()

proc makeDir*(path: string): TuckResult[tuple[]] =
  ## NOT offloaded, same rationale as fileExists. Idempotent by an explicit
  ## check rather than relying on os.createDir's own already-exists
  ## behavior, so all three backends agree on the same contract.
  if os.dirExists(path): return tokVoid()
  try:
    os.createDir(path)
    tokVoid()
  except OSError as e:
    if e.errorCode == 13: fsErr[tuple[]](iosAccessDenied)
    else: fsErr[tuple[]](iosIoFailed)

# --- std/net: TCP and UDP over the reactor ------------------------------------------
#
# Sockets have real readiness, so every one of these SUSPENDS the calling task
# through the reactor rather than blocking the process. None of them touch the
# blocking worker — that is only for files, path metadata and DNS, which have
# no readiness to await (thoughts/async-endgame-measurements.md).
#
# Raw posix rather than std/net: Nim's Socket is a blocking abstraction over
# the same fds, and the whole point is to hand codegen a plain int fd that
# `on select | read fd` can await directly.

proc netErr[T](e: NetErrKind): TuckResult[T] =
  ## One place mapping an errno class onto the NetError variants declared in
  ## std/net.tuck. Exhaustive, so a new kind is a compile error here.
  case e
  of nekRefused: terr[T](errCode("net/NetError.Refused"))
  of nekAddressInUse: terr[T](errCode("net/NetError.AddressInUse"))
  of nekUnreachable: terr[T](errCode("net/NetError.Unreachable"))
  of nekClosed: terr[T](errCode("net/NetError.Closed"))
  of nekIoFailed: terr[T](errCode("net/NetError.IoFailed"))

proc classifyErrno(): NetErrKind =
  ## errno at the moment of failure, bucketed into what a Tuck program can act
  ## on. Anything unrecognised is IoFailed rather than a guess.
  let e = osLastError().int32
  if e == posix.ECONNREFUSED: nekRefused
  elif e == posix.EADDRINUSE: nekAddressInUse
  elif e == posix.ENETUNREACH or e == posix.EHOSTUNREACH: nekUnreachable
  elif e == posix.EPIPE or e == posix.ECONNRESET: nekClosed
  else: nekIoFailed

proc setNonBlocking(fd: cint) =
  ## Puts `fd` in non-blocking mode, so the reactor can wait on it instead of
  ## the call blocking the thread.
  let fl = posix.fcntl(fd, posix.F_GETFL, 0)
  discard posix.fcntl(fd, posix.F_SETFL, fl or posix.O_NONBLOCK)

proc listen*(port: int): TuckResult[tuple[fd: int]] =
  ## A non-blocking TCP socket listening on all interfaces at `port`
  ## (SO_REUSEADDR set, backlog 64), or the classified errno.
  let sh = posix.socket(posix.AF_INET, posix.SOCK_STREAM, 0)
  if cint(sh) < 0: return netErr[tuple[fd: int]](classifyErrno())
  let fd = cint(sh)
  # SO_REUSEADDR so a restarted server does not trip over its own TIME_WAIT
  # sockets — without it, rebinding within ~60s of a shutdown fails.
  var yes: cint = 1
  discard posix.setsockopt(posix.SocketHandle(fd), posix.SOL_SOCKET,
                           posix.SO_REUSEADDR, addr yes,
                           posix.SockLen(sizeof(yes)))
  var sa: posix.Sockaddr_in
  sa.sin_family = posix.TSa_Family(posix.AF_INET)
  sa.sin_port = posix.htons(uint16(port))
  sa.sin_addr.s_addr = posix.INADDR_ANY
  if posix.bindSocket(posix.SocketHandle(fd), cast[ptr posix.SockAddr](addr sa),
                      posix.SockLen(sizeof(sa))) < 0:
    let k = classifyErrno()
    discard posix.close(fd)
    return netErr[tuple[fd: int]](k)
  if posix.listen(posix.SocketHandle(fd), 64) < 0:
    let k = classifyErrno()
    discard posix.close(fd)
    return netErr[tuple[fd: int]](k)
  setNonBlocking(fd)
  tok((fd: fd.int))

proc accept*(fd: int): TuckResult[tuple[fd: int]] =
  ## Suspends on the listening fd until a client arrives. The loop re-parks on
  ## a spurious wake (another coroutine took the connection first).
  while true:
    let c = cint(posix.accept(posix.SocketHandle(fd), nil, nil))
    if c >= 0:
      setNonBlocking(c)
      return tok((fd: c.int))
    let e = osLastError().int32
    if e != posix.EAGAIN and e != posix.EWOULDBLOCK:
      return netErr[tuple[fd: int]](classifyErrno())
    if not tuckAwaitRead(fd): return netErr[tuple[fd: int]](nekClosed)

proc connect*(host: string, port: int): TuckResult[tuple[fd: int]] =
  ## Non-blocking connect: the syscall returns posix.EINPROGRESS immediately and the
  ## fd becomes WRITABLE when the handshake finishes, so the task suspends on
  ## write-readiness rather than blocking.
  let sh = posix.socket(posix.AF_INET, posix.SOCK_STREAM, 0)
  if cint(sh) < 0: return netErr[tuple[fd: int]](classifyErrno())
  let fd = cint(sh)
  setNonBlocking(fd)
  var sa: posix.Sockaddr_in
  sa.sin_family = posix.TSa_Family(posix.AF_INET)
  sa.sin_port = posix.htons(uint16(port))
  sa.sin_addr.s_addr = posix.inet_addr(host)
  if sa.sin_addr.s_addr == posix.InAddrScalar(0xFFFFFFFF'u32) and
     host != "255.255.255.255":
    # inet_addr only parses dotted quads; a hostname needs DNS, which blocks
    # and therefore belongs on the worker. Not wired yet — say so rather than
    # connecting somewhere unintended.
    discard posix.close(fd)
    return netErr[tuple[fd: int]](nekUnreachable)
  let rc = posix.connect(posix.SocketHandle(fd),
                         cast[ptr posix.SockAddr](addr sa),
                         posix.SockLen(sizeof(sa)))
  if rc < 0:
    let e = osLastError().int32
    if e != posix.EINPROGRESS:
      let k = classifyErrno()
      discard posix.close(fd)
      return netErr[tuple[fd: int]](k)
    tuckAwaitWrite(fd.int)
    # The handshake's real outcome lands in SO_ERROR, not in connect's return.
    var soErr: cint = 0
    var sl = posix.SockLen(sizeof(soErr))
    discard posix.getsockopt(posix.SocketHandle(fd), posix.SOL_SOCKET,
                             posix.SO_ERROR, addr soErr, addr sl)
    if soErr != 0:
      discard posix.close(fd)
      return netErr[tuple[fd: int]](
        if soErr == posix.ECONNREFUSED: nekRefused
        elif soErr == posix.ENETUNREACH or soErr == posix.EHOSTUNREACH: nekUnreachable
        else: nekIoFailed)
  tok((fd: fd.int))

var MSG_DONTWAIT {.importc, header: "<sys/socket.h>".}: cint

type ReadBuffer = object
  at: pointer
  size: int

var readBuffer {.threadvar.}: ReadBuffer

proc roomToRead(size: int): pointer =
  ## Where this thread reads what arrives, before it is copied out at the size
  ## it turned out to have. One per thread, as nothing waits between the two:
  ## a `recv` that waits holds no buffer.
  if readBuffer.size < size:
    readBuffer.at = c_realloc(readBuffer.at, csize_t(size))
    if readBuffer.at == nil: raise newException(OutOfMemDefect, "recv")
    readBuffer.size = size
  readBuffer.at

proc arrived(n: int): string =
  ## The `n` bytes just read, in a text of their own size.
  result = newString(n)
  copyMem(addr result[0], readBuffer.at, n)

proc recv*(fd: int, max: int): TuckResult[tuple[data: string]] =
  ## An EMPTY result means the peer closed cleanly — not an error, so callers
  ## test `.data.len == 0` rather than matching a variant.
  if max <= 0: return tok((data: ""))
  while true:
    let n = posix.recv(posix.SocketHandle(fd), roomToRead(max), max, MSG_DONTWAIT)
    if n > 0: return tok((data: arrived(n)))
    if n == 0: return tok((data: ""))
    let e = osLastError().int32
    if e != posix.EAGAIN and e != posix.EWOULDBLOCK:
      return netErr[tuple[data: string]](classifyErrno())
    if not tuckAwaitRead(fd): return netErr[tuple[data: string]](nekClosed)

proc send*(fd: int, data: string): TuckResult[tuple[sent: int]] =
  ## Sends ALL of it, suspending on write-readiness whenever the kernel buffer
  ## fills. A partial write is not surfaced: the caller asked to send a value.
  ## A peer that has left is an error to answer, never the SIGPIPE that would
  ## end the program (MSG_NOSIGNAL).
  if data.len == 0: return tok((sent: 0))
  var sent = 0
  while sent < data.len:
    let n = posix.send(posix.SocketHandle(fd), unsafeAddr data[sent],
                       data.len - sent, posix.MSG_NOSIGNAL)
    if n > 0:
      sent += n
    else:
      let e = osLastError().int32
      if e == posix.EAGAIN or e == posix.EWOULDBLOCK:
        if not tuckAwaitWrite(fd): return netErr[tuple[sent: int]](nekClosed)
      else:
        return netErr[tuple[sent: int]](classifyErrno())
  tok((sent: sent))

# UDP: single packets, each whole or lost.

proc bindUdp*(port: int): TuckResult[tuple[fd: int]] =
  ## A non-blocking UDP socket on all interfaces at `port`.
  let sh = posix.socket(posix.AF_INET, posix.SOCK_DGRAM, 0)
  if cint(sh) < 0: return netErr[tuple[fd: int]](classifyErrno())
  var sa: posix.Sockaddr_in
  sa.sin_family = posix.TSa_Family(posix.AF_INET)
  sa.sin_port = posix.htons(uint16(port))
  sa.sin_addr.s_addr = posix.INADDR_ANY
  if posix.bindSocket(sh, cast[ptr posix.SockAddr](addr sa), posix.SockLen(sizeof(sa))) < 0:
    let k = classifyErrno()
    discard posix.close(cint(sh))
    return netErr[tuple[fd: int]](k)
  setNonBlocking(cint(sh))
  tok((fd: int(cint(sh))))

type Peer = tuple[host: string, port: int]

proc peerOf*(fd: int): TuckResult[Peer] =
  ## Who is at the other end of a connection.
  var sa: posix.Sockaddr_in
  var size = posix.SockLen(sizeof(sa))
  if posix.getpeername(posix.SocketHandle(fd), cast[ptr posix.SockAddr](addr sa), addr size) < 0:
    return netErr[Peer](classifyErrno())
  tok((host: $posix.inet_ntoa(sa.sin_addr), port: int(posix.ntohs(sa.sin_port))))

type Datagram = tuple[data: string, host: string, port: int]

proc recvFrom*(fd: int, max: int): TuckResult[Datagram] =
  ## Waits for one packet: up to `max` bytes of it, and where it came from.
  while true:
    var sa: posix.Sockaddr_in
    var size = posix.SockLen(sizeof(sa))
    let n = posix.recvfrom(posix.SocketHandle(fd), roomToRead(max(max, 1)), max(max, 0), MSG_DONTWAIT,
                           cast[ptr posix.SockAddr](addr sa), addr size)
    if n >= 0:
      let data = if n > 0: arrived(n) else: ""
      return tok((data: data, host: $posix.inet_ntoa(sa.sin_addr), port: int(posix.ntohs(sa.sin_port))))
    let e = osLastError().int32
    if e != posix.EAGAIN and e != posix.EWOULDBLOCK:
      return netErr[Datagram](classifyErrno())
    if not tuckAwaitRead(fd): return netErr[Datagram](nekClosed)

proc sendTo*(fd: int, host: string, port: int, data: string): TuckResult[tuple[sent: int]] =
  ## One packet, and never a wait: what the system has no room for is lost.
  var sa: posix.Sockaddr_in
  sa.sin_family = posix.TSa_Family(posix.AF_INET)
  sa.sin_port = posix.htons(uint16(port))
  sa.sin_addr.s_addr = posix.inet_addr(host)
  if sa.sin_addr.s_addr == posix.InAddrScalar(0xFFFFFFFF'u32) and host != "255.255.255.255":
    return netErr[tuple[sent: int]](nekUnreachable)
  let n = posix.sendto(posix.SocketHandle(fd), cstring(data), data.len, MSG_DONTWAIT or posix.MSG_NOSIGNAL,
                       cast[ptr posix.SockAddr](addr sa), posix.SockLen(sizeof(sa)))
  if n >= 0: return tok((sent: n))
  let e = osLastError().int32
  if e == posix.EAGAIN or e == posix.EWOULDBLOCK: return tok((sent: 0))
  netErr[tuple[sent: int]](classifyErrno())

proc shutdown*(fd: int) =
  ## Ends the conversation both ways: whoever waits to read gets no data.
  discard posix.shutdown(posix.SocketHandle(fd), cint(posix.SHUT_RDWR))

proc close*(fd: int) =
  ## Closes an fd. Errors are ignored: there is nothing a caller can do.
  tuckCloseFd(fd)

proc runCommand*(line: string): int =
  ## Runs `line` through the shell, output going where the program's own
  ## goes, and returns its exit code. Blocks the caller until it ends.
  osproc.execCmd(line)

proc cPopen(cmd, mode: cstring): pointer {.importc: "popen", header: "<stdio.h>".}
proc cPclose(f: pointer): cint {.importc: "pclose", header: "<stdio.h>".}
proc cFread(buf: pointer, size, n: csize_t, f: pointer): csize_t
  {.importc: "fread", header: "<stdio.h>".}

proc captureCommand*(line: string): tuple[code: int, output: string] =
  ## Runs `line` through the shell (C's popen, as the Odin and D runtimes do)
  ## and answers its stdout and exit status: the code it exited with, or 128 +
  ## N when signal N ended it. stderr is not captured.
  let f = cPopen(cstring(line), "r")
  if f == nil: return (code: 127, output: "")
  var buf: array[4096, char]
  while true:
    let n = cFread(addr buf[0], 1, csize_t(buf.len), f)
    if n == 0: break
    for i in 0 ..< int(n): result.output.add(buf[i])
  let status = int(cPclose(f))
  result.code = if (status and 0x7f) == 0: (status shr 8) and 0xff
                else: 128 + (status and 0x7f)

# --- child processes with pipes (std/sys) --------------------------------------
# A child is started with posix_spawnp and three pipes. The PARENT ends are
# plain descriptors (non-blocking, close-on-exec) that Tuck holds as ints and
# reads and writes through fdRead / fdWrite, which suspend only the calling task
# on the reactor, exactly as a socket does. The child's ends are closed in the
# parent the moment it starts.
type SpawnFileActions {.importc: "posix_spawn_file_actions_t",
                        header: "<spawn.h>".} = object
proc c_spawnp(pid: ptr cint, file: cstring, fa: ptr SpawnFileActions, attr: pointer,
              argv: cstringArray, envp: cstringArray): cint
  {.importc: "posix_spawnp", header: "<spawn.h>", cdecl.}
proc c_fa_init(fa: ptr SpawnFileActions): cint
  {.importc: "posix_spawn_file_actions_init", header: "<spawn.h>", cdecl.}
proc c_fa_destroy(fa: ptr SpawnFileActions): cint
  {.importc: "posix_spawn_file_actions_destroy", header: "<spawn.h>", cdecl.}
proc c_fa_dup2(fa: ptr SpawnFileActions, fd, newfd: cint): cint
  {.importc: "posix_spawn_file_actions_adddup2", header: "<spawn.h>", cdecl.}
proc c_fa_close(fa: ptr SpawnFileActions, fd: cint): cint
  {.importc: "posix_spawn_file_actions_addclose", header: "<spawn.h>", cdecl.}
var c_environ {.importc: "environ", header: "<unistd.h>".}: cstringArray
var gSpawnedOnce = false

proc spawnProcess*(argv: string): tuple[pid: int, input: int, output: int, errors: int] =
  ## Starts the program (searched on PATH) named by the first of the
  ## NUL-separated `argv`. pid < 0: it could not be started. `input` is the
  ## write end of the child's stdin; `output` and `errors` are the read ends of
  ## its stdout and stderr.
  let failed = (pid: -1, input: -1, output: -1, errors: -1)
  if not gSpawnedOnce:
    posix.signal(posix.SIGPIPE, posix.SIG_IGN)   # a closed pipe is an error, not a kill
    gSpawnedOnce = true
  var parts: seq[string]
  var cur = ""
  for c in argv:
    if c == '\0':
      parts.add cur
      cur = ""
    else: cur.add c
  parts.add cur
  if parts[0].len == 0: return failed
  var inP, outP, errP: array[2, cint]
  if posix.pipe(inP) != 0 or posix.pipe(outP) != 0 or posix.pipe(errP) != 0:
    return failed
  var fa: SpawnFileActions
  discard c_fa_init(addr fa)
  discard c_fa_dup2(addr fa, inP[0], 0)
  discard c_fa_dup2(addr fa, outP[1], 1)
  discard c_fa_dup2(addr fa, errP[1], 2)
  for fd in [inP[0], inP[1], outP[0], outP[1], errP[0], errP[1]]:
    discard c_fa_close(addr fa, fd)
  var args = allocCStringArray(parts)
  var pid: cint
  let rc = c_spawnp(addr pid, parts[0].cstring, addr fa, nil, args, c_environ)
  deallocCStringArray(args)
  discard c_fa_destroy(addr fa)
  discard posix.close(inP[0]); discard posix.close(outP[1]); discard posix.close(errP[1])
  if rc != 0:
    discard posix.close(inP[1]); discard posix.close(outP[0]); discard posix.close(errP[0])
    return failed
  for fd in [inP[1], outP[0], errP[0]]:
    discard posix.fcntl(fd, posix.F_SETFD, posix.FD_CLOEXEC)
    let fl = posix.fcntl(fd, posix.F_GETFL)
    discard posix.fcntl(fd, posix.F_SETFL, fl or posix.O_NONBLOCK)
  (pid: int(pid), input: int(inP[1]), output: int(outP[0]), errors: int(errP[0]))

proc fdRead*(fd: int, max: int): tuple[data: string] =
  ## Up to `max` bytes from a pipe or file descriptor, suspending the calling
  ## task until some are there. "" is the end of the stream (every writer has
  ## closed it).
  if max <= 0: return (data: "")
  while true:
    # a read here may block
    if not tuckReadyNow(fd) and not tuckAwaitRead(fd): return (data: "")
    let n = posix.read(cint(fd), roomToRead(max), max)
    if n > 0: return (data: arrived(n))
    if n == 0: return (data: "")
    if posix.errno != posix.EAGAIN and posix.errno != posix.EWOULDBLOCK:
      return (data: "")

proc fdReadWithin*(fd: int, max: int, timeoutMs: int): TuckResult[tuple[data: string]] =
  ## As fdRead, but nothing (none) when `timeoutMs` passes first. "" is still
  ## the end of the stream.
  if max <= 0: return tok((data: ""))
  while true:
    var closed = false
    if not tuckAwaitReadWithin(fd, timeoutMs, closed):
      return tnone[tuple[data: string]]()
    if closed: return tok((data: ""))
    let n = posix.read(cint(fd), roomToRead(max), max)
    if n > 0: return tok((data: arrived(n)))
    if n == 0: return tok((data: ""))
    if posix.errno != posix.EAGAIN and posix.errno != posix.EWOULDBLOCK:
      return tok((data: ""))

proc fdWrite*(fd: int, data: string): tuple[sent: int] =
  ## Writes ALL of `data`, suspending on write-readiness while the pipe is
  ## full. Fewer than len(data) is reported when the reader has gone.
  var sent = 0
  while sent < data.len:
    let n = posix.write(cint(fd), unsafeAddr data[sent], data.len - sent)
    if n > 0:
      sent += n
    elif posix.errno == posix.EAGAIN or posix.errno == posix.EWOULDBLOCK:
      if not tuckAwaitWrite(fd): break
    else:
      break
  (sent: sent)

proc fdClose*(fd: int) =
  tuckCloseFd(fd)

proc statusCode(st: cint): int =
  if (st and 0x7f) == 0: int((st shr 8) and 0xff)
  else: 128 + int(st and 0x7f)

proc waitProcess*(pid: int): tuple[code: int] =
  ## Waits for the child and answers its exit code (128 + N when signal N
  ## ended it). BLOCKS the caller: read the child's output first.
  var st: cint
  while true:
    let r = posix.waitpid(posix.Pid(pid), st, 0)
    if r >= 0: return (code: statusCode(st))
    if posix.errno != posix.EINTR: return (code: 127)

proc pollProcess*(pid: int): TuckResult[tuple[code: int]] =
  ## How the child ended, or none while it still runs.
  var st: cint
  let r = posix.waitpid(posix.Pid(pid), st, posix.WNOHANG)
  if r == 0: return tnone[tuple[code: int]]()
  if r < 0: return tok((code: 127))
  tok((code: statusCode(st)))

proc killProcess*(pid: int, sig: int): tuple[code: int] =
  (code: int(posix.kill(posix.Pid(pid), cint(sig))))

proc setEnv*(name: string, value: string): tuple[code: int] =
  ## Sets (or replaces) an environment variable of this process.
  try:
    os.putEnv(name, value)
    (code: 0)
  except OSError:
    (code: -1)

proc unsetEnv*(name: string): tuple[code: int] =
  try:
    os.delEnv(name)
    (code: 0)
  except OSError:
    (code: -1)

proc currentDir*(): tuple[path: string] =
  (path: os.getCurrentDir())

proc changeDir*(path: string): tuple[code: int] =
  try:
    os.setCurrentDir(path)
    (code: 0)
  except OSError:
    (code: -1)

proc cpuCount*(): tuple[cores: int] =
  (cores: max(1, osproc.countProcessors()))

proc hostName*(): tuple[name: string] =
  (name: (try: getHostname() except OSError: ""))

proc osName*(): tuple[name: string] =
  (name: hostOS)

proc exePath*(): tuple[path: string] =
  (path: (try: os.getAppFilename() except OSError: ""))

# --- signals as values (std/sys) ----------------------------------------------
# One signalfd for the process: every watched signal is blocked for normal
# delivery and read from it instead, so receiving one is reading a descriptor,
# which the reactor can await like a socket.
type SignalfdInfo {.importc: "struct signalfd_siginfo",
                   header: "<sys/signalfd.h>".} = object
  ssi_signo: uint32
var SFD_NONBLOCK {.importc, header: "<sys/signalfd.h>".}: cint
var SFD_CLOEXEC {.importc, header: "<sys/signalfd.h>".}: cint
proc c_signalfd(fd: cint, mask: ptr posix.Sigset, flags: cint): cint {.
  importc: "signalfd", header: "<sys/signalfd.h>".}
proc c_pthread_sigmask(how: cint, s, old: ptr posix.Sigset): cint {.
  importc: "pthread_sigmask", header: "<signal.h>".}
proc c_raise(sig: cint): cint {.importc: "raise", header: "<signal.h>".}

var gSigMask: posix.Sigset
var gSigFd: cint = -1

proc watchSignal*(number: int) =
  ## Block `number` for the calling thread and route it to the signalfd.
  if gSigFd < 0: discard posix.sigemptyset(gSigMask)
  discard posix.sigaddset(gSigMask, cint(number))
  discard c_pthread_sigmask(posix.SIG_BLOCK, addr gSigMask, nil)
  gSigFd = c_signalfd(gSigFd, addr gSigMask, SFD_NONBLOCK or SFD_CLOEXEC)

proc nextSignal*(timeoutMs: int): TuckResult[tuple[number: int]] =
  ## The next watched signal, or none after `timeoutMs`. In a task the wait
  ## suspends only that task; from main, the scheduler runs while it waits.
  if gSigFd < 0: return tnone[tuple[number: int]]()
  var info: SignalfdInfo
  while true:
    let n = posix.read(gSigFd, addr info, sizeof(info))
    if n == sizeof(info): return tok((number: int(info.ssi_signo)))
    if n >= 0 or (posix.errno != posix.EAGAIN and posix.errno != posix.EWOULDBLOCK):
      return tnone[tuple[number: int]]()
    if not tuckAwaitReadOrTimeout(int(gSigFd), timeoutMs):
      return tnone[tuple[number: int]]()

proc raiseSignal*(number: int) =
  ## raise(3): to the calling thread, which is the one that blocked it.
  discard c_raise(cint(number))

proc getEnv*(name: string): TuckResult[tuple[value: string]] =
  ## The environment variable `name`, or none when it is unset.
  if os.existsEnv(name):
    tok((value: os.getEnv(name)))
  else:
    tnone[tuple[value: string]]()

# std/random — the generator itself is Tuck (std/random.tuck); only the OS
# entropy read is a shim.
proc osSeed*(): tuple[seed: uint64] =
  var seed: uint64
  let bytes = sysrand.urandom(sizeof(seed))
  copyMem(addr seed, unsafeAddr bytes[0], sizeof(seed))
  (seed: seed)
