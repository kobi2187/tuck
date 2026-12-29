// D impl module for stdlib-project sys.fs — the twin of disk_shim.nim.
module disk_shim;

import core.sys.posix.dirent : opendir, readdir, closedir;
import core.sys.posix.fcntl : open, O_WRONLY, O_CREAT;
import core.sys.posix.sys.stat : stat, stat_t, fchmod;
import core.sys.posix.unistd : close, ftruncate, readlink, symlink;
import core.sys.posix.stdlib : mkdtemp;
import core.stdc.errno : errno, ENOENT, ENOTDIR, EACCES, EPERM, EEXIST, ENOTEMPTY;
import core.stdc.string : strlen;
import std.string : toStringz;

// 1 not found, 2 access denied, 3 in the way, 4 anything else.
private long why()
{
    switch (errno)
    {
    case ENOENT, ENOTDIR: return 1;
    case EACCES, EPERM: return 2;
    case EEXIST, ENOTEMPTY: return 3;
    default: return 4;
    }
}

private ubyte[] failed()
{
    return [cast(ubyte)('0' + why())];
}

ubyte[] diskNames(string path)
{
    auto d = opendir(toStringz(path));
    if (d is null) return failed();
    scope (exit) closedir(d);
    ubyte[] names;
    while (true)
    {
        errno = 0;
        auto e = readdir(d);
        if (e is null) return errno != 0 ? failed() : names;
        auto name = e.d_name.ptr[0 .. strlen(e.d_name.ptr)];
        if (name == "." || name == "..") continue;
        names ~= cast(ubyte) '/';
        names ~= cast(ubyte[]) name;
    }
}

ubyte[] diskUnique(string start)
{
    char[] path = start.dup ~ "XXXXXX\0";
    if (mkdtemp(path.ptr) is null) return failed();
    return cast(ubyte[]) path[0 .. $ - 1];
}

long diskLike(string src, string dst)
{
    stat_t st;
    if (stat(toStringz(src), &st) != 0) return why();
    // closed to everyone else until it has the mode it is to keep
    int fd = open(toStringz(dst), O_WRONLY | O_CREAT, 384);
    if (fd < 0) return why();
    scope (exit) close(fd);
    return fchmod(fd, st.st_mode & 511) != 0 || ftruncate(fd, 0) != 0 ? why() : 0;
}

long diskLink(string src, string dst)
{
    char[4097] target;
    auto n = readlink(toStringz(src), target.ptr, target.length - 1);
    if (n < 0) return why();
    target[n] = '\0';
    return symlink(target.ptr, toStringz(dst)) != 0 ? why() : 0;
}
