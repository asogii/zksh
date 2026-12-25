const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const ls = @import("ls.zig");

pub const FALLBACK_SHELL = "/bin/sh";
pub const EnvMap = std.process.Environ.Map;
const MAX_INJECT_BYTES = 1024 * 1024;

pub const Alias = struct {
    name: []u8,
    value: []u8,
};

pub const ShellState = struct {
    previous_dir: ?[]u8 = null,
    cached_commands: std.ArrayList([]u8) = .empty,
    commands_dirty: bool = true,
    aliases: std.ArrayList(Alias) = .empty,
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

        return .{
            .is_koreader = is_koreader,
            .exe_path = try gpa.dupe(u8, exe_slice),
            .env_map = env_map,
        };
    }

    pub fn deinit(self: *ShellState, gpa: std.mem.Allocator) void {
        if (self.previous_dir) |p| gpa.free(p);
        for (self.cached_commands.items) |cmd| gpa.free(cmd);
        self.cached_commands.deinit(gpa);
        self.clearAliases(gpa);
        self.aliases.deinit(gpa);
        gpa.free(self.exe_path);
    }

    pub fn getAlias(self: *const ShellState, name: []const u8) ?[]const u8 {
        for (self.aliases.items) |al| {
            if (std.mem.eql(u8, al.name, name)) return al.value;
        }
        return null;
    }

    pub fn setAlias(self: *ShellState, gpa: std.mem.Allocator, name: []const u8, value: []const u8) !void {
        for (self.aliases.items) |*al| {
            if (std.mem.eql(u8, al.name, name)) {
                const new_val = try gpa.dupe(u8, value);
                gpa.free(al.value);
                al.value = new_val;
                return;
            }
        }
        const name_copy = try gpa.dupe(u8, name);
        errdefer gpa.free(name_copy);
        const val_copy = try gpa.dupe(u8, value);
        errdefer gpa.free(val_copy);
        try self.aliases.append(gpa, .{ .name = name_copy, .value = val_copy });
    }

    pub fn removeAlias(self: *ShellState, gpa: std.mem.Allocator, name: []const u8) bool {
        for (self.aliases.items, 0..) |al, idx| {
            if (std.mem.eql(u8, al.name, name)) {
                gpa.free(al.name);
                gpa.free(al.value);
                const last = self.aliases.items.len - 1;
                if (idx != last) {
                    self.aliases.items[idx] = self.aliases.items[last];
                }
                self.aliases.items.len = last;
                return true;
            }
        }
        return false;
    }

    pub fn clearAliases(self: *ShellState, gpa: std.mem.Allocator) void {
        for (self.aliases.items) |al| {
            gpa.free(al.name);
            gpa.free(al.value);
        }
        self.aliases.clearRetainingCapacity();
    }

    pub fn rehash(self: *ShellState, gpa: std.mem.Allocator, io: std.Io) !void {
        for (self.cached_commands.items) |cmd| gpa.free(cmd);
        self.cached_commands.clearRetainingCapacity();

        const builtins = [_][]const u8{ "alias", "cd", "exit", "export", "ls", "quit", "rehash", "unalias", "unset" };
        for (builtins) |b| {
            const copy = try gpa.dupe(u8, b);
            errdefer gpa.free(copy);
            try self.cached_commands.append(gpa, copy);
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
                    if (ent.kind == .directory) continue;
                    var name_z = sys.StackZ.init(gpa, ent.name) catch continue;
                    defer name_z.deinit(gpa);

                    if (sys.statAt(dir.handle, name_z.ptr(), true)) |st| {
                        if (st.isReg() and (st.mode & 0o111) != 0) {
                            const copy = gpa.dupe(u8, ent.name) catch continue;
                            self.cached_commands.append(gpa, copy) catch {
                                gpa.free(copy);
                                continue;
                            };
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
        self.commands_dirty = false;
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

pub fn isValidAliasName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |ch| {
        if (ch <= 0x20 or ch == 0x7F) return false;
        switch (ch) {
            '=', '/', '\'', '"', '\\', '|', '&', ';', '<', '>', '(', ')', '$', '`' => return false,
            else => {},
        }
    }
    return true;
}

fn isAliasWordDelim(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == '|' or ch == '&' or ch == ';' or ch == '<' or ch == '>' or ch == '(' or ch == ')';
}

pub fn expandAliasesSlice(gpa: std.mem.Allocator, aliases: []const Alias, line: []const u8) !?[]u8 {
    if (aliases.len == 0 or line.len == 0) return null;

    var seen: [16][]const u8 = undefined;
    var seen_len: usize = 0;

    var owned: ?[]u8 = null;
    errdefer if (owned) |o| gpa.free(o);

    while (seen_len < seen.len) {
        const cur: []const u8 = owned orelse line;
        var start: usize = 0;
        while (start < cur.len and (cur[start] == ' ' or cur[start] == '\t')) : (start += 1) {}
        if (start >= cur.len) break;

        var word_end = start;
        var has_escape_or_quote = false;
        while (word_end < cur.len and !isAliasWordDelim(cur[word_end])) : (word_end += 1) {
            const ch = cur[word_end];
            if (ch == '\\' or ch == '\'' or ch == '"' or ch == '=') {
                has_escape_or_quote = true;
            }
        }
        if (has_escape_or_quote or word_end == start) break;

        const word = cur[start..word_end];

        var already_seen = false;
        for (seen[0..seen_len]) |s| {
            if (std.mem.eql(u8, s, word)) {
                already_seen = true;
                break;
            }
        }
        if (already_seen) break;

        var matched: ?Alias = null;
        for (aliases) |al| {
            if (std.mem.eql(u8, al.name, word)) {
                matched = al;
                break;
            }
        }
        const al = matched orelse break;

        seen[seen_len] = al.name;
        seen_len += 1;

        const next = try std.fmt.allocPrint(gpa, "{s}{s}", .{ al.value, cur[word_end..] });
        if (owned) |o| gpa.free(o);
        owned = next;
    }

    return owned;
}

pub fn expandAliases(gpa: std.mem.Allocator, state: *const ShellState, line: []const u8) !?[]u8 {
    return expandAliasesSlice(gpa, state.aliases.items, line);
}

pub fn loadRcFile(gpa: std.mem.Allocator, io: std.Io, state: *ShellState) void {
    const cfg_home = state.env_map.get("XDG_CONFIG_HOME") orelse return;
    const path_z = std.fmt.allocPrintSentinel(gpa, "{s}/zksh/rc", .{cfg_home}, 0) catch return;
    defer gpa.free(path_z);

    const raw = sys.readFileAlloc(gpa, path_z.ptr, 128 * 1024) orelse return;
    defer gpa.free(raw);

    var multi_buf: std.ArrayList(u8) = .empty;
    defer multi_buf.deinit(gpa);

    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |raw_line| {
        const line = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r')
            raw_line[0 .. raw_line.len - 1]
        else
            raw_line;

        if (multi_buf.items.len == 0) {
            const trimmed = std.mem.trim(u8, line, " \t");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;
        }

        if (hasLineContinuation(line)) {
            multi_buf.appendSlice(gpa, line) catch {
                multi_buf.clearRetainingCapacity();
                continue;
            };
            multi_buf.append(gpa, '\n') catch {
                multi_buf.clearRetainingCapacity();
                continue;
            };
            continue;
        }

        const full_cmd: []const u8 = if (multi_buf.items.len > 0) blk: {
            multi_buf.appendSlice(gpa, line) catch {
                multi_buf.clearRetainingCapacity();
                continue;
            };
            break :blk multi_buf.items;
        } else line;
        defer multi_buf.clearRetainingCapacity();

        const trimmed_cmd = std.mem.trim(u8, full_cmd, " \t\r\n");
        if (trimmed_cmd.len == 0) continue;

        const should_stop = execute(gpa, io, state, full_cmd) catch false;
        if (should_stop) break;
    }

    if (multi_buf.items.len > 0) {
        _ = execute(gpa, io, state, multi_buf.items) catch false;
    }

    state.last_status = 0;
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
    if (row == 0) return null;
    const col: ?usize = if (it.next()) |col_s| blk: {
        const c = std.fmt.parseInt(usize, col_s, 10) catch return null;
        if (c == 0) return null;
        break :blk c;
    } else null;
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
    if (spec.row == 0) return null;
    if (spec.col) |c| {
        if (c == 0) return null;
    }

    const expanded_cmd = expandAliases(gpa, state, spec.cmd) catch null;
    defer if (expanded_cmd) |e| gpa.free(e);
    const cmd_to_run = expanded_cmd orelse spec.cmd;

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

        execWrappedShell(gpa, cmd_to_run, state.last_status, envp);
        linux.exit_group(127);
    }

    _ = linux.close(fds[1]);
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);

    var buf: [2048]u8 = undefined;
    var newlines_seen: usize = 0;
    while (raw.items.len < MAX_INJECT_BYTES and newlines_seen < spec.row) {
        const want = @min(buf.len, MAX_INJECT_BYTES - raw.items.len);
        const rc = linux.read(fds[0], &buf, want);
        if (sys.isErr(rc)) {
            if (sys.isEintr(rc)) continue;
            break;
        }
        if (rc == 0) break;
        const chunk = buf[0..rc];
        raw.appendSlice(gpa, chunk) catch break;
        for (chunk) |ch| {
            if (ch == '\n') newlines_seen += 1;
        }
    }
    _ = linux.close(fds[0]);

    state.last_status = waitChild(pid);

    const cleaned = stripAnsiAndControl(gpa, raw.items) catch return null;
    defer gpa.free(cleaned);

    var line_it = std.mem.splitScalar(u8, cleaned, '\n');
    var cur_row: usize = 0;
    while (line_it.next()) |line| {
        cur_row += 1;
        if (cur_row == spec.row) {
            if (spec.col) |target_col| {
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

fn needsPosixDollar(line: []const u8, pos: usize) bool {
    if (pos + 1 >= line.len) return false;
    const next = line[pos + 1];
    switch (next) {
        '(', '\'', '$', '@', '*', '#', '!', '-', '0'...'9' => return true,
        '?' => return false,
        '{' => {
            const name_start = pos + 2;
            const close = std.mem.indexOfScalarPos(u8, line, name_start, '}') orelse return true;
            const inner = line[name_start..close];
            if (std.mem.eql(u8, inner, "?") or isValidIdentifier(inner)) return false;
            return true;
        },
        else => return false,
    }
}

pub fn needsPosixShell(line: []const u8) bool {
    if (std.mem.indexOfScalar(u8, line, '\n') != null) return true;

    var in_single = false;
    var in_double = false;
    var escaped = false;
    var first_word_done = false;
    var seen_non_ws = false;
    var at_word_start = true;

    var i: usize = 0;
    while (i < line.len) {
        const ch = line[i];
        if (escaped) {
            escaped = false;
            at_word_start = false;
            i += 1;
            continue;
        }
        if (in_single) {
            if (ch == '\'') in_single = false;
            i += 1;
            continue;
        }
        if (in_double) {
            if (ch == '\\') {
                escaped = true;
            } else if (ch == '"') {
                in_double = false;
            } else if (ch == '`') {
                return true;
            } else if (ch == '$' and needsPosixDollar(line, i)) {
                return true;
            }
            i += 1;
            continue;
        }
        switch (ch) {
            '\\' => {
                escaped = true;
                seen_non_ws = true;
                at_word_start = false;
                i += 1;
            },
            '\'' => {
                in_single = true;
                seen_non_ws = true;
                at_word_start = false;
                i += 1;
            },
            '"' => {
                in_double = true;
                seen_non_ws = true;
                at_word_start = false;
                i += 1;
            },
            ' ', '\t' => {
                if (seen_non_ws) first_word_done = true;
                at_word_start = true;
                i += 1;
            },
            '#' => {
                if (at_word_start) break;
                seen_non_ws = true;
                at_word_start = false;
                i += 1;
            },
            '|', '>', '<', '&', ';', '*', '?', '[', '`', '(', ')' => return true,
            '$' => {
                if (needsPosixDollar(line, i)) return true;
                seen_non_ws = true;
                at_word_start = false;
                if (i + 1 < line.len and line[i + 1] == '?') {
                    i += 2;
                } else if (i + 1 < line.len and line[i + 1] == '{') {
                    const close = std.mem.indexOfScalarPos(u8, line, i + 2, '}') orelse return true;
                    i = close + 1;
                } else {
                    i += 1;
                }
            },
            '=' => {
                if (!first_word_done and seen_non_ws) return true;
                seen_non_ws = true;
                at_word_start = false;
                i += 1;
            },
            else => {
                seen_non_ws = true;
                at_word_start = false;
                i += 1;
            },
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
    var has_eq = false;
    var after_assign_delim = false;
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
                has_eq = false;
                after_assign_delim = false;
            }
            i += 1;
            continue;
        }

        if (!in_word and ch == '#') break;

        const can_tilde = ch == '~' and
            ((!in_word and (i + 1 == line.len or line[i + 1] == '/' or line[i + 1] == ' ' or line[i + 1] == '\t')) or
                (in_word and has_eq and after_assign_delim and (i + 1 == line.len or line[i + 1] == '/' or line[i + 1] == ':' or line[i + 1] == ' ' or line[i + 1] == '\t')));
        if (can_tilde) {
            in_word = true;
            after_assign_delim = false;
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
            after_assign_delim = false;
            i += 1;
        } else if (ch == '"') {
            in_double = true;
            after_assign_delim = false;
            i += 1;
        } else if (ch == '\\' and i + 1 < line.len) {
            try cur.append(gpa, line[i + 1]);
            after_assign_delim = false;
            i += 2;
        } else if (ch == '$') {
            after_assign_delim = false;
            i = try appendEnvVar(gpa, env_map, last_status, &cur, line, i);
        } else {
            try cur.append(gpa, ch);
            if (ch == '=' and !has_eq) {
                has_eq = true;
                after_assign_delim = true;
            } else if (ch == ':' and has_eq) {
                after_assign_delim = true;
            } else {
                after_assign_delim = false;
            }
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

    const expanded = try expandAliases(gpa, state, trimmed);
    defer if (expanded) |e| gpa.free(e);
    const effective = if (expanded) |e| std.mem.trim(u8, e, " \t\r\n") else trimmed;
    if (effective.len == 0) return false;

    if (std.mem.indexOfScalar(u8, effective, '\n') != null or needsPosixShell(effective)) {
        state.last_status = runPosixShell(gpa, state, effective);
        return false;
    }

    var words = splitAndExpand(gpa, state.env_map, state.last_status, effective) catch {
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
            if (std.fmt.parseInt(i64, words.items[1], 10)) |v| {
                state.last_status = @truncate(@as(u64, @bitCast(v)));
            } else |_| {
                state.last_status = 2;
            }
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
    if (std.mem.eql(u8, cmd, "alias")) {
        state.last_status = runAlias(gpa, state, words.items[1..]);
        return false;
    }
    if (std.mem.eql(u8, cmd, "unalias")) {
        state.last_status = runUnalias(gpa, state, words.items[1..]);
        return false;
    }
    if (std.mem.eql(u8, cmd, "export")) {
        state.last_status = runExport(gpa, state, words.items[1..]);
        return false;
    }
    if (std.mem.eql(u8, cmd, "unset")) {
        state.last_status = runUnset(state, words.items[1..]);
        return false;
    }
    if (std.mem.eql(u8, cmd, "ls")) {
        state.last_status = ls.run(gpa, io, words.items[1..], state.is_koreader, state.env_map.get("TZ"));
        return false;
    }

    state.last_status = runExternal(gpa, state, words.items);
    return false;
}

fn appendSingleQuoted(gpa: std.mem.Allocator, out: *std.ArrayList(u8), val: []const u8) !void {
    try out.append(gpa, '\'');
    for (val) |ch| {
        if (ch == '\'') {
            try out.appendSlice(gpa, "'\\''");
        } else {
            try out.append(gpa, ch);
        }
    }
    try out.append(gpa, '\'');
}

fn runAlias(gpa: std.mem.Allocator, state: *ShellState, args: []const []u8) u8 {
    if (args.len == 0) {
        var list: std.ArrayList(Alias) = .empty;
        defer list.deinit(gpa);
        list.appendSlice(gpa, state.aliases.items) catch return 1;
        std.mem.sort(Alias, list.items, {}, struct {
            fn lessThan(_: void, a: Alias, b: Alias) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lessThan);

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        for (list.items) |al| {
            out.appendSlice(gpa, "alias ") catch break;
            out.appendSlice(gpa, al.name) catch break;
            out.append(gpa, '=') catch break;
            appendSingleQuoted(gpa, &out, al.value) catch break;
            out.append(gpa, '\n') catch break;
        }
        sys.writeAll(sys.STDOUT, out.items);
        return 0;
    }

    var ret: u8 = 0;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    for (args) |arg| {
        if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
            const name = arg[0..eq];
            const val = arg[eq + 1 ..];
            if (!isValidAliasName(name)) {
                var err_buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&err_buf, "zksh: alias: '{s}': invalid alias name\n", .{name}) catch "zksh: alias: invalid name\n";
                sys.writeAll(sys.STDERR, msg);
                ret = 1;
                continue;
            }
            state.setAlias(gpa, name, val) catch {
                ret = 1;
                continue;
            };
        } else {
            if (state.getAlias(arg)) |val| {
                out.appendSlice(gpa, "alias ") catch continue;
                out.appendSlice(gpa, arg) catch continue;
                out.append(gpa, '=') catch continue;
                appendSingleQuoted(gpa, &out, val) catch continue;
                out.append(gpa, '\n') catch continue;
            } else {
                var err_buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&err_buf, "zksh: alias: '{s}': not found\n", .{arg}) catch "zksh: alias: not found\n";
                sys.writeAll(sys.STDERR, msg);
                ret = 1;
            }
        }
    }
    if (out.items.len > 0) sys.writeAll(sys.STDOUT, out.items);
    return ret;
}

fn runUnalias(gpa: std.mem.Allocator, state: *ShellState, args: []const []u8) u8 {
    if (args.len == 0) {
        sys.writeAll(sys.STDERR, "zksh: unalias: usage: unalias [-a] name [name ...]\n");
        return 2;
    }

    var ret: u8 = 0;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-a")) {
            state.clearAliases(gpa);
            continue;
        }
        if (!state.removeAlias(gpa, arg)) {
            var err_buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&err_buf, "zksh: unalias: '{s}': not found\n", .{arg}) catch "zksh: unalias: not found\n";
            sys.writeAll(sys.STDERR, msg);
            ret = 1;
        }
    }
    return ret;
}

fn runExport(gpa: std.mem.Allocator, state: *ShellState, args: []const []u8) u8 {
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
            out.append(gpa, '=') catch break;
            appendSingleQuoted(gpa, &out, v) catch break;
            out.append(gpa, '\n') catch break;
        }
        sys.writeAll(sys.STDOUT, out.items);
        return 0;
    }

    var ret: u8 = 0;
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
            if (std.mem.eql(u8, key, "PATH")) state.commands_dirty = true;
        } else if (!isValidIdentifier(arg)) {
            var err_buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&err_buf, "zksh: export: '{s}': not a valid identifier\n", .{arg}) catch "zksh: export: invalid identifier\n";
            sys.writeAll(sys.STDERR, msg);
            ret = 1;
        }
    }
    return ret;
}

fn runUnset(state: *ShellState, args: []const []u8) u8 {
    var ret: u8 = 0;
    for (args) |arg| {
        if (!isValidIdentifier(arg)) {
            var err_buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&err_buf, "zksh: unset: '{s}': not a valid identifier\n", .{arg}) catch "zksh: unset: invalid identifier\n";
            sys.writeAll(sys.STDERR, msg);
            ret = 1;
            continue;
        }
        removeEnvKey(state.env_map, arg);
        if (std.mem.eql(u8, arg, "PATH")) state.commands_dirty = true;
    }
    return ret;
}

fn runCd(gpa: std.mem.Allocator, io: std.Io, state: *ShellState, arg: ?[]const u8) u8 {
    var cwd_buf: [4096]u8 = undefined;
    const old_cwd: ?[]const u8 = if (std.process.currentPath(io, &cwd_buf)) |n| cwd_buf[0..n] else |_| null;

    const is_dash = if (arg) |a| std.mem.eql(u8, a, "-") else false;
    const target: []const u8 = if (is_dash) blk: {
        if (state.previous_dir) |prev| break :blk prev;
        sys.writeAll(sys.STDERR, "cd: no previous directory\n");
        return 1;
    } else if (arg) |a|
        a
    else
        state.env_map.get("HOME") orelse "/mnt/us/home";

    const target_z = gpa.dupeSentinel(u8, target, 0) catch return 1;
    defer gpa.free(target_z);

    if (sys.isErr(linux.chdir(target_z.ptr))) {
        var err_buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "cd: cannot change directory to '{s}'\n", .{target}) catch "cd failed\n";
        sys.writeAll(sys.STDERR, msg);
        return 1;
    }

    if (is_dash) {
        sys.writeAll(sys.STDOUT, target);
        sys.writeAll(sys.STDOUT, "\n");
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
        var argv: std.ArrayList(?[*:0]const u8) = .empty;
        for (words) |w| {
            const wz = gpa.dupeSentinel(u8, w, 0) catch linux.exit_group(127);
            argv.append(gpa, wz.ptr) catch linux.exit_group(127);
        }
        const argv_z = argv.toOwnedSliceSentinel(gpa, null) catch linux.exit_group(127);
        const exec_err = execvpWithEnv(gpa, words, argv_z.ptr, envp.ptr, state.env_map.get("PATH"));

        var err_buf: [256]u8 = undefined;
        if (exec_err == .NOENT) {
            const msg = std.fmt.bufPrint(&err_buf, "zksh: {s}: command not found\n", .{words[0]}) catch "zksh: command not found\n";
            sys.writeAll(sys.STDERR, msg);
            linux.exit_group(127);
        }
        const msg = std.fmt.bufPrint(&err_buf, "zksh: {s}: {s}\n", .{ words[0], sys.errnoMessage(exec_err) }) catch "zksh: exec failed\n";
        sys.writeAll(sys.STDERR, msg);
        linux.exit_group(126);
    }

    return waitChild(pid);
}

fn execScriptViaFallback(
    gpa: std.mem.Allocator,
    script_z: [:0]const u8,
    words: []const []u8,
    envp: [*:null]const ?[*:0]const u8,
) void {
    var sh_argv: std.ArrayList(?[*:0]const u8) = .empty;
    sh_argv.append(gpa, FALLBACK_SHELL) catch return;
    sh_argv.append(gpa, script_z.ptr) catch return;
    for (words[1..]) |w| {
        const wz = gpa.dupeSentinel(u8, w, 0) catch return;
        sh_argv.append(gpa, wz.ptr) catch return;
    }
    const sh_argv_z = sh_argv.toOwnedSliceSentinel(gpa, null) catch return;
    _ = linux.execve(FALLBACK_SHELL, sh_argv_z.ptr, envp);
}

fn execvpWithEnv(
    gpa: std.mem.Allocator,
    words: []const []u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    path_env: ?[]const u8,
) linux.E {
    const cmd = words[0];
    if (std.mem.indexOfScalar(u8, cmd, '/') != null) {
        const cmd_z = gpa.dupeSentinel(u8, cmd, 0) catch return .NOMEM;
        const rc = linux.execve(cmd_z.ptr, argv, envp);
        const err = sys.getErrno(rc);
        if (err == .NOEXEC) {
            execScriptViaFallback(gpa, cmd_z, words, envp);
        } else if (err == .ACCES) {
            if (sys.statPath(cmd_z.ptr, true)) |st| {
                if (st.isDir()) return .ISDIR;
            }
        }
        return err;
    }

    const search_path = path_env orelse "/usr/sbin:/usr/bin:/sbin:/bin";
    var saved_err: linux.E = .NOENT;
    var it = std.mem.splitScalar(u8, search_path, ':');
    while (it.next()) |dir| {
        const full_z = if (dir.len == 0)
            (gpa.dupeSentinel(u8, cmd, 0) catch continue)
        else
            (std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dir, cmd }, 0) catch continue);
        defer gpa.free(full_z);

        const rc = linux.execve(full_z.ptr, argv, envp);
        const err = sys.getErrno(rc);
        if (err == .NOEXEC) {
            execScriptViaFallback(gpa, full_z, words, envp);
            if (saved_err == .NOENT) saved_err = .NOEXEC;
        } else if (err != .NOENT and err != .NOTDIR) {
            if (err == .ACCES) {
                if (sys.statPath(full_z.ptr, true)) |st| {
                    if (st.isDir()) continue;
                }
            }
            if (saved_err == .NOENT) saved_err = err;
        }
    }
    return saved_err;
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
        execWrappedShell(gpa, line, state.last_status, envp);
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
        const rc = linux.waitpid(pid, &status, linux.W.UNTRACED);
        if (!sys.isErr(rc)) {
            const w: u32 = @bitCast(status);
            if ((w & 0xff) == 0x7f) {
                _ = linux.kill(pid, .CONT);
                continue;
            }
            return waitStatusToExitCode(status);
        }
        if (!sys.isEintr(rc)) return 1;
    }
}

fn execWrappedShell(gpa: std.mem.Allocator, line: []const u8, last_status: u8, envp: [:null]?[*:0]u8) void {
    const wrapped = (if (last_status == 0)
        std.fmt.allocPrintSentinel(
            gpa,
            "ls() {{ \"$ZKSH_EXE\" ls \"$@\"; }}\n{s}",
            .{line},
            0,
        )
    else
        std.fmt.allocPrintSentinel(
            gpa,
            "ls() {{ \"$ZKSH_EXE\" ls \"$@\"; }}\n_s() {{ return {d}; }}\n_s\n{s}",
            .{ last_status, line },
            0,
        )) catch linux.exit_group(127);

    const argv = [_:null]?[*:0]const u8{
        FALLBACK_SHELL,
        "-c",
        wrapped.ptr,
    };
    _ = linux.execve(FALLBACK_SHELL, &argv, envp.ptr);
}

pub fn execFallbackShellScript(gpa: std.mem.Allocator, env_map: *const EnvMap, script_args: []const []const u8) noreturn {
    const envp = buildEnvp(gpa, env_map, null) catch std.process.exit(1);
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    argv.append(gpa, FALLBACK_SHELL) catch std.process.exit(1);
    argv.append(gpa, "-c") catch std.process.exit(1);
    for (script_args) |arg| {
        const arg_z = gpa.dupeSentinel(u8, arg, 0) catch std.process.exit(1);
        argv.append(gpa, arg_z.ptr) catch std.process.exit(1);
    }
    const argv_z = argv.toOwnedSliceSentinel(gpa, null) catch std.process.exit(1);
    _ = linux.execve(FALLBACK_SHELL, argv_z.ptr, envp.ptr);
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

test "isValidAliasName" {
    try std.testing.expect(isValidAliasName("ll"));
    try std.testing.expect(isValidAliasName(".."));
    try std.testing.expect(isValidAliasName("ls-a"));
    try std.testing.expect(!isValidAliasName(""));
    try std.testing.expect(!isValidAliasName("a=b"));
    try std.testing.expect(!isValidAliasName("a/b"));
    try std.testing.expect(!isValidAliasName("a b"));
}

test "expandAliasesSlice handles chaining, cycles, pipes, newlines and bypass" {
    const gpa = std.testing.allocator;
    const aliases = [_]Alias{
        .{ .name = @constCast("ll"), .value = @constCast("ls -lh") },
        .{ .name = @constCast("ls"), .value = @constCast("ls -F") },
        .{ .name = @constCast("a"), .value = @constCast("b") },
        .{ .name = @constCast("b"), .value = @constCast("a") },
    };

    const e1 = (try expandAliasesSlice(gpa, &aliases, "ll /mnt")).?;
    defer gpa.free(e1);
    try std.testing.expectEqualStrings("ls -F -lh /mnt", e1);

    const e2 = (try expandAliasesSlice(gpa, &aliases, "ll|head")).?;
    defer gpa.free(e2);
    try std.testing.expectEqualStrings("ls -F -lh|head", e2);

    const e_cont = (try expandAliasesSlice(gpa, &aliases, "ll \\\n/mnt")).?;
    defer gpa.free(e_cont);
    try std.testing.expectEqualStrings("ls -F -lh \\\n/mnt", e_cont);

    const e_nl = (try expandAliasesSlice(gpa, &aliases, "ll\necho ok")).?;
    defer gpa.free(e_nl);
    try std.testing.expectEqualStrings("ls -F -lh\necho ok", e_nl);

    // Backslash bypasses alias expansion
    try std.testing.expectEqual(@as(?[]u8, null), try expandAliasesSlice(gpa, &aliases, "\\ll /mnt"));

    // Mutual cycle terminates cleanly without infinite loop
    const e3 = (try expandAliasesSlice(gpa, &aliases, "a 123")).?;
    defer gpa.free(e3);
    try std.testing.expectEqualStrings("a 123", e3);
}

test "splitAndExpand preserves single quotes, handles comments and expands $?" {
    const gpa = std.testing.allocator;
    var words = try splitAndExpand(gpa, null, 42, "echo '$?' $? \"${?}\" c\\ d a#b # trailing comment");
    defer {
        for (words.items) |w| gpa.free(w);
        words.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, 6), words.items.len);
    try std.testing.expectEqualStrings("echo", words.items[0]);
    try std.testing.expectEqualStrings("$?", words.items[1]);
    try std.testing.expectEqualStrings("42", words.items[2]);
    try std.testing.expectEqualStrings("42", words.items[3]);
    try std.testing.expectEqualStrings("c d", words.items[4]);
    try std.testing.expectEqualStrings("a#b", words.items[5]);
}

test "needsPosixShell respects quotes, comments, parameter expansion and subshells" {
    try std.testing.expect(!needsPosixShell("echo 'a|b' \"c>d\""));
    try std.testing.expect(!needsPosixShell("export FOO=bar # inline comment | ignored"));
    try std.testing.expect(!needsPosixShell("alias ll='ls -lh'"));
    try std.testing.expect(!needsPosixShell("alias psg='ps | grep'"));
    try std.testing.expect(!needsPosixShell("echo ${HOME} $? ${?}"));
    try std.testing.expect(needsPosixShell("ls -la | grep foo"));
    try std.testing.expect(needsPosixShell("FOO=1 env"));
    try std.testing.expect(needsPosixShell("echo a\necho b"));
    try std.testing.expect(needsPosixShell("(ls)"));
    try std.testing.expect(needsPosixShell("echo ${FOO:-bar}"));
    try std.testing.expect(needsPosixShell("echo \"${#FOO}\""));
    try std.testing.expect(needsPosixShell("echo $$"));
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

    try std.testing.expectEqual(@as(?InjectSpec, null), parseInject("ls |> 0"));
    try std.testing.expectEqual(@as(?InjectSpec, null), parseInject("ls |> 1 0"));
}
