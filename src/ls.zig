const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const utf8 = @import("utf8.zig");
const tz = @import("tz.zig");

const ColorMode = enum { auto, always, never };

const Options = struct {
    all: bool = false,
    almost_all: bool = false,
    long: bool = false,
    human: bool = false,
    one_per_line: bool = false,
    classify: bool = false,
    reverse: bool = false,
    sort_time: bool = false,
    sort_size: bool = false,
    color_mode: ColorMode = .auto,
    width_override: ?usize = null,
};

const Entry = struct {
    name: []u8,
    st: sys.StatInfo,
    has_stat: bool,
    target_exists: bool,
    link_target: ?[]u8,

    fn deinit(self: *Entry, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        if (self.link_target) |t| gpa.free(t);
    }
};

pub fn run(gpa: std.mem.Allocator, io: std.Io, args: []const []const u8, is_koreader: bool, tz_env: ?[]const u8) u8 {
    var opts = Options{};
    if (is_koreader) {
        opts.color_mode = .never;
    }

    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(gpa);

    var parse_flags = true;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (parse_flags and std.mem.eql(u8, arg, "--")) {
            parse_flags = false;
            continue;
        }
        if (parse_flags and arg.len > 1 and arg[0] == '-') {
            if (arg[1] == '-') {
                if (std.mem.eql(u8, arg, "--all")) {
                    opts.all = true;
                    opts.almost_all = false;
                } else if (std.mem.eql(u8, arg, "--almost-all")) {
                    opts.almost_all = true;
                    opts.all = false;
                } else if (std.mem.eql(u8, arg, "--human-readable")) {
                    opts.human = true;
                } else if (std.mem.eql(u8, arg, "--classify")) {
                    opts.classify = true;
                } else if (std.mem.eql(u8, arg, "--reverse")) {
                    opts.reverse = true;
                } else if (std.mem.eql(u8, arg, "--color") or std.mem.eql(u8, arg, "--color=always")) {
                    opts.color_mode = .always;
                } else if (std.mem.eql(u8, arg, "--color=auto")) {
                    opts.color_mode = .auto;
                } else if (std.mem.eql(u8, arg, "--color=never")) {
                    opts.color_mode = .never;
                } else if (std.mem.startsWith(u8, arg, "--width=")) {
                    const val = arg["--width=".len..];
                    opts.width_override = std.fmt.parseInt(usize, val, 10) catch {
                        var err_buf: [256]u8 = undefined;
                        const msg = std.fmt.bufPrint(&err_buf, "ls: invalid line width: '{s}'\n", .{val}) catch "ls: invalid line width\n";
                        sys.writeAll(sys.STDERR, msg);
                        return 2;
                    };
                } else {
                    var err_buf: [256]u8 = undefined;
                    const msg = std.fmt.bufPrint(&err_buf, "ls: unrecognized option '{s}'\n", .{arg}) catch "ls: unrecognized option\n";
                    sys.writeAll(sys.STDERR, msg);
                    return 2;
                }
                continue;
            }

            var j: usize = 1;
            while (j < arg.len) : (j += 1) {
                switch (arg[j]) {
                    'a' => {
                        opts.all = true;
                        opts.almost_all = false;
                    },
                    'A' => {
                        opts.almost_all = true;
                        opts.all = false;
                    },
                    'l' => {
                        opts.long = true;
                        opts.one_per_line = false;
                    },
                    'h' => opts.human = true,
                    '1' => {
                        opts.one_per_line = true;
                        opts.long = false;
                    },
                    'F' => opts.classify = true,
                    'r' => opts.reverse = true,
                    't' => {
                        opts.sort_time = true;
                        opts.sort_size = false;
                    },
                    'S' => {
                        opts.sort_size = true;
                        opts.sort_time = false;
                    },
                    'w' => {
                        const val: []const u8 = if (j + 1 < arg.len)
                            arg[j + 1 ..]
                        else if (i + 1 < args.len) blk: {
                            i += 1;
                            break :blk args[i];
                        } else {
                            sys.writeAll(sys.STDERR, "ls: option requires an argument -- 'w'\n");
                            return 2;
                        };
                        opts.width_override = std.fmt.parseInt(usize, val, 10) catch {
                            var err_buf: [256]u8 = undefined;
                            const msg = std.fmt.bufPrint(&err_buf, "ls: invalid line width: '{s}'\n", .{val}) catch "ls: invalid line width\n";
                            sys.writeAll(sys.STDERR, msg);
                            return 2;
                        };
                        break;
                    },
                    else => |ch| {
                        var err_buf: [64]u8 = undefined;
                        const msg = std.fmt.bufPrint(&err_buf, "ls: invalid option -- '{c}'\n", .{ch}) catch "ls: invalid option\n";
                        sys.writeAll(sys.STDERR, msg);
                        return 2;
                    },
                }
            }
            continue;
        }
        paths.append(gpa, arg) catch return 1;
    }

    if (paths.items.len == 0) {
        paths.append(gpa, ".") catch return 1;
    }

    const stdout_is_tty = std.Io.File.stdout().isTty(io) catch false;
    if (is_koreader and stdout_is_tty and opts.width_override == null) {
        opts.width_override = 0;
    }

    const use_color = switch (opts.color_mode) {
        .always => true,
        .never => false,
        .auto => stdout_is_tty and !is_koreader,
    };

    const term_width: usize = if (opts.width_override) |w|
        w
    else blk: {
        const cols = sys.getWinsizeCols(sys.STDOUT);
        break :blk if (cols > 0) cols else 80;
    };

    var id_cache = if (opts.long) sys.IdNameCache.init(gpa) else sys.IdNameCache{};
    defer id_cache.deinit(gpa);

    var tz_cache = if (opts.long) tz.TzCache.init(gpa, tz_env) else tz.TzCache{};
    defer tz_cache.deinit(gpa);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    var file_entries: std.ArrayList(Entry) = .empty;
    defer {
        for (file_entries.items) |*e| e.deinit(gpa);
        file_entries.deinit(gpa);
    }

    var dir_paths: std.ArrayList([]const u8) = .empty;
    defer dir_paths.deinit(gpa);

    var exit_code: u8 = 0;

    for (paths.items) |p| {
        var p_z = sys.StackZ.init(gpa, p) catch return 1;
        defer p_z.deinit(gpa);

        const trailing_slash = p.len > 0 and p[p.len - 1] == '/';
        switch (sys.statPathResult(p_z.ptr(), false)) {
            .err => |err| {
                var err_buf: [512]u8 = undefined;
                const msg = std.fmt.bufPrint(&err_buf, "ls: cannot access '{s}': {s}\n", .{ p, sys.errnoMessage(err) }) catch "ls: error\n";
                sys.writeAll(sys.STDERR, msg);
                exit_code = 2;
            },
            .ok => |lst| {
                if (lst.isDir()) {
                    dir_paths.append(gpa, p) catch return 1;
                } else if (lst.isLnk() and !trailing_slash and !(opts.long or opts.classify)) {
                    if (sys.statPath(p_z.ptr(), true)) |target_st| {
                        if (target_st.isDir()) {
                            dir_paths.append(gpa, p) catch return 1;
                            continue;
                        }
                    }
                    const entry = buildEntry(gpa, linux.AT.FDCWD, p, p_z.ptr(), lst, opts.long, use_color) catch return 1;
                    file_entries.append(gpa, entry) catch return 1;
                } else {
                    const entry = buildEntry(gpa, linux.AT.FDCWD, p, p_z.ptr(), lst, opts.long, use_color) catch return 1;
                    file_entries.append(gpa, entry) catch return 1;
                }
            },
        }
    }

    const multi = paths.items.len > 1;
    if (file_entries.items.len > 0) {
        sortEntries(file_entries.items, opts);
        renderEntries(gpa, &out, file_entries.items, opts, use_color, stdout_is_tty, term_width, &id_cache, &tz_cache) catch return 1;
        if (dir_paths.items.len > 0) out.append(gpa, '\n') catch return 1;
    }

    for (dir_paths.items, 0..) |dir_path, idx| {
        if (multi) {
            if (idx > 0) out.append(gpa, '\n') catch return 1;
            out.appendSlice(gpa, dir_path) catch return 1;
            out.appendSlice(gpa, ":\n") catch return 1;
        }
        if (!listDir(gpa, io, &out, dir_path, opts, use_color, stdout_is_tty, term_width, &id_cache, &tz_cache)) {
            exit_code = 2;
        }
    }

    sys.writeAll(sys.STDOUT, out.items);
    return exit_code;
}

fn listDir(
    gpa: std.mem.Allocator,
    io: std.Io,
    out: *std.ArrayList(u8),
    dir_path: []const u8,
    opts: Options,
    use_color: bool,
    stdout_is_tty: bool,
    term_width: usize,
    id_cache: *sys.IdNameCache,
    tz_cache: *const tz.TzCache,
) bool {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| {
        var err_buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "ls: cannot open directory '{s}': {s}\n", .{ dir_path, @errorName(err) }) catch "ls: error\n";
        sys.writeAll(sys.STDERR, msg);
        return false;
    };
    defer dir.close(io);

    var entries: std.ArrayList(Entry) = .empty;
    defer {
        for (entries.items) |*e| e.deinit(gpa);
        entries.deinit(gpa);
    }

    const needs_stat = opts.long or opts.classify or opts.sort_time or opts.sort_size or use_color;
    var had_err = false;

    if (opts.all) {
        appendDirEntry(gpa, dir.handle, &entries, dir_path, ".", needs_stat, opts.long, use_color, &had_err) catch return false;
        appendDirEntry(gpa, dir.handle, &entries, dir_path, "..", needs_stat, opts.long, use_color, &had_err) catch return false;
    }

    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        const name = ent.name;
        if (name.len > 0 and name[0] == '.') {
            if (!opts.all and !opts.almost_all) continue;
        }
        appendDirEntry(gpa, dir.handle, &entries, dir_path, name, needs_stat, opts.long, use_color, &had_err) catch return false;
    }

    sortEntries(entries.items, opts);
    renderEntries(gpa, out, entries.items, opts, use_color, stdout_is_tty, term_width, id_cache, tz_cache) catch return false;
    return !had_err;
}

fn appendDirEntry(
    gpa: std.mem.Allocator,
    dir_fd: linux.fd_t,
    entries: *std.ArrayList(Entry),
    dir_path: []const u8,
    name: []const u8,
    needs_stat: bool,
    read_target: bool,
    check_link_target: bool,
    had_err: *bool,
) !void {
    if (needs_stat) {
        var name_z = try sys.StackZ.init(gpa, name);
        defer name_z.deinit(gpa);
        switch (sys.statAtResult(dir_fd, name_z.ptr(), false)) {
            .ok => |st| {
                try entries.append(gpa, try buildEntry(gpa, dir_fd, name, name_z.ptr(), st, read_target, check_link_target));
                return;
            },
            .err => |err| {
                var err_buf: [512]u8 = undefined;
                const sep: []const u8 = if (dir_path.len > 0 and dir_path[dir_path.len - 1] != '/') "/" else "";
                const msg = std.fmt.bufPrint(&err_buf, "ls: cannot access '{s}{s}{s}': {s}\n", .{ dir_path, sep, name, sys.errnoMessage(err) }) catch "ls: error\n";
                sys.writeAll(sys.STDERR, msg);
                had_err.* = true;
            },
        }
    }
    try entries.append(gpa, .{
        .name = try gpa.dupe(u8, name),
        .st = std.mem.zeroes(sys.StatInfo),
        .has_stat = false,
        .target_exists = true,
        .link_target = null,
    });
}

fn buildEntry(
    gpa: std.mem.Allocator,
    dir_fd: linux.fd_t,
    name: []const u8,
    path_z: [*:0]const u8,
    st: sys.StatInfo,
    read_target: bool,
    check_link_target: bool,
) !Entry {
    var target_exists = true;
    var link_target: ?[]u8 = null;

    if (st.isLnk()) {
        if (check_link_target) {
            target_exists = sys.statAt(dir_fd, path_z, true) != null;
        }
        if (read_target) {
            var lbuf: [4096]u8 = undefined;
            const rc = linux.readlinkat(dir_fd, path_z, &lbuf, lbuf.len);
            if (!sys.isErr(rc) and rc > 0) {
                link_target = try gpa.dupe(u8, lbuf[0..rc]);
            }
        }
    }

    return .{
        .name = try gpa.dupe(u8, name),
        .st = st,
        .has_stat = true,
        .target_exists = target_exists,
        .link_target = link_target,
    };
}

fn sortEntries(entries: []Entry, opts: Options) void {
    const Ctx = struct { opts: Options };
    std.mem.sort(Entry, entries, Ctx{ .opts = opts }, struct {
        fn lessThan(ctx: Ctx, a: Entry, b: Entry) bool {
            const ord: std.math.Order = if (ctx.opts.sort_time) blk: {
                if (a.st.mtime_sec != b.st.mtime_sec) {
                    break :blk if (a.st.mtime_sec > b.st.mtime_sec) .lt else .gt;
                }
                break :blk std.mem.order(u8, a.name, b.name);
            } else if (ctx.opts.sort_size) blk: {
                if (a.st.size != b.st.size) {
                    break :blk if (a.st.size > b.st.size) .lt else .gt;
                }
                break :blk std.mem.order(u8, a.name, b.name);
            } else std.mem.order(u8, a.name, b.name);

            return if (ctx.opts.reverse) ord == .gt else ord == .lt;
        }
    }.lessThan);
}

fn renderEntries(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    entries: []const Entry,
    opts: Options,
    use_color: bool,
    stdout_is_tty: bool,
    term_width: usize,
    id_cache: *sys.IdNameCache,
    tz_cache: *const tz.TzCache,
) !void {
    if (entries.len == 0) return;

    if (opts.long) {
        var max_nlink_w: usize = 1;
        var max_uid_w: usize = 1;
        var max_gid_w: usize = 1;
        var max_size_w: usize = 1;
        var num_buf: [32]u8 = undefined;

        for (entries) |e| {
            const nl = if (e.has_stat) (std.fmt.bufPrint(&num_buf, "{d}", .{e.st.nlink}) catch "") else "?";
            max_nlink_w = @max(max_nlink_w, nl.len);

            const u_str: []const u8 = if (!e.has_stat)
                "?"
            else
                id_cache.uidName(e.st.uid) orelse (std.fmt.bufPrint(&num_buf, "{d}", .{e.st.uid}) catch "0");
            max_uid_w = @max(max_uid_w, u_str.len);

            const g_str: []const u8 = if (!e.has_stat)
                "?"
            else
                id_cache.gidName(e.st.gid) orelse (std.fmt.bufPrint(&num_buf, "{d}", .{e.st.gid}) catch "0");
            max_gid_w = @max(max_gid_w, g_str.len);

            const sz = if (e.has_stat) formatSize(e.st.size, opts.human, &num_buf) else "?";
            max_size_w = @max(max_size_w, sz.len);
        }

        for (entries) |e| {
            if (e.has_stat) {
                var mode_buf: [10]u8 = undefined;
                formatMode(e.st, &mode_buf);
                try out.appendSlice(gpa, &mode_buf);
            } else {
                try out.appendSlice(gpa, "??????????");
            }
            try out.append(gpa, ' ');

            const nl = if (e.has_stat) (std.fmt.bufPrint(&num_buf, "{d}", .{e.st.nlink}) catch "1") else "?";
            try out.appendNTimes(gpa, ' ', max_nlink_w - nl.len);
            try out.appendSlice(gpa, nl);
            try out.append(gpa, ' ');

            const u_str: []const u8 = if (!e.has_stat)
                "?"
            else
                id_cache.uidName(e.st.uid) orelse (std.fmt.bufPrint(&num_buf, "{d}", .{e.st.uid}) catch "0");
            try out.appendSlice(gpa, u_str);
            try out.appendNTimes(gpa, ' ', max_uid_w - u_str.len + 1);

            const g_str: []const u8 = if (!e.has_stat)
                "?"
            else
                id_cache.gidName(e.st.gid) orelse (std.fmt.bufPrint(&num_buf, "{d}", .{e.st.gid}) catch "0");
            try out.appendSlice(gpa, g_str);
            try out.appendNTimes(gpa, ' ', max_gid_w - g_str.len + 1);

            const sz = if (e.has_stat) formatSize(e.st.size, opts.human, &num_buf) else "?";
            try out.appendNTimes(gpa, ' ', max_size_w - sz.len);
            try out.appendSlice(gpa, sz);
            try out.append(gpa, ' ');

            const ts = if (e.has_stat) formatTimestamp(e.st.mtime_sec, tz_cache, &num_buf) else "????-??-?? ??:??";
            try out.appendSlice(gpa, ts);
            try out.append(gpa, ' ');

            try appendColoredName(gpa, out, e, use_color, opts.classify);
            if (e.link_target) |target| {
                try out.appendSlice(gpa, " -> ");
                try out.appendSlice(gpa, target);
            }
            try out.append(gpa, '\n');
        }
        return;
    }

    if (opts.one_per_line or (!stdout_is_tty and opts.width_override == null)) {
        for (entries) |e| {
            try appendColoredName(gpa, out, e, use_color, opts.classify);
            try out.append(gpa, '\n');
        }
        return;
    }

    if (term_width == 0) {
        for (entries, 0..) |e, idx| {
            if (idx > 0) try out.appendSlice(gpa, "  ");
            try appendColoredName(gpa, out, e, use_color, opts.classify);
        }
        try out.append(gpa, '\n');
        return;
    }

    var max_w: usize = 0;
    for (entries) |e| {
        const suffix_w: usize = if (opts.classify and classifySuffix(e) != null) 1 else 0;
        max_w = @max(max_w, utf8.displayWidth(e.name) + suffix_w);
    }

    const col_w = max_w + 2;
    const cols = @max(@as(usize, 1), (term_width + 2) / col_w);
    const rows = (entries.len + cols - 1) / cols;

    var r: usize = 0;
    while (r < rows) : (r += 1) {
        var col: usize = 0;
        while (col < cols) : (col += 1) {
            const idx = col * rows + r;
            if (idx >= entries.len) break;
            const e = entries[idx];
            try appendColoredName(gpa, out, e, use_color, opts.classify);
            if (col + 1 < cols and (col + 1) * rows + r < entries.len) {
                const suffix_w: usize = if (opts.classify and classifySuffix(e) != null) 1 else 0;
                const w = utf8.displayWidth(e.name) + suffix_w;
                try out.appendNTimes(gpa, ' ', col_w - w);
            }
        }
        try out.append(gpa, '\n');
    }
}

fn formatTimestamp(sec: i64, tz_cache: *const tz.TzCache, buf: *[32]u8) []const u8 {
    const local_sec = sec + @as(i64, tz_cache.offsetFor(sec));
    if (local_sec < 0) return "1970-01-01 00:00";
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(local_sec) };
    const ed = es.getEpochDay();
    const yd = ed.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(
        buf,
        "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}",
        .{
            yd.year,
            md.month.numeric(),
            @as(u32, md.day_index) + 1,
            ds.getHoursIntoDay(),
            ds.getMinutesIntoHour(),
        },
    ) catch "1970-01-01 00:00";
}

fn classifySuffix(e: Entry) ?u8 {
    if (!e.has_stat) return null;
    if (e.st.isDir()) return '/';
    if (e.st.isLnk()) return '@';
    if (e.st.isFifo()) return '|';
    if (e.st.isSock()) return '=';
    if ((e.st.mode & 0o111) != 0) return '*';
    return null;
}

fn appendColoredName(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    e: Entry,
    use_color: bool,
    classify: bool,
) !void {
    const color: ?[]const u8 = if (use_color and e.has_stat) blk: {
        if (e.st.isDir()) break :blk "\x1b[1;34m";
        if (e.st.isLnk()) break :blk if (e.target_exists) "\x1b[1;36m" else "\x1b[1;31m";
        if (e.st.isFifo() or e.st.isChr() or e.st.isBlk()) break :blk "\x1b[1;33m";
        if (e.st.isSock()) break :blk "\x1b[1;35m";
        if ((e.st.mode & 0o111) != 0) break :blk "\x1b[1;32m";
        if (isArchive(e.name)) break :blk "\x1b[1;31m";
        break :blk null;
    } else null;

    if (color) |seq| try out.appendSlice(gpa, seq);
    try out.appendSlice(gpa, e.name);
    if (color != null) try out.appendSlice(gpa, "\x1b[0m");
    if (classify) {
        if (classifySuffix(e)) |ch| try out.append(gpa, ch);
    }
}

fn isArchive(name: []const u8) bool {
    const exts = [_][]const u8{ ".tar", ".gz", ".tgz", ".xz", ".bz2", ".zip", ".7z", ".zst" };
    for (exts) |ext| {
        if (std.mem.endsWith(u8, name, ext)) return true;
    }
    return false;
}

fn formatMode(st: sys.StatInfo, buf: *[10]u8) void {
    const m = st.mode;
    buf[0] = if (st.isDir()) 'd' else if (st.isLnk()) 'l' else if (st.isChr()) 'c' else if (st.isBlk()) 'b' else if (st.isFifo()) 'p' else if (st.isSock()) 's' else '-';
    buf[1] = if ((m & 0o400) != 0) 'r' else '-';
    buf[2] = if ((m & 0o200) != 0) 'w' else '-';
    buf[3] = if ((m & 0o4000) != 0)
        (if ((m & 0o100) != 0) 's' else 'S')
    else if ((m & 0o100) != 0)
        'x'
    else
        '-';
    buf[4] = if ((m & 0o040) != 0) 'r' else '-';
    buf[5] = if ((m & 0o020) != 0) 'w' else '-';
    buf[6] = if ((m & 0o2000) != 0)
        (if ((m & 0o010) != 0) 's' else 'S')
    else if ((m & 0o010) != 0)
        'x'
    else
        '-';
    buf[7] = if ((m & 0o004) != 0) 'r' else '-';
    buf[8] = if ((m & 0o002) != 0) 'w' else '-';
    buf[9] = if ((m & 0o1000) != 0)
        (if ((m & 0o001) != 0) 't' else 'T')
    else if ((m & 0o001) != 0)
        'x'
    else
        '-';
}

fn formatSize(size: i64, human: bool, buf: *[32]u8) []const u8 {
    if (!human or size < 1024) {
        return std.fmt.bufPrint(buf, "{d}", .{size}) catch "0";
    }
    const units = [_]u8{ 'K', 'M', 'G', 'T', 'P', 'E' };
    var val: u64 = @intCast(size);
    var u_idx: usize = 0;
    while (true) : (u_idx += 1) {
        const rem = val & 1023;
        val >>= 10;
        if (val < 10) {
            const tenths = (rem * 10 + 512) >> 10;
            if (tenths == 10) {
                val += 1;
                if (val < 10) {
                    return std.fmt.bufPrint(buf, "{d}.0{c}", .{ val, units[u_idx] }) catch "0";
                }
                return std.fmt.bufPrint(buf, "{d}{c}", .{ val, units[u_idx] }) catch "0";
            }
            return std.fmt.bufPrint(buf, "{d}.{d}{c}", .{ val, tenths, units[u_idx] }) catch "0";
        }
        const rounded = val + @intFromBool(rem >= 512);
        if (rounded < 1024 or u_idx + 1 == units.len) {
            return std.fmt.bufPrint(buf, "{d}{c}", .{ rounded, units[u_idx] }) catch "0";
        }
    }
}

test "formatMode renders suid, sgid and sticky bits" {
    var buf: [10]u8 = undefined;
    formatMode(.{ .mode = linux.S.IFREG | 0o4755, .size = 0, .mtime_sec = 0, .nlink = 1, .uid = 0, .gid = 0 }, &buf);
    try std.testing.expectEqualStrings("-rwsr-xr-x", &buf);

    formatMode(.{ .mode = linux.S.IFDIR | 0o3770, .size = 0, .mtime_sec = 0, .nlink = 1, .uid = 0, .gid = 0 }, &buf);
    try std.testing.expectEqualStrings("drwxrws--T", &buf);
}

test "formatSize uses integer rounding without floats" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0", formatSize(0, true, &buf));
    try std.testing.expectEqualStrings("1023", formatSize(1023, true, &buf));
    try std.testing.expectEqualStrings("1.0K", formatSize(1024, true, &buf));
    try std.testing.expectEqualStrings("1.5K", formatSize(1536, true, &buf));
    try std.testing.expectEqualStrings("10K", formatSize(10239, true, &buf));
    try std.testing.expectEqualStrings("10K", formatSize(10240, true, &buf));
    try std.testing.expectEqualStrings("1.0M", formatSize(1024 * 1024 - 1, true, &buf));
    try std.testing.expectEqualStrings("1.5M", formatSize(1536 * 1024, true, &buf));
    try std.testing.expectEqualStrings("1024", formatSize(1024, false, &buf));
}
