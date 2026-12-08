//! ECMA-335 II.23.2 compressed unsigned integer decoder, shared by the WinMD
//! metadata row reader (gen/model.zig) and the signature blob cursor
//! (gen/sig.zig).

const std = @import("std");

/// Read a compressed unsigned integer from `blob`, advancing `p` by the number
/// of bytes consumed. Returns null on an invalid prefix or truncated input;
/// the prefix byte is consumed even when a continuation byte is missing.
pub fn read(blob: []const u8, p: *usize) ?u32 {
    if (p.* >= blob.len) return null;
    const b = blob[p.*];
    p.* += 1;
    if (b & 0x80 == 0) return b;
    if (b & 0xC0 == 0x80) {
        if (p.* >= blob.len) return null;
        const b2 = blob[p.*];
        p.* += 1;
        return (@as(u32, b & 0x3f) << 8) | b2;
    }
    if (b & 0xE0 == 0xC0) {
        if (p.* + 3 > blob.len) return null;
        const b2 = blob[p.*];
        const b3 = blob[p.* + 1];
        const b4 = blob[p.* + 2];
        p.* += 3;
        return (@as(u32, b & 0x1f) << 24) | (@as(u32, b2) << 16) |
            (@as(u32, b3) << 8) | b4;
    }
    return null;
}

test "compressed integers: 1/2/4-byte forms and truncation" {
    var p: usize = 0;
    try std.testing.expectEqual(@as(u32, 5), read(&.{0x05}, &p).?);
    try std.testing.expectEqual(@as(usize, 1), p);

    p = 0;
    try std.testing.expectEqual(@as(u32, 0x123), read(&.{ 0x81, 0x23 }, &p).?);
    try std.testing.expectEqual(@as(usize, 2), p);

    p = 0;
    const four = [_]u8{ 0xC1, 0x23, 0x45, 0x67 };
    try std.testing.expectEqual(@as(u32, 0x1234567), read(&four, &p).?);
    try std.testing.expectEqual(@as(usize, 4), p);

    p = 0;
    try std.testing.expect(read(&.{ 0xC1, 0x23 }, &p) == null);
    try std.testing.expectEqual(@as(usize, 1), p); // prefix consumed, continuation missing
}
