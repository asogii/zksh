const std = @import("std");
const sys = @import("sys.zig");
const utf8 = @import("utf8.zig");
const exec = @import("exec.zig");

const MAX_HISTORY_ENTRIES = 500;
const MAX_PASTE_BYTES = 256 * 1024;

pub const ReadResult = union(enum) {
    line: []u8,
    interrupted,
    eof,
};

pub const Viewport = struct {
    start: usize,
    end: usize,
    cursor: usize,
};

const EscapeOutcome = enum {
    normal,
    paste_start,
};

pub const History = struct {
    entries: std.ArrayList([]u8) = .empty,
    file_path: ?[]u8 = null,
    dirty: bool = false,

    pub fn init(gpa: std.mem.Allocator, env_map: *const exec.EnvMap) History {
        var h = History{};
        const state_home = env_map.get("XDG_STATE_HOME") orelse return h;
        const dir_path = std.fmt.allocPrint(gpa, "{s}/zksh", .{state_home}) catch return h;
        defer gpa.free(dir_path);
        sys.mkdirP(gpa, dir_path);

        const path = std.fmt.allocPrint(gpa, "{s}/history", .{dir_path}) catch return h;
        h.file_path = path;

        const path_z = gpa.dupeSentinel(u8, path, 0) catch return h;
        defer gpa.free(path_z);

        if (sys.readFileAlloc(gpa, path_z.ptr, 512 * 1024)) |raw| {
            defer gpa.free(raw);
            var it = std.mem.splitScalar(u8, raw, '\n');
            while (it.next()) |line| {
                const trimmed = std.mem.trim(u8, line, "\r");
                if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "#V2")) continue;
                const copy = gpa.dupe(u8, trimmed) catch break;
                h.entries.append(gpa, copy) catch {
                    gpa.free(copy);
                    break;
                };
            }
            h.trimToLimit(gpa);
        }
        return h;
    }

    pub fn deinit(self: *History, gpa: std.mem.Allocator) void {
        for (self.entries.items) |e| gpa.free(e);
        self.entries.deinit(gpa);
        if (self.file_path) |p| gpa.free(p);
    }

    pub fn add(self: *History, gpa: std.mem.Allocator, line: []const u8) void {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) return;
        if (self.entries.items.len > 0 and std.mem.eql(u8, self.entries.items[self.entries.items.len - 1], trimmed)) {
            return;
        }
        const copy = gpa.dupe(u8, trimmed) catch return;
        self.entries.append(gpa, copy) catch {
            gpa.free(copy);
            return;
        };
        if (std.mem.indexOfScalar(u8, trimmed, '\n') == null) {
            self.dirty = true;
        }
        self.trimToLimit(gpa);
    }

    pub fn save(self: *const History, gpa: std.mem.Allocator) void {
        const path = self.file_path orelse return;
        if (!self.dirty or self.entries.items.len == 0) return;

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);

        for (self.entries.items) |e| {
            if (std.mem.indexOfScalar(u8, e, '\n') != null) continue;
            buf.appendSlice(gpa, e) catch return;
            buf.append(gpa, '\n') catch return;
        }
        if (buf.items.len == 0) return;

        _ = sys.writeFileAtomic(gpa, path, buf.items);
    }

    fn trimToLimit(self: *History, gpa: std.mem.Allocator) void {
        if (self.entries.items.len <= MAX_HISTORY_ENTRIES) return;
        const drop = self.entries.items.len - MAX_HISTORY_ENTRIES;
        for (self.entries.items[0..drop]) |e| gpa.free(e);
        std.mem.copyForwards([]u8, self.entries.items[0..MAX_HISTORY_ENTRIES], self.entries.items[drop..]);
        self.entries.items.len = MAX_HISTORY_ENTRIES;
    }
};

pub fn readline(
    gpa: std.mem.Allocator,
    io: std.Io,
    tty: *const sys.TtyGuard,
    state: *exec.ShellState,
    history: *History,
    prompt_dir: []const u8,
    initial_text: ?[]const u8,
    is_continuation: bool,
) !ReadResult {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(gpa);

    if (initial_text) |init_s| {
        try buf.appendSlice(gpa, init_s);
    }
    var cursor: usize = buf.items.len;
    var hist_idx: usize = history.entries.items.len;
    var prev_drawn: usize = 0;

    tty.enterRaw();
    defer tty.exitRaw();

    redraw(gpa, &frame, state.is_koreader, prompt_dir, is_continuation, buf.items, cursor, &prev_drawn);

    while (true) {
        const b = sys.readByte(sys.STDIN) orelse {
            sys.writeAll(sys.STDOUT, "\r\n");
            buf.deinit(gpa);
            return .eof;
        };

        switch (b) {
            '\r', '\n' => {
                sys.writeAll(sys.STDOUT, "\r\n");
                return .{ .line = try buf.toOwnedSlice(gpa) };
            },
            0x03 => { // Ctrl+C
                sys.writeAll(sys.STDOUT, "^C\r\n");
                buf.deinit(gpa);
                return .interrupted;
            },
            0x04 => { // Ctrl+D
                if (buf.items.len == 0) {
                    sys.writeAll(sys.STDOUT, "\r\n");
                    buf.deinit(gpa);
                    return if (is_continuation) .interrupted else .eof;
                }
                if (cursor < buf.items.len) {
                    const next = utf8.nextBoundary(buf.items, cursor);
                    buf.replaceRange(gpa, cursor, next - cursor, &.{}) catch {};
                    redraw(gpa, &frame, state.is_koreader, prompt_dir, is_continuation, buf.items, cursor, &prev_drawn);
                }
            },
            0x01 => { // Ctrl+A (Home)
                if (cursor != 0) {
                    cursor = 0;
                    redraw(gpa, &frame, state.is_koreader, prompt_dir, is_continuation, buf.items, cursor, &prev_drawn);
                }
            },
            0x05 => { // Ctrl+E (End)
                if (cursor != buf.items.len) {
                    cursor = buf.items.len;
                    redraw(gpa, &frame, state.is_koreader, prompt_dir, is_continuation, buf.items, cursor, &prev_drawn);
                }
            },
            0x15 => { // Ctrl+U (kill to start)
                if (cursor > 0) {
                    buf.replaceRange(gpa, 0, cursor, &.{}) catch {};
                    cursor = 0;
                    redraw(gpa, &frame, state.is_koreader, prompt_dir, is_continuation, buf.items, cursor, &prev_drawn);
                }
            },
            0x0B => { // Ctrl+K (kill to end)
                if (cursor < buf.items.len) {
                    buf.items.len = cursor;
                    redraw(gpa, &frame, state.is_koreader, prompt_dir, is_continuation, buf.items, cursor, &prev_drawn);
                }
            },
            0x17 => { // Ctrl+W (delete previous word)
                if (cursor > 0) {
                    var start = cursor;
                    while (start > 0 and isWordSep(buf.items[start - 1])) : (start -= 1) {}
                    while (start > 0 and !isWordSep(buf.items[start - 1])) : (start = utf8.prevBoundary(buf.items, start)) {}
                    buf.replaceRange(gpa, start, cursor - start, &.{}) catch {};
                    cursor = start;
                    redraw(gpa, &frame, state.is_koreader, prompt_dir, is_continuation, buf.items, cursor, &prev_drawn);
                }
            },
            0x0C => { // Ctrl+L (clear screen on SSH)
                if (!state.is_koreader) {
                    sys.writeAll(sys.STDOUT, "\x1b[2J\x1b[H");
                    prev_drawn = 0;
                    redraw(gpa, &frame, state.is_koreader, prompt_dir, is_continuation, buf.items, cursor, &prev_drawn);
                }
            },
            0x7F, 0x08 => { // Backspace / Ctrl+H
                if (cursor > 0) {
                    const prev = utf8.prevBoundary(buf.items, cursor);
                    buf.replaceRange(gpa, prev, cursor - prev, &.{}) catch {};
                    cursor = prev;
                    redraw(gpa, &frame, state.is_koreader, prompt_dir, is_continuation, buf.items, cursor, &prev_drawn);
                }
            },
            0x09 => { // Tab completion
                handleTab(gpa, io, state, &buf, &cursor, &prev_drawn);
                redraw(gpa, &frame, state.is_koreader, prompt_dir, is_continuation, buf.items, cursor, &prev_drawn);
            },
            0x1B => { // Escape sequence (CSI / SS3 / Bracketed Paste)
                const outcome = handleEscape(gpa, history, &buf, &cursor, &hist_idx);
                if (outcome == .paste_start) {
                    if (!readBracketedPaste(gpa, &buf, &cursor)) {
                        sys.writeAll(sys.STDOUT, "\r\n");
                        buf.deinit(gpa);
                        return .eof;
                    }
                }
                redraw(gpa, &frame, state.is_koreader, prompt_dir, is_continuation, buf.items, cursor, &prev_drawn);
            },
            else => {
                if (b < 0x20) continue;
                var seq: [4]u8 = undefined;
                seq[0] = b;
                const seq_len: usize = std.unicode.utf8ByteSequenceLength(b) catch 1;
                var ok = true;
                var k: usize = 1;
                while (k < seq_len) : (k += 1) {
                    if (sys.readByte(sys.STDIN)) |nb| {
                        seq[k] = nb;
                    } else {
                        ok = false;
                        break;
                    }
                }
                if (ok) {
                    buf.insertSlice(gpa, cursor, seq[0..seq_len]) catch {};
                    cursor += seq_len;
                    redraw(gpa, &frame, state.is_koreader, prompt_dir, is_continuation, buf.items, cursor, &prev_drawn);
                }
            },
        }
    }
}

fn isWordSep(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n';
}

fn isTabWordSep(ch: u8) bool {
    return isWordSep(ch) or ch == '|' or ch == '&' or ch == ';' or ch == '<' or ch == '>' or ch == '(' or ch == ')';
}

pub fn isCommandPosition(line_before_word: []const u8) bool {
    var end = line_before_word.len;
    while (end > 0 and (line_before_word[end - 1] == ' ' or line_before_word[end - 1] == '\t')) : (end -= 1) {}
    if (end == 0) return true;
    return switch (line_before_word[end - 1]) {
        '|', '&', ';', '(' => true,
        else => false,
    };
}

fn appendPasteByte(
    gpa: std.mem.Allocator,
    pasted: *std.ArrayList(u8),
    existing_len: usize,
    b: u8,
    prev_cr: *bool,
) void {
    if (existing_len + pasted.items.len >= MAX_PASTE_BYTES) return;
    if (b == '\r') {
        pasted.append(gpa, '\n') catch {};
        prev_cr.* = true;
    } else if (b == '\n') {
        if (!prev_cr.*) {
            pasted.append(gpa, '\n') catch {};
        }
        prev_cr.* = false;
    } else if (b == '\t' or (b >= 0x20 and b != 0x7F)) {
        prev_cr.* = false;
        pasted.append(gpa, b) catch {};
    } else {
        prev_cr.* = false;
    }
}

fn readBracketedPaste(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), cursor: *usize) bool {
    const end_seq = "[201~";
    var pasted: std.ArrayList(u8) = .empty;
    defer pasted.deinit(gpa);

    var prev_cr = false;

    while (true) {
        const b = sys.readByte(sys.STDIN) orelse return false;
        if (b == 0x1b) {
            prev_cr = false;
            var matched: usize = 0;
            while (matched < end_seq.len) {
                const nb = sys.readByte(sys.STDIN) orelse return false;
                if (nb == end_seq[matched]) {
                    matched += 1;
                } else if (nb == 0x1b) {
                    for (end_seq[0..matched]) |eb| {
                        appendPasteByte(gpa, &pasted, buf.items.len, eb, &prev_cr);
                    }
                    prev_cr = false;
                    matched = 0;
                } else {
                    for (end_seq[0..matched]) |eb| {
                        appendPasteByte(gpa, &pasted, buf.items.len, eb, &prev_cr);
                    }
                    appendPasteByte(gpa, &pasted, buf.items.len, nb, &prev_cr);
                    break;
                }
            }
            if (matched == end_seq.len) break;
            continue;
        }

        appendPasteByte(gpa, &pasted, buf.items.len, b, &prev_cr);
    }

    while (pasted.items.len > 0) {
        const last_start = utf8.prevBoundary(pasted.items, pasted.items.len);
        const seq_len = std.unicode.utf8ByteSequenceLength(pasted.items[last_start]) catch {
            if ((pasted.items[last_start] & 0xC0) == 0x80) {
                pasted.items.len = last_start;
                continue;
            }
            break;
        };
        if (last_start + seq_len <= pasted.items.len) break;
        pasted.items.len = last_start;
    }

    if (pasted.items.len > 0) {
        buf.insertSlice(gpa, cursor.*, pasted.items) catch return true;
        cursor.* += pasted.items.len;
    }
    return true;
}

fn handleNavKey(
    gpa: std.mem.Allocator,
    history: *const History,
    buf: *std.ArrayList(u8),
    cursor: *usize,
    hist_idx: *usize,
    key: u8,
) void {
    switch (key) {
        'A' => { // Up
            if (hist_idx.* > 0) {
                hist_idx.* -= 1;
                buf.clearRetainingCapacity();
                buf.appendSlice(gpa, history.entries.items[hist_idx.*]) catch {};
                cursor.* = buf.items.len;
            }
        },
        'B' => { // Down
            if (hist_idx.* + 1 < history.entries.items.len) {
                hist_idx.* += 1;
                buf.clearRetainingCapacity();
                buf.appendSlice(gpa, history.entries.items[hist_idx.*]) catch {};
                cursor.* = buf.items.len;
            } else if (hist_idx.* + 1 == history.entries.items.len) {
                hist_idx.* += 1;
                buf.clearRetainingCapacity();
                cursor.* = 0;
            }
        },
        'C' => { // Right
            if (cursor.* < buf.items.len) cursor.* = utf8.nextBoundary(buf.items, cursor.*);
        },
        'D' => { // Left
            if (cursor.* > 0) cursor.* = utf8.prevBoundary(buf.items, cursor.*);
        },
        'H' => cursor.* = 0,
        'F' => cursor.* = buf.items.len,
        else => {},
    }
}

fn handleEscape(
    gpa: std.mem.Allocator,
    history: *const History,
    buf: *std.ArrayList(u8),
    cursor: *usize,
    hist_idx: *usize,
) EscapeOutcome {
    const b1 = sys.readByte(sys.STDIN) orelse return .normal;
    if (b1 == '[') {
        const b2 = sys.readByte(sys.STDIN) orelse return .normal;
        switch (b2) {
            'A', 'B', 'C', 'D', 'H', 'F' => handleNavKey(gpa, history, buf, cursor, hist_idx, b2),
            '0'...'9' => {
                var param: u32 = b2 - '0';
                var has_extra = false;
                while (true) {
                    const ch = sys.readByte(sys.STDIN) orelse return .normal;
                    if (ch >= '0' and ch <= '9') {
                        if (!has_extra) param = (param *| 10) +| (ch - '0');
                        continue;
                    }
                    if (ch >= 0x20 and ch <= 0x3F) {
                        has_extra = true;
                        continue;
                    }
                    if (ch == '~' and !has_extra) {
                        switch (param) {
                            1, 7 => cursor.* = 0,
                            4, 8 => cursor.* = buf.items.len,
                            3 => { // Delete
                                if (cursor.* < buf.items.len) {
                                    const next = utf8.nextBoundary(buf.items, cursor.*);
                                    buf.replaceRange(gpa, cursor.*, next - cursor.*, &.{}) catch {};
                                }
                            },
                            200 => return .paste_start,
                            else => {},
                        }
                    }
                    return .normal;
                }
            },
            0x20...0x2F, 0x3A...0x3F => {
                while (true) {
                    const ch = sys.readByte(sys.STDIN) orelse return .normal;
                    if (!(ch >= 0x20 and ch <= 0x3F)) break;
                }
            },
            else => {},
        }
    } else if (b1 == 'O') {
        const b2 = sys.readByte(sys.STDIN) orelse return .normal;
        handleNavKey(gpa, history, buf, cursor, hist_idx, b2);
    }
    return .normal;
}

fn handleTab(
    gpa: std.mem.Allocator,
    io: std.Io,
    state: *exec.ShellState,
    buf: *std.ArrayList(u8),
    cursor: *usize,
    prev_drawn: *usize,
) void {
    const before_cursor = buf.items[0..cursor.*];
    var word_start = cursor.*;
    while (word_start > 0 and !isTabWordSep(before_cursor[word_start - 1])) : (word_start -= 1) {}

    const prefix = buf.items[word_start..cursor.*];
    const line_start = if (std.mem.lastIndexOfScalar(u8, buf.items[0..word_start], '\n')) |nl| nl + 1 else 0;
    const complete_cmd = isCommandPosition(buf.items[line_start..word_start]) and
        std.mem.indexOfScalar(u8, prefix, '/') == null and
        !std.mem.startsWith(u8, prefix, "~");

    var matches: std.ArrayList([]u8) = .empty;
    defer {
        for (matches.items) |m| gpa.free(m);
        matches.deinit(gpa);
    }

    if (complete_cmd) {
        if (state.commands_dirty) {
            state.rehash(gpa, io) catch {};
        }
        for (state.cached_commands.items) |cmd| {
            if (std.mem.startsWith(u8, cmd, prefix)) {
                const copy = gpa.dupe(u8, cmd) catch continue;
                matches.append(gpa, copy) catch {
                    gpa.free(copy);
                    continue;
                };
            }
        }
        for (state.aliases.items) |al| {
            if (std.mem.startsWith(u8, al.name, prefix)) {
                const copy = gpa.dupe(u8, al.name) catch continue;
                matches.append(gpa, copy) catch {
                    gpa.free(copy);
                    continue;
                };
            }
        }
    } else {
        collectPathMatches(gpa, io, state.env_map, prefix, &matches);
    }

    if (matches.items.len == 0) return;

    std.mem.sort([]u8, matches.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    // Deduplicate sorted matches (e.g. alias shadowing a command name)
    if (matches.items.len > 1) {
        var w: usize = 1;
        var r: usize = 1;
        while (r < matches.items.len) : (r += 1) {
            if (std.mem.eql(u8, matches.items[r], matches.items[w - 1])) {
                gpa.free(matches.items[r]);
            } else {
                matches.items[w] = matches.items[r];
                w += 1;
            }
        }
        matches.items.len = w;
    }

    if (matches.items.len == 1) {
        const m = matches.items[0];
        const add_space = !std.mem.endsWith(u8, m, "/");
        buf.replaceRange(gpa, word_start, cursor.* - word_start, m) catch return;
        cursor.* = word_start + m.len;
        if (add_space) {
            buf.insert(gpa, cursor.*, ' ') catch {};
            cursor.* += 1;
        }
        return;
    }

    var lcp = matches.items[0];
    for (matches.items[1..]) |m| {
        var k: usize = 0;
        const limit = @min(lcp.len, m.len);
        while (k < limit and lcp[k] == m[k]) : (k += 1) {}
        while (k > 0 and k < lcp.len and (lcp[k] & 0xC0) == 0x80) : (k -= 1) {}
        lcp = lcp[0..k];
    }

    if (lcp.len > prefix.len) {
        buf.replaceRange(gpa, word_start, cursor.* - word_start, lcp) catch return;
        cursor.* = word_start + lcp.len;
        return;
    }

    var list_out: std.ArrayList(u8) = .empty;
    defer list_out.deinit(gpa);
    list_out.appendSlice(gpa, "\r\n") catch return;
    for (matches.items, 0..) |m, idx| {
        if (idx > 0) list_out.appendSlice(gpa, "  ") catch break;
        list_out.appendSlice(gpa, m) catch break;
    }
    list_out.appendSlice(gpa, "\r\n") catch return;
    sys.writeAll(sys.STDOUT, list_out.items);
    prev_drawn.* = 0;
}

fn collectPathMatches(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *const exec.EnvMap,
    prefix: []const u8,
    out: *std.ArrayList([]u8),
) void {
    if (std.mem.eql(u8, prefix, "~")) {
        const cand = gpa.dupe(u8, "~/") catch return;
        out.append(gpa, cand) catch gpa.free(cand);
        return;
    }

    const slash_idx = std.mem.lastIndexOfScalar(u8, prefix, '/');
    const dir_display = if (slash_idx) |idx| prefix[0 .. idx + 1] else "";
    const base_prefix = if (slash_idx) |idx| prefix[idx + 1 ..] else prefix;

    var open_path_owned: ?[]u8 = null;
    defer if (open_path_owned) |p| gpa.free(p);

    const open_path: []const u8 = if (dir_display.len == 0)
        "."
    else if (std.mem.startsWith(u8, dir_display, "~/")) blk: {
        const home = env_map.get("HOME") orelse "/mnt/us/home";
        open_path_owned = std.fmt.allocPrint(gpa, "{s}/{s}", .{ home, dir_display[2..] }) catch return;
        break :blk open_path_owned.?;
    } else dir_display;

    var dir = std.Io.Dir.cwd().openDir(io, open_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        if (ent.name.len == 0) continue;
        if (ent.name[0] == '.' and !std.mem.startsWith(u8, base_prefix, ".")) continue;
        if (!std.mem.startsWith(u8, ent.name, base_prefix)) continue;

        const is_dir = blk: {
            if (ent.kind == .directory) break :blk true;
            if (ent.kind == .file) break :blk false;
            var name_z = sys.StackZ.init(gpa, ent.name) catch break :blk false;
            defer name_z.deinit(gpa);
            break :blk sys.dirExistsAt(dir.handle, name_z.ptr());
        };

        const cand = if (is_dir)
            std.fmt.allocPrint(gpa, "{s}{s}/", .{ dir_display, ent.name }) catch continue
        else
            std.fmt.allocPrint(gpa, "{s}{s}", .{ dir_display, ent.name }) catch continue;
        out.append(gpa, cand) catch {
            gpa.free(cand);
            continue;
        };
    }
}

pub fn truncateLeftToWidth(s: []const u8, max_cells: usize) []const u8 {
    if (max_cells == 0 or s.len == 0) return "";
    var start = s.len;
    var acc: usize = 0;
    while (start > 0) {
        const prev = utf8.prevBoundary(s, start);
        const d = utf8.decodeNext(s[prev..start]);
        const w = utf8.codepointWidth(d.cp);
        if (acc + w > max_cells) break;
        acc += w;
        start = prev;
    }
    return s[start..];
}

fn appendPrompt(
    gpa: std.mem.Allocator,
    frame: *std.ArrayList(u8),
    is_koreader: bool,
    prompt_dir: []const u8,
    is_continuation: bool,
    prompt_budget: usize,
) !usize {
    if (prompt_budget < 2) return 0;

    if (is_continuation) {
        if (is_koreader) {
            try frame.appendSlice(gpa, "> ");
        } else {
            try frame.appendSlice(gpa, "\x1b[1;33m> \x1b[0m");
        }
        return 2;
    }

    if (prompt_budget <= 8) {
        if (is_koreader) {
            try frame.appendSlice(gpa, "$ ");
        } else {
            try frame.appendSlice(gpa, "\x1b[1;32m$ \x1b[0m");
        }
        return 2;
    }

    const dir_budget = prompt_budget - 8;
    const full_w = utf8.displayWidth(prompt_dir);

    if (!is_koreader) {
        try frame.appendSlice(gpa, "\x1b[1;32mzksh:\x1b[1;34m");
    } else {
        try frame.appendSlice(gpa, "zksh:");
    }

    var dir_cells: usize = 0;
    if (full_w <= dir_budget) {
        try frame.appendSlice(gpa, prompt_dir);
        dir_cells = full_w;
    } else if (dir_budget >= 4) {
        const tail = truncateLeftToWidth(prompt_dir, dir_budget - 3);
        try frame.appendSlice(gpa, "...");
        try frame.appendSlice(gpa, tail);
        dir_cells = 3 + utf8.displayWidth(tail);
    } else {
        const tail = truncateLeftToWidth(prompt_dir, dir_budget);
        try frame.appendSlice(gpa, tail);
        dir_cells = utf8.displayWidth(tail);
    }

    if (!is_koreader) {
        try frame.appendSlice(gpa, "\x1b[0m $ ");
    } else {
        try frame.appendSlice(gpa, " $ ");
    }
    return 8 + dir_cells;
}

fn editorCharWidth(cp: u21) usize {
    if (cp == '\n') return 2;
    if (cp == '\t') return 1;
    return utf8.codepointWidth(cp);
}

fn editorDisplayWidth(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const d = utf8.decodeNext(s[i..]);
        if (d.len == 0) break;
        w += editorCharWidth(d.cp);
        i += d.len;
    }
    return w;
}

fn appendRenderedSlice(gpa: std.mem.Allocator, frame: *std.ArrayList(u8), s: []const u8, is_koreader: bool) !void {
    for (s) |ch| {
        if (ch == '\n') {
            if (is_koreader) {
                try frame.appendSlice(gpa, "\\n");
            } else {
                try frame.appendSlice(gpa, "\x1b[2m\\n\x1b[0m");
            }
        } else if (ch == '\t') {
            try frame.append(gpa, ' ');
        } else {
            try frame.append(gpa, ch);
        }
    }
}

pub fn computeViewport(line: []const u8, raw_cursor: usize, max_disp_cells: usize) Viewport {
    const cursor = @min(raw_cursor, line.len);
    const total_cells = editorDisplayWidth(line);
    const cursor_cells = editorDisplayWidth(line[0..cursor]);
    const cur_w: usize = if (cursor < line.len) blk: {
        const d = utf8.decodeNext(line[cursor..]);
        break :blk @max(@as(usize, 1), editorCharWidth(d.cp));
    } else 1;

    var view_start: usize = 0;
    var view_end: usize = line.len;

    if (total_cells > max_disp_cells) {
        if (cursor_cells + cur_w < max_disp_cells) {
            view_start = 0;
            view_end = 0;
            var acc: usize = 0;
            while (view_end < line.len) {
                const d = utf8.decodeNext(line[view_end..]);
                if (d.len == 0) break;
                const w = editorCharWidth(d.cp);
                if (acc + w > max_disp_cells -| 1) break;
                acc += w;
                view_end += d.len;
            }
        } else {
            view_end = if (cursor < line.len) utf8.nextBoundary(line, cursor) else line.len;
            const suffix_reserve: usize = if (view_end < line.len) 1 else 0;
            const budget = max_disp_cells -| (1 + suffix_reserve);
            view_start = view_end;
            var acc: usize = 0;
            while (view_start > 0) {
                const prev = utf8.prevBoundary(line, view_start);
                const d = utf8.decodeNext(line[prev..view_start]);
                const w = editorCharWidth(d.cp);
                if (acc + w > budget) break;
                acc += w;
                view_start = prev;
            }
        }
    }

    if (view_start > cursor) view_start = cursor;
    if (view_end < cursor) view_end = cursor;
    return .{
        .start = view_start,
        .end = view_end,
        .cursor = std.math.clamp(cursor, view_start, view_end),
    };
}

fn redraw(
    gpa: std.mem.Allocator,
    frame: *std.ArrayList(u8),
    is_koreader: bool,
    prompt_dir: []const u8,
    is_continuation: bool,
    line: []const u8,
    cursor: usize,
    prev_drawn: *usize,
) void {
    const raw_cols = sys.getWinsizeCols(sys.STDOUT);
    const term_cols: usize = if (raw_cols > 0)
        raw_cols
    else if (is_koreader)
        55
    else
        80;

    const safe_cols = term_cols -| 1;
    const min_input_cells: usize = if (safe_cols >= 24) 12 else @max(@as(usize, 4), safe_cols / 3);
    const prompt_budget = if (safe_cols < 4) 0 else safe_cols -| min_input_cells;

    frame.clearRetainingCapacity();

    frame.append(gpa, '\r') catch return;
    const prompt_cells = appendPrompt(gpa, frame, is_koreader, prompt_dir, is_continuation, prompt_budget) catch return;

    const max_disp_cells = @max(@as(usize, 1), safe_cols -| prompt_cells);
    const vp = computeViewport(line, cursor, max_disp_cells);

    const prefix: []const u8 = if (vp.start > 0) "<" else "";
    const suffix: []const u8 = if (vp.end < line.len) ">" else "";
    const visible = line[vp.start..vp.end];

    const visible_cells = editorDisplayWidth(visible);
    const total_drawn = prompt_cells + prefix.len + visible_cells + suffix.len;
    const after_cursor_cells = editorDisplayWidth(line[vp.cursor..vp.end]) + suffix.len;

    frame.appendSlice(gpa, prefix) catch return;
    appendRenderedSlice(gpa, frame, visible, is_koreader) catch return;
    frame.appendSlice(gpa, suffix) catch return;

    if (!is_koreader) {
        frame.appendSlice(gpa, "\x1b[K") catch return;
        if (after_cursor_cells > 0) {
            var csi_buf: [24]u8 = undefined;
            const csi = std.fmt.bufPrint(&csi_buf, "\x1b[{d}D", .{after_cursor_cells}) catch "";
            frame.appendSlice(gpa, csi) catch return;
        }
    } else {
        const extra_spaces = prev_drawn.* -| total_drawn;
        frame.appendNTimes(gpa, ' ', extra_spaces) catch return;
        const back_cells = after_cursor_cells + extra_spaces;
        frame.appendNTimes(gpa, 0x08, back_cells) catch return;
        prev_drawn.* = total_drawn;
    }

    sys.writeAll(sys.STDOUT, frame.items);
}

test "computeViewport never panics on wide chars, newlines and narrow widths" {
    const line = "for p in 中文目录/*; do\n\techo \"$p\"\ndone";
    var cur: usize = 0;
    while (cur <= line.len) : (cur = if (cur < line.len) utf8.nextBoundary(line, cur) else line.len + 1) {
        inline for ([_]usize{ 4, 6, 10, 20, 80 }) |w| {
            const vp = computeViewport(line, cur, w);
            try std.testing.expect(vp.start <= vp.cursor);
            try std.testing.expect(vp.cursor <= vp.end);
            try std.testing.expect(vp.end <= line.len);
        }
    }
}

test "computeViewport keeps wide char under cursor visible at right edge" {
    const line = "ab中c";
    const vp = computeViewport(line, 2, 4);
    try std.testing.expectEqual(@as(usize, 2), vp.start);
    try std.testing.expectEqual(@as(usize, 2), vp.cursor);
    try std.testing.expectEqual(@as(usize, 5), vp.end);
}

test "truncateLeftToWidth keeps UTF-8 tail within cell budget" {
    try std.testing.expectEqualStrings("dir", truncateLeftToWidth("/mnt/us/dir", 3));
    try std.testing.expectEqualStrings("目录", truncateLeftToWidth("/mnt/中文目录", 4));
    try std.testing.expectEqualStrings("录", truncateLeftToWidth("/mnt/中文目录", 3));
}

test "isCommandPosition distinguishes command separators and redirections" {
    try std.testing.expect(isCommandPosition(""));
    try std.testing.expect(isCommandPosition("   "));
    try std.testing.expect(isCommandPosition("ls | "));
    try std.testing.expect(isCommandPosition("ls && "));
    try std.testing.expect(isCommandPosition("ls;"));
    try std.testing.expect(isCommandPosition("("));
    try std.testing.expect(!isCommandPosition("ls "));
    try std.testing.expect(!isCommandPosition("echo hi > "));
}

test "History keeps multiline in memory without marking dirty" {
    const gpa = std.testing.allocator;
    var h = History{};
    defer h.deinit(gpa);

    h.add(gpa, "for i in 1 2; do\n  echo $i\ndone");
    try std.testing.expectEqual(@as(usize, 1), h.entries.items.len);
    try std.testing.expect(!h.dirty);

    h.add(gpa, "ls -lah");
    try std.testing.expectEqual(@as(usize, 2), h.entries.items.len);
    try std.testing.expect(h.dirty);
}
