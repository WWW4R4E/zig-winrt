//! gen/whitelist_facts.zig — generate the fact layer of the projection
//! whitelist (docs/19 §2.5 / §4.5), the counterpart of the `controls.txt`
//! fact layer.
//!
//! Usage:
//!   zigwinrt-gen-whitelist-facts <graph.json> <controls.txt> <src-dir> \
//!       <whitelist.txt> <out.txt> <version> [prev-facts.txt]
//!
//! `gen/whitelist.txt` is the human decision layer (B/C entries). This tool
//! derives the A entries from three fact sources:
//!   A1  graph + `control` roster of controls.txt: class / factory /
//!       interfaces[] / property typeRef enums, plus the `extends` chain.
//!   A2  runtime seeds: scan `src/**/*.zig` for `gen.<Symbol>` references,
//!       strip IID_/class_id_/_Vtbl/_iid and map the short name back to the
//!       whitelist entry it names.
//!   A3  the graph itself supplies IIDs / method sigs / enum members at emit
//!       time (emit.zig), so no whitelist facts are needed for those.
//!
//! The generated `gen/whitelist.facts.txt` carries one row per original
//! whitelist entry, tagged `fact` (derived) or `decision` (mirrors the human
//! file), in a frozen order. That frozen order is the row seed: regeneration
//! is idempotent (docs/19 §2.5, same self-seed scheme as controls.facts.txt)
//! and keeps `zig build gen` byte-identical because emit writes declarations
//! in whitelist order and dedupes by short name. On first bootstrap (no prev
//! file) the un-thinned whitelist itself is the order seed.

const std = @import("std");
const gir = @import("graph_ir.zig");

pub const Error = error{BadArguments, BadManifest, TypeNotFound} || std.mem.Allocator.Error || std.Io.Error;

const wl = @import("whitelist_entry.zig");
const shortName = @import("name_util.zig").shortName;

pub const Kind = wl.Kind;
pub const Entry = wl.Entry;

pub const Tag = enum { fact, decision };

pub const Row = struct {
    kind: Kind,
    name: []const u8,
};

const parseKind = wl.parseKind;
const kindName = wl.kindName;
const entryKey = wl.entryKey;

/// Parse a plain whitelist file (`<kind> <FullName>`), ignoring comments.
fn parseWhitelist(a: std.mem.Allocator, data: []const u8) ![]Entry {
    var out: std.ArrayListUnmanaged(Entry) = .empty;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const kind_s = words.next() orelse continue;
        const name = words.next() orelse continue;
        const kind = parseKind(kind_s) orelse continue;
        try out.append(a, .{ .kind = kind, .name = try a.dupe(u8, name) });
    }
    return out.toOwnedSlice(a);
}

/// Parse a fact-layer file (tagged) OR a plain whitelist (untagged). Untagged
/// rows get tag `.fact` here; their real tag is recomputed from the derived
/// set when generating. This is what lets the un-thinned whitelist act as the
/// bootstrap order seed.
fn parseOrder(a: std.mem.Allocator, data: []const u8) ![]Row {
    var out: std.ArrayListUnmanaged(Row) = .empty;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const t0 = words.next() orelse continue;
        var kind_s: []const u8 = undefined;
        var name: []const u8 = undefined;
        if (std.mem.eql(u8, t0, "fact") or std.mem.eql(u8, t0, "decision")) {
            kind_s = words.next() orelse continue;
            name = words.next() orelse continue;
        } else {
            kind_s = t0;
            name = words.next() orelse continue;
        }
        const kind = parseKind(kind_s) orelse continue;
        try out.append(a, .{ .kind = kind, .name = try a.dupe(u8, name) });
    }
    return out.toOwnedSlice(a);
}

fn isIdentStart(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or c == '_';
}

fn isIdent(c: u8) bool {
    return isIdentStart(c) or (c >= '0' and c <= '9');
}

/// Strip the emit-side decorations off a `gen.<Symbol>` reference, yielding
/// the whitelist short name it names (mirrors the spike's seed rule).
fn seedBase(sym: []const u8) []const u8 {
    var s = sym;
    if (std.mem.startsWith(u8, s, "IID_")) s = s[4..];
    if (std.mem.startsWith(u8, s, "class_id_")) s = s[9..];
    if (std.mem.endsWith(u8, s, "_Vtbl")) s = s[0 .. s.len - 5];
    if (std.mem.endsWith(u8, s, "_iid")) s = s[0 .. s.len - 4];
    return s;
}

/// A2: collect the short names of every `gen.<Symbol>` referenced under src/.
fn collectSeedBases(a: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir, src_path: []const u8) !std.StringHashMapUnmanaged(void) {
    var bases: std.StringHashMapUnmanaged(void) = .empty;
    var dir = cwd.openDir(io, src_path, .{ .iterate = true }) catch |e| {
        std.debug.print("whitelist-facts: cannot open src dir '{s}' ({s})\n", .{ src_path, @errorName(e) });
        return e;
    };
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const data = entry.dir.readFileAlloc(io, entry.basename, a, .limited(8 << 20)) catch continue;
        var i: usize = 0;
        while (i + 4 <= data.len) : (i += 1) {
            if (data[i] != 'g' or data[i + 1] != 'e' or data[i + 2] != 'n' or data[i + 3] != '.') continue;
            if (i != 0 and isIdent(data[i - 1])) continue; // regex \bgen\.
            const start = i + 4;
            if (start >= data.len or !isIdentStart(data[start])) continue;
            var j = start + 1;
            while (j < data.len and isIdent(data[j])) : (j += 1) {}
            const base = seedBase(data[start..j]);
            if (base.len != 0) try bases.put(a, base, {});
            i = j - 1; // resume after the identifier
        }
    }
    return bases;
}

/// A1: expand one class node into its class / factory / interfaces / property
/// enums (all expressed as whitelist entries) and add them to `derived`.
fn expandClass(
    a: std.mem.Allocator,
    index: *const std.StringHashMapUnmanaged(*const gir.TypeNode),
    full: []const u8,
    derived: *std.StringHashMapUnmanaged(Entry),
) !void {
    const node = index.get(full) orelse return;
    const class_e = Entry{ .kind = .class, .name = full };
    try derived.put(a, try entryKey(a, class_e), class_e);
    if (node.factory.len != 0) {
        const e = Entry{ .kind = .type, .name = node.factory };
        try derived.put(a, try entryKey(a, e), e);
    }
    for (node.interfaces) |iface| {
        const e = Entry{ .kind = .type, .name = iface };
        try derived.put(a, try entryKey(a, e), e);
    }
    for (node.properties) |*p| {
        if (p.typeRef.len == 0) continue;
        const tr = index.get(p.typeRef) orelse continue;
        if (!std.mem.eql(u8, tr.kind, "enum_type")) continue;
        const e = Entry{ .kind = .enum_type, .name = p.typeRef };
        try derived.put(a, try entryKey(a, e), e);
    }
}

/// Derive the A set from the graph roster, its extends chains and src seeds.
/// `order_rows` supplies the short-name index used to resolve A2 seeds back to
/// (kind, full name) — it is the frozen full whitelist, not the thinned one.
pub fn derive(
    a: std.mem.Allocator,
    index: *const std.StringHashMapUnmanaged(*const gir.TypeNode),
    controls_data: []const u8,
    seed_bases: *const std.StringHashMapUnmanaged(void),
    order_rows: []const Row,
) !std.StringHashMapUnmanaged(Entry) {
    var derived: std.StringHashMapUnmanaged(Entry) = .empty;

    // short name -> every (kind, full) whitelist entry carrying it.
    var short_index: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(Entry)) = .empty;
    for (order_rows) |r| {
        const short = shortName(r.name);
        const gop = try short_index.getOrPut(a, short);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(a, .{ .kind = r.kind, .name = r.name });
    }

    // control roster (dedup, metadata/line order).
    var roster: std.ArrayListUnmanaged([]const u8) = .empty;
    var seen_ctrl: std.StringHashMapUnmanaged(void) = .empty;
    var lines = std.mem.splitScalar(u8, controls_data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, "control")) continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        _ = words.next();
        const name = words.next() orelse continue;
        if (seen_ctrl.contains(name)) continue;
        try seen_ctrl.put(a, name, {});
        try roster.append(a, name);
    }

    // A1-core: each roster class itself.
    for (roster.items) |c| try expandClass(a, index, c, &derived);

    // A1-ext: ancestors along extends (global visited set, depth guard).
    var ext_seen: std.StringHashMapUnmanaged(void) = .empty;
    for (roster.items) |c| {
        const node = index.get(c) orelse continue;
        var cur = node.extends;
        var depth: usize = 0;
        while (cur.len != 0 and depth < 24 and !ext_seen.contains(cur)) {
            try ext_seen.put(a, cur, {});
            const ancestor = index.get(cur) orelse break;
            try expandClass(a, index, ancestor.full, &derived);
            cur = ancestor.extends;
            depth += 1;
        }
    }

    // A2: a seed resolves only when its short name maps to one distinct full
    // name (duplicate lines with the same full name are not ambiguous).
    var sit = seed_bases.iterator();
    while (sit.next()) |seed| {
        const matches = short_index.get(seed.key_ptr.*) orelse continue;
        var distinct: std.StringHashMapUnmanaged(void) = .empty;
        for (matches.items) |m| try distinct.put(a, m.name, {});
        if (distinct.count() != 1) continue;
        for (matches.items) |m| {
            try derived.put(a, try entryKey(a, m), m);
        }
    }
    return derived;
}

pub const Counts = struct { facts: usize, decisions: usize };

/// Generate the fact-layer file. Returns fact/decision row counts.
pub fn generate(
    a: std.mem.Allocator,
    w: *std.Io.Writer,
    index: *const std.StringHashMapUnmanaged(*const gir.TypeNode),
    controls_data: []const u8,
    human_data: []const u8,
    prev_data: []const u8,
    seed_bases: *const std.StringHashMapUnmanaged(void),
) !Counts {
    const human = try parseWhitelist(a, human_data);
    var decision_set: std.StringHashMapUnmanaged(void) = .empty;
    for (human) |e| try decision_set.put(a, try entryKey(a, e), {});

    // Frozen order source: previous fact file, else the un-thinned whitelist.
    const order_src = if (prev_data.len != 0) prev_data else human_data;
    const order_rows = try parseOrder(a, order_src);
    const derived = try derive(a, index, controls_data, seed_bases, order_rows);

    try w.writeAll(
        \\# GENERATED fact layer of gen/whitelist.txt — DO NOT EDIT.
        \\# Regenerate with: zig build gen-whitelist-facts
        \\# Row format: <tag> <kind> <FullName>   (tag = fact | decision)
        \\# fact     : derived from WinMD graph + controls.txt roster + src gen.* seeds.
        \\# decision : mirrors gen/whitelist.txt (human decision layer, B/C).
        \\# Row order is frozen across regeneration (idempotent self-seed).
        \\
    );

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var counts = Counts{ .facts = 0, .decisions = 0 };

    for (order_rows) |r| {
        const k = try entryKey(a, .{ .kind = r.kind, .name = r.name });
        const tag: Tag = if (derived.contains(k)) .fact else if (decision_set.contains(k)) .decision else continue;
        try w.print("{s} {s} {s}\n", .{ if (tag == .fact) "fact" else "decision", kindName(r.kind), r.name });
        try seen.put(a, k, {});
        if (tag == .fact) counts.facts += 1 else counts.decisions += 1;
    }

    // The row universe is the reviewed whitelist frozen in the fact file (the
    // prev seed / bootstrap file). The derivation re-classifies those rows but
    // never expands the universe: a derived ancestor/interface that was
    // deliberately left out of the projection must stay out (adding it would
    // emit a new binding). Adding new controls is a reviewed re-bootstrap of
    // the fact file, the same frozen-slot discipline as controls.facts.txt.

    // Newly added human decisions not present in the frozen order: append in
    // whitelist.txt order so a human edit takes effect without hand-editing
    // the fact file.
    for (human) |e| {
        const k = try entryKey(a, e);
        if (seen.contains(k)) continue;
        try w.print("decision {s} {s}\n", .{ kindName(e.kind), e.name });
        counts.decisions += 1;
    }
    return counts;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(a);
    if (argv.len < 7 or argv.len > 8) {
        std.debug.print(
            "usage: zigwinrt-gen-whitelist-facts <graph.json> <controls.txt> <src-dir> <whitelist.txt> <out.txt> <version> [prev-facts.txt]\n",
            .{},
        );
        return error.BadArguments;
    }
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    const graph = try gir.load(a, io, cwd, argv[1]);
    try gir.requireVersion(graph, argv[6]);
    const index = try gir.byFull(a, graph);

    const controls_data = try cwd.readFileAlloc(io, argv[2], a, .limited(1 << 20));
    const human_data = try cwd.readFileAlloc(io, argv[4], a, .limited(1 << 20));
    const prev_data = if (argv.len == 8)
        cwd.readFileAlloc(io, argv[7], a, .limited(1 << 20)) catch ""
    else
        "";

    var seed_bases = try collectSeedBases(a, io, cwd, argv[3]);

    var file = try cwd.createFile(io, argv[5], .{ .truncate = true });
    defer file.close(io);
    var buf: [16384]u8 = undefined;
    var fw = file.writer(io, &buf);
    const counts = try generate(a, &fw.interface, &index, controls_data, human_data, prev_data, &seed_bases);
    try fw.interface.flush();
    std.debug.print(
        "gen-whitelist-facts: wrote {s} ({d} fact rows, {d} decision rows)\n",
        .{ argv[5], counts.facts, counts.decisions },
    );
}

// ---------------------------------------------------------------- unit tests

test "whitelist facts derive A entries from roster, extends and property enums" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const g = try std.json.parseFromSliceLeaky(gir.Graph, a,
        \\{"version":"2.6.5.0","types":[
        \\{"full":"Demo.IChild","kind":"interface","extends":"","interfaces":[],"properties":[]},
        \\{"full":"Demo.Mode","kind":"enum_type","extends":"System.Enum","properties":[],"enumMembers":[{"name":"On","value":1}]},
        \\{"full":"Demo.Base","kind":"class","extends":"","factory":"Demo.IBaseFactory","interfaces":["Demo.IBase"],"properties":[]},
        \\{"full":"Demo.IBase","kind":"interface","extends":"","properties":[]},
        \\{"full":"Demo.IBaseFactory","kind":"interface","extends":"","properties":[]},
        \\{"full":"Demo.Child","kind":"class","extends":"Demo.Base","factory":"Demo.IChildFactory","interfaces":["Demo.IChild"],"properties":[{"name":"Mode","typeRef":"Demo.Mode"}]}
        \\]}
    , .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed });
    const index = try gir.byFull(a, g);

    const controls =
        \\control Demo.Child Child Child
        \\
    ;
    const order =
        \\type Demo.IChild
        \\class Demo.Child
        \\enum Demo.Mode
        \\type Demo.IApplicationStatics
        \\
    ;
    var seeds: std.StringHashMapUnmanaged(void) = .empty;
    try seeds.put(a, "IApplicationStatics", {}); // A2 resolves via order rows' short name
    try seeds.put(a, "IChild", {}); // already derived by A1; must not duplicate

    const derived = try derive(a, &index, controls, &seeds, try parseOrder(a, order));
    try std.testing.expect(derived.contains(try entryKey(a, .{ .kind = .class, .name = "Demo.Child" })));
    try std.testing.expect(derived.contains(try entryKey(a, .{ .kind = .class, .name = "Demo.Base" }))); // extends
    try std.testing.expect(derived.contains(try entryKey(a, .{ .kind = .type, .name = "Demo.IChildFactory" })));
    try std.testing.expect(derived.contains(try entryKey(a, .{ .kind = .type, .name = "Demo.IBaseFactory" })));
    try std.testing.expect(derived.contains(try entryKey(a, .{ .kind = .enum_type, .name = "Demo.Mode" })));
    try std.testing.expect(derived.contains(try entryKey(a, .{ .kind = .type, .name = "Demo.IApplicationStatics" })));
}

test "generate freezes order and tags human decisions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const g = try std.json.parseFromSliceLeaky(gir.Graph, a,
        \\{"version":"2.6.5.0","types":[
        \\{"full":"Demo.IFoo","kind":"interface","properties":[]},
        \\{"full":"Demo.Bar","kind":"class","properties":[]}
        \\]}
    , .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed });
    const index = try gir.byFull(a, g);
    const controls = "control Demo.Bar Bar Bar\n";
    const human = "type Demo.IFoo\nclass Demo.Bar\n";
    const prev = "type Demo.IFoo\nclass Demo.Bar\n";
    var seeds: std.StringHashMapUnmanaged(void) = .empty;

    var w = std.Io.Writer.Allocating.init(a);
    defer w.deinit();
    const counts = try generate(a, &w.writer, &index, controls, human, prev, &seeds);
    try std.testing.expectEqual(@as(usize, 1), counts.facts);
    try std.testing.expectEqual(@as(usize, 1), counts.decisions);
    const text = w.written();
    // Human decision row comes first (frozen bootstrap order), tagged decision.
    try std.testing.expect(std.mem.indexOf(u8, text, "decision type Demo.IFoo\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "fact class Demo.Bar\n") != null);
    // Re-feeding the generated file must reproduce it byte-for-byte.
    var w2 = std.Io.Writer.Allocating.init(a);
    defer w2.deinit();
    _ = try generate(a, &w2.writer, &index, controls, human, text, &seeds);
    try std.testing.expectEqualStrings(text, w2.written());
}
