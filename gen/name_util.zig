//! Shared short-name helper for WinRT full names (`A.B.C` -> `C`).
//!
//! Returns a slice into `full` — no allocation. Callers that need an owned
//! identifier can `allocator.dupe(u8, shortName(full))`. Exported to consumers
//! through `gen/zigwinui_core.zig` so the generators on both sides of the repo
//! boundary agree on one spelling.

const std = @import("std");

pub fn shortName(full: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, full, '.')) |dot| full[dot + 1 ..] else full;
}

test "shortName returns the last dotted segment" {
    try std.testing.expectEqualStrings("IButton", shortName("Microsoft.UI.Xaml.Controls.IButton"));
    try std.testing.expectEqualStrings("IButton", shortName("IButton"));
    try std.testing.expectEqualStrings("", shortName("A."));
}
