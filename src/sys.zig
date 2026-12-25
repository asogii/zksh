const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const STDIN: linux.fd_t = 0;
pub const STDOUT: linux.fd_t = 1;
pub const STDERR: linux.fd_t = 2;

var g_terminated: std.atomic.Value(bool) = .init(false);
var g_statx_enosys: bool = false;

fn handleTerminate(_: linux.SIG) callconv(.c) void {
    g_terminated.store(true, .release);
}

pub fn isTerminated() bool {
    return g_terminated.load(.acquire);
}

pub fn installTerminateHandlers() void {
    const act: linux.Sigaction = .{
        .handler = .{ .handler = handleTerminate },
        .mask = std.mem.zeroes(linux.sigset_t),
        .flags = 0,
    };
    std.posix.sigaction(.HUP, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}

pub fn isErr(rc: usize) bool {
    const s: isize = @bitCast(rc);
    return s < 0 and s >= -4095;
}

pub fn getErrno(rc: usize) linux.E {
    if (!isErr(rc)) return .SUCCESS;
    const s: isize = @bitCast(rc);
    return @enumFromInt(@as(@typeInfo(linux.E).@"enum".tag_type, @intCast(-s)));
}

pub fn errnoMessage(err: linux.E) []const u8 {
    return switch (err) {
        .NOENT => "No such file or directory",
        .ACCES => "Permission denied",
        .PERM => "Operation not permitted",
        .NOTDIR => "Not a directory",
        .ISDIR => "Is a directory",
        .LOOP => "Too many levels of symbolic links",
        .NAMETOOLONG => "File name too long",
        .IO => "Input/output error",
        .NOEXEC => "Exec format error",
        else => "Access error",
    };
}

pub fn isEintr(rc: usize) bool {
    const s: isize = @bitCast(rc);
    return s == -@as(isize, @intFromEnum(linux.E.INTR));
}

fn isNosys(rc: usize) bool {
    const s: isize = @bitCast(rc);
    return s == -@as(isize, @intFromEnum(linux.E.NOSYS));
}

pub fn writeAll(fd: linux.fd_t, data: []const u8) void {
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.write(fd, data[off..].ptr, data.len - off);
        if (isErr(rc)) {
            if (isEintr(rc)) continue;
            return;
        }
        if (rc == 0) return;
        off += rc;
    }
}

pub fn readByte(fd: linux.fd_t) ?u8 {
    var b: [1]u8 = undefined;
    while (true) {
        if (isTerminated()) return null;
        const rc = linux.read(fd, &b, 1);
        if (isErr(rc)) {
            if (isEintr(rc)) {
                if (isTerminated()) return null;
                continue;
            }
            return null;
        }
        if (rc == 0) return null;
        return b[0];
    }
}

pub const StackZ = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,
    heap: ?[:0]u8 = null,

    pub fn init(gpa: std.mem.Allocator, s: []const u8) !StackZ {
        var res: StackZ = .{ .len = s.len };
        if (s.len < res.buf.len) {
            @memcpy(res.buf[0..s.len], s);
            res.buf[s.len] = 0;
            return res;
        }
        res.heap = try gpa.dupeSentinel(u8, s, 0);
        return res;
    }

    pub fn slice(self: *const StackZ) [:0]const u8 {
        if (self.heap) |h| return h;
        return self.buf[0..self.len :0];
    }

    pub fn ptr(self: *const StackZ) [*:0]const u8 {
        return self.slice().ptr;
    }

    pub fn deinit(self: *StackZ, gpa: std.mem.Allocator) void {
        if (self.heap) |h| gpa.free(h);
    }
};

pub const StatInfo = struct {
    mode: u32,
    size: i64,
    mtime_sec: i64,
    nlink: u64,
    uid: u32,
    gid: u32,

    pub fn isDir(self: StatInfo) bool {
        return (self.mode & linux.S.IFMT) == linux.S.IFDIR;
    }
    pub fn isLnk(self: StatInfo) bool {
        return (self.mode & linux.S.IFMT) == linux.S.IFLNK;
    }
    pub fn isReg(self: StatInfo) bool {
        return (self.mode & linux.S.IFMT) == linux.S.IFREG;
    }
    pub fn isFifo(self: StatInfo) bool {
        return (self.mode & linux.S.IFMT) == linux.S.IFIFO;
    }
    pub fn isSock(self: StatInfo) bool {
        return (self.mode & linux.S.IFMT) == linux.S.IFSOCK;
    }
    pub fn isChr(self: StatInfo) bool {
        return (self.mode & linux.S.IFMT) == linux.S.IFCHR;
    }
    pub fn isBlk(self: StatInfo) bool {
        return (self.mode & linux.S.IFMT) == linux.S.IFBLK;
    }
};

pub const StatResult = union(enum) {
    ok: StatInfo,
    err: linux.E,
};

const ArmStat64 = extern struct {
    dev: u64,
    __pad0: [4]u8,
    __st_ino: u32,
    mode: u32,
    nlink: u32,
    uid: u32,
    gid: u32,
    rdev: u64,
    __pad3: [4]u8,
    size: i64,
    blksize: u32,
    blocks: u64,
    atime: i32,
    atime_nsec: u32,
    mtime: i32,
    mtime_nsec: u32,
    ctime: i32,
    ctime_nsec: u32,
    ino: u64,
};

pub fn statAtResult(dir_fd: linux.fd_t, path_z: [*:0]const u8, follow_symlinks: bool) StatResult {
    const flags: u32 = if (follow_symlinks) 0 else linux.AT.SYMLINK_NOFOLLOW;

    if (!(builtin.cpu.arch == .arm and g_statx_enosys)) {
        const mask: linux.STATX = .{
            .TYPE = true,
            .MODE = true,
            .NLINK = true,
            .UID = true,
            .GID = true,
            .MTIME = true,
            .SIZE = true,
        };

        var stx: linux.Statx = undefined;
        const rc = linux.statx(dir_fd, path_z, flags, mask, &stx);
        if (!isErr(rc)) {
            const mtime_sec: i64 = if (@hasField(@TypeOf(stx.mtime), "sec")) stx.mtime.sec else stx.mtime.tv_sec;
            return .{ .ok = .{
                .mode = stx.mode,
                .size = @intCast(stx.size),
                .mtime_sec = mtime_sec,
                .nlink = stx.nlink,
                .uid = stx.uid,
                .gid = stx.gid,
            } };
        }
        if (builtin.cpu.arch != .arm or !isNosys(rc)) return .{ .err = getErrno(rc) };
        g_statx_enosys = true;
    }

    if (builtin.cpu.arch == .arm) {
        comptime {
            std.debug.assert(@sizeOf(ArmStat64) == 104);
            std.debug.assert(@offsetOf(ArmStat64, "size") == 48);
            std.debug.assert(@offsetOf(ArmStat64, "mtime") == 80);
        }
        var st64: ArmStat64 = undefined;
        const rc64 = linux.syscall4(
            .fstatat64,
            @as(usize, @bitCast(@as(isize, dir_fd))),
            @intFromPtr(path_z),
            @intFromPtr(&st64),
            flags,
        );
        if (isErr(rc64)) return .{ .err = getErrno(rc64) };
        return .{ .ok = .{
            .mode = st64.mode,
            .size = st64.size,
            .mtime_sec = st64.mtime,
            .nlink = st64.nlink,
            .uid = st64.uid,
            .gid = st64.gid,
        } };
    }

    return .{ .err = .NOSYS };
}

pub fn statPathResult(path_z: [*:0]const u8, follow_symlinks: bool) StatResult {
    return statAtResult(linux.AT.FDCWD, path_z, follow_symlinks);
}

pub fn statAt(dir_fd: linux.fd_t, path_z: [*:0]const u8, follow_symlinks: bool) ?StatInfo {
    return switch (statAtResult(dir_fd, path_z, follow_symlinks)) {
        .ok => |st| st,
        .err => null,
    };
}

pub fn statPath(path_z: [*:0]const u8, follow_symlinks: bool) ?StatInfo {
    return statAt(linux.AT.FDCWD, path_z, follow_symlinks);
}

pub fn dirExistsAt(dir_fd: linux.fd_t, path_z: [*:0]const u8) bool {
    const st = statAt(dir_fd, path_z, true) orelse return false;
    return st.isDir();
}

pub fn dirExists(path_z: [*:0]const u8) bool {
    return dirExistsAt(linux.AT.FDCWD, path_z);
}

pub fn readFileAlloc(gpa: std.mem.Allocator, path_z: [*:0]const u8, max_bytes: usize) ?[]u8 {
    const fd_rc = linux.open(path_z, .{ .ACCMODE = .RDONLY }, 0);
    if (isErr(fd_rc)) return null;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    var buf: [4096]u8 = undefined;
    while (out.items.len < max_bytes) {
        const want = @min(buf.len, max_bytes - out.items.len);
        const rc = linux.read(fd, &buf, want);
        if (isErr(rc)) {
            if (isEintr(rc)) continue;
            return null;
        }
        if (rc == 0) break;
        out.appendSlice(gpa, buf[0..rc]) catch return null;
    }
    return out.toOwnedSlice(gpa) catch null;
}

pub fn writeFile(path_z: [*:0]const u8, data: []const u8) bool {
    const fd_rc = linux.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    if (isErr(fd_rc)) return false;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);

    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.write(fd, data[off..].ptr, data.len - off);
        if (isErr(rc)) {
            if (isEintr(rc)) continue;
            return false;
        }
        if (rc == 0) return false;
        off += rc;
    }
    return true;
}

pub fn writeFileAtomic(gpa: std.mem.Allocator, path: []const u8, data: []const u8) bool {
    const tmp_z = std.fmt.allocPrintSentinel(gpa, "{s}.{d}.tmp", .{ path, linux.getpid() }, 0) catch return false;
    defer gpa.free(tmp_z);

    if (!writeFile(tmp_z.ptr, data)) {
        _ = linux.unlinkat(linux.AT.FDCWD, tmp_z.ptr, 0);
        return false;
    }

    const path_z = gpa.dupeSentinel(u8, path, 0) catch {
        _ = linux.unlinkat(linux.AT.FDCWD, tmp_z.ptr, 0);
        return false;
    };
    defer gpa.free(path_z);

    if (isErr(linux.renameat(linux.AT.FDCWD, tmp_z.ptr, linux.AT.FDCWD, path_z.ptr))) {
        _ = linux.unlinkat(linux.AT.FDCWD, tmp_z.ptr, 0);
        return false;
    }
    return true;
}

pub fn mkdirP(gpa: std.mem.Allocator, path: []const u8) void {
    if (path.len == 0) return;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);

    var i: usize = 0;
    if (path[0] == '/') {
        buf.append(gpa, '/') catch return;
        i = 1;
    }
    while (i < path.len) {
        const next_slash = std.mem.indexOfScalarPos(u8, path, i, '/') orelse path.len;
        const seg = path[i..next_slash];
        if (seg.len > 0) {
            if (buf.items.len > 0 and buf.items[buf.items.len - 1] != '/') {
                buf.append(gpa, '/') catch return;
            }
            buf.appendSlice(gpa, seg) catch return;
            const z = gpa.dupeSentinel(u8, buf.items, 0) catch return;
            defer gpa.free(z);
            _ = linux.mkdir(z.ptr, 0o755);
        }
        i = next_slash + 1;
    }
}

pub fn setSignalIgnore(sig: linux.SIG) void {
    const act: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.IGN },
        .mask = std.mem.zeroes(linux.sigset_t),
        .flags = 0,
    };
    std.posix.sigaction(sig, &act, null);
}

pub fn setSignalDefault(sig: linux.SIG) void {
    const act: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.DFL },
        .mask = std.mem.zeroes(linux.sigset_t),
        .flags = 0,
    };
    std.posix.sigaction(sig, &act, null);
}

pub fn getWinsizeCols(fd: linux.fd_t) usize {
    var ws: std.posix.winsize = std.mem.zeroes(std.posix.winsize);
    const rc = linux.ioctl(fd, linux.T.IOCGWINSZ, @intFromPtr(&ws));
    if (!isErr(rc) and ws.col > 0) return ws.col;
    return 0;
}

pub const TtyGuard = struct {
    original: ?linux.termios = null,
    cooked_no_susp: ?linux.termios = null,
    bracketed_paste: bool = false,

    pub fn init(enable_bracketed_paste: bool) TtyGuard {
        const orig = std.posix.tcgetattr(STDIN) catch return .{};
        var cooked = orig;
        cooked.cc[@intFromEnum(linux.V.SUSP)] = 0;
        std.posix.tcsetattr(STDIN, .NOW, cooked) catch {};
        return .{
            .original = orig,
            .cooked_no_susp = cooked,
            .bracketed_paste = enable_bracketed_paste,
        };
    }

    pub fn enterRaw(self: *const TtyGuard) void {
        var raw = self.cooked_no_susp orelse return;
        raw.iflag.BRKINT = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.oflag.OPOST = false;
        raw.cflag.CSIZE = .CS8;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;
        raw.cc[@intFromEnum(linux.V.MIN)] = 1;
        raw.cc[@intFromEnum(linux.V.TIME)] = 0;
        std.posix.tcsetattr(STDIN, .NOW, raw) catch {};
        if (self.bracketed_paste) {
            writeAll(STDOUT, "\x1b[?2004h");
        }
    }

    pub fn exitRaw(self: *const TtyGuard) void {
        if (self.bracketed_paste) {
            writeAll(STDOUT, "\x1b[?2004l");
        }
        if (self.cooked_no_susp) |cooked| {
            std.posix.tcsetattr(STDIN, .NOW, cooked) catch {};
        }
    }

    pub fn deinit(self: *const TtyGuard) void {
        if (self.bracketed_paste) {
            writeAll(STDOUT, "\x1b[?2004l");
        }
        if (self.original) |orig| {
            std.posix.tcsetattr(STDIN, .NOW, orig) catch {};
        }
    }
};

pub const IdNameCache = struct {
    passwd_raw: ?[]u8 = null,
    group_raw: ?[]u8 = null,
    last_uid: ?u32 = null,
    last_uid_name: ?[]const u8 = null,
    last_gid: ?u32 = null,
    last_gid_name: ?[]const u8 = null,

    pub fn init(gpa: std.mem.Allocator) IdNameCache {
        return .{
            .passwd_raw = readFileAlloc(gpa, "/etc/passwd", 64 * 1024),
            .group_raw = readFileAlloc(gpa, "/etc/group", 64 * 1024),
        };
    }

    pub fn deinit(self: *IdNameCache, gpa: std.mem.Allocator) void {
        if (self.passwd_raw) |b| gpa.free(b);
        if (self.group_raw) |b| gpa.free(b);
    }

    pub fn uidName(self: *IdNameCache, uid: u32) ?[]const u8 {
        if (self.last_uid) |cached| {
            if (cached == uid) return self.last_uid_name;
        }
        const raw = self.passwd_raw orelse return null;
        const name = lookupEtcId(raw, uid);
        self.last_uid = uid;
        self.last_uid_name = name;
        return name;
    }

    pub fn gidName(self: *IdNameCache, gid: u32) ?[]const u8 {
        if (self.last_gid) |cached| {
            if (cached == gid) return self.last_gid_name;
        }
        const raw = self.group_raw orelse return null;
        const name = lookupEtcId(raw, gid);
        self.last_gid = gid;
        self.last_gid_name = name;
        return name;
    }

    fn lookupEtcId(raw: []const u8, target_id: u32) ?[]const u8 {
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            var cols = std.mem.splitScalar(u8, line, ':');
            const name = cols.next() orelse continue;
            _ = cols.next() orelse continue;
            const id_str = cols.next() orelse continue;
            const parsed = std.fmt.parseInt(u32, id_str, 10) catch continue;
            if (parsed == target_id) return name;
        }
        return null;
    }
};

test "getErrno maps negative syscall return" {
    const enoent_rc: usize = @bitCast(-@as(isize, @intFromEnum(linux.E.NOENT)));
    try std.testing.expect(isErr(enoent_rc));
    try std.testing.expectEqual(linux.E.NOENT, getErrno(enoent_rc));
    try std.testing.expectEqual(linux.E.SUCCESS, getErrno(0));
}

test "StackZ uses stack for short strings and heap for long strings" {
    const gpa = std.testing.allocator;
    var short = try StackZ.init(gpa, "hello");
    defer short.deinit(gpa);
    try std.testing.expect(short.heap == null);
    try std.testing.expectEqualStrings("hello", short.slice());

    const long_src: [600]u8 = @splat('a');
    var long = try StackZ.init(gpa, &long_src);
    defer long.deinit(gpa);
    try std.testing.expect(long.heap != null);
    try std.testing.expectEqualStrings(&long_src, long.slice());
}
