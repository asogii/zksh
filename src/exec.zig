const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const ls = @import("ls.zig");

pub const FALLBACK_SHELL = "/bin/sh";
pub const EnvMap = std.process.Environ.Map;

pub const ShellState = struct {
    previous_dir: ?[]u8 = null,
    cached_commands: std.ArrayList([]u8) = .empty,
    is_koreader: bool = false,
    last_status: u8 = 0,
    exe_path: []u8,
    env_map: *EnvMap,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, env_map: *EnvMap, is_koreader: bool) !ShellState {
        var exe_buf: [4096]u8 = undefined;
        const exe_slice = if (std.process.executablePath(io, &exe_buf)) |n|
            exe_buf[0..n]
        else |_|
            "/mnt/us/home/.local/bin/zksh";

        var st = ShellState{
            .is_koreader = is_koreader,
            .exe_path = try gpa.dupe(u8, exe_slice),
            .env_map = env_map,
        };
        try st.rehash(gpa, io);
        return st;
    }

    pub fn deinit(self: *ShellState, gpa: std.mem.Allocator) void {
        if (self.previous_dir) |p| gpa.free(p);
        for (self.cached_commands.items) |cmd| gpa.free(cmd);
        self.cached_commands.deinit(gpa);
        gpa.free(self.exe_path);
    }

    pub fn rehash(self: *ShellState, gpa: std.mem.Allocator, io: std.Io) !void {
        for (self.cached_commands.items) |cmd| gpa.free(cmd);
        self.cached_commands.clearRetainingCapacity();

        const builtins = [_][]const u8{ "cd", "exit", "export", "ls", "quit", "rehash", "unset" };
        for (builtins) |b| {
            try self.cached_commands.append(gpa, try gpa.dupe(u8, b));
        }

        if (self.env_map.get("PATH")) |raw_path| {
            var it = std.mem.splitScalar(u8, raw_path, ':');
            while (it.next()) |dir_path| {
                if (dir_path.len == 0) continue;
                var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
                defer dir.close(io);

                var dir_it = dir.iterate();
                while (dir_it.next(io) catch null) |ent| {
                    if (ent.name.len == 0 or ent.name[0] == '.') continue;
                    const full_z = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dir_path, ent.name }, 0) catch continue;
                    defer gpa.free(full_z);

                    if (sys.statPath(full_z.ptr, true)) |st| {
                        if (st.isReg() and (st.mode & 0o111) != 0) {
                            self.cached_commands.append(gpa, try gpa.dupe(u8, ent.name)) catch continue;
                        }
                    }
                }
            }
        }

        std.mem.sort([]u8, self.cached_commands.items, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);

        if (self.cached_commands.items.len > 1) {
            var w: usize = 1;
            var r: usize = 1;
            while (r < self.cached_commands.items.len) : (r += 1) {
                if (std.mem.eql(u8, self.cached_commands.items[r], self.cached_commands.items[w - 1])) {
                    gpa.free(self.cached_commands.items[r]);
                } else {
                    self.cached_commands.items[w] = self.cached_commands.items[r];
                    w += 1;
                }
            }
            self.cached_commands.items.len = w;
        }
    }
};

pub const InjectSpec = struct {
    cmd: []const u8,
    row: usize,
    col: ?usize,
};

pub fn hasLineContinuation(line: []const u8) bool {
    var count: usize = 0;
    var i = line.len;
    while (i > 0 and line[i - 1] == '\\') : (i -= 1) {
        count += 1;
    }
    return (count % 2) == 1;
}

pub fn parseInject(line: []const u8) ?InjectSpec {
    const idx = std.mem.lastIndexOf(u8, line, "|>") orelse return null;
    const left = std.mem.trim(u8, line[0..idx], " \t");
    if (left.len == 0) return null;
    const right = std.mem.trim(u8, line[idx + 2 ..], " \t");
    if (right.len == 0) return .{ .cmd = left, .row = 1, .col = null };

    var it = std.mem.tokenizeAny(u8, right, " \t");
    const row_s = it.next() orelse return .{ .cmd = left, .row = 1, .col = null };
    const row = std.fmt.parseInt(usize, row_s, 10) catch return null;
    const col: ?usize = if (it.next()) |col_s|
        std.fmt.parseInt(usize, col_s, 10) catch return null
    else
        null;
    if (it.next() != null) return null;
    return .{ .cmd = left, .row = row, .col = col };
}

pub fn stripAnsiAndControl(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var i: usize = 0;
    while (i < raw.len) {
        const ch = raw[i];
        if (ch == 0x1b) {
            i += 1;
            if (i < raw.len and raw[i] == '[') {
                i += 1;
                while (i < raw.len and !(raw[i] >= 0x40 and raw[i] <= 0x7E)) : (i += 1) {}
                if (i < raw.len) i += 1;
            } else if (i < raw.len and raw[i] == ']') {
                i += 1;
                while (i < raw.len) : (i += 1) {
                    if (raw[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (raw[i] == 0x1b and i + 1 < raw.len and raw[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                }
            } else if (i < raw.len) {
                i += 1;
            }
            continue;
        }
        if (ch == '\n') {
            try out.append(gpa, '\n');
        } else if (ch == '\t') {
            try out.append(gpa, ' ');
        } else if (ch >= 0x20 and ch != 0x7F) {
            try out.append(gpa, ch);
        }
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

pub fn runInject(gpa: std.mem.Allocator, state: *ShellState, spec: InjectSpec) ?[]u8 {
    var fds: [2]linux.fd_t = undefined;
    if (sys.isErr(linux.pipe2(&fds, .{}))) return null;

    const envp = buildEnvp(gpa, state.env_map, state.exe_path) catch {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
        return null;
    };
    defer freeEnvp(gpa, envp);

    const pid_rc = linux.fork();
    if (sys.isErr(pid_rc)) {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
        return null;
    }
    const pid: linux.pid_t = @intCast(pid_rc);

    if (pid == 0) {
        restoreDefaultSignals();
        _ = linux.close(fds[0]);
        const devnull_rc = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        if (!sys.isErr(devnull_rc)) {
            const devnull: linux.fd_t = @intCast(devnull_rc);
            _ = linux.dup2(devnull, sys.STDIN);
            _ = linux.dup2(devnull, sys.STDERR);
            _ = linux.close(devnull);
        }
        _ = linux.dup2(fds[1], sys.STDOUT);
        _ = linux.close(fds[1]);

        execWrappedShell(gpa, spec.cmd, envp);
        linux.exit_group(127);
    }

    _ = linux.close(fds[1]);
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);

    var buf: [2048]u8 = undefined;
    while (true) {
        const rc = linux.read(fds[0], &buf, buf.len);
        if (sys.isErr(rc)) {
            if (sys.isEintr(rc)) continue;
            break;
        }
        if (rc == 0) break;
        raw.appendSlice(gpa, buf[0..rc]) catch break;
    }
    _ = linux.close(fds[0]);

    state.last_status = waitChild(pid);

    const cleaned = stripAnsiAndControl(gpa, raw.items) catch return null;
    defer gpa.free(cleaned);

    if (spec.row == 0) return null;
    var line_it = std.mem.splitScalar(u8, cleaned, '\n');
    var cur_row: usize = 0;
    while (line_it.next()) |line| {
        cur_row += 1;
        if (cur_row == spec.row) {
            if (spec.col) |target_col| {
                if (target_col == 0) return null;
                var col_it = std.mem.tokenizeAny(u8, line, " \t");
                var cur_col: usize = 0;
                while (col_it.next()) |tok| {
                    cur_col += 1;
                    if (cur_col == target_col) {
                        return gpa.dupe(u8, tok) catch null;
                    }
                }
                return null;
            }
            return gpa.dupe(u8, std.mem.trim(u8, line, " \t")) catch null;
        }
    }
    return null;
}

pub fn needsPosixShell(line: []const u8) bool {
    if (std.mem.indexOfScalar(u8, line, '\n') != null) return true;

    var in_single = false;
    var in_double = false;
    var escaped = false;
    var first_word_done = false;
    var seen_non_ws = false;

    for (line, 0..) |ch, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (in_single) {
            if (ch == '\'') in_single = false;
            continue;
        }
        if (in_double) {
            if (ch == '\\') {
                escaped = true;
            } else if (ch == '"') {
                in_double = false;
            } else if (ch == '`' or (ch == '$' and i + 1 < line.len and line[i + 1] == '(')) {
                return true;
            }
            continue;
        }
        switch (ch) {
            '\\' => escaped = true,
            '\'' => {
                in_single = true;
                seen_non_ws = true;
            },
            '"' => {
                in_double = true;
                seen_non_ws = true;
            },
            ' ', '\t' => {
                if (seen_non_ws) first_word_done = true;
            },
            '|', '>', '<', '&', ';', '*', '?', '[', '`' => return true,
            '$' => {
                if (i + 1 < line.len and line[i + 1] == '(') return true;
                seen_non_ws = true;
            },
            '=' => {
                if (!first_word_done and seen_non_ws) return true;
            },
            else => seen_non_ws = true,
        }
    }
    return false;
}

pub fn splitAndExpand(
    gpa: std.mem.Allocator,
    env_map: ?*const EnvMap,
    last_status: u8,
    line: []const u8,
) !std.ArrayList([]u8) {
    var words: std.ArrayList([]u8) = .empty;
    errdefer {
        for (words.items) |w| gpa.free(w);
        words.deinit(gpa);
    }

    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(gpa);

    var in_word = false;
    var in_single = false;
    var in_double = false;
    var i: usize = 0;

    while (i < line.len) {
        const ch = line[i];

        if (in_single) {
            if (ch == '\'') {
                in_single = false;
            } else {
                try cur.append(gpa, ch);
            }
            i += 1;
            continue;
        }

        if (in_double) {
            if (ch == '"') {
                in_double = false;
                i += 1;
            } else if (ch == '\\' and i + 1 < line.len) {
                const next = line[i + 1];
                if (next == '"' or next == '\\' or next == '$' or next == '`') {
                    try cur.append(gpa, next);
                    i += 2;
                } else {
                    try cur.append(gpa, ch);
                    i += 1;
                }
            } else if (ch == '$') {
                i = try appendEnvVar(gpa, env_map, last_status, &cur, line, i);
            } else {
                try cur.append(gpa, ch);
                i += 1;
            }
            continue;
        }

        if (ch == ' ' or ch == '\t') {
            if (in_word) {
                try words.append(gpa, try cur.toOwnedSlice(gpa));
                in_word = false;
            }
            i += 1;
            continue;
        }

        if (!in_word and ch == '~' and (i + 1 == line.len or line[i + 1] == '/' or line[i + 1] == ' ' or line[i + 1] == '\t')) {
            in_word = true;
            if (env_map) |m| {
                if (m.get("HOME")) |home| {
                    try cur.appendSlice(gpa, home);
                } else {
                    try cur.append(gpa, '~');
                }
            } else {
                try cur.append(gpa, '~');
            }
            i += 1;
            continue;
        }

        in_word = true;
        if (ch == '\'') {
            in_single = true;
            i += 1;
        } else if (ch == '"') {
            in_double = true;
            i += 1;
        } else if (ch == '\\' and i + 1 < line.len) {
            try cur.append(gpa, line[i + 1]);
            i += 2;
        } else if (ch == '$') {
            i = try appendEnvVar(gpa, env_map, last_status, &cur, line, i);
        } else {
            try cur.append(gpa, ch);
            i += 1;
        }
    }

    if (in_single or in_double) return error.UnclosedQuote;
    if (in_word) try words.append(gpa, try cur.toOwnedSlice(gpa));
    return words;
}

fn appendEnvVar(
    gpa: std.mem.Allocator,
    env_map: ?*const EnvMap,
    last_status: u8,
    out: *std.ArrayList(u8),
    line: []const u8,
    start: usize,
) !usize {
    const i = start + 1;
    if (i >= line.len) {
        try out.append(gpa, '$');
        return i;
    }

    if (line[i] == '?') {
        var num_buf: [8]u8 = undefined;
        const s = std.fmt.bufPrint(&num_buf, "{d}", .{last_status}) catch "0";
        try out.appendSlice(gpa, s);
        return i + 1;
    }

    var name_start = i;
    var name_end = i;
    var next_pos = i;

    if (line[i] == '{') {
        name_start = i + 1;
        const close = std.mem.indexOfScalarPos(u8, line, name_start, '}') orelse {
            try out.append(gpa, '$');
            return i;
        };
        name_end = close;
        next_pos = close + 1;
        if (std.mem.eql(u8, line[name_start..name_end], "?")) {
            var num_buf: [8]u8 = undefined;
            const s = std.fmt.bufPrint(&num_buf, "{d}", .{last_status}) catch "0";
            try out.appendSlice(gpa, s);
            return next_pos;
        }
    } else if (isVarStart(line[i])) {
        name_end = i + 1;
        while (name_end < line.len and isVarCont(line[name_end])) : (name_end += 1) {}
        next_pos = name_end;
    } else {
        try out.append(gpa, '$');
        return i;
    }

    if (name_end > name_start) {
        if (env_map) |m| {
            if (m.get(line[name_start..name_end])) |val| {
                try out.appendSlice(gpa, val);
            }
        }
    }
    return next_pos;
}

fn isVarStart(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or ch == '_';
}

fn isVarCont(ch: u8) bool {
    return isVarStart(ch) or (ch >= '0' and ch <= '9');
}

pub fn isValidIdentifier(name: []const u8) bool {
    if (name.len == 0 or !isVarStart(name[0])) return false;
    for (name[1..]) |ch| {
        if (!isVarCont(ch)) return false;
    }
    return true;
}

fn removeEnvKey(env_map: *EnvMap, key: []const u8) void {
    if (@hasDecl(EnvMap, "swapRemove")) {
        if (@typeInfo(@TypeOf(EnvMap.swapRemove)).@"fn".return_type == void) {
            env_map.swapRemove(key);
        } else {
            _ = env_map.swapRemove(key);
        }
    } else if (@hasDecl(EnvMap, "remove")) {
        if (@typeInfo(@TypeOf(EnvMap.remove)).@"fn".return_type == void) {
            env_map.remove(key);
        } else {
            _ = env_map.remove(key);
        }
    }
}

pub fn execute(gpa: std.mem.Allocator, io: std.Io, state: *ShellState, line: []const u8) !bool {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return false;

    if (std.mem.indexOfScalar(u8, line, '\n') != null) {
        state.last_status = runPosixShell(gpa, state, line);
        return false;
    }

    if (needsPosixShell(trimmed)) {
        state.last_status = runPosixShell(gpa, state, trimmed);
        return false;
    }

    var words = splitAndExpand(gpa, state.env_map, state.last_status, trimmed) catch {
        sys.writeAll(sys.STDERR, "zksh: syntax error: unclosed quote\n");
        state.last_status = 2;
        return false;
    };
    defer {
        for (words.items) |w| gpa.free(w);
        words.deinit(gpa);
    }
    if (words.items.len == 0) return false;

    const cmd = words.items[0];
    if (std.mem.eql(u8, cmd, "exit") or std.mem.eql(u8, cmd, "quit")) {
        if (words.items.len > 1) {
            state.last_status = std.fmt.parseInt(u8, words.items[1], 10) catch 2;
        }
        return true;
    }
    if (std.mem.eql(u8, cmd, "rehash")) {
        try state.rehash(gpa, io);
        if (state.is_koreader) {
            sys.writeAll(sys.STDOUT, "Command cache rebuilt\n");
        } else {
            sys.writeAll(sys.STDOUT, "\x1b[1;32mCommand cache rebuilt\x1b[0m\n");
        }
        state.last_status = 0;
        return false;
    }
    if (std.mem.eql(u8, cmd, "cd")) {
        state.last_status = runCd(gpa, io, state, if (words.items.len > 1) words.items[1] else null);
        return false;
    }
    if (std.mem.eql(u8, cmd, "export")) {
        state.last_status = runExport(gpa, io, state, words.items[1..]);
        return false;
    }
    if (std.mem.eql(u8, cmd, "unset")) {
        state.last_status = runUnset(gpa, io, state, words.items[1..]);
        return false;
    }
    if (std.mem.eql(u8, cmd, "ls")) {
        state.last_status = ls.run(gpa, io, words.items[1..], state.is_koreader, state.env_map.get("TZ"));
        return false;
    }

    state.last_status = runExternal(gpa, state, words.items);
    return false;
}

fn runExport(gpa: std.mem.Allocator, io: std.Io, state: *ShellState, args: []const []u8) u8 {
    if (args.len == 0) {
        var keys: std.ArrayList([]const u8) = .empty;
        defer keys.deinit(gpa);

        var it = state.env_map.iterator();
        while (it.next()) |entry| {
            keys.append(gpa, entry.key_ptr.*) catch break;
        }
        std.mem.sort([]const u8, keys.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        for (keys.items) |k| {
            const v = state.env_map.get(k) orelse "";
            out.appendSlice(gpa, "export ") catch break;
            out.appendSlice(gpa, k) catch break;
            out.appendSlice(gpa, "='") catch break;
            for (v) |ch| {
                if (ch == '\'') {
                    out.appendSlice(gpa, "'\\''") catch break;
                } else {
                    out.append(gpa, ch) catch break;
                }
            }
            out.appendSlice(gpa, "'\n") catch break;
        }
        sys.writeAll(sys.STDOUT, out.items);
        return 0;
    }

    var ret: u8 = 0;
    var path_changed = false;
    for (args) |arg| {
        if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
            const key = arg[0..eq];
            const val = arg[eq + 1 ..];
            if (!isValidIdentifier(key)) {
                var err_buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&err_buf, "zksh: export: '{s}': not a valid identifier\n", .{arg}) catch "zksh: export: invalid identifier\n";
                sys.writeAll(sys.STDERR, msg);
                ret = 1;
                continue;
            }
            state.env_map.put(key, val) catch {
                ret = 1;
                continue;
            };
            if (std.mem.eql(u8, key, "PATH")) path_changed = true;
        } else if (!isValidIdentifier(arg)) {
            var err_buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&err_buf, "zksh: export: '{s}': not a valid identifier\n", .{arg}) catch "zksh: export: invalid identifier\n";
            sys.writeAll(sys.STDERR, msg);
            ret = 1;
        }
    }
    if (path_changed) state.rehash(gpa, io) catch {};
    return ret;
}

fn runUnset(gpa: std.mem.Allocator, io: std.Io, state: *ShellState, args: []const []u8) u8 {
    var ret: u8 = 0;
    var path_changed = false;
    for (args) |arg| {
        if (!isValidIdentifier(arg)) {
            var err_buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&err_buf, "zksh: unset: '{s}': not a valid identifier\n", .{arg}) catch "zksh: unset: invalid identifier\n";
            sys.writeAll(sys.STDERR, msg);
            ret = 1;
            continue;
        }
        removeEnvKey(state.env_map, arg);
        if (std.mem.eql(u8, arg, "PATH")) path_changed = true;
    }
    if (path_changed) state.rehash(gpa, io) catch {};
    return ret;
}

fn runCd(gpa: std.mem.Allocator, io: std.Io, state: *ShellState, arg: ?[]const u8) u8 {
    var cwd_buf: [4096]u8 = undefined;
    const old_cwd: ?[]const u8 = if (std.process.currentPath(io, &cwd_buf)) |n| cwd_buf[0..n] else |_| null;

    const target: []const u8 = if (arg) |a| blk: {
        if (std.mem.eql(u8, a, "-")) {
            if (state.previous_dir) |prev| {
                sys.writeAll(sys.STDOUT, prev);
                sys.writeAll(sys.STDOUT, "\n");
                break :blk prev;
            }
            sys.writeAll(sys.STDERR, "cd: no previous directory\n");
            return 1;
        }
        break :blk a;
    } else state.env_map.get("HOME") orelse "/mnt/us/home";

    const target_z = gpa.dupeSentinel(u8, target, 0) catch return 1;
    defer gpa.free(target_z);

    if (sys.isErr(linux.chdir(target_z.ptr))) {
        var err_buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "cd: cannot change directory to '{s}'\n", .{target}) catch "cd failed\n";
        sys.writeAll(sys.STDERR, msg);
        return 1;
    }

    if (old_cwd) |old| {
        if (gpa.dupe(u8, old) catch null) |saved| {
            if (state.previous_dir) |prev| gpa.free(prev);
            state.previous_dir = saved;
        }
        state.env_map.put("OLDPWD", old) catch {};
    }
    var new_buf: [4096]u8 = undefined;
    if (std.process.currentPath(io, &new_buf)) |n| {
        state.env_map.put("PWD", new_buf[0..n]) catch {};
    } else |_| {}
    return 0;
}

pub fn buildEnvp(gpa: std.mem.Allocator, env_map: *const EnvMap, zksh_exe: ?[]const u8) ![:null]?[*:0]u8 {
    var list: std.ArrayList(?[*:0]u8) = .empty;
    errdefer {
        for (list.items) |item| {
            if (item) |p| gpa.free(std.mem.span(p));
        }
        list.deinit(gpa);
    }

    var it = env_map.iterator();
    while (it.next()) |entry| {
        if (zksh_exe != null and std.mem.eql(u8, entry.key_ptr.*, "ZKSH_EXE")) continue;
        const kv = try std.fmt.allocPrintSentinel(gpa, "{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }, 0);
        try list.append(gpa, kv.ptr);
    }
    if (zksh_exe) |exe| {
        const kv = try std.fmt.allocPrintSentinel(gpa, "ZKSH_EXE={s}", .{exe}, 0);
        try list.append(gpa, kv.ptr);
    }
    return list.toOwnedSliceSentinel(gpa, null);
}

pub fn freeEnvp(gpa: std.mem.Allocator, envp: [:null]?[*:0]u8) void {
    for (envp) |item| {
        if (item) |p| gpa.free(std.mem.span(p));
    }
    gpa.free(envp);
}

fn runExternal(gpa: std.mem.Allocator, state: *const ShellState, words: []const []u8) u8 {
    const envp = buildEnvp(gpa, state.env_map, null) catch return 1;
    defer freeEnvp(gpa, envp);

    const pid_rc = linux.fork();
    if (sys.isErr(pid_rc)) {
        sys.writeAll(sys.STDERR, "zksh: fork failed\n");
        return 1;
    }
    const pid: linux.pid_t = @intCast(pid_rc);

    if (pid == 0) {
        restoreDefaultSignals();
        var argv: std.ArrayList(?[*:0]u8) = .empty;
        for (words) |w| {
            const wz = gpa.dupeSentinel(u8, w, 0) catch linux.exit_group(127);
            argv.append(gpa, wz.ptr) catch linux.exit_group(127);
        }
        const argv_z = argv.toOwnedSliceSentinel(gpa, null) catch linux.exit_group(127);
        execvpWithEnv(gpa, words[0], argv_z.ptr, envp.ptr, state.env_map.get("PATH"));

        var err_buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "zksh: {s}: command not found\n", .{words[0]}) catch "zksh: exec failed\n";
        sys.writeAll(sys.STDERR, msg);
        linux.exit_group(127);
    }

    return waitChild(pid);
}

fn execvpWithEnv(
    gpa: std.mem.Allocator,
    cmd: []const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    path_env: ?[]const u8,
) void {
    if (std.mem.indexOfScalar(u8, cmd, '/') != null) {
        const cmd_z = gpa.dupeSentinel(u8, cmd, 0) catch return;
        _ = linux.execve(cmd_z.ptr, argv, envp);
        return;
    }

    const search_path = path_env orelse "/usr/sbin:/usr/bin:/sbin:/bin";
    var it = std.mem.splitScalar(u8, search_path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full_z = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dir, cmd }, 0) catch continue;
        _ = linux.execve(full_z.ptr, argv, envp);
        gpa.free(full_z);
    }
}

fn runPosixShell(gpa: std.mem.Allocator, state: *const ShellState, line: []const u8) u8 {
    const envp = buildEnvp(gpa, state.env_map, state.exe_path) catch return 1;
    defer freeEnvp(gpa, envp);

    const pid_rc = linux.fork();
    if (sys.isErr(pid_rc)) {
        sys.writeAll(sys.STDERR, "zksh: fork failed\n");
        return 1;
    }
    const pid: linux.pid_t = @intCast(pid_rc);

    if (pid == 0) {
        restoreDefaultSignals();
        execWrappedShell(gpa, line, envp);
        linux.exit_group(127);
    }

    return waitChild(pid);
}

pub fn waitStatusToExitCode(status: i32) u8 {
    const w: u32 = @bitCast(status);
    const sig = w & 0x7f;
    if (sig == 0) return @intCast((w >> 8) & 0xff);
    if (sig != 0x7f) return @truncate(128 + sig);
    return 1;
}

fn waitChild(pid: linux.pid_t) u8 {
    var status: i32 = 0;
    while (true) {
        const rc = linux.waitpid(pid, &status, 0);
        if (!sys.isErr(rc)) return waitStatusToExitCode(status);
        if (!sys.isEintr(rc)) return 1;
    }
}

fn execWrappedShell(gpa: std.mem.Allocator, line: []const u8, envp: [:null]?[*:0]u8) void {
    const wrapped = std.fmt.allocPrintSentinel(
        gpa,
        "ls() {{ \"$ZKSH_EXE\" ls \"$@\"; }}; {s}",
        .{line},
        0,
    ) catch linux.exit_group(127);

    const argv = [_:null]?[*:0]const u8{
        FALLBACK_SHELL,
        "-c",
        wrapped.ptr,
    };
    _ = linux.execve(FALLBACK_SHELL, &argv, envp.ptr);
}

pub fn execFallbackShellScript(gpa: std.mem.Allocator, env_map: *const EnvMap, script: []const u8) noreturn {
    const envp = buildEnvp(gpa, env_map, null) catch std.process.exit(1);
    const script_z = gpa.dupeSentinel(u8, script, 0) catch std.process.exit(1);
    const argv = [_:null]?[*:0]const u8{
        FALLBACK_SHELL,
        "-c",
        script_z.ptr,
    };
    _ = linux.execve(FALLBACK_SHELL, &argv, envp.ptr);
    sys.writeAll(sys.STDERR, "zksh: failed to exec /bin/sh\n");
    std.process.exit(127);
}

pub fn execFallbackShellInteractive(gpa: std.mem.Allocator, env_map: *const EnvMap) noreturn {
    const envp = buildEnvp(gpa, env_map, null) catch std.process.exit(1);
    const argv = [_:null]?[*:0]const u8{FALLBACK_SHELL};
    _ = linux.execve(FALLBACK_SHELL, &argv, envp.ptr);
    sys.writeAll(sys.STDERR, "zksh: failed to exec /bin/sh\n");
    std.process.exit(127);
}

pub fn restoreDefaultSignals() void {
    sys.setSignalDefault(.INT);
    sys.setSignalDefault(.QUIT);
    sys.setSignalDefault(.TSTP);
    sys.setSignalDefault(.HUP);
    sys.setSignalDefault(.TERM);
}

test "hasLineContinuation parity" {
    try std.testing.expect(!hasLineContinuation(""));
    try std.testing.expect(!hasLineContinuation("echo hi"));
    try std.testing.expect(hasLineContinuation("echo hi \\"));
    try std.testing.expect(!hasLineContinuation("echo hi \\\\"));
    try std.testing.expect(hasLineContinuation("echo hi \\\\\\"));
    try std.testing.expect(!hasLineContinuation("echo hi \\ "));
}

test "splitAndExpand preserves single quotes and expands $?" {
    const gpa = std.testing.allocator;
    var words = try splitAndExpand(gpa, null, 42, "echo '$?' $? \"${?}\" c\\ d");
    defer {
        for (words.items) |w| gpa.free(w);
        words.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, 5), words.items.len);
    try std.testing.expectEqualStrings("echo", words.items[0]);
    try std.testing.expectEqualStrings("$?", words.items[1]);
    try std.testing.expectEqualStrings("42", words.items[2]);
    try std.testing.expectEqualStrings("42", words.items[3]);
    try std.testing.expectEqualStrings("c d", words.items[4]);
}

test "needsPosixShell respects quotes, export and multiline" {
    try std.testing.expect(!needsPosixShell("echo 'a|b' \"c>d\""));
    try std.testing.expect(!needsPosixShell("export FOO=bar"));
    try std.testing.expect(needsPosixShell("ls -la | grep foo"));
    try std.testing.expect(needsPosixShell("FOO=1 env"));
    try std.testing.expect(needsPosixShell("echo a\necho b"));
}

test "waitStatusToExitCode" {
    try std.testing.expectEqual(@as(u8, 0), waitStatusToExitCode(0));
    try std.testing.expectEqual(@as(u8, 2), waitStatusToExitCode(2 << 8));
    try std.testing.expectEqual(@as(u8, 130), waitStatusToExitCode(2));
}

test "isValidIdentifier" {
    try std.testing.expect(isValidIdentifier("FOO_1"));
    try std.testing.expect(!isValidIdentifier("1FOO"));
    try std.testing.expect(!isValidIdentifier("FOO-BAR"));
    try std.testing.expect(!isValidIdentifier(""));
}

test "stripAnsiAndControl removes CSI sequences" {
    const gpa = std.testing.allocator;
    const res = try stripAnsiAndControl(gpa, "\x1b[1;32mhello\x1b[0m world\r\n");
    defer gpa.free(res);
    try std.testing.expectEqualStrings("hello world\n", res);
}

test "parseInject syntax" {
    const s1 = parseInject("ls -1 |> 2 1").?;
    try std.testing.expectEqualStrings("ls -1", s1.cmd);
    try std.testing.expectEqual(@as(usize, 2), s1.row);
    try std.testing.expectEqual(@as(?usize, 1), s1.col);

    const s2 = parseInject("pwd |>").?;
    try std.testing.expectEqual(@as(usize, 1), s2.row);
    try std.testing.expectEqual(@as(?usize, null), s2.col);
}
