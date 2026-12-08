//! zigwinrt-check: byte-exact comparison of generated files against a baseline.
//!
//! Usage:
//!   zigwinrt-check diff <expected> <actual> [label]
//!
//! Used by `zig build api-check` / `zig build gen-check`: a generator is
//! re-run to a temp path and the result compared against the checked-in /
//! locally-generated baseline. `OK` on a match, `STALE` with the first
//! differing line on a mismatch (and a non-zero exit).

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(a);
    if (argv.len < 4 or !std.mem.eql(u8, argv[1], "diff")) return usage();
    const expected_path = argv[2];
    const actual_path = argv[3];
    const label = if (argv.len >= 5) argv[4] else expected_path;

    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const expected = cwd.readFileAlloc(io, expected_path, a, .limited(128 * 1024 * 1024)) catch |e| {
        std.debug.print("check: cannot read baseline '{s}' ({s})\n", .{ expected_path, @errorName(e) });
        return e;
    };
    const actual = cwd.readFileAlloc(io, actual_path, a, .limited(128 * 1024 * 1024)) catch |e| {
        std.debug.print("check: cannot read regenerated '{s}' ({s})\n", .{ actual_path, @errorName(e) });
        return e;
    };

    if (diffBytes(a, expected, actual)) |d| {
        std.debug.print("STALE {s}: line {d} differs\n", .{ label, d.line });
        std.debug.print("  expected: {s}\n", .{d.expected_line});
        std.debug.print("  actual:   {s}\n", .{d.actual_line});
        return error.Stale;
    }
    std.debug.print("OK {s}: up to date ({d} bytes)\n", .{ label, actual.len });
}

pub const Diff = struct { line: usize, expected_line: []const u8, actual_line: []const u8 };

/// Return the first differing line (1-based), or null when the inputs match
/// after trimming '\r' from each line's end.
pub fn diffBytes(a: std.mem.Allocator, expected: []const u8, actual: []const u8) ?Diff {
    if (std.mem.eql(u8, expected, actual)) return null;
    var ei = std.mem.splitScalar(u8, expected, '\n');
    var ai = std.mem.splitScalar(u8, actual, '\n');
    var line: usize = 0;
    while (true) {
        const e = ei.next();
        const act = ai.next();
        line += 1;
        if (e == null and act == null) return null; // equal after CRLF trimming
        const es = if (e) |s| std.mem.trimEnd(u8, s, "\r") else "<EOF>";
        const as = if (act) |s| std.mem.trimEnd(u8, s, "\r") else "<EOF>";
        if (!std.mem.eql(u8, es, as)) {
            return .{
                .line = line,
                .expected_line = a.dupe(u8, es) catch es,
                .actual_line = a.dupe(u8, as) catch as,
            };
        }
        if (e == null or act == null) break;
    }
    // Fallback: byte lengths differ (e.g. trailing bytes) but lines matched.
    return .{ .line = line, .expected_line = "<byte-length differs>", .actual_line = "<byte-length differs>" };
}

fn usage() error{InvalidArguments} {
    std.debug.print(
        \\usage: zigwinrt-check diff <expected> <actual> [label]
        \\
        \\  Compares two generated files byte-for-byte. OK on match, STALE on diff.
        \\
    , .{});
    return error.InvalidArguments;
}

test "diffBytes detects first differing line and ignores CRLF" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(diffBytes(a, "a\nb\nc\n", "a\nb\nc\n") == null);
    try std.testing.expect(diffBytes(a, "a\nb\nc\n", "a\nb\r\nc\n") == null);
    const d = diffBytes(a, "a\nb\nc\n", "a\nx\nc\n").?;
    try std.testing.expectEqual(@as(usize, 2), d.line);
    try std.testing.expectEqualStrings("b", d.expected_line);
    try std.testing.expectEqualStrings("x", d.actual_line);
}
