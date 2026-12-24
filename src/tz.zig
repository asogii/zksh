const std = @import("std");
const sys = @import("sys.zig");

pub const TzCache = struct {
    fixed_offset: i32 = 0,
    tzif_buf: ?[]u8 = null,
    transitions_off: usize = 0,
    types_off: usize = 0,
    ttinfo_off: usize = 0,
    timecnt: u32 = 0,
    typecnt: u32 = 0,
    is_v2: bool = false,

    pub fn init(gpa: std.mem.Allocator, tz_env: ?[]const u8) TzCache {
        if (tz_env) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len > 0) {
                if (trimmed[0] == ':') {
                    if (loadTzifFromName(gpa, trimmed[1..])) |c| return c;
                    return .{};
                }
                if (loadTzifFromName(gpa, trimmed)) |c| return c;
                if (parsePosixTzOffset(trimmed)) |off| {
                    return .{ .fixed_offset = off };
                }
                return .{};
            }
        }

        if (loadTzifFile(gpa, "/etc/localtime")) |c| return c;

        if (sys.readFileAlloc(gpa, "/etc/TZ", 256)) |etc_tz| {
            defer gpa.free(etc_tz);
            const trimmed = std.mem.trim(u8, etc_tz, " \t\r\n");
            if (parsePosixTzOffset(trimmed)) |off| {
                return .{ .fixed_offset = off };
            }
        }

        return .{};
    }

    pub fn deinit(self: *TzCache, gpa: std.mem.Allocator) void {
        if (self.tzif_buf) |b| gpa.free(b);
        self.tzif_buf = null;
    }

    pub fn offsetFor(self: *const TzCache, utc_sec: i64) i32 {
        const data = self.tzif_buf orelse return self.fixed_offset;
        if (self.typecnt == 0) return 0;
        if (self.timecnt == 0) return readTtinfoOffset(data, self.ttinfo_off, 0);

        const first_t = readTransition(data, self.transitions_off, 0, self.is_v2);
        if (utc_sec < first_t) return firstStdOffset(data, self.ttinfo_off, self.typecnt);

        var lo: u32 = 0;
        var hi: u32 = self.timecnt;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            const t = readTransition(data, self.transitions_off, mid, self.is_v2);
            if (t <= utc_sec) {
                lo = mid;
            } else {
                hi = mid;
            }
        }

        const type_idx = data[self.types_off + lo];
        if (type_idx >= self.typecnt) return 0;
        return readTtinfoOffset(data, self.ttinfo_off, type_idx);
    }
};

fn loadTzifFromName(gpa: std.mem.Allocator, name: []const u8) ?TzCache {
    if (name.len == 0) return null;
    if (name[0] == '/') {
        const path_z = gpa.dupeSentinel(u8, name, 0) catch return null;
        defer gpa.free(path_z);
        return loadTzifFile(gpa, path_z.ptr);
    }
    const full_z = std.fmt.allocPrintSentinel(gpa, "/usr/share/zoneinfo/{s}", .{name}, 0) catch return null;
    defer gpa.free(full_z);
    return loadTzifFile(gpa, full_z.ptr);
}

fn loadTzifFile(gpa: std.mem.Allocator, path_z: [*:0]const u8) ?TzCache {
    const data = sys.readFileAlloc(gpa, path_z, 64 * 1024) orelse return null;
    if (parseTzif(data)) |parsed| {
        return parsed;
    }
    gpa.free(data);
    return null;
}

fn parseTzif(data: []u8) ?TzCache {
    const v1 = parseBlock(data, 0, false) orelse return null;
    const version = data[4];
    if (version == '2' or version == '3' or version == '4') {
        if (parseBlock(data, v1.next_off, true)) |v2| {
            return .{
                .tzif_buf = data,
                .transitions_off = v2.transitions_off,
                .types_off = v2.types_off,
                .ttinfo_off = v2.ttinfo_off,
                .timecnt = v2.timecnt,
                .typecnt = v2.typecnt,
                .is_v2 = true,
            };
        }
    }
    return .{
        .tzif_buf = data,
        .transitions_off = v1.transitions_off,
        .types_off = v1.types_off,
        .ttinfo_off = v1.ttinfo_off,
        .timecnt = v1.timecnt,
        .typecnt = v1.typecnt,
        .is_v2 = false,
    };
}

const ParsedBlock = struct {
    transitions_off: usize,
    types_off: usize,
    ttinfo_off: usize,
    timecnt: u32,
    typecnt: u32,
    next_off: usize,
};

fn parseBlock(data: []const u8, base: usize, is_v2: bool) ?ParsedBlock {
    if (base > data.len or data.len - base < 44) return null;
    if (!std.mem.eql(u8, data[base..][0..4], "TZif")) return null;

    const isutcnt: u64 = std.mem.readInt(u32, data[base + 20 ..][0..4], .big);
    const isstdcnt: u64 = std.mem.readInt(u32, data[base + 24 ..][0..4], .big);
    const leapcnt: u64 = std.mem.readInt(u32, data[base + 28 ..][0..4], .big);
    const timecnt: u32 = std.mem.readInt(u32, data[base + 32 ..][0..4], .big);
    const typecnt: u32 = std.mem.readInt(u32, data[base + 36 ..][0..4], .big);
    const charcnt: u64 = std.mem.readInt(u32, data[base + 40 ..][0..4], .big);

    const time_size: u64 = if (is_v2) 8 else 4;
    const leap_size: u64 = if (is_v2) 12 else 8;

    const transitions_off: u64 = @as(u64, base) + 44;
    const types_off: u64 = transitions_off + @as(u64, timecnt) * time_size;
    const ttinfo_off: u64 = types_off + @as(u64, timecnt);
    const chars_off: u64 = ttinfo_off + @as(u64, typecnt) * 6;
    const end_off: u64 = chars_off + charcnt + leapcnt * leap_size + isstdcnt + isutcnt;

    if (end_off > data.len) return null;

    return .{
        .transitions_off = @intCast(transitions_off),
        .types_off = @intCast(types_off),
        .ttinfo_off = @intCast(ttinfo_off),
        .timecnt = timecnt,
        .typecnt = typecnt,
        .next_off = @intCast(end_off),
    };
}

fn readTransition(data: []const u8, off: usize, idx: u32, is_v2: bool) i64 {
    if (is_v2) {
        const p = off + @as(usize, idx) * 8;
        return std.mem.readInt(i64, data[p..][0..8], .big);
    }
    const p = off + @as(usize, idx) * 4;
    return std.mem.readInt(i32, data[p..][0..4], .big);
}

fn readTtinfoOffset(data: []const u8, off: usize, type_idx: u32) i32 {
    const p = off + @as(usize, type_idx) * 6;
    return std.mem.readInt(i32, data[p..][0..4], .big);
}

fn firstStdOffset(data: []const u8, ttinfo_off: usize, typecnt: u32) i32 {
    var idx: u32 = 0;
    while (idx < typecnt) : (idx += 1) {
        const p = ttinfo_off + @as(usize, idx) * 6;
        if (data[p + 4] == 0) {
            return std.mem.readInt(i32, data[p..][0..4], .big);
        }
    }
    return readTtinfoOffset(data, ttinfo_off, 0);
}

/// Parses POSIX TZ offset (e.g. "CST-8", "UTC0", "EST5EDT", "<+0530>-5:30").
/// POSIX sign is inverted relative to UTC (CST-8 => +28800s).
pub fn parsePosixTzOffset(s: []const u8) ?i32 {
    if (s.len == 0) return null;
    var i: usize = 0;
    const name_start = i;

    if (s[i] == '<') {
        i += 1;
        const close = std.mem.indexOfScalarPos(u8, s, i, '>') orelse return null;
        if (close == i) return null;
        i = close + 1;
    } else {
        while (i < s.len and std.ascii.isAlphabetic(s[i])) : (i += 1) {}
        if (i - name_start < 3) return null;
    }

    if (i == s.len) {
        const name = s[name_start..i];
        if (std.mem.eql(u8, name, "UTC") or std.mem.eql(u8, name, "GMT")) return 0;
        return null;
    }

    var sign: i32 = 1;
    if (s[i] == '+') {
        sign = 1;
        i += 1;
    } else if (s[i] == '-') {
        sign = -1;
        i += 1;
    } else if (!std.ascii.isDigit(s[i])) {
        return null;
    }

    const hh = parseSmallInt(s, &i, 24) orelse return null;
    var mm: i32 = 0;
    var ss: i32 = 0;

    if (i < s.len and s[i] == ':') {
        i += 1;
        mm = parseSmallInt(s, &i, 59) orelse return null;
        if (i < s.len and s[i] == ':') {
            i += 1;
            ss = parseSmallInt(s, &i, 59) orelse return null;
        }
    }

    if (i < s.len and s[i] == '/') return null;

    return -(sign * (hh * 3600 + mm * 60 + ss));
}

fn parseSmallInt(s: []const u8, i: *usize, max_val: i32) ?i32 {
    const start = i.*;
    var val: i32 = 0;
    while (i.* < s.len and std.ascii.isDigit(s[i.*]) and i.* - start < 2) : (i.* += 1) {
        val = val * 10 + @as(i32, s[i.*] - '0');
    }
    if (i.* == start or val > max_val) return null;
    return val;
}

test "parsePosixTzOffset" {
    try std.testing.expectEqual(@as(?i32, 28800), parsePosixTzOffset("CST-8"));
    try std.testing.expectEqual(@as(?i32, 0), parsePosixTzOffset("UTC0"));
    try std.testing.expectEqual(@as(?i32, 0), parsePosixTzOffset("UTC"));
    try std.testing.expectEqual(@as(?i32, -18000), parsePosixTzOffset("EST5EDT"));
    try std.testing.expectEqual(@as(?i32, 19800), parsePosixTzOffset("<+0530>-5:30"));
    try std.testing.expectEqual(@as(?i32, null), parsePosixTzOffset("Asia/Shanghai"));
}

test "parseTzif v1 synthetic" {
    // Minimal TZif v1 with 0 transitions and 1 ttinfo (+28800s)
    var buf: [44 + 6]u8 = @splat(0);
    @memcpy(buf[0..4], "TZif");
    std.mem.writeInt(u32, buf[36..40], 1, .big); // typecnt = 1
    std.mem.writeInt(i32, buf[44..48], 28800, .big); // utoff = +8h

    const cache = parseTzif(&buf).?;
    try std.testing.expectEqual(@as(i32, 28800), cache.offsetFor(1_700_000_000));
}

test "parseTzif v4 prefers first non-DST ttinfo before first transition" {
    // v1 block: 0 transitions, 1 ttinfo; v4 block: 1 transition at t=1000, 2 ttinfo (0=DST +7200, 1=STD +3600)
    var buf: [(44 + 6) + (44 + 8 + 1 + 12)]u8 = @splat(0);
    @memcpy(buf[0..4], "TZif");
    buf[4] = '4';
    std.mem.writeInt(u32, buf[36..40], 1, .big);

    const base = 50;
    @memcpy(buf[base..][0..4], "TZif");
    buf[base + 4] = '4';
    std.mem.writeInt(u32, buf[base + 32 ..][0..4], 1, .big); // timecnt = 1
    std.mem.writeInt(u32, buf[base + 36 ..][0..4], 2, .big); // typecnt = 2
    std.mem.writeInt(i64, buf[base + 44 ..][0..8], 1000, .big);
    buf[base + 52] = 0; // transition -> type 0 (DST)
    // ttinfo[0]: +7200, dst=1
    std.mem.writeInt(i32, buf[base + 53 ..][0..4], 7200, .big);
    buf[base + 57] = 1;
    // ttinfo[1]: +3600, dst=0
    std.mem.writeInt(i32, buf[base + 59 ..][0..4], 3600, .big);
    buf[base + 63] = 0;

    const cache = parseTzif(&buf).?;
    try std.testing.expect(cache.is_v2);
    try std.testing.expectEqual(@as(i32, 3600), cache.offsetFor(500));
    try std.testing.expectEqual(@as(i32, 7200), cache.offsetFor(1500));
}
