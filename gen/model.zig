//! WinMD semantic model: type names, IIDs, methods, inheritance.
//!
//! Built on top of `winmd.zig`'s raw table reader. Everything here is derived
//! from metadata only; no hardcoded GUIDs.

const std = @import("std");
const winmd = @import("winmd.zig");
const Reader = winmd.Reader;
const readCompressed = @import("compressed.zig").read;

pub const Error = winmd.Error || error{
    TypeNotFound,
    DuplicateType,
    InvalidGuidBlob,
    InvalidSignature,
};

/// A resolved delegate type for an EventType coded token: the full name of the
/// base delegate (e.g. `Windows.Foundation.TypedEventHandler`) plus optional
/// generic argument type names (sender, args) when the EventType is a
/// TypeSpec `GENERICINST`. Non-generic delegates have zero arguments.
pub const DelegateType = struct {
    name: []const u8 = "",
    args: []const []const u8 = &.{},
};

pub const TypeDef = struct {
    rid: u32,
    namespace: []const u8,
    name: []const u8,
    full: []const u8,
    flags: u32,
    extends: u32, // TypeDefOrRef coded index, 0 = none
    field_list: u32,
    field_end: u32, // exclusive
    method_list: u32,
    method_end: u32, // exclusive
    property_list: u32 = 0,
    property_end: u32 = 0, // exclusive (from PropertyMap 0x15)
    event_list: u32 = 0,
    event_end: u32 = 0, // exclusive (from EventMap 0x12)
};

pub const Field = struct {
    rid: u32,
    name: []const u8,
    /// Raw FieldSig blob (FIELD prefix then the element type).
    sig: []const u8,
};

pub const Method = struct {
    rid: u32,
    name: []const u8,
    /// Raw MethodDef signature blob (for signature decoding in emit.zig).
    sig: []const u8,
};

pub const Interface = struct {
    rid: u32,
    /// Coded TypeDefOrRef value.
    value: u32,
};

/// ECMA-335 type classification used by the graph IR.
pub const TypeKind = enum { class, interface, enum_type, struct_type, delegate };

/// One property fact read from the authoritative Property (0x17) table, with
/// its getter/setter bound via MethodSemantics (0x18). `iface` is filled by the
/// caller (a property belongs to the interface that declares its accessors).
pub const PropertyFact = struct {
    rid: u32,
    name: []const u8,
    type_sig: []const u8,
    get: ?[]const u8 = null,
    put: ?[]const u8 = null,
};

/// Accessor names bound to a Property rid (from MethodSemantics 0x18).
const PropAccessors = struct { get: ?[]const u8 = null, put: ?[]const u8 = null };

/// One event fact read from the authoritative Event (0x14) table, with its
/// add/remove/raise bound via MethodSemantics (0x18). `iface` is filled by the
/// graph builder (an event belongs to the interface that declares its add/remove).
/// `delegate` is the full name of the EventType (the delegate type), resolved
/// from the EventType coded index when building the graph.
pub const EventFact = struct {
    rid: u32,
    name: []const u8,
    /// Coded TypeDefOrRef token of the EventType (delegate); resolved by caller.
    delegate_value: u32 = 0,
    add: ?[]const u8 = null,
    remove: ?[]const u8 = null,
};

/// Accessor names bound to an Event rid (from MethodSemantics 0x18).
const EventAccessors = struct {
    add: ?[]const u8 = null,
    remove: ?[]const u8 = null,
};

pub const AttrSet = struct {
    activatable: bool = false,
    composable: bool = false,
};

pub const Model = struct {
    allocator: std.mem.Allocator,
    reader: *const Reader,
    types: []TypeDef,
    /// full name -> index into `types`
    by_name: std.StringHashMapUnmanaged(usize) = .empty,
    /// type index -> IID (16 raw bytes, GUID wire layout)
    iid: std.AutoHashMapUnmanaged(usize, [16]u8) = .empty,
    /// type index -> CustomAttribute kinds seen (for composable/activatable)
    attrs: std.AutoHashMapUnmanaged(usize, AttrSet) = .empty,
    /// TypeRef rid -> full name
    typeref_names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    /// Assembly.Name of this WinMD (borrowed from reader-owned bytes).
    assembly_name: []const u8 = "",
    /// Property rid -> accessor method names (one pass over MethodSemantics).
    prop_accessors: std.AutoHashMapUnmanaged(u32, PropAccessors) = .empty,
    /// Event rid -> accessor method names (same pass over MethodSemantics).
    event_accessors: std.AutoHashMapUnmanaged(u32, EventAccessors) = .empty,
    /// Type index -> factory interface name (from Activatable/Composable attrs).
    factories: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, r: *const Reader) Error!Model {
        var m = Model{
            .allocator = allocator,
            .reader = r,
            .types = &.{},
        };
        try m.readAssemblyName();

        const n = r.rows[0x02];
        const types = try allocator.alloc(TypeDef, n);
        for (0..n) |i| {
            const rid: u32 = @intCast(i + 1);
            var c = try r.row(0x02, rid);
            const flags = try c.readU32();
            const name = try c.string();
            const ns = try c.string();
            const extends = try c.coded(.TypeDefOrRef);
            const field_list = try c.tableIndex(4);
            const method_list = try c.tableIndex(6);
            const full = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ ns, name });
            types[i] = .{
                .rid = rid,
                .namespace = ns,
                .name = name,
                .full = full,
                .flags = flags,
                .extends = extends,
                .field_list = field_list,
                .field_end = 0,
                .method_list = method_list,
                .method_end = 0,
            };
        }
        // MethodList is a contiguous run; the next non-shared list start is
        // the exclusive end of this type's methods.
        for (0..n) |i| {
            const start = types[i].method_list;
            var end: u32 = r.rows[0x06] + 1;
            for (i + 1..n) |j| {
                if (types[j].method_list > start) {
                    end = types[j].method_list;
                    break;
                }
            }
            types[i].method_end = end;

            // FieldList is a contiguous run too (Field table = 0x04).
            const fstart = types[i].field_list;
            var fend: u32 = r.rows[0x04] + 1;
            for (0..n) |j| {
                if (types[j].field_list > fstart) {
                    fend = types[j].field_list;
                    break;
                }
            }
            types[i].field_end = fend;
        }

        // PropertyMap (0x15) maps TypeDef rid -> first Property rid. Build a
        // per-type property range once (O(rows)) so propertiesOf() need not
        // rescan the table for every type (avoids O(n²) graph building).
        var pmap: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        for (1..r.rows[0x15] + 1) |i| {
            var c = try r.row(0x15, @intCast(i));
            const class_rid = try c.tableIndex(2);
            const plist = try c.tableIndex(0x17);
            try pmap.put(allocator, class_rid, plist);
        }
        // Sorted distinct PropertyList starts: next start after t's is its end.
        var starts: std.ArrayListUnmanaged(u32) = .empty;
        var pit = pmap.iterator();
        while (pit.next()) |e| try starts.append(allocator, e.value_ptr.*);
        std.mem.sort(u32, starts.items, {}, std.sort.asc(u32));
        for (types) |*t| {
            if (pmap.get(t.rid)) |start| {
                t.property_list = start;
                var end: u32 = r.rows[0x17] + 1;
                for (starts.items) |pl| {
                    if (pl > start) {
                        end = pl;
                        break;
                    }
                }
                t.property_end = end;
            }
        }

        // EventMap (0x12) maps TypeDef rid -> first Event rid. Same contiguous
        // range precomputation as PropertyMap above (table 0x14 for Event).
        var emap: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        for (1..r.rows[0x12] + 1) |i| {
            var c = try r.row(0x12, @intCast(i));
            const class_rid = try c.tableIndex(2);
            const elist = try c.tableIndex(0x14);
            try emap.put(allocator, class_rid, elist);
        }
        var estates: std.ArrayListUnmanaged(u32) = .empty;
        var eit = emap.iterator();
        while (eit.next()) |e| try estates.append(allocator, e.value_ptr.*);
        std.mem.sort(u32, estates.items, {}, std.sort.asc(u32));
        for (types) |*t| {
            if (emap.get(t.rid)) |start| {
                t.event_list = start;
                var end: u32 = r.rows[0x14] + 1;
                for (estates.items) |el| {
                    if (el > start) {
                        end = el;
                        break;
                    }
                }
                t.event_end = end;
            }
        }
        m.types = types;
        for (types, 0..) |t, i| try m.by_name.put(allocator, t.full, i);

        try m.collectTypeRefs();
        try m.collectCustomAttributes();
        try m.collectMethodSemantics();
        return m;
    }

    /// One pass over MethodSemantics (0x18): binds Property rid -> get/put and
    /// Event rid -> add/remove/raise method names. This is the single Mechanism-
    /// Semantics table that binds both kinds of members (ECMA-335: events are
    /// "another kind of setter"). Avoids rescanning ~14k rows per type.
    fn collectMethodSemantics(self: *Model) Error!void {
        const r = self.reader;
        for (1..r.rows[0x18] + 1) |i| {
            var c = try r.row(0x18, @intCast(i));
            const semantics = try c.readU16();
            const method_rid = try c.tableIndex(0x06);
            const assoc = try c.coded(.HasSemantics);
            const d = winmd.Reader.decodeTag(.HasSemantics, assoc) orelse continue;
            // HasSemantics tag 0 = Event (0x14), tag 1 = Property (0x17).
            if (d.table != 0x17 and d.table != 0x14) continue;
            // Method name is needed only for a relevant semantic flag.
            const relevant = if (d.table == 0x17)
                (semantics & 0x0003 != 0) // Getter(0x2)/Setter(0x1)
            else
                (semantics & 0x0038 != 0); // Add(0x8)/Remove(0x10)/Raise(0x20)
            if (!relevant) continue;
            var mc = try r.row(0x06, method_rid);
            _ = try mc.readU32(); // RVA
            _ = try mc.readU16(); // ImplFlags
            _ = try mc.readU16(); // Flags
            const mname = try mc.string();
            if (d.table == 0x17) {
                var acc = self.prop_accessors.get(d.rid) orelse PropAccessors{};
                if (semantics & 0x0002 != 0) acc.get = mname; // Getter
                if (semantics & 0x0001 != 0) acc.put = mname; // Setter
                try self.prop_accessors.put(self.allocator, d.rid, acc);
            } else {
                var acc = self.event_accessors.get(d.rid) orelse EventAccessors{};
                if (semantics & 0x0008 != 0) acc.add = mname; // AddOn
                if (semantics & 0x0010 != 0) acc.remove = mname; // RemoveOn
                try self.event_accessors.put(self.allocator, d.rid, acc);
            }
        }
    }

    /// Read Assembly.Name (row rid 1). ECMA-335 II.22.2 requires exactly one
    /// Assembly row per manifest module. Name is a string-heap slice borrowed
    /// from the reader-owned WinMD bytes (no allocation needed).
    fn readAssemblyName(self: *Model) Error!void {
        const r = self.reader;
        if (r.rows[0x20] == 0) return; // netmodule without assembly row
        var c = try r.row(0x20, 1);
        _ = c.readU32() catch return; // HashAlgId
        _ = c.readU16() catch return; // Major
        _ = c.readU16() catch return; // Minor
        _ = c.readU16() catch return; // Build
        _ = c.readU16() catch return; // Revision
        _ = c.readU32() catch return; // Flags
        _ = c.blobIndex() catch return; // PublicKey
        self.assembly_name = c.string() catch "";
    }

    /// TypeRef full names, needed to identify attribute ctor parent types.
    fn collectTypeRefs(self: *Model) Error!void {
        const r = self.reader;
        for (1..r.rows[0x01] + 1) |i| {
            const rid: u32 = @intCast(i);
            var c = try r.row(0x01, rid);
            _ = try c.coded(.ResolutionScope);
            const name = try c.string();
            const ns = try c.string();
            const full = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ ns, name });
            try self.typeref_names.put(self.allocator, rid, full);
        }
    }

    pub fn typeRefName(self: *const Model, rid: u32) ?[]const u8 {
        return self.typeref_names.get(rid);
    }

    /// Scan CustomAttribute rows for GuidAttribute (IID) and the WinRT
    /// Activatable / Composable / Static / ExclusiveTo markers.
    fn collectCustomAttributes(self: *Model) Error!void {
        const r = self.reader;
        for (1..r.rows[0x0C] + 1) |i| {
            const rid: u32 = @intCast(i);
            var c = try r.row(0x0C, rid);
            const parent = try c.coded(.HasCustomAttribute);
            const ctor = try c.coded(.CustomAttributeType);
            const blob_idx = try c.blobIndex();

            // CustomAttributeType tag 3 = MemberRef (tag 2 = MethodDef)
            const ctor_decoded = winmd.Reader.decodeTag(.CustomAttributeType, ctor);
            if (ctor_decoded == null or ctor_decoded.?.table != 0x0A) continue;
            var cr = try r.row(0x0A, ctor_decoded.?.rid);
            const parent_tag = try cr.coded(.MemberRefParent);
            const ctor_name = try cr.string();
            if (!std.mem.eql(u8, ctor_name, ".ctor")) continue;

            const parent_decoded = winmd.Reader.decodeTag(.MemberRefParent, parent_tag);
            var type_name: ?[]const u8 = null;
            if (parent_decoded) |pd| {
                switch (pd.table) {
                    0x01 => {
                        type_name = self.typeref_names.get(pd.rid);
                    },
                    0x02 => {
                        if (pd.rid >= 1 and pd.rid <= self.types.len)
                            type_name = self.types[pd.rid - 1].full;
                    },
                    else => {},
                }
            }

            // Which TypeDef does this attribute apply to?
            const target = winmd.Reader.decodeTag(.HasCustomAttribute, parent);
            if (target == null or target.?.table != 0x02) continue;
            const t_rid = target.?.rid;
            if (t_rid == 0 or t_rid > self.types.len) continue;
            const ti = t_rid - 1;

            const blob = r.blobAt(blob_idx) catch continue;

            if (type_name) |tn| {
                if (std.mem.eql(u8, tn, "Windows.Foundation.Metadata.GuidAttribute")) {
                    // prolog(2) + 16-byte GUID + named-count(2) = 20 bytes
                    if (blob.len < 18) continue;
                    var g: [16]u8 = undefined;
                    @memcpy(&g, blob[2..18]);
                    try self.iid.put(self.allocator, ti, g);
                    continue;
                }
                var set = self.attrs.get(ti) orelse AttrSet{};
                if (std.mem.eql(u8, tn, "Windows.Foundation.Metadata.ActivatableAttribute")) {
                    set.activatable = true;
                    if (firstSerString(blob)) |f| if (f.len != 0)
                        try self.factories.put(self.allocator, ti, f);
                } else if (std.mem.eql(u8, tn, "Windows.Foundation.Metadata.ComposableAttribute")) {
                    set.composable = true;
                    if (firstSerString(blob)) |f| if (f.len != 0)
                        try self.factories.put(self.allocator, ti, f);
                }
                try self.attrs.put(self.allocator, ti, set);
            }
        }
    }

    pub fn find(self: *const Model, full_name: []const u8) ?usize {
        return self.by_name.get(full_name);
    }

    pub fn methods(self: *const Model, ti: usize) Error![]Method {
        const t = self.types[ti];
        const count = t.method_end - t.method_list;
        const out = try self.allocator.alloc(Method, count);
        for (0..count) |k| {
            const rid = t.method_list + @as(u32, @intCast(k));
            var c = try self.reader.row(0x06, rid);
            _ = try c.readU32(); // RVA
            _ = try c.readU16(); // ImplFlags
            _ = try c.readU16(); // Flags
            const name = try c.string();
            const sig_idx = try c.blobIndex();
            const sig = self.reader.blobAt(sig_idx) catch &.{};
            out[k] = .{ .rid = rid, .name = name, .sig = sig };
        }
        return out;
    }

    /// Field (0x04) rows owned by this type, in metadata order.
    pub fn fields(self: *const Model, ti: usize) Error![]Field {
        const t = self.types[ti];
        const count = t.field_end - t.field_list;
        const out = try self.allocator.alloc(Field, count);
        for (0..count) |k| {
            const rid = t.field_list + @as(u32, @intCast(k));
            var c = try self.reader.row(0x04, rid);
            _ = try c.readU16(); // flags
            const name = try c.string();
            const bidx = try c.blobIndex();
            out[k] = .{
                .rid = rid,
                .name = name,
                .sig = try self.reader.blobAt(bidx),
            };
        }
        return out;
    }

    /// InterfaceImpl rows whose Class == this type, in metadata order.
    /// WinRT vtable order is: own methods after the base interface's slots.
    pub fn interfaces(self: *const Model, ti: usize) Error![]Interface {
        const r = self.reader;
        var list: std.ArrayListUnmanaged(Interface) = .empty;
        const wanted = self.types[ti].rid;
        for (1..r.rows[0x09] + 1) |i| {
            const rid: u32 = @intCast(i);
            var c = try r.row(0x09, rid);
            const class_idx = try c.tableIndex(2);
            const iface = try c.coded(.TypeDefOrRef);
            if (class_idx == wanted)
                try list.append(self.allocator, .{ .rid = rid, .value = iface });
        }
        return list.toOwnedSlice(self.allocator);
    }

    /// Resolve a TypeDefOrRef coded value to a full type name if it points
    /// at a TypeDef in this file or a TypeRef we recorded.
    pub fn resolveTypeName(self: *const Model, value: u32) ?[]const u8 {
        return self.resolveDelegate(value).name;
    }

    /// Resolve an EventType TypeDefOrRef token to a delegate type. Handles all
    /// four tags of the coded index:
    ///   tag 0 = TypeDef -> that type's full name
    ///   tag 1 = TypeRef -> that TypeRef's full name
    ///   tag 2 = TypeSpec -> decode its GENERICINST signature: the base delegate
    ///           (e.g. Windows.Foundation.TypedEventHandler) plus arg names
    ///   tag 3 = TypeRef (same as tag 1)
    /// Non-generic delegates carry zero args; `TypedEventHandler<Sender, Args>`
    /// yields name=`Windows.Foundation.TypedEventHandler` and args=[Sender, Args].
    pub fn resolveDelegate(self: *const Model, value: u32) DelegateType {
        const d = winmd.Reader.decodeTag(.TypeDefOrRef, value) orelse return .{};
        if (d.rid == 0) return .{};
        switch (d.table) {
            0x02 => return if (d.rid <= self.types.len)
                .{ .name = self.types[d.rid - 1].full }
            else
                .{},
            0x01 => return .{ .name = self.typeref_names.get(d.rid) orelse "" },
            0x1B => {}, // TypeSpec: decode below
            else => return .{},
        }
        // TypeSpec (0x1B) row: Signature blob index. Its blob is a
        // GENERICINST (0x15) CLASS|VALUETYPE(0x11/0x12) <coded-token> <arg-count> <args...>.
        var c = (self.reader.row(0x1B, d.rid) catch return .{});
        const blob_idx = c.blobIndex() catch return .{};
        const blob = self.reader.blobAt(blob_idx) catch return .{};
        return self.decodeGenericInst(blob);
    }

    /// Decode a TypeSpec GENERICINST blob into base delegate + arg names.
    /// Blob layout (ECMA-335 II.23.2.15):
    ///   GENERICINST(0x15) (CLASS 0x12 | VALUETYPE 0x11) <coded-token> <gen-arg-count> <gen-args...>
    fn decodeGenericInst(self: *const Model, blob: []const u8) DelegateType {
        var p: usize = 0;
        if (p >= blob.len or blob[p] != 0x15) return .{};
        p += 1;
        if (p >= blob.len) return .{};
        const kind = blob[p];
        if (kind != 0x11 and kind != 0x12) return .{}; // only valuetype/class generic insts
        p += 1;
        // Compressed coded TypeDefOrRef token (2-bit tag, rid >> 2).
        const tok = readCompressed(blob, &p) orelse return .{};
        const base = self.resolveTypeName(tok) orelse return .{};
        const count = readCompressed(blob, &p) orelse return .{};
        if (count == 0 or count > 16) return .{ .name = base };
        var args: [16][]const u8 = undefined;
        var n: usize = 0;
        while (n < count and p < blob.len) : (n += 1) {
            const elem = blob[p];
            p += 1;
            switch (elem) {
                0x11, 0x12 => {
                    // VALUETYPE/CLASS followed by a coded token.
                    const at = readCompressed(blob, &p) orelse break;
                    args[n] = self.resolveTypeName(at) orelse "";
                },
                0x1c => args[n] = "System.Object", // ELEMENT_TYPE_OBJECT
                0x0e => args[n] = "System.String",
                else => args[n] = "", // primitives/other: name not tracked here
            }
        }
        return .{ .name = base, .args = self.allocator.dupe([]const u8, args[0..n]) catch &.{} };
    }

    /// Classify a TypeDef by metadata flags + extends chain (ECMA-335).
    /// Interface bit is TypeAttributes.Interface (0x20). Enums/structs extend
    /// System.Enum / System.ValueType; WinRT delegates extend System.MulticastDelegate.
    pub fn kindOf(self: *const Model, ti: usize) TypeKind {
        const t = self.types[ti];
        if (t.flags & 0x20 != 0) return .interface;
        if (t.extends != 0) {
            if (self.resolveTypeName(t.extends)) |base| {
                if (std.mem.eql(u8, base, "System.Enum")) return .enum_type;
                if (std.mem.eql(u8, base, "System.ValueType")) return .struct_type;
                if (std.mem.eql(u8, base, "System.MulticastDelegate") or
                    std.mem.eql(u8, base, "System.Delegate")) return .delegate;
            }
        }
        return .class;
    }

    /// First fixed SerString arg of a custom-attribute blob (ECMA-335 prolog
    /// 01 00 + single-byte length + UTF-8). Used by factoryOf.
    fn firstSerString(blob: []const u8) ?[]const u8 {
        if (blob.len < 3 or blob[0] != 0x01 or blob[1] != 0x00) return null;
        const len = blob[2];
        if (len == 0xFF or blob.len < 3 + len) return null;
        return blob[3 .. 3 + len];
    }

    /// Factory interface name from the Activatable/Composable attribute on a class.
    pub fn factoryOf(self: *const Model, ti: usize) Error!?[]const u8 {
        // Precomputed in collectCustomAttributes (one pass) — no per-type rescan.
        return self.factories.get(ti);
    }

    /// Properties declared on a TypeDef, read from the authoritative Property
    /// (0x17) table via PropertyMap (0x15), with getter/setter names bound by
    /// MethodSemantics (0x18). Interface attribution is added by the graph
    /// builder (a property belongs to the interface whose methods are bound).
    pub fn propertiesOf(self: *const Model, ti: usize, allocator: std.mem.Allocator) Error![]PropertyFact {
        const r = self.reader;
        const t = self.types[ti];

        // PropertyList/end precomputed once in init() from PropertyMap (0x15).
        const pstart = t.property_list;
        const pend = t.property_end;
        if (pstart == 0 or pstart >= pend) return &.{};

        var out: std.ArrayListUnmanaged(PropertyFact) = .empty;
        for (pstart..pend) |prid_usize| {
            const prid: u32 = @intCast(prid_usize);
            var c = try r.row(0x17, prid);
            _ = try c.readU16(); // flags
            const name = try c.string();
            const type_sig_idx = try c.blobIndex();
            const type_sig = r.blobAt(type_sig_idx) catch &.{};
            const acc = self.prop_accessors.get(prid) orelse PropAccessors{};
            try out.append(allocator, .{
                .rid = prid,
                .name = name,
                .type_sig = type_sig,
                .get = acc.get,
                .put = acc.put,
            });
        }
        return out.toOwnedSlice(allocator);
    }

    /// Events declared on a TypeDef, read from the authoritative Event (0x14)
    /// table via EventMap (0x12), with add/remove/raise names bound by
    /// MethodSemantics (0x18). The EventType coded token is returned raw; the
    /// graph builder resolves it to the delegate's full type name.
    pub fn eventsOf(self: *const Model, ti: usize, allocator: std.mem.Allocator) Error![]EventFact {
        const r = self.reader;
        const t = self.types[ti];

        const estart = t.event_list;
        const eend = t.event_end;
        if (estart == 0 or estart >= eend) return &.{};

        var out: std.ArrayListUnmanaged(EventFact) = .empty;
        for (estart..eend) |erid_usize| {
            const erid: u32 = @intCast(erid_usize);
            var c = try r.row(0x14, erid);
            _ = try c.readU16(); // EventFlags
            const name = try c.string();
            const event_type = try c.coded(.TypeDefOrRef);
            const acc = self.event_accessors.get(erid) orelse EventAccessors{};
            try out.append(allocator, .{
                .rid = erid,
                .name = name,
                .delegate_value = event_type,
                .add = acc.add,
                .remove = acc.remove,
            });
        }
        return out.toOwnedSlice(allocator);
    }

    pub const EnumValue = struct { name: []const u8, value: i32 };

    /// Enum member name -> constant value for a given enum TypeDef.
    /// WinRT enums store values in the Constant table; its HasConstant coded
    /// index points at the Field row (tag 0 = Field).
    pub fn enumValues(self: *const Model, allocator: std.mem.Allocator, ti: usize) Error![]EnumValue {
        const r = self.reader;
        const t = self.types[ti];
        var out: std.ArrayListUnmanaged(EnumValue) = .empty;

        var field_end: u32 = r.rows[0x04] + 1;
        for (ti + 1..self.types.len) |j| {
            if (self.types[j].field_list > t.field_list) {
                field_end = self.types[j].field_list;
                break;
            }
        }
        for (1..r.rows[0x0B] + 1) |i| {
            const rid: u32 = @intCast(i);
            var c = try r.row(0x0B, rid);
            _ = try c.readU16(); // type byte + padding
            const parent = try c.coded(.HasConstant);
            const blob_idx = try c.blobIndex();
            const decoded = winmd.Reader.decodeTag(.HasConstant, parent) orelse continue;
            if (decoded.table != 0x04) continue;
            const f_rid = decoded.rid;
            if (f_rid < t.field_list or f_rid >= field_end) continue;
            var f = try r.row(0x04, f_rid);
            _ = try f.readU16(); // flags
            const name = try f.string();
            if (std.mem.eql(u8, name, "value__")) continue;
            const blob = r.blobAt(blob_idx) catch continue;
            if (blob.len != 4) continue;
            try out.append(allocator, .{
                .name = name,
                .value = std.mem.readInt(i32, blob[0..4], .little),
            });
        }
        return out.toOwnedSlice(allocator);
    }

    /// Format an IID's 16 wire bytes into the canonical GUID string.
    /// Wire layout: first 3 fields little-endian, last 8 bytes in order.
    pub fn formatIid(g: [16]u8, buf: []u8) []const u8 {
        const a = std.mem.readInt(u32, g[0..4], .little);
        const b = std.mem.readInt(u16, g[4..6], .little);
        const c = std.mem.readInt(u16, g[6..8], .little);
        return std.fmt.bufPrint(buf, "{x:0>8}-{x:0>4}-{x:0>4}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{
            a, b, c,
            g[8], g[9], g[10], g[11], g[12], g[13], g[14], g[15],
        }) catch unreachable;
    }
};

test "formatIid matches windows-rs IButton IID" {
    // blob bytes of Microsoft.UI.Xaml.Controls.IButton (stable across 2.6.x)
    const g = [16]u8{
        0x3d, 0x18, 0x6c, 0x21, 0x7a, 0xd0, 0xa5, 0x5a,
        0xb8, 0xa4, 0x03, 0x00, 0xa2, 0x68, 0x3e, 0x87,
    };
    var buf: [64]u8 = undefined;
    const s = Model.formatIid(g, &buf);
    try std.testing.expectEqualStrings("216c183d-d07a-5aa5-b8a4-0300a2683e87", s);
}

test "readCompressed handles 1/2/4-byte forms and rejects truncation" {
    {
        var p: usize = 0;
        try std.testing.expectEqual(@as(u32, 0x05), readCompressed(&.{0x05}, &p).?);
        try std.testing.expectEqual(@as(usize, 1), p);
    }
    {
        var p: usize = 0;
        try std.testing.expectEqual(@as(u32, 0x123), readCompressed(&.{ 0x81, 0x23 }, &p).?);
        try std.testing.expectEqual(@as(usize, 2), p);
    }
    {
        const blob = [_]u8{ 0xC1, 0x23, 0x45, 0x67 };
        var p: usize = 0;
        try std.testing.expectEqual(@as(u32, 0x1234567), readCompressed(&blob, &p).?);
        try std.testing.expectEqual(@as(usize, 4), p);
    }
    {
        var p: usize = 0;
        try std.testing.expect(readCompressed(&.{ 0xC1, 0x23 }, &p) == null);
    }
}

test "formatIid matches windows-rs IBorder IID" {
    const g = [16]u8{
        0x47, 0x3b, 0xa1, 0x1c, 0x5c, 0xff, 0xbc, 0x5a,
        0xa4, 0x11, 0xa1, 0x77, 0xdf, 0x94, 0x82, 0xa9,
    };
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "1ca13b47-ff5c-5abc-a411-a177df9482a9",
        Model.formatIid(g, &buf),
    );
}
