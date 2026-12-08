//! method_probe.zig — dump a WinUI 3 type's methods in vtable order (now reads
//! the shared graph IR; temporary diagnostic helper).
//!
//! Usage (from repo root):
//!   zig run gen/method_probe.zig -- Microsoft.UI.Xaml.Controls.IButton
//!   zig run gen/method_probe.zig -- --graph <graph.json> <TypeName...>
//!
//! The graph stores methods in metadata (vtable) order; the array index is the
//! slot after the IInspectable base (6), matching the old @6+ offset output.

const std = @import("std");
const gir = @import("graph_ir.zig");
const shortOf = @import("name_util.zig").shortName;

const default_graph = "docs/winmd-graph.json";

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(a);
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    var graph_path: []const u8 = default_graph;
    var queries: std.ArrayListUnmanaged([]const u8) = .empty;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--graph")) {
            if (i + 1 >= argv.len) return error.BadArguments;
            i += 1;
            graph_path = argv[i];
        } else if (std.mem.startsWith(u8, arg, "--graph=")) {
            graph_path = arg[8..];
        } else {
            try queries.append(a, arg);
        }
    }

    const graph = try gir.load(a, io, cwd, graph_path);
    const index = try gir.byFull(a, graph);

    for (queries.items) |q| {
        const node = index.get(q) orelse blk: {
            // Short-name fallback.
            var hit: ?*const gir.TypeNode = null;
            for (graph.types) |*t| {
                if (std.mem.eql(u8, shortOf(t.full), q)) {
                    hit = t;
                    break;
                }
            }
            break :blk hit orelse {
                std.debug.print("NOT FOUND: {s}\n", .{q});
                continue;
            };
        };
        std.debug.print("{s} ({d} methods):\n", .{ node.full, node.methods.len });
        for (node.methods, 0..) |m, slot| {
            std.debug.print("  @6+{d} {s}\n", .{ slot, m.name });
        }
    }
}

