# Nim impl module for stdlib-project sys.fs — the twins are disk_shim.odin,
# disk_shim.d and disk_shim.c, beside this file.
#
# An answer that is bytes opens with a digit when it is a failure: a path or a
# list of names (each after a `/`) from here never does.
import std/posix

proc why(): int =
  ## 1 not found, 2 access denied, 3 in the way, 4 anything else.
  let e = posix.errno
  if e == ENOENT or e == ENOTDIR: 1
  elif e == EACCES or e == EPERM: 2
  elif e == EEXIST or e == ENOTEMPTY: 3
  else: 4

proc failed(): seq[uint8] = @[uint8(ord('0') + why())]

proc bytesOf(s: cstring): seq[uint8] =
  for c in s: result.add uint8(c)

proc diskNames*(path: string): seq[uint8] =
  let d = opendir(path.cstring)
  if d == nil: return failed()
  while true:
    posix.errno = 0
    let e = readdir(d)
    if e == nil:
      if posix.errno != 0: result = failed()
      break
    let name = cast[cstring](addr e.d_name)
    if name == "." or name == "..": continue
    result.add uint8('/')
    result.add bytesOf(name)
  discard closedir(d)

proc diskUnique*(start: string): seq[uint8] =
  var path = start & "XXXXXX"
  if mkdtemp(path.cstring) == nil: failed() else: bytesOf(path.cstring)

proc diskLike*(src, dst: string): int =
  var st: Stat
  if stat(src.cstring, st) != 0: return why()
  # closed to everyone else until it has the mode it is to keep
  let fd = posix.open(dst.cstring, O_WRONLY or O_CREAT, Mode(0o600))
  if fd < 0: return why()
  if fchmod(fd, Mode(int(st.st_mode) and 0o777)) != 0 or ftruncate(fd, 0) != 0: result = why()
  discard close(fd)

proc diskLink*(src, dst: string): int =
  var target: array[4097, char]
  let n = readlink(src.cstring, cast[cstring](addr target), target.len - 1)
  if n < 0: return why()
  target[n] = '\0'
  if symlink(cast[cstring](addr target), dst.cstring) != 0: why() else: 0
