const std = @import("std");

pub const Decoded = struct {
    cp: u21,
    len: usize,
};

pub fn decodeNext(bytes: []const u8) Decoded {
    if (bytes.len == 0) return .{ .cp = 0, .len = 0 };
    const seq_len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch {
        return .{ .cp = 0xFFFD, .len = 1 };
    };
    if (seq_len > bytes.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(bytes[0..seq_len]) catch {
        return .{ .cp = 0xFFFD, .len = 1 };
    };
    return .{ .cp = cp, .len = seq_len };
}

pub fn prevBoundary(bytes: []const u8, pos: usize) usize {
    if (pos == 0 or bytes.len == 0) return 0;
    var i = @min(pos, bytes.len) - 1;
    while (i > 0 and (bytes[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

pub fn nextBoundary(bytes: []const u8, pos: usize) usize {
    if (pos >= bytes.len) return bytes.len;
    const d = decodeNext(bytes[pos..]);
    return @min(bytes.len, pos + @max(@as(usize, 1), d.len));
}

pub fn codepointWidth(cp: u21) usize {
    if (cp == 0 or cp < 0x20 or (cp >= 0x7F and cp < 0xA0) or cp == 0x00AD or cp == 0xFEFF) return 0;

    if ((cp >= 0x0300 and cp <= 0x036F) or
        (cp >= 0x1160 and cp <= 0x11FF) or
        (cp >= 0x1AB0 and cp <= 0x1AFF) or
        (cp >= 0x1DC0 and cp <= 0x1DFF) or
        (cp >= 0x200B and cp <= 0x200F) or
        (cp >= 0x202A and cp <= 0x202E) or
        (cp >= 0x2060 and cp <= 0x206F) or
        (cp >= 0x20D0 and cp <= 0x20FF) or
        (cp >= 0x3099 and cp <= 0x309A) or
        (cp >= 0xFE00 and cp <= 0xFE0F) or
        (cp >= 0xFE20 and cp <= 0xFE2F) or
        (cp >= 0x1F3FB and cp <= 0x1F3FF) or
        (cp >= 0xE0100 and cp <= 0xE01EF))
    {
        return 0;
    }

    if ((cp >= 0x1100 and cp <= 0x115F) or
        cp == 0x2329 or cp == 0x232A or
        (cp >= 0x2E80 and cp <= 0x303E) or
        (cp >= 0x3040 and cp <= 0xA4CF) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE10 and cp <= 0xFE19) or
        (cp >= 0xFE30 and cp <= 0xFE6F) or
        (cp >= 0xFF00 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6) or
        (cp >= 0x1F300 and cp <= 0x1FAFF) or
        (cp >= 0x20000 and cp <= 0x3FFFD))
    {
        return 2;
    }

    return 1;
}

pub fn displayWidth(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const d = decodeNext(s[i..]);
        if (d.len == 0) break;
        w += codepointWidth(d.cp);
        i += d.len;
    }
    return w;
}

test "utf8 display width and boundaries" {
    const s = "a中b";
    try std.testing.expectEqual(@as(usize, 4), displayWidth(s));
    try std.testing.expectEqual(@as(usize, 1), nextBoundary(s, 0));
    try std.testing.expectEqual(@as(usize, 4), nextBoundary(s, 1));
    try std.testing.expectEqual(@as(usize, 1), prevBoundary(s, 4));
    try std.testing.expectEqual(@as(usize, 0), prevBoundary("", 0));
    try std.testing.expectEqual(@as(usize, 0), prevBoundary("", 5));
    try std.testing.expectEqual(@as(usize, 0), codepointWidth(0x3099));
    try std.testing.expectEqual(@as(usize, 0), codepointWidth(0x1F3FB));
    try std.testing.expectEqual(@as(usize, 0), codepointWidth(0xFEFF));
}
