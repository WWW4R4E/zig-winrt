//! zigwinrt-gen: graph JSON -> Zig binding generator.
//!
//! Usage: zigwinrt-gen <graph.json> <whitelist> <out.zig> <version> [facts]
//!
//! The generator is intentionally a standalone executable (no `win32` import),
//! so it can run on any host and be unit-tested separately. Emission is driven
//! by two layers (docs/19 §2.5):
//!   * `whitelist`  — the human decision layer (gen/whitelist.txt, B/C rows).
//!   * `facts`      — the generated fact layer (gen/whitelist.facts.txt),
//!                    carrying every original row tagged `fact`/`decision` in
//!                    frozen order.
//! The graph IR (docs/winmd-graph.json) supplies IIDs, methods, struct fields
//! and enum values. Missing graph JSON reports a clear `zig build graph` hint —
//! no implicit dependency is wired into the build. `facts` is optional for CLI
//! compatibility: when omitted it defaults to gen/whitelist.facts.txt, and if
//! that file is absent the decision layer alone is used.

const std = @import("std");
const gir = @import("graph_ir.zig");
const emit = @import("emit.zig");

const Entry = emit.Entry;
const Kind = emit.Kind;
const wl = @import("whitelist_entry.zig");
const parseKind = wl.parseKind;
const entryKey = wl.entryKey;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();

    const argv = try init.minimal.args.toSlice(a);
    if (argv.len < 5 or argv.len > 6) return usage();
    const graph_path = argv[1];
    const whitelist_path = argv[2]; // decision layer (CLI unchanged)
    const out_path = argv[3];
    const version = argv[4];
    const facts_path = if (argv.len == 6) argv[5] else "gen/whitelist.facts.txt";

    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    // ---- read shared graph IR (single typed view; no per-generator WinMD parse) ----
    const graph = try gir.load(a, io, cwd, graph_path);
    try gir.requireVersion(graph, version);
    const index = try gir.byFull(a, graph);

    // ---- read the human decision layer (B/C rows) ----
    const wl_data = try cwd.readFileAlloc(io, whitelist_path, a, .limited(1 << 20));
    var decisions: std.StringHashMapUnmanaged(void) = .empty;
    {
        var lines = std.mem.splitScalar(u8, wl_data, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var words = std.mem.tokenizeAny(u8, line, " \t");
            const kind_s = words.next() orelse continue;
            const name = words.next() orelse continue;
            const kind: Kind = parseKind(kind_s) orelse {
                std.debug.print("gen: unknown whitelist kind '{s}' (line: {s})\n", .{ kind_s, line });
                continue;
            };
            try decisions.put(a, try entryKey(a, .{ .kind = kind, .name = try a.dupe(u8, name) }), {});
        }
    }

    var entries: std.ArrayListUnmanaged(Entry) = .empty;

    // ---- read the generated fact layer in frozen order ----
    // When present, its rows drive emission order; `fact` rows are always
    // included, `decision` rows only when the human layer still lists them.
    const facts_present = blk: {
        const data = cwd.readFileAlloc(io, facts_path, a, .limited(1 << 20)) catch break :blk false;
        var used_decisions: std.StringHashMapUnmanaged(void) = .empty;
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var words = std.mem.tokenizeAny(u8, line, " \t");
            const tag = words.next() orelse continue;
            const kind_s = words.next() orelse continue;
            const name = words.next() orelse continue;
            const kind = parseKind(kind_s) orelse continue;
            const entry = Entry{ .kind = kind, .name = try a.dupe(u8, name) };
            if (std.mem.eql(u8, tag, "fact")) {
                try entries.append(a, entry);
            } else if (std.mem.eql(u8, tag, "decision")) {
                const k = try entryKey(a, entry);
                if (!decisions.contains(k)) continue;
                try used_decisions.put(a, k, {});
                try entries.append(a, entry);
            }
        }
        // Surface human decisions missing from the fact file: regeneration is
        // required before they take effect (gen-check will catch the staleness).
        var dit = decisions.iterator();
        while (dit.next()) |d| {
            if (!used_decisions.contains(d.key_ptr.*))
                std.debug.print("gen: decision '{s}' not in fact layer — run `zig build gen-whitelist-facts`\n", .{d.key_ptr.*});
        }
        break :blk true;
    };

    // ---- pure decision-layer fallback (CLI without facts) ----
    if (!facts_present) {
        var lines = std.mem.splitScalar(u8, wl_data, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var words = std.mem.tokenizeAny(u8, line, " \t");
            const kind_s = words.next() orelse continue;
            const name = words.next() orelse continue;
            const kind: Kind = parseKind(kind_s) orelse continue;
            try entries.append(a, .{ .kind = kind, .name = try a.dupe(u8, name) });
        }
    }

    std.debug.print("gen: {d} whitelist entries ({s}), {d} graph types\n", .{
        entries.items.len,
        if (facts_present) "fact+decision layers" else "decision layer only",
        graph.types.len,
    });

    // ---- emit ----
    var file = try cwd.createFile(io, out_path, .{ .truncate = true });
    defer file.close(io);
    var buf: [8192]u8 = undefined;
    var fw = file.writer(io, &buf);
    try emit.generate(a, .{
        .graph = graph,
        .index = &index,
        .whitelist = entries.items,
        .version = version,
    }, &fw.interface);
    try fw.interface.flush();
    std.debug.print("gen: wrote {s}\n", .{out_path});
}

fn usage() error{InvalidArguments} {
    std.debug.print(
        \\usage: zigwinrt-gen <graph.json> <whitelist> <out.zig> <version> [facts]
        \\
        \\  graph.json  graph IR from `zig build graph` (docs/winmd-graph.json)
        \\  whitelist   human decision layer (gen/whitelist.txt)
        \\  out.zig     generated output (src/winrt/generated.zig)
        \\  version     Windows App SDK version string, e.g. 2.6.5.0
        \\  facts       generated fact layer (gen/whitelist.facts.txt, optional)
        \\
    , .{});
    return error.InvalidArguments;
}
