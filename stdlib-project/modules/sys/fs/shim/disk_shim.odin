// Odin impl module for stdlib-project sys.fs — the twin of disk_shim.nim.
package disk_shim

import "core:strings"
import "core:sys/posix"

// 1 not found, 2 access denied, 3 in the way, 4 anything else.
@(private)
why :: proc() -> int {
	#partial switch posix.errno() {
	case .ENOENT, .ENOTDIR:   return 1
	case .EACCES, .EPERM:     return 2
	case .EEXIST, .ENOTEMPTY: return 3
	}
	return 4
}

@(private)
failed :: proc() -> [dynamic]u8 {
	out := make([dynamic]u8)
	append(&out, u8('0' + why()))
	return out
}

@(private)
cstr :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

diskNames :: proc(path: string) -> [dynamic]u8 {
	d := posix.opendir(cstr(path))
	if d == nil do return failed()
	defer posix.closedir(d)
	out := make([dynamic]u8)
	for {
		posix.set_errno(.NONE)
		e := posix.readdir(d)
		if e == nil {
			if posix.errno() == .NONE do return out
			delete(out)
			return failed()
		}
		name := string(cstring(raw_data(e.d_name[:])))
		if name == "." || name == ".." do continue
		append(&out, u8('/'))
		append(&out, ..transmute([]u8)name)
	}
}

diskUnique :: proc(start: string) -> [dynamic]u8 {
	path := make([dynamic]u8)
	append(&path, ..transmute([]u8)start)
	append(&path, "XXXXXX")
	append(&path, 0)
	if posix.mkdtemp(raw_data(path)) == nil {
		delete(path)
		return failed()
	}
	pop(&path)
	return path
}

diskLike :: proc(src: string, dst: string) -> int {
	st: posix.stat_t
	if posix.stat(cstr(src), &st) != .OK do return why()
	// closed to everyone else until it has the mode it is to keep
	fd := posix.open(cstr(dst), {.WRONLY, .CREAT}, {.IRUSR, .IWUSR})
	if fd < 0 do return why()
	defer posix.close(fd)
	mode := st.st_mode & (posix.S_IRWXU + posix.S_IRWXG + posix.S_IRWXO)
	if posix.fchmod(fd, mode) != .OK || posix.ftruncate(fd, 0) != .OK do return why()
	return 0
}

diskLink :: proc(src: string, dst: string) -> int {
	target: [4097]u8
	n := posix.readlink(cstr(src), raw_data(target[:]), len(target) - 1)
	if n < 0 do return why()
	target[n] = 0
	return 0 if posix.symlink(cstring(raw_data(target[:])), cstr(dst)) == .OK else why()
}
