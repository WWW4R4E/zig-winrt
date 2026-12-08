//! gen/winmd_graph.zig — WinUI 3 type relationship graph (the "graph IR").
//!
//! Extracts ONE pass over all pinned WinMDs into a queryable, serializable
//! graph: types + extends/interfaces edges + properties (authoritative
//! Property/MethodSemantics tables) + methods + enum members + struct fields.
//! Consumed by graph_main.zig (JSON output + CLI query); future generators can
//! read the JSON instead of each re-parsing WinMD (docs/generator/15-generators.md §3).
//!
//! Zig 0.17: lives in gen/ so @import of model.zig/sig.zig stays in module path.

const std = @import("std");
const winmd = @import("winmd.zig");
const model_mod = @import("model.zig");
const sig = @import("sig.zig");
const Model = model_mod.Model;

pub const Error = model_mod.Error || error{
    DuplicateFullName,
    OutOfMemory,
};

pub const MethodFact = struct {
    name: []const u8,
    /// Raw signature blob as lowercase hex (no 0x prefix).
    sig_hex: []const u8,
};

pub const PropertyFact = struct {
    name: []const u8,
    /// Interface full name this property is declared on ("" for class-only).
    iface: []const u8,
    get: ?[]const u8 = null,
    put: ?[]const u8 = null,
    /// Return element byte of the getter (e.g. 0x02 bool, 0x11 valuetype).
    return_elem: ?u8 = null,
    /// For 0x11 enums: full enum type name (else "").
    type_ref: []const u8 = "",
};

/// One event fact read from the authoritative Event (0x14) table, with its
/// add/remove bound via MethodSemantics (0x18). `iface` is the interface that
/// declares the accessors; `delegate` is the resolved EventType full name.
/// Whether an event is generatable / its payload shape is policy (event_facts),
/// kept separate from this raw fact layer.
pub const EventFact = struct {
    name: []const u8,
    iface: []const u8 = "",
    add: []const u8 = "",
    remove: []const u8 = "",
    delegate: []const u8 = "",
    /// Generic args of `TypedEventHandler<Sender, Args>` (empty for a
    /// non-generic delegate). Resolved from the EventType TypeSpec blob.
    delegate_args: []const []const u8 = &.{},
};

pub const EnumMember = struct { name: []const u8, value: i32 };
pub const FieldFact = struct { name: []const u8, sig_hex: []const u8 };

/// TypeRef rid -> full name table for one WinMD (assembly name is the key).
/// Generator① needs this to resolve coded TypeDefOrRef tokens inside sig blobs
/// (tag 1 = TypeRef); `names[rid-1]` is the full name, "" for an unused rid.
pub const TypeRefTable = struct {
    assembly: []const u8,
    names: []const []const u8 = &.{},
};

pub const TypeNode = struct {
    full: []const u8,
    kind: model_mod.TypeKind,
    assembly: []const u8,
    extends: []const u8 = "",
    iid: []const u8 = "", // canonical GUID string, "" if none
    interfaces: []const []const u8 = &.{},
    activatable: bool = false,
    composable: bool = false,
    factory: []const u8 = "",
    methods: []const MethodFact = &.{},
    properties: []const PropertyFact = &.{},
    events: []const EventFact = &.{},
    enum_members: []const EnumMember = &.{},
    struct_fields: []const FieldFact = &.{},
};

pub const Graph = struct {
    version: []const u8,
    types: []const TypeNode,
    /// Comma-separated WinMD paths this graph was built from; emitted into
    /// generated.zig as `WINMD_INPUTS` so generator① no longer needs them on
    /// its own CLI.
    winmd_inputs: []const []const u8 = &.{},
    /// One TypeRef name table per source WinMD, keyed by assembly name.
    type_refs: []const TypeRefTable = &.{},
};

/// Hex-encode raw bytes (lowercase, no prefix). Allocates.
pub fn hexAlloc(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const out = try a.alloc(u8, bytes.len * 2);
    const digits = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 0xf];
    }
    return out;
}

/// Resolve a full type name across all models by exact full-name lookup.
/// Rejects ambiguous duplicates (fail loud, never silently take the first).
pub fn resolveAcrossModels(models: []const Model, full: []const u8) !?struct { mi: usize, ti: usize } {
    var hit: ?struct { mi: usize, ti: usize } = null;
    for (models, 0..) |*m, mi| {
        if (m.find(full)) |ti| {
            if (hit != null) return error.DuplicateFullName;
            hit = .{ .mi = mi, .ti = ti };
        }
    }
    return hit;
}

/// Build the full graph from all models. `version` is the pinned WinAppSDK
/// version string emitted into the JSON header.
pub fn buildGraph(
    a: std.mem.Allocator,
    models: []const Model,
    version: []const u8,
    winmd_inputs: []const []const u8,
) Error!Graph {
    var types: std.ArrayListUnmanaged(TypeNode) = .empty;

    // Per-WinMD TypeRef name tables (generator① resolves sig coded tokens).
    var type_refs = try a.alloc(TypeRefTable, models.len);
    for (models, 0..) |*m, mi| {
        var max_rid: u32 = 0;
        var it = m.typeref_names.keyIterator();
        while (it.next()) |rid| {
            if (rid.* > max_rid) max_rid = rid.*;
        }
        const names = try a.alloc([]const u8, max_rid);
        @memset(names, "");
        var nit = m.typeref_names.iterator();
        while (nit.next()) |entry| {
            const rid = entry.key_ptr.*;
            if (rid >= 1 and rid <= max_rid) names[rid - 1] = entry.value_ptr.*;
        }
        type_refs[mi] = .{ .assembly = m.assembly_name, .names = names };
    }

    for (models) |*m| {
        for (m.types, 0..) |t, ti| {
            const kind = m.kindOf(ti);

            // extends: resolve to a full name if possible.
            var extends: []const u8 = "";
            if (t.extends != 0) {
                if (m.resolveTypeName(t.extends)) |nm| extends = nm;
            }

            // iid: canonical GUID string for interfaces.
            var iid_buf: [64]u8 = undefined;
            var iid: []const u8 = "";
            if (m.iid.get(ti)) |g| iid = try a.dupe(u8, Model.formatIid(g, &iid_buf));

            // interfaces: InterfaceImpl -> full names. Build ONE map of
            // accessor name -> {declaring interface, sig} so per-property work
            // is O(1). WinRT property sigs live on the interface (R-03).
            var ifaces: std.ArrayListUnmanaged([]const u8) = .empty;
            const AccessorInfo = struct { iface: []const u8, sig: []const u8 };
            var accessor_info: std.StringHashMapUnmanaged(AccessorInfo) = .empty;
            // Event accessors are keyed separately: add_/remove_/raise_ have
            // distinct prefixes from get_/put_ and map to an EventFact.iface,
            // not a property signature (no collisions either way).
            var event_accessor_info: std.StringHashMapUnmanaged([]const u8) = .empty;
            const impls = try m.interfaces(ti);
            for (impls) |im| {
                const nm = m.resolveTypeName(im.value) orelse continue;
                try ifaces.append(a, nm);
                if (m.find(nm)) |iii| {
                    const imeths = m.methods(iii) catch continue;
                    for (imeths) |mt| {
                        if (std.mem.startsWith(u8, mt.name, "get_") or std.mem.startsWith(u8, mt.name, "put_")) {
                            try accessor_info.put(a, mt.name, .{ .iface = nm, .sig = mt.sig });
                        } else if (std.mem.startsWith(u8, mt.name, "add_") or
                            std.mem.startsWith(u8, mt.name, "remove_"))
                        {
                            try event_accessor_info.put(a, mt.name, nm);
                        }
                    }
                }
            }

            // factory + activation flags.
            const factory = (try m.factoryOf(ti)) orelse "";
            const attrs = m.attrs.get(ti);

            // methods: name + raw sig hex.
            var methods: std.ArrayListUnmanaged(MethodFact) = .empty;
            const meths = try m.methods(ti);
            for (meths) |mt| {
                try methods.append(a, .{
                    .name = mt.name,
                    .sig_hex = try hexAlloc(a, mt.sig),
                });
            }

            // enum members / struct fields.
            var enums: std.ArrayListUnmanaged(EnumMember) = .empty;
            var fields: std.ArrayListUnmanaged(FieldFact) = .empty;
            if (kind == .enum_type) {
                const evs = try m.enumValues(a, ti);
                for (evs) |ev| try enums.append(a, .{ .name = ev.name, .value = ev.value });
            } else if (kind == .struct_type) {
                const flds = try m.fields(ti);
                for (flds) |f| try fields.append(a, .{ .name = f.name, .sig_hex = try hexAlloc(a, f.sig) });
            }

            // properties: authoritative Property table. A class's PropertyMap
            // is the full union (own + inherited); emit each once and attribute
            // `iface` by finding the interface that declares the accessor.
            var props: std.ArrayListUnmanaged(PropertyFact) = .empty;
            const pfacts = try m.propertiesOf(ti, a);
            for (pfacts) |pf| {
                // Skip DependencyProperty identifier getters (get_XProperty).
                if (pf.get) |g| if (std.mem.endsWith(u8, g, "Property")) continue;

                // Attribute to the interface declaring the getter (or setter),
                // and use its sig (R-03: real signature lives on the interface).
                var iface_name: []const u8 = if (kind == .interface) t.full else "";
                var gsig: []const u8 = "";
                if (pf.get) |g| {
                    if (accessor_info.get(g)) |info| {
                        iface_name = info.iface;
                        gsig = info.sig;
                    }
                }
                if (iface_name.len == 0) {
                    if (pf.put) |p| {
                        if (accessor_info.get(p)) |info| iface_name = info.iface;
                    }
                }
                // Interfaces: sig is on the interface itself (not in accessor_info).
                if (kind == .interface and gsig.len == 0) {
                    if (pf.get) |g| gsig = findMethodSig(m, ti, g) orelse "";
                }

                var return_elem: ?u8 = null;
                var type_ref: []const u8 = "";
                decodeReturn(m, gsig, &return_elem, &type_ref);
                try props.append(a, .{
                    .name = pf.name,
                    .iface = iface_name,
                    .get = pf.get,
                    .put = pf.put,
                    .return_elem = return_elem,
                    .type_ref = type_ref,
                });
            }

            // events: authoritative Event (0x14) table, attributed to the
            // interface declaring add_/remove_ and resolved to the EventType
            // delegate's full name (avoids parsing genericinst add_ sigs).
            var events: std.ArrayListUnmanaged(EventFact) = .empty;
            const efacts = try m.eventsOf(ti, a);
            for (efacts) |ef| {
                var iface_name: []const u8 = if (kind == .interface) t.full else "";
                if (ef.add) |add| {
                    if (event_accessor_info.get(add)) |nm| iface_name = nm;
                }
                if (iface_name.len == 0) {
                    if (ef.remove) |rm| {
                        if (event_accessor_info.get(rm)) |nm| iface_name = nm;
                    }
                }
                // Interfaces: accessors live on the interface itself, so the
                // name-based map (built from other types' InterfaceImpl rows)
                // may not contain them — self-attribute in that case.
                if (kind == .interface and iface_name.len == 0) iface_name = t.full;

                const dt: model_mod.DelegateType = if (ef.delegate_value != 0)
                    m.resolveDelegate(ef.delegate_value)
                else
                    .{};
                try events.append(a, .{
                    .name = ef.name,
                    .iface = iface_name,
                    .add = ef.add orelse "",
                    .remove = ef.remove orelse "",
                    .delegate = dt.name,
                    .delegate_args = dt.args,
                });
            }

            try types.append(a, .{
                .full = t.full,
                .kind = kind,
                .assembly = m.assembly_name,
                .extends = extends,
                .iid = iid,
                .interfaces = try ifaces.toOwnedSlice(a),
                .activatable = if (attrs) |x| x.activatable else false,
                .composable = if (attrs) |x| x.composable else false,
                .factory = if (factory.len != 0) try a.dupe(u8, factory) else "",
                .methods = try methods.toOwnedSlice(a),
                .properties = try props.toOwnedSlice(a),
                .events = try events.toOwnedSlice(a),
                .enum_members = try enums.toOwnedSlice(a),
                .struct_fields = try fields.toOwnedSlice(a),
            });
        }
    }
    return .{
        .version = version,
        .types = try types.toOwnedSlice(a),
        .winmd_inputs = winmd_inputs,
        .type_refs = type_refs,
    };
}

/// Decode return element + enum type_ref from a getter sig.
fn decodeReturn(m: *const Model, gsig: []const u8, return_elem: *?u8, type_ref: *[]const u8) void {
    if (gsig.len == 0) return;
    return_elem.* = sig.returnElementByte(gsig);
    if (sig.valuetypeToken(gsig)) |tok| {
        if (sig.resolveCodedToken(m, tok)) |nm| type_ref.* = nm;
    }
}

fn findMethodSig(m: *const Model, ti: usize, name: []const u8) ?[]const u8 {
    const meths = m.methods(ti) catch return null;
    for (meths) |mt| if (std.mem.eql(u8, mt.name, name)) return mt.sig;
    return null;
}
