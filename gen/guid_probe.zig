//! guid_probe.zig — print the GuidAttribute IID of WinUI 3 types (delegate
//! PIID derivation helper; now reads the shared graph IR).
//!
//! Usage (from repo root):
//!   zig run gen/guid_probe.zig -- Microsoft.UI.Xaml.Controls.PivotSelectionChangedEventArgs
//!   zig run gen/guid_probe.zig -- --graph <graph.json> <TypeName...>
//!
//! Default graph: docs/winmd-graph.json (`zig build graph`). The graph stores
//! IIDs as already-formatted hyphenated strings, so no WinMD parsing is needed.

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
        var found = false;
        if (index.get(q)) |node| {
            if (node.iid.len != 0) {
                std.debug.print("{s} = {s}\n", .{ node.full, node.iid });
                found = true;
            }
        }
        if (!found) {
            // Fall back to short-name / suffix matches.
            for (graph.types) |*t| {
                const short = shortOf(t.full);
                if ((std.mem.eql(u8, short, q) or std.mem.endsWith(u8, t.full, q)) and t.iid.len != 0) {
                    std.debug.print("{s} = {s}\n", .{ t.full, t.iid });
                    found = true;
                    break;
                }
            }
        }
        if (!found) std.debug.print("NOT FOUND (or no IID): {s}\n", .{q});
    }
}

