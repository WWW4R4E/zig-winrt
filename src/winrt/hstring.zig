//! HSTRING wrapper: UTF-8 (Zig source) <-> UTF-16 (WinRT ABI).
//!
//! Owns the HSTRING handle; `deinit()` must be called. For short-lived class
//! ids, prefer `fromWide`/`Reference` (a stack-allocated fast-pass string).

const std = @import("std");
const w = @import("win32");
const abi = @import("abi.zig");
const check = abi.check;

pub const HSTRING = abi.HSTRING;

pub const Error = abi.Error || error{ InvalidUtf8, OutOfMemory };

/// Owning HSTRING created with WindowsCreateString.
pub const HString = struct {
    handle: ?HSTRING = null,

    pub fn initUtf8(allocator: std.mem.Allocator, utf8: []const u8) Error!HString {
        const wide_buf = try utf8ToWide(allocator, utf8);
        defer allocator.free(wide_buf);
        return initWide(wide_buf);
    }

    /// `wide` must be NUL-terminated UTF-16.
    pub fn initWide(wide_buf: [:0]const u16) Error!HString {
        var out: ?HSTRING = null;
        try check(w.api_ms_win.core_winrt_string.WindowsCreateString(
            wide_buf.ptr,
            @intCast(wide_buf.len),
            &out,
        ));
        return .{ .handle = out };
    }

    pub fn deinit(self: *HString) void {
        if (self.handle) |h| {
            _ = w.api_ms_win.core_winrt_string.WindowsDeleteString(h);
            self.handle = null;
        }
    }

    pub fn wide(self: HString) ?[:0]const u16 {
        const h = self.handle orelse return null;
        var len: u32 = 0;
        const p = w.api_ms_win.core_winrt_string.WindowsGetStringRawBuffer(h, &len);
        if (p) |ptr| return ptr[0..len :0];
        return null;
    }

    pub fn toUtf8(self: HString, allocator: std.mem.Allocator) Error![]u8 {
        const wide_buf = self.wide() orelse return allocator.dupe(u8, "");
        return wideToUtf8(allocator, wide_buf);
    }
};

/// Non-owning, no-allocation "fast-pass" HSTRING backed by a stack header.
/// Valid only while `wide` is alive. Use for class ids in activation calls.
pub const Reference = struct {
    header: w.system.win_rt.HSTRING_HEADER = undefined,
    handle: ?HSTRING = null,

    pub fn init(wide_buf: [:0]const u16) Error!Reference {
        var r = Reference{};
        var out: ?HSTRING = null;
        try check(w.api_ms_win.core_winrt_string.WindowsCreateStringReference(
            wide_buf.ptr,
            @intCast(wide_buf.len),
            &r.header,
            &out,
        ));
        r.handle = out;
        return r;
    }
};

/// UTF-8 -> UTF-16LE + NUL terminator. Caller owns the returned slice.
pub fn utf8ToWide(allocator: std.mem.Allocator, utf8: []const u8) Error![:0]u16 {
    // Worst case: every UTF-8 byte becomes one UTF-16 code unit.
    var list = try std.ArrayListUnmanaged(u16).initCapacity(allocator, utf8.len + 1);
    errdefer list.deinit(allocator);
    var view = std.unicode.Utf8View.init(utf8) catch return error.InvalidUtf8;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp <= 0xffff) {
            try list.append(allocator, @intCast(cp));
        } else {
            const v = cp - 0x10000;
            try list.append(allocator, @intCast(0xd800 + (v >> 10)));
            try list.append(allocator, @intCast(0xdc00 + (v & 0x3ff)));
        }
    }
    try list.append(allocator, 0);
    const slice = try list.toOwnedSlice(allocator);
    return slice[0 .. slice.len - 1 :0];
}

/// UTF-16 -> UTF-8 into a caller-owned buffer, no allocation. Truncates at a
/// whole scalar boundary when `out` is too small; returns bytes written.
/// Used by event payloads (`ui/read.zig`) where an allocator is not handy.
pub fn utf16ToUtf8Buf(out: []u8, wide: []const u16) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < wide.len) {
        const u = wide[i];
        var cp: u21 = undefined;
        if (u >= 0xd800 and u <= 0xdbff and i + 1 < wide.len) {
            const lo = wide[i + 1];
            if (lo >= 0xdc00 and lo <= 0xdfff) {
                cp = @as(u21, 0x10000) +
                    (@as(u21, u - 0xd800) << 10) + (lo - 0xdc00);
                i += 2;
            } else {
                cp = u;
                i += 1;
            }
        } else {
            cp = u;
            i += 1;
        }
        var buf: [4]u8 = undefined;
        const m = std.unicode.utf8Encode(cp, &buf) catch break;
        if (n + m > out.len) break;
        @memcpy(out[n .. n + m], buf[0..m]);
        n += m;
    }
    return n;
}

/// Full UTF-8 byte length of `wide`, without writing anything. Used by
/// payload readers to report whether a fixed-size snapshot truncated.
pub fn utf16ToUtf8Len(wide: []const u16) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < wide.len) {
        const u = wide[i];
        var cp: u21 = undefined;
        if (u >= 0xd800 and u <= 0xdbff and i + 1 < wide.len) {
            const lo = wide[i + 1];
            if (lo >= 0xdc00 and lo <= 0xdfff) {
                cp = @as(u21, 0x10000) +
                    (@as(u21, u - 0xd800) << 10) + (lo - 0xdc00);
                i += 2;
            } else {
                cp = u;
                i += 1;
            }
        } else {
            cp = u;
            i += 1;
        }
        var buf: [4]u8 = undefined;
        n += std.unicode.utf8Encode(cp, &buf) catch break;
    }
    return n;
}

/// UTF-16LE (NUL-terminated) -> UTF-8. Caller owns the returned slice.
pub fn wideToUtf8(allocator: std.mem.Allocator, wide: [:0]const u16) Error![]u8 {
    var list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer list.deinit(allocator);
    var i: usize = 0;
    while (i < wide.len) {
        const u = wide[i];
        var cp: u21 = undefined;
        if (u >= 0xd800 and u <= 0xdbff and i + 1 < wide.len) {
            const lo = wide[i + 1];
            if (lo >= 0xdc00 and lo <= 0xdfff) {
                cp = @as(u21, 0x10000) +
                    (@as(u21, u - 0xd800) << 10) + (lo - 0xdc00);
                i += 2;
            } else {
                cp = u;
                i += 1;
            }
        } else {
            cp = u;
            i += 1;
        }
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidUtf8;
        try list.appendSlice(allocator, buf[0..n]);
    }
    return list.toOwnedSlice(allocator);
}

// --------------------------------------------------------------------- tests
test "utf8 <-> utf16 round trip, including emoji and CJK" {
    const a = std.testing.allocator;
    const src = "Hello 世界 🦀 WinUI";
    const wide = try utf8ToWide(a, src);
    defer a.free(wide);
    const back = try wideToUtf8(a, wide);
    defer a.free(back);
    try std.testing.expectEqualStrings(src, back);
}

test "utf8ToWide emits a NUL terminator" {
    const a = std.testing.allocator;
    const wide = try utf8ToWide(a, "ab");
    defer a.free(wide);
    try std.testing.expectEqual(@as(usize, 2), wide.len);
    try std.testing.expectEqual(@as(u16, 'a'), wide[0]);
    try std.testing.expectEqual(@as(u16, 'b'), wide[1]);
    try std.testing.expectEqual(@as(u16, 0), wide.ptr[2]);
}

test "utf16ToUtf8Buf converts without allocating and truncates whole scalars" {
    const wide = [_]u16{ 'a', 0x4e16, 0x754c, 0xd83e, 0xdd80 }; // "a世界🦀"
    var buf: [64]u8 = undefined;
    const n = utf16ToUtf8Buf(&buf, &wide);
    try std.testing.expectEqualStrings("a世界🦀", buf[0..n]);

    // Too small for the emoji: stop at the CJK boundary instead of splitting.
    const m = utf16ToUtf8Buf(buf[0..7], &wide);
    try std.testing.expectEqualStrings("a世界", buf[0..m]);
}

test "HString creates and deletes an HSTRING" {
    const a = std.testing.allocator;
    var s = try HString.initUtf8(a, "zigwinrt");
    defer s.deinit();
    try std.testing.expect(s.handle != null);
    const wide = s.wide().?;
    try std.testing.expectEqual(@as(usize, 8), wide.len);
    const back = try s.toUtf8(a);
    defer a.free(back);
    try std.testing.expectEqualStrings("zigwinrt", back);
}
