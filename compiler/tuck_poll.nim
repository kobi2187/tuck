# compiler/tuck_poll.nim — waiting on descriptors and timers, for the event loop
# in tuck_coro. On Linux and Android it is epoll and timerfd, called directly:
# std/selectors does the same through os, strutils and nativesockets, whose
# type-checking was the largest part of a default build (#303). Elsewhere it IS
# std/selectors (kqueue), and the names here are the ones it uses.
when not (defined(linux) or defined(android)):
  import std/selectors
  export selectors
else:
  import std/[posix, epoll]

  type
    Event* {.pure.} = enum Read, Write, Error, Timer

    ReadyKey* = object
      ## A descriptor something happened on.
      fd*: int
      events*: set[Event]

    Slot[T] = object
      used, isTimer: bool
      data: T

    SelectorObj[T] = object
      epollFd: cint
      slots: ptr UncheckedArray[Slot[T]]   # by descriptor
      cap: int

    Selector*[T] = ptr SelectorObj[T]

  proc timerfd_create(clock: ClockId, flags: cint): cint
    {.importc, header: "<sys/timerfd.h>".}
  proc timerfd_settime(fd, flags: cint, fresh: ptr Itimerspec, old: pointer): cint
    {.importc, header: "<sys/timerfd.h>".}

  proc failWith(what: string, fd: int) {.noreturn.} =
    raise newException(OSError, what & " fd " & $fd & ": " & $strerror(errno))

  proc newSelector*[T](): Selector[T] =
    result = cast[Selector[T]](alloc0(sizeof(SelectorObj[T])))
    result.epollFd = epoll_create1(O_CLOEXEC)
    if result.epollFd < 0: failWith("epoll_create1", -1)

  proc close*[T](s: Selector[T]) =
    discard posix.close(s.epollFd)
    if s.slots != nil: dealloc(s.slots)
    dealloc(s)

  proc has[T](s: Selector[T], fd: int): bool =
    fd >= 0 and fd < s.cap and s.slots[fd].used

  proc add[T](s: Selector[T], fd: int, events: uint32, isTimer: bool, data: T) =
    if fd < 0: failWith("waiting on", fd)
    doAssert not s.has(fd), "Descriptor " & $fd & " already registered"
    if fd >= s.cap:
      let cap = max(64, max(s.cap * 2, fd + 1))
      s.slots = cast[ptr UncheckedArray[Slot[T]]](
        realloc0(s.slots, s.cap * sizeof(Slot[T]), cap * sizeof(Slot[T])))
      s.cap = cap
    var ev = EpollEvent(events: events)
    ev.data.u64 = uint64(fd)
    if epoll_ctl(s.epollFd, EPOLL_CTL_ADD, cint(fd), addr ev) != 0:
      failWith("waiting on", fd)
    s.slots[fd] = Slot[T](used: true, isTimer: isTimer, data: data)

  proc registerHandle*[T](s: Selector[T], fd: int, events: set[Event], data: T) =
    ## Wait for `fd` to become readable, writable, or either.
    var mask = uint32(EPOLLRDHUP)
    if Event.Read in events: mask = mask or uint32(EPOLLIN)
    if Event.Write in events: mask = mask or uint32(EPOLLOUT)
    s.add(fd, mask, false, data)

  proc registerTimer*[T](s: Selector[T], timeoutMs: int, oneshot: bool, data: T): int =
    ## A timer that fires once, `timeoutMs` from now, as a descriptor.
    let fd = timerfd_create(CLOCK_MONOTONIC, O_CLOEXEC or O_NONBLOCK)
    if fd < 0: failWith("timerfd_create", -1)
    var spec: Itimerspec
    let ms = max(timeoutMs, 0)
    spec.it_value.tv_sec = posix.Time(ms div 1000)
    # All zero would disarm the timer, and a wait of 0 would never end.
    spec.it_value.tv_nsec = max((ms mod 1000) * 1_000_000, if ms == 0: 1 else: 0)
    if timerfd_settime(fd, 0, addr spec, nil) != 0: failWith("timerfd_settime", int(fd))
    s.add(int(fd), uint32(EPOLLIN) or uint32(EPOLLONESHOT), true, data)
    int(fd)

  proc unregister*[T](s: Selector[T], fd: int) =
    ## Stop waiting on `fd`. A timer's descriptor is closed: it was made here.
    if not s.has(fd): return
    var ev: EpollEvent
    discard epoll_ctl(s.epollFd, EPOLL_CTL_DEL, cint(fd), addr ev)
    if s.slots[fd].isTimer: discard posix.close(cint(fd))
    s.slots[fd] = default(Slot[T])

  proc getData*[T](s: Selector[T], fd: int): T =
    if s.has(fd): result = s.slots[fd].data

  proc select*[T](s: Selector[T], timeoutMs: int): seq[ReadyKey] =
    ## What happened within `timeoutMs`, or at any time when it is negative.
    var got: array[64, EpollEvent]
    let n = epoll_wait(s.epollFd, addr got[0], cint(got.len), cint(timeoutMs))
    if n < 0:
      if errno == EINTR: return
      failWith("epoll_wait", int(s.epollFd))
    result = newSeq[ReadyKey](n)
    for i in 0 ..< int(n):
      let fd = int(got[i].data.u64)
      let bits = got[i].events
      var events: set[Event]
      if (bits and uint32(EPOLLERR or EPOLLHUP)) != 0: events.incl Event.Error
      if (bits and uint32(EPOLLOUT)) != 0: events.incl Event.Write
      if (bits and uint32(EPOLLIN)) != 0:
        events.incl(if s.has(fd) and s.slots[fd].isTimer: Event.Timer else: Event.Read)
      result[i] = ReadyKey(fd: fd, events: events)
