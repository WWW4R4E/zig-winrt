//! gen/graph_ir.zig — typed JSON view of docs/winmd-graph.json (docs/28).
//!
//! Shared reader for generators ①②④ so they consume the graph IR instead of
//! re-parsing pinned WinMDs. ① (emit.zig) needs the raw method/field signature
//! bytes and TypeRef name tables carried here to lay out COM vtables and extern
//! structs; sig bytes are hex-encoded in JSON and decoded via `decodeHex`.
//! ③ (gen-api) is pure-text and has no graph input.
//!
//! The DTO mirrors the literal JSON keys written by gen/graph_main.zig; field
//! names must stay byte-for-byte (std.json does no camelCase mapping).

const std = @import("std");

pub const Error = error{
    GraphVersionMismatch,
    GraphTypeNotFound,
    BadHex,
} || std.mem.Allocator.Error || std.json.ParseError(std.json.Scanner);

pub const PropertyFact = struct {
    name: []const u8 = "",
    iface: []const u8 = "",
    get: []const u8 = "",
    put: []const u8 = "",
    returnElem: ?u8 = null,
    typeRef: []const u8 = "",
};

/// One event fact from the graph. `delegate` is the EventType full name;
/// whether an event is generatable / its payload shape is policy (event_facts),
/// kept separate from this fact layer.
pub const EventFact = struct {
    name: []const u8 = "",
    iface: []const u8 = "",
    add: []const u8 = "",
    remove: []const u8 = "",
    delegate: []const u8 = "",
    delegateArgs: []const []const u8 = &.{},
};

pub const EnumMember = struct {
    name: []const u8 = "",
    value: i32 = 0,
};

/// Raw signature fact (hex-encoded in JSON, decode with `decodeHex`).
pub const MethodFact = struct {
    name: []const u8 = "",
    sig: []const u8 = "",
};

pub const FieldFact = struct {
    name: []const u8 = "",
    sig: []const u8 = "",
};

/// TypeRef rid -> full name table of one source WinMD, keyed by assembly.
pub const TypeRefTable = struct {
    assembly: []const u8 = "",
    names: []const []const u8 = &.{},
};

pub const TypeNode = struct {
    full: []const u8 = "",
    kind: []const u8 = "",
    assembly: []const u8 = "",
    extends: []const u8 = "",
    iid: []const u8 = "",
    activatable: bool = false,
    composable: bool = false,
    factory: []const u8 = "",
    interfaces: []const []const u8 = &.{},
    methods_names: []const []const u8 = &.{},
    /// Full method facts with raw sig hex (generator①); `methods_names` stays
    /// for generators②④. Both are in metadata order.
    methods: []const MethodFact = &.{},
    /// Raw FieldSig hex for struct types (generator①).
    structFields: []const FieldFact = &.{},
    properties: []const PropertyFact = &.{},
    events: []const EventFact = &.{},
    /// "enumMembers" is omitted by the writer for non-enum nodes.
    enumMembers: ?[]const EnumMember = null,
};

pub const Graph = struct {
    GENERATED: []const u8 = "",
    version: []const u8 = "",
    winmd_inputs: []const []const u8 = &.{},
    type_refs: []const TypeRefTable = &.{},
    types: []const TypeNode = &.{},
};

/// Load the graph JSON into `a` (caller-owned arena). `data` buffer is leaked
/// into `a` intentionally so parsed slices stay valid for the generator's life.
pub fn load(a: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir, path: []const u8) !Graph {
    const data = cwd.readFileAlloc(io, path, a, .limited(64 * 1024 * 1024)) catch |e| {
        std.debug.print("graph_ir: cannot read '{s}' ({s}) — run `zig build graph` first\n", .{ path, @errorName(e) });
        return e;
    };
    const g = std.json.parseFromSliceLeaky(Graph, a, data, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_if_needed,
    }) catch |e| {
        std.debug.print("graph_ir: invalid graph JSON '{s}' ({s})\n", .{ path, @errorName(e) });
        return e;
    };
    return g;
}

pub fn requireVersion(g: Graph, expected: []const u8) !void {
    if (!std.mem.eql(u8, g.version, expected)) {
        std.debug.print(
            "graph_ir: graph version '{s}' != pinned WinAppSDK '{s}' — run `zig build graph` with the pinned WinMD\n",
            .{ g.version, expected },
        );
        return error.GraphVersionMismatch;
    }
}

/// First-match-wins full-name index. Preserves array order (4 `.<Module>` nodes
/// share the same `full`, consumers must see the first one like Model.find did).
pub fn byFull(a: std.mem.Allocator, g: Graph) !std.StringHashMapUnmanaged(*const TypeNode) {
    var map: std.StringHashMapUnmanaged(*const TypeNode) = .empty;
    for (g.types) |*t| {
        if (map.contains(t.full)) continue;
        try map.put(a, t.full, t);
    }
    return map;
}

/// Find a property by (interface full name, property name) on a type node.
pub fn propertyOn(t: *const TypeNode, iface: []const u8, name: []const u8) ?*const PropertyFact {
    for (t.properties) |*p| {
        if (std.mem.eql(u8, p.name, name) and (iface.len == 0 or std.mem.eql(u8, p.iface, iface))) return p;
    }
    return null;
}

/// Find an event by (interface full name, event name) on a type node.
/// `iface.len == 0` is a wildcard (mirrors `propertyOn`).
pub fn eventOn(t: *const TypeNode, iface: []const u8, name: []const u8) ?*const EventFact {
    for (t.events) |*e| {
        if (std.mem.eql(u8, e.name, name) and (iface.len == 0 or std.mem.eql(u8, e.iface, iface))) return e;
    }
    return null;
}

/// Does `methods_names` contain `name`?
pub fn hasMethod(t: *const TypeNode, name: []const u8) bool {
    for (t.methods_names) |m| if (std.mem.eql(u8, m, name)) return true;
    return false;
}

/// Decode a lowercase-hex string (as written by graph_main.zig) into raw bytes.
/// Fails on odd length or non-hex digits; allocates into `a`.
pub fn decodeHex(a: std.mem.Allocator, hex: []const u8) ![]const u8 {
    if (hex.len % 2 != 0) return error.BadHex;
    const out = try a.alloc(u8, hex.len / 2);
    for (out, 0..) |*b, i| {
        const hi = std.fmt.charToDigit(hex[i * 2], 16) catch return error.BadHex;
        const lo = std.fmt.charToDigit(hex[i * 2 + 1], 16) catch return error.BadHex;
        b.* = (hi << 4) | lo;
    }
    return out;
}

/// Find a full method fact by name (metadata order preserved in the array).
pub fn methodOn(t: *const TypeNode, name: []const u8) ?*const MethodFact {
    for (t.methods) |*m| if (std.mem.eql(u8, m.name, name)) return m;
    return null;
}

/// Look up the TypeRef name table for an assembly.
pub fn typeRefsFor(g: Graph, assembly: []const u8) ?*const TypeRefTable {
    for (g.type_refs) |*tr| if (std.mem.eql(u8, tr.assembly, assembly)) return tr;
    return null;
}

// ---------------------------------------------------------------- inheritance walk
//
// A class node's `properties[]` is the union of its own PropertyMap across every
// versioned interface it implements (INavigationView + INavigationView2, …).
// Inherited properties live on each ancestor in the `extends` chain and are NOT
// flattened into the child, so `collectProperties` walks that chain.

/// Where a collected property came from.
pub const PropertyOrigin = enum { own, inherited };

/// A property fact plus the inheritance context needed by downstream emitters.
pub const CollectedProperty = struct {
    prop: *const PropertyFact,
    /// Full name of the type node that contributed this property.
    owner: []const u8,
    origin: PropertyOrigin,
    /// 0 for the requested class, 1 for its direct parent, …
    depth: usize,
};

pub const CollectOptions = struct {
    /// false = only the requested class's own properties (phase 3 "selected" mode).
    include_inherited: bool = true,
    /// Guard against malformed/cyclic extends chains.
    max_depth: usize = 32,
};

/// Shared extends-chain walk for `collectProperties` / `collectEvents`.
///
/// Both collectors take a node's already-flattened fact list (properties[] or
/// events[]), dedupe by (iface, name) derived-first, and walk the resolved
/// `extends` chain in metadata order. Keeping the walk here means fixes to
/// depth bounds or dedupe semantics land in both collectors at once.
fn collectAlongExtends(
    a: std.mem.Allocator,
    index: *const std.StringHashMapUnmanaged(*const TypeNode),
    node: *const TypeNode,
    opts: CollectOptions,
    comptime items_field: []const u8,
    comptime Out: type,
    comptime out_field: []const u8,
) ![]Out {
    var out: std.ArrayListUnmanaged(Out) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    var cur: ?*const TypeNode = node;
    var depth: usize = 0;
    while (cur) |n| : (depth += 1) {
        for (@field(n, items_field)) |*item| {
            // Dedupe key = iface + "\x00" + name. Allocated in the caller arena.
            const key = if (item.iface.len != 0)
                try std.fmt.allocPrint(a, "{s}\x00{s}", .{ item.iface, item.name })
            else
                try std.fmt.allocPrint(a, "\x00{s}", .{item.name});
            if (seen.contains(key)) continue;
            try seen.put(a, key, {});
            var result: Out = undefined;
            @field(result, out_field) = item;
            result.owner = n.full;
            result.origin = if (depth == 0) .own else .inherited;
            result.depth = depth;
            try out.append(a, result);
        }

        if (!opts.include_inherited) break;
        if (depth + 1 > opts.max_depth) break;
        // `extends` is an already-resolved full name; byFull spans all WinMDs.
        cur = if (n.extends.len != 0) index.get(n.extends) else null;
    }
    return out.toOwnedSlice(a);
}

/// Collect a class's properties along its `extends` chain. Each node's
/// `properties[]` already covers all of that node's versioned interfaces, so
/// only the class chain needs walking (WinRT versioned interfaces have no
/// inheritance edges of their own — see docs/15 §3.1).
///
/// De-duplication is by (iface, name), derived-first wins: a property declared
/// on a child overrides the same-named property on an ancestor. Properties whose
/// `iface` is unresolved ("") dedupe by name alone. Result order is derived →
/// base, metadata order within each node — stable for code generation.
pub fn collectProperties(
    a: std.mem.Allocator,
    index: *const std.StringHashMapUnmanaged(*const TypeNode),
    node: *const TypeNode,
    opts: CollectOptions,
) ![]CollectedProperty {
    return collectAlongExtends(a, index, node, opts, "properties", CollectedProperty, "prop");
}

/// Where a collected event came from. Structurally identical to PropertyOrigin;
/// kept as a separate type so event consumers need not import property types.
pub const EventOrigin = enum { own, inherited };

/// An event fact plus the inheritance context needed by downstream emitters.
pub const CollectedEvent = struct {
    event: *const EventFact,
    /// Full name of the type node that contributed this event.
    owner: []const u8,
    origin: EventOrigin,
    /// 0 for the requested class, 1 for its direct parent, …
    depth: usize,
};

/// Collect a class's events along its `extends` chain. Mirrors `collectProperties`:
/// each node's `events[]` already covers all of that node's versioned interfaces,
/// so only the class chain needs walking (WinRT versioned interfaces have no
/// inheritance edges — see docs/15 §3.1). De-dup is by (iface, name), derived-first
/// wins; events with unresolved iface ("") dedupe by name alone. Result order is
/// derived → base, metadata order within each node — stable for code generation.
pub fn collectEvents(
    a: std.mem.Allocator,
    index: *const std.StringHashMapUnmanaged(*const TypeNode),
    node: *const TypeNode,
    opts: CollectOptions,
) ![]CollectedEvent {
    return collectAlongExtends(a, index, node, opts, "events", CollectedEvent, "event");
}

test "graph_ir parses a minimal JSON and enforces version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture =
        \\{"GENERATED":"x","version":"2.6.5.0",
        \\"winmd_inputs":["Demo.winmd"],
        \\"type_refs":[{"assembly":"Demo","names":["System.Object","Demo.Bar"]}],
        \\"types":[
        \\{"full":"Demo.IFoo","kind":"interface","assembly":"Demo","extends":"","iid":"","activatable":false,"composable":false,"factory":"","interfaces":[],"methods_names":["get_Bar","add_Changed","remove_Changed"],"methods":[{"name":"get_Bar","sig":"20000102"}],"properties":[{"name":"Bar","iface":"Demo.IFoo","get":"get_Bar","put":"","returnElem":17,"typeRef":"Demo.Bar"}],"events":[{"name":"Changed","iface":"Demo.IFoo","add":"add_Changed","remove":"remove_Changed","delegate":"Demo.ChangedEventHandler","delegateArgs":[]}]},
        \\{"full":"Demo.S","kind":"struct_type","assembly":"Demo","extends":"System.ValueType","iid":"","activatable":false,"composable":false,"factory":"","interfaces":[],"methods_names":[],"methods":[],"structFields":[{"name":"x","sig":"0608"}],"properties":[]},
        \\{"full":"Demo.Bar","kind":"enum_type","assembly":"Demo","extends":"","iid":"","activatable":false,"composable":false,"factory":"","interfaces":[],"methods_names":[],"methods":[],"properties":[],"enumMembers":[{"name":"A","value":0}]}
        \\]}
        \\
    ;
    const g = try std.json.parseFromSliceLeaky(Graph, a, fixture, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed });
    try std.testing.expectEqualStrings("2.6.5.0", g.version);
    try std.testing.expectEqualStrings("Demo.winmd", g.winmd_inputs[0]);
    const tr = typeRefsFor(g, "Demo").?;
    try std.testing.expectEqualStrings("Demo.Bar", tr.names[1]);
    try requireVersion(g, "2.6.5.0");
    const map = try byFull(a, g);
    const foo = map.get("Demo.IFoo").?;
    const p = propertyOn(foo, "Demo.IFoo", "Bar").?;
    try std.testing.expectEqual(@as(u8, 17), p.returnElem.?);
    try std.testing.expectEqualStrings("Demo.Bar", p.typeRef);
    try std.testing.expect(hasMethod(foo, "get_Bar"));
    try std.testing.expect(!hasMethod(foo, "get_Nope"));
    const ev = eventOn(foo, "Demo.IFoo", "Changed").?;
    try std.testing.expectEqualStrings("add_Changed", ev.add);
    try std.testing.expectEqualStrings("Demo.ChangedEventHandler", ev.delegate);
    try std.testing.expectEqual(@as(usize, 0), ev.delegateArgs.len);
    try std.testing.expect(eventOn(foo, "Demo.IFoo", "Nope") == null);
    try std.testing.expectEqual(@as(i32, 0), map.get("Demo.Bar").?.enumMembers.?[0].value);
    // New generator① facts: raw sig hex + struct fields + TypeRef table.
    const sig = try decodeHex(a, methodOn(foo, "get_Bar").?.sig);
    try std.testing.expectEqualSlices(u8, &.{ 0x20, 0x00, 0x01, 0x02 }, sig);
    const sf = map.get("Demo.S").?.structFields;
    try std.testing.expectEqualStrings("x", sf[0].name);
    const raw = try decodeHex(a, sf[0].sig);
    try std.testing.expectEqualSlices(u8, &.{ 0x06, 0x08 }, raw);
    try std.testing.expectError(error.BadHex, decodeHex(a, "abc"));
    try std.testing.expectError(error.BadHex, decodeHex(a, "zz"));
}

test "graph_ir collectProperties walks extends chain, dedupes derived-first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture =
        \\{"GENERATED":"x","version":"2.6.5.0","winmd_inputs":["Demo.winmd"],"type_refs":[],"types":[
        \\{"full":"Demo.IChild","kind":"interface","assembly":"Demo","extends":"","iid":"","activatable":false,"composable":false,"factory":"","interfaces":[],"methods_names":[],"methods":[],"properties":[]},
        \\{"full":"Demo.IBase","kind":"interface","assembly":"Demo","extends":"","iid":"","activatable":false,"composable":false,"factory":"","interfaces":[],"methods_names":[],"methods":[],"properties":[]},
        \\{"full":"Demo.Base","kind":"class","assembly":"Demo","extends":"","iid":"","activatable":false,"composable":false,"factory":"","interfaces":["Demo.IBase"],"methods_names":[],"methods":[],"properties":[
        \\  {"name":"Shared","iface":"Demo.IBase","get":"g","put":"p","returnElem":2,"typeRef":""},
        \\  {"name":"BaseOnly","iface":"Demo.IBase","get":"g","put":"p","returnElem":14,"typeRef":""}]},
        \\{"full":"Demo.Child","kind":"class","assembly":"Demo","extends":"Demo.Base","iid":"","activatable":false,"composable":false,"factory":"","interfaces":["Demo.IChild"],"methods_names":[],"methods":[],"properties":[
        \\  {"name":"Shared","iface":"Demo.IChild","get":"g","put":"p","returnElem":2,"typeRef":""},
        \\  {"name":"ChildOnly","iface":"Demo.IChild","get":"g","put":"p","returnElem":14,"typeRef":""}]}
        \\]}
        \\
    ;
    const g = try std.json.parseFromSliceLeaky(Graph, a, fixture, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed });
    const index = try byFull(a, g);
    const child = index.get("Demo.Child").?;

    // own-only: just the child's two properties, depth 0.
    const own = try collectProperties(a, &index, child, .{ .include_inherited = false });
    try std.testing.expectEqual(@as(usize, 2), own.len);
    try std.testing.expectEqualStrings("Shared", own[0].prop.name);
    try std.testing.expectEqual(PropertyOrigin.own, own[0].origin);
    try std.testing.expectEqual(@as(usize, 0), own[0].depth);

    // full: Shared(IChild) + ChildOnly + Shared(IBase, same name different iface)
    // + BaseOnly. The two "Shared" entries have distinct ifaces so both survive;
    // a same-(iface,name) duplicate would be dropped derived-first.
    const full = try collectProperties(a, &index, child, .{});
    try std.testing.expectEqual(@as(usize, 4), full.len);
    try std.testing.expectEqualStrings("Demo.Child", full[0].owner);
    try std.testing.expectEqualStrings("Demo.Base", full[2].owner);
    try std.testing.expectEqual(PropertyOrigin.inherited, full[2].origin);
    try std.testing.expectEqual(@as(usize, 1), full[2].depth);

    // Same (iface,name) on both levels: child wins, only one entry.
    const g2 = try std.json.parseFromSliceLeaky(Graph, a,
        \\{"version":"2.6.5.0","types":[
        \\{"full":"Demo.I","kind":"interface","extends":"","properties":[]},
        \\{"full":"Demo.B","kind":"class","extends":"","interfaces":["Demo.I"],"properties":[{"name":"Dup","iface":"Demo.I","returnElem":2}]},
        \\{"full":"Demo.C","kind":"class","extends":"Demo.B","interfaces":["Demo.I"],"properties":[{"name":"Dup","iface":"Demo.I","returnElem":14}]}
        \\]}
    , .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed });
    const index2 = try byFull(a, g2);
    const deduped = try collectProperties(a, &index2, index2.get("Demo.C").?, .{});
    try std.testing.expectEqual(@as(usize, 1), deduped.len);
    try std.testing.expectEqual(@as(u8, 14), deduped[0].prop.returnElem.?); // child's value
    try std.testing.expectEqualStrings("Demo.C", deduped[0].owner);
}

test "graph_ir collectEvents walks extends chain, dedupes derived-first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture =
        \\{"version":"2.6.5.0","types":[
        \\{"full":"Demo.IChild","kind":"interface","extends":"","events":[]},
        \\{"full":"Demo.IBase","kind":"interface","extends":"","events":[]},
        \\{"full":"Demo.Base","kind":"class","extends":"","interfaces":["Demo.IBase"],"events":[
        \\  {"name":"Shared","iface":"Demo.IBase","add":"add_Shared","remove":"remove_Shared","delegate":"Demo.EH"},
        \\  {"name":"BaseOnly","iface":"Demo.IBase","add":"add_BaseOnly","remove":"remove_BaseOnly","delegate":"Demo.EH"}]},
        \\{"full":"Demo.Child","kind":"class","extends":"Demo.Base","interfaces":["Demo.IChild"],"events":[
        \\  {"name":"Shared","iface":"Demo.IChild","add":"add_Shared2","remove":"remove_Shared2","delegate":"Demo.EH"},
        \\  {"name":"ChildOnly","iface":"Demo.IChild","add":"add_ChildOnly","remove":"remove_ChildOnly","delegate":"Demo.EH"}]}
        \\]}
        \\
    ;
    const g = try std.json.parseFromSliceLeaky(Graph, a, fixture, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed });
    const index = try byFull(a, g);
    const child = index.get("Demo.Child").?;

    const own = try collectEvents(a, &index, child, .{ .include_inherited = false });
    try std.testing.expectEqual(@as(usize, 2), own.len);
    try std.testing.expectEqualStrings("Shared", own[0].event.name);
    try std.testing.expectEqual(EventOrigin.own, own[0].origin);
    try std.testing.expectEqual(@as(usize, 0), own[0].depth);

    // Shared(IChild) + ChildOnly + Shared(IBase, same name different iface) + BaseOnly.
    const full = try collectEvents(a, &index, child, .{});
    try std.testing.expectEqual(@as(usize, 4), full.len);
    try std.testing.expectEqualStrings("Demo.Child", full[0].owner);
    try std.testing.expectEqualStrings("Demo.Base", full[2].owner);
    try std.testing.expectEqual(EventOrigin.inherited, full[2].origin);
    try std.testing.expectEqual(@as(usize, 1), full[2].depth);

    // Same (iface,name) on both levels: child wins, only one entry.
    const g2 = try std.json.parseFromSliceLeaky(Graph, a,
        \\{"version":"2.6.5.0","types":[
        \\{"full":"Demo.I","kind":"interface","events":[]},
        \\{"full":"Demo.B","kind":"class","extends":"","interfaces":["Demo.I"],"events":[{"name":"Dup","iface":"Demo.I","add":"add_B","remove":"remove_B","delegate":"Demo.EH"}]},
        \\{"full":"Demo.C","kind":"class","extends":"Demo.B","interfaces":["Demo.I"],"events":[{"name":"Dup","iface":"Demo.I","add":"add_C","remove":"remove_C","delegate":"Demo.EH"}]}
        \\]}
    , .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed });
    const index2 = try byFull(a, g2);
    const deduped = try collectEvents(a, &index2, index2.get("Demo.C").?, .{});
    try std.testing.expectEqual(@as(usize, 1), deduped.len);
    try std.testing.expectEqualStrings("add_C", deduped[0].event.add); // child's accessor
    try std.testing.expectEqualStrings("Demo.C", deduped[0].owner);
}
