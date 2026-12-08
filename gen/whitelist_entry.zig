//! Shared whitelist entry shape and key helpers (docs/19 §2.5).
//!
//! Both the binding generator (emit.zig, via re-export) and the fact-layer
//! generator (whitelist_facts.zig) use the same `{kindName} {name}` key. Keeping
//! the parsing and formatting in one place prevents a spelling change in one
//! generator from silently breaking fact-layer lookups in the other.

const std = @import("std");

pub const Kind = enum { type, class, factory, enum_type };

pub const Entry = struct {
    kind: Kind,
    name: []const u8,
};

pub fn parseKind(s: []const u8) ?Kind {
    if (std.mem.eql(u8, s, "type")) return .type;
    if (std.mem.eql(u8, s, "class")) return .class;
    if (std.mem.eql(u8, s, "factory")) return .factory;
    if (std.mem.eql(u8, s, "enum")) return .enum_type;
    return null;
}

pub fn kindName(k: Kind) []const u8 {
    return switch (k) {
        .type => "type",
        .class => "class",
        .factory => "factory",
        .enum_type => "enum",
    };
}

pub fn entryKey(a: std.mem.Allocator, e: Entry) ![]const u8 {
    return std.fmt.allocPrint(a, "{s} {s}", .{ kindName(e.kind), e.name });
}

test "whitelist entry keys round-trip through parseKind / kindName" {
    const cases = [_]struct { text: []const u8, kind: Kind }{
        .{ .text = "type", .kind = .type },
        .{ .text = "class", .kind = .class },
        .{ .text = "factory", .kind = .factory },
        .{ .text = "enum", .kind = .enum_type },
    };
    for (cases) |c| {
        try std.testing.expectEqual(c.kind, parseKind(c.text).?);
        try std.testing.expectEqualStrings(c.text, kindName(c.kind));
    }
    try std.testing.expect(parseKind("bogus") == null);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "enum Windows.UI.Xaml.Controls.Primitives.Mode",
        try entryKey(a, .{ .kind = .enum_type, .name = "Windows.UI.Xaml.Controls.Primitives.Mode" }),
    );
}
