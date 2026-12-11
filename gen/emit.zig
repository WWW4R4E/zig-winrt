//! Whitelist-driven Zig binding emitter.
//!
//! Generates `src/winrt/generated.zig` containing, for each requested type:
//!   - `IID_<short>` : a 16-byte GUID constant (from GuidAttribute blobs)
//!   - `<Short>_Vtbl` : an `extern struct` with the interface's method slots
//!   - `<Short>` : a `ComPtr` alias (see src/winrt/abi.zig)
//!   - `class_id_<short>` : the runtime class name (UTF-16 sentinel literal)
//!   - factory hints: `composable` / `activatable`
//!
//! Method signatures are decoded from raw sig bytes carried by the graph JSON
//! (docs/winmd-graph.json). Unsupported element types panic with the type/method
//! name (R-03) instead of emitting a wrong vtable slot.

const std = @import("std");
const sigt = @import("sig.zig");
const gir = @import("graph_ir.zig");

pub const Error = error{
    UnsupportedElementType,
    InvalidToken,
    InvalidSignature,
    TypeNotFound,
    BadHex,
    DuplicateAssembly,
    WriteFailed,
} || gir.Error || std.mem.Allocator.Error;

const wl = @import("whitelist_entry.zig");
const name_util = @import("name_util.zig");

/// Re-exported so downstream callers can keep using `emit.Entry` / `emit.Kind`.
pub const Kind = wl.Kind;
pub const Entry = wl.Entry;

pub const Source = struct {
    graph: gir.Graph,
    index: *const std.StringHashMapUnmanaged(*const gir.TypeNode),
    whitelist: []Entry,
    version: []const u8,
};

/// ECMA-335 element codes live in the shared decoder (gen/sig.zig).
const Element = sigt.Element;

/// Decoded signature of one method.
pub const Sig = struct {
    ret: []const u8 = "void",
    params: []const []const u8 = &.{},
};

const StructRef = struct {
    /// Full WinRT name of the struct (looked up in the resolver at emit time).
    full: []const u8,
    zig_name: []const u8,
};

/// Stable Zig identifier for a generic instantiation: IVector`1 + [String]
/// becomes IVector_String. Nested instantiations compose recursively so
/// IAsyncOperation<IVectorView<String>> stays distinct from other arguments.
fn genericName(allocator: std.mem.Allocator, def: []const u8, arg_labels: []const []const u8) ![]const u8 {
    const short = try shortName(allocator, def);
    const base_end = std.mem.indexOfScalar(u8, short, '`') orelse short.len;
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    try buf.appendSlice(allocator, short[0..base_end]);
    for (arg_labels) |label| {
        try buf.append(allocator, '_');
        for (label) |ch|
            try buf.append(allocator, if (std.ascii.isAlphanumeric(ch)) ch else '_');
    }
    return buf.toOwnedSlice(allocator);
}

/// A parameterized interface instance found in a method signature, e.g.
/// IVector<IInspectable>. Unlike the old opaque fallback this carries enough
/// information to emit its own vtable, ComPtr alias and parameterized IID.
const GenericInst = struct {
    def: []const u8,
    piid_sig: []const u8,
    arg_zig: []const []const u8,
    arg_frags: []const []const u8,
    arg_labels: []const []const u8,
    zig_name: []const u8,
};

/// Collects parameterized interface instances the same way StructCollector
/// collects value types: signatures can discover more instances while we emit
/// them (GetView returns IVectorView<T>), so callers use an index-based loop.
const GenericCollector = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayListUnmanaged(GenericInst) = .empty,
    by_key: std.StringHashMapUnmanaged(usize) = .empty,

    fn add(
        self: *GenericCollector,
        def: []const u8,
        def_iid: []const u8,
        sig_frag: []const u8,
        arg_zig: []const []const u8,
        arg_frags: []const []const u8,
        arg_labels: []const []const u8,
    ) !void {
        if (def_iid.len == 0) return; // no GuidAttribute -> no PIID
        const key = try std.fmt.allocPrint(self.allocator, "{s}\x00{s}", .{ def, sig_frag });
        if (self.by_key.contains(key)) return;

        const zig_name = try genericName(self.allocator, def, arg_labels);

        const piid_sig = try std.fmt.allocPrint(
            self.allocator,
            "pinterface({{{s}}};{s})",
            .{ def_iid, sig_frag },
        );
        const idx = self.items.items.len;
        try self.by_key.put(self.allocator, key, idx);
        try self.items.append(self.allocator, .{
            .def = def,
            .piid_sig = piid_sig,
            .arg_zig = arg_zig,
            .arg_frags = arg_frags,
            .arg_labels = arg_labels,
            .zig_name = zig_name,
        });
    }
};

/// Struct value types discovered in method signatures. Emitted after all
/// whitelisted interfaces (Zig top-level declarations are order-independent).
/// Nested struct fields discovered while emitting are appended to the same
/// list, so the emit loop must be index-based, not a `for`.
const StructCollector = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayListUnmanaged(StructRef) = .empty,
    /// full WinRT name -> index into `items`
    by_full: std.StringHashMapUnmanaged(usize) = .empty,
    /// short Zig name -> full WinRT name (for collision detection)
    by_short: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Names already emitted as interfaces/classes/enums by the whitelist.
    reserved: std.StringHashMapUnmanaged(void) = .empty,

    fn reserve(self: *StructCollector, allocator: std.mem.Allocator, name: []const u8) !void {
        try self.reserved.put(allocator, name, {});
    }

    fn add(self: *StructCollector, full: []const u8) ![]const u8 {
        if (self.by_full.get(full)) |idx| return self.items.items[idx].zig_name;
        const short = try shortName(self.allocator, full);
        var name: ?[]const u8 = short;
        if (self.by_short.get(short)) |other| {
            if (!std.mem.eql(u8, other, full)) name = null;
        }
        if (name != null and self.reserved.contains(short)) name = null;
        if (name == null) {
            // Same-named struct in another namespace or a whitelist clash:
            // use the full WinRT name as the Zig identifier instead.
            const buf = try self.allocator.alloc(u8, full.len);
            for (full, 0..) |c, i| buf[i] = if (c == '.') '_' else c;
            name = buf;
        }
        try self.by_short.put(self.allocator, name.?, full);
        const idx = self.items.items.len;
        try self.items.append(self.allocator, .{ .full = full, .zig_name = name.? });
        try self.by_full.put(self.allocator, full, idx);
        return name.?;
    }
};

/// Resolves coded TypeDefOrRef tokens inside sig blobs from graph JSON, and
/// provides the type/field/enum facts formerly read through gen/model.zig.
const Resolver = struct {
    g: gir.Graph,
    index: *const std.StringHashMapUnmanaged(*const gir.TypeNode),
    /// assembly -> its TypeDef nodes in metadata (RID) order. graph.types is
    /// emitted model-by-model in TypeDef order, so filtering by assembly keeps
    /// `names[rid-1]` aligned with the old Model.types[rid-1].full lookup.
    by_assembly: std.StringHashMapUnmanaged([]const *const gir.TypeNode) = .empty,

    fn init(a: std.mem.Allocator, g: gir.Graph, index: *const std.StringHashMapUnmanaged(*const gir.TypeNode)) !Resolver {
        var r = Resolver{ .g = g, .index = index };
        var lists: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(*const gir.TypeNode)) = .empty;
        for (g.types) |*t| {
            const gop = try lists.getOrPut(a, t.assembly);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(a, t);
        }
        var it = lists.iterator();
        while (it.next()) |e| {
            try r.by_assembly.put(a, e.key_ptr.*, e.value_ptr.items);
        }
        return r;
    }

    fn typeDef(self: *const Resolver, assembly: []const u8, rid: u32) ?[]const u8 {
        if (rid == 0) return null;
        const list = self.by_assembly.get(assembly) orelse return null;
        if (rid > list.len) return null;
        return list[rid - 1].full;
    }

    fn typeRef(self: *const Resolver, assembly: []const u8, rid: u32) ?[]const u8 {
        if (rid == 0) return null;
        const tr = gir.typeRefsFor(self.g, assembly) orelse return null;
        if (rid > tr.names.len) return null;
        const name = tr.names[rid - 1];
        return if (name.len == 0) null else name;
    }

    fn find(self: *const Resolver, full: []const u8) ?*const gir.TypeNode {
        return self.index.get(full);
    }
};

const SigReader = struct {
    blob: []const u8,
    p: usize = 0,
    resolver: ?*const Resolver = null,
    /// Assembly of the type whose sig is being decoded (scopes coded tokens).
    assembly: []const u8 = "",
    collector: ?*StructCollector = null,
    allocator: std.mem.Allocator = undefined,
    generics: ?*GenericCollector = null,
    /// Set while emitting a generic definition's methods: VAR i resolves to
    /// the concrete argument of the instantiation being emitted.
    generic_args: []const []const u8 = &.{},
    generic_frags: []const []const u8 = &.{},
    generic_labels: []const []const u8 = &.{},

    fn byte(s: *SigReader) Error!u8 {
        var c = sigt.Cursor{ .blob = s.blob, .p = s.p };
        const v = c.byte() orelse return error.InvalidSignature;
        s.p = c.p;
        return v;
    }
    fn compressed(s: *SigReader) Error!u32 {
        var c = sigt.Cursor{ .blob = s.blob, .p = s.p };
        const v = c.compressed() orelse return error.InvalidToken;
        s.p = c.p;
        return v;
    }

    /// Decode a TypeDefOrRef coded token (compressed integer) to a full name.
    fn typeName(s: *SigReader) Error![]const u8 {
        var c = sigt.Cursor{ .blob = s.blob, .p = s.p };
        const tok = sigt.readCodedToken(&c) orelse return error.InvalidToken;
        s.p = c.p;
        const r = s.resolver orelse return "anyopaque";
        // emit policy: unresolved / TypeSpec (tag 2/3) -> "anyopaque".
        // (20 §2.1⑥: no sentinel byte after the token — handled in readCodedToken.)
        return switch (tok.tag) {
            0 => r.typeDef(s.assembly, tok.rid) orelse "anyopaque",
            1 => r.typeRef(s.assembly, tok.rid) orelse "anyopaque",
            else => "anyopaque",
        };
    }

    fn skipCustomMods(s: *SigReader) Error!void {
        var c = sigt.Cursor{ .blob = s.blob, .p = s.p };
        sigt.skipCustomMods(&c) orelse return error.InvalidToken;
        s.p = c.p;
    }

    fn typeRef(s: *SigReader) Error![]const u8 {
        return s.typeRefFrag(null, null);
    }

    /// Decode one element type into a Zig type string. `frag_out` / `label_out`,
    /// when provided, receive the WinRT PIID signature fragment and a short
    /// human-readable label used to name generic instantiations.
    fn typeRefFrag(s: *SigReader, frag_out: ?*[]const u8, label_out: ?*[]const u8) Error![]const u8 {
        if (frag_out) |o| o.* = "";
        if (label_out) |o| o.* = "";
        try s.skipCustomMods();
        const e: Element = @enumFromInt(try s.byte());
        return switch (e) {
            .void_ => "void",
            .boolean => blk: {
                if (frag_out) |o| o.* = "b1";
                if (label_out) |o| o.* = "Boolean";
                break :blk "bool";
            },
            .char_ => blk: {
                if (frag_out) |o| o.* = "c2";
                if (label_out) |o| o.* = "Char";
                break :blk "u16";
            },
            .i1, .u1, .i2, .u2, .i4, .u4, .i8, .u8, .r4, .r8 => blk: {
                const frag: []const u8 = switch (e) {
                    .i1 => "i1", .u1 => "u1", .i2 => "i2", .u2 => "u2",
                    .i4 => "i4", .u4 => "u4", .i8 => "i8", .u8 => "u8",
                    // WinRT signature fragments are f4/f8 (see C++/WinRT
                    // basic_signature_v<float|double> in cppwinrt/base.h).
                    // "r4"/"r8" are .NET/CLI spellings and derive the WRONG
                    // parameterized IID for IReference<float|double>.
                    .r4 => "f4", .r8 => "f8", else => unreachable,
                };
                if (frag_out) |o| o.* = frag;
                // Keep the Zig identifier label stable (IReference_r8 etc.) —
                // only the PIID signature text must use the WinRT spelling.
                if (label_out) |o| o.* = switch (e) {
                    .r4 => "r4", .r8 => "r8", else => frag,
                };
                break :blk switch (e) {
                    .i1 => "i8", .u1 => "u8", .i2 => "i16", .u2 => "u16",
                    .i4 => "i32", .u4 => "u32", .i8 => "i64", .u8 => "u64",
                    .r4 => "f32", .r8 => "f64", else => unreachable,
                };
            },
            .i => blk: {
                if (frag_out) |o| o.* = "i8";
                if (label_out) |o| o.* = "IntPtr";
                break :blk "isize";
            },
            .u => blk: {
                if (frag_out) |o| o.* = "u8";
                if (label_out) |o| o.* = "UIntPtr";
                break :blk "usize";
            },
            .string => blk: {
                if (frag_out) |o| o.* = "string";
                if (label_out) |o| o.* = "String";
                break :blk "?HSTRING";
            },
            .object => blk: {
                if (frag_out) |o| o.* = "cinterface(IInspectable)";
                if (label_out) |o| o.* = "Inspectable";
                break :blk "?*anyopaque";
            },
            .var_ => blk: {
                const idx = try s.compressed();
                if (idx >= s.generic_args.len) return error.UnsupportedElementType;
                if (frag_out) |o| o.* = if (idx < s.generic_frags.len) s.generic_frags[idx] else "";
                if (label_out) |o| o.* = if (idx < s.generic_labels.len) s.generic_labels[idx] else "T";
                break :blk s.generic_args[idx];
            },
            .valuetype, .class_ => blk: {
                const name = try s.typeName();
                // Enums travel as their i32 underlying type; structs are
                // plain `extern struct` values on the ABI (NOT IReference
                // boxes — see docs/02 §1.1). `extends` on the graph node is
                // the already-resolved base full name (System.Enum /
                // System.ValueType), matching Model.resolveTypeName.
                const node = if (s.resolver) |r| r.find(name) else null;
                if (node) |n| {
                    if (std.mem.eql(u8, n.extends, "System.Enum")) {
                        if (frag_out) |o| o.* = "i4";
                        if (label_out) |o| o.* = name;
                        break :blk "i32";
                    }
                    if (std.mem.eql(u8, n.extends, "System.ValueType") and s.collector != null) {
                        // Struct PIID fragments need their own GUID layout,
                        // which this emitter does not derive — leave frag empty.
                        if (label_out) |o| o.* = name;
                        break :blk try s.collector.?.add(name);
                    }
                }
                if (std.mem.eql(u8, name, "IInspectable")) {
                    if (frag_out) |o| o.* = "cinterface(IInspectable)";
                } else if (node) |n| {
                    if (n.iid.len != 0) {
                        // ABI: interface PIID args are bare {iid}; runtime classes use rc(name;{iid}).
                        if (frag_out) |o| {
                            o.* = if (std.mem.eql(u8, n.kind, "interface"))
                                try std.fmt.allocPrint(s.allocator, "{{{s}}}", .{n.iid})
                            else
                                try std.fmt.allocPrint(s.allocator, "rc({s};{{{s}}})", .{ name, n.iid });
                        }
                    }
                }
                if (label_out) |o| o.* = name;
                // Interfaces / classes / generic params are pointer refs.
                break :blk "?*anyopaque";
            },
            .szarray => blk: {
                _ = try s.typeRef();
                break :blk "?*anyopaque";
            },
            .genericinst => blk: {
                _ = try s.byte(); // ELEMENT_TYPE_CLASS / VALUETYPE marker
                const def = try s.typeName();
                const def_iid = if (s.resolver) |r|
                    if (r.find(def)) |n| n.iid else ""
                else
                    "";
                const n = try s.compressed();
                var zigs: std.ArrayListUnmanaged([]const u8) = .empty;
                var frags: std.ArrayListUnmanaged([]const u8) = .empty;
                var labels: std.ArrayListUnmanaged([]const u8) = .empty;
                var complete = true;
                for (0..n) |_| {
                    var frag: []const u8 = "";
                    var label: []const u8 = "";
                    const zig = try s.typeRefFrag(&frag, &label);
                    if (frag.len == 0) complete = false;
                    try zigs.append(s.allocator, zig);
                    try frags.append(s.allocator, frag);
                    try labels.append(s.allocator, label);
                }
                if (complete and def_iid.len != 0) {
                    var joined: std.ArrayListUnmanaged(u8) = .empty;
                    for (frags.items, 0..) |frag, i| {
                        if (i != 0) try joined.append(s.allocator, ';');
                        try joined.appendSlice(s.allocator, frag);
                    }
                    const joined_s = try joined.toOwnedSlice(s.allocator);
                    const piid_sig = try std.fmt.allocPrint(
                        s.allocator,
                        "pinterface({{{s}}};{s})",
                        .{ def_iid, joined_s },
                    );
                    // The instantiation is emitted separately; ABI params
                    // stay ?*anyopaque (COM interface pointer).
                    if (s.generics) |gc|
                        try gc.add(def, def_iid, joined_s, zigs.items, frags.items, labels.items);
                    if (frag_out) |o| o.* = piid_sig;
                    if (label_out) |o| o.* = try genericName(s.allocator, def, labels.items);
                }
                break :blk "?*anyopaque";
            },
            .ptr => blk: {
                _ = try s.typeRef();
                break :blk "?*anyopaque";
            },
            .byref => blk: {
                _ = try s.typeRef();
                break :blk "*anyopaque";
            },
            else => error.UnsupportedElementType,
        };
    }

    fn decode(s: *SigReader, allocator: std.mem.Allocator, ctx: []const u8) Error!Sig {
        s.allocator = allocator;
        // MethodDefSig header decoded by the shared primitive (gen/sig.zig).
        var c = sigt.Cursor{ .blob = s.blob, .p = s.p };
        const header = sigt.methodHeader(&c) orelse return error.InvalidSignature;
        s.p = c.p;
        const ret = try s.typeRef();
        const params = try allocator.alloc([]const u8, header.param_count);
        for (0..header.param_count) |i| {
            params[i] = s.typeRef() catch |err| {
                std.debug.print("unsupported signature element in {s} param {d}\n", .{ ctx, i });
                return err;
            };
        }
        return .{ .ret = ret, .params = params };
    }
};

/// Short, unique Zig identifier from a full WinRT name. Owned copy; the shared
/// slice form lives in `name_util.shortName`.
pub fn shortName(allocator: std.mem.Allocator, full: []const u8) ![]const u8 {
    return allocator.dupe(u8, name_util.shortName(full));
}

pub fn generate(allocator: std.mem.Allocator, src: Source, out: *std.Io.Writer) Error!void {
    const w = out;
    try w.writeAll(
        \\// Generated by zigwinrt-gen. DO NOT EDIT.
        \\// Regenerate with: zig build gen
        \\
        \\const std = @import("std");
        \\const abi = @import("zig_winrt").abi;
        \\const piid = @import("zig_winrt").piid;
        \\const Guid = abi.Guid;
        \\const HRESULT = abi.HRESULT;
        \\const HSTRING = abi.HSTRING;
        \\const ComPtr = abi.ComPtr;
        \\
    );
    try w.print("pub const WINAPPSDK_VERSION = \"{s}\";\n", .{src.version});
    try w.writeAll("pub const WINMD_INPUTS = [_][]const u8{\n");
    for (src.graph.winmd_inputs) |p| try w.print("    \"{s}\",\n", .{p});
    try w.writeAll("};\n\n");

    const resolver = try Resolver.init(allocator, src.graph, src.index);
    var structs = StructCollector{ .allocator = allocator };
    var generics = GenericCollector{ .allocator = allocator };

    // Reserve every whitelist name up front: a struct discovered early in a
    // signature must not clash with a whitelist type emitted later.
    var projected: std.StringHashMapUnmanaged(void) = .empty;
    for (src.whitelist) |entry| {
        try structs.reserve(allocator, try shortName(allocator, entry.name));
        try projected.put(allocator, entry.name, {});
    }

    // Resolve each whitelist entry against the graph index.
    var emitted: std.StringHashMapUnmanaged(void) = .empty;
    for (src.whitelist) |entry| {
        const maybe_node = resolver.find(entry.name);
        if (maybe_node == null) {
            std.debug.print("whitelist entry not found in graph: {s}\n", .{entry.name});
            continue;
        }
        const node = maybe_node.?;
        const short = try shortName(allocator, entry.name);
        if (emitted.contains(short)) continue;
        try emitted.put(allocator, short, {});
        try structs.reserve(allocator, short);

        const iid: ?[]const u8 = if (node.iid.len != 0) node.iid else null;
        if (iid) |g| {
            try w.print("pub const IID_{s} = Guid.initString(\"{s}\");\n", .{ short, g });
        } else if (entry.kind == .type or entry.kind == .factory) {
            try w.print("// NOTE: {s} has no GuidAttribute (not an interface)\n", .{entry.name});
        }

        switch (entry.kind) {
            .type, .factory => {
                try w.print("pub const {s}_Vtbl = extern struct {{\n", .{short});
                // R-03: COM interface inheritance is vtable-prefix — the
                // parent's slots precede the derived interface's own slots.
                // Nest a projected, single, non-generic parent's vtable as
                // `base` instead of dropping its slots (ITextSelection :
                // ITextRange is the motivating case). Multi-parent/generic
                // inheritance has no single prefix and keeps IInspectable.
                var base_type: []const u8 = "abi.IInspectable_Vtbl";
                if (node.interfaces.len == 1) {
                    const base_full = node.interfaces[0];
                    if (std.mem.indexOfScalar(u8, base_full, '`') == null and projected.contains(base_full)) {
                        base_type = try std.fmt.allocPrint(allocator, "{s}_Vtbl", .{try shortName(allocator, base_full)});
                    }
                }
                try w.print("    base: {s},\n", .{base_type});
                // WinRT allows overloaded methods (same name, different
                // signature). Zig struct fields cannot repeat, so append _2,
                // _3 ... while preserving metadata/slot order.
                var used: std.StringHashMapUnmanaged(u32) = .empty;
                for (node.methods) |meth| {
                    const raw = gir.decodeHex(allocator, meth.sig) catch |err| {
                        std.debug.print("  in {s}.{s} sig={s} ({s})\n", .{ entry.name, meth.name, meth.sig, @errorName(err) });
                        return err;
                    };
                    var sr = SigReader{
                        .blob = raw,
                        .resolver = &resolver,
                        .assembly = node.assembly,
                        .collector = &structs,
                        .allocator = allocator,
                        .generics = &generics,
                    };
                    const sig = sr.decode(allocator, entry.name) catch |err| {
                        std.debug.print("  in {s}.{s} sig={x}\n", .{ entry.name, meth.name, raw });
                        return err;
                    };
                    const base_name = sanitizeIdent(meth.name);
                    const gop = try used.getOrPut(allocator, base_name);
                    if (!gop.found_existing) {
                        gop.value_ptr.* = 1;
                    } else {
                        gop.value_ptr.* += 1;
                    }
                    const field_name = if (gop.value_ptr.* == 1)
                        base_name
                    else
                        try std.fmt.allocPrint(allocator, "{s}_{d}", .{ base_name, gop.value_ptr.* });
                    try w.print("    {s}: *const fn (", .{field_name});
                    try w.writeAll("self: *anyopaque");
                    for (sig.params) |pt| try w.print(", {s}", .{pt});
                    // WinRT ABI: every method returns HRESULT. A non-void
                    // "return type" in the metadata signature is really the
                    // last out-parameter (getters, factory CreateInstance, ...).
                    if (!std.mem.eql(u8, sig.ret, "void"))
                        try w.print(", *{s}", .{sig.ret});
                    try w.writeAll(") callconv(.winapi) HRESULT,\n");
                }
                try w.writeAll("};\n");
                try w.print("pub const {s} = ComPtr({s}_Vtbl);\n", .{ short, short });
                if (iid != null)
                    try w.print("pub const {s}_iid = IID_{s};\n", .{ short, short });
            },
            .class => {
                try w.print("pub const class_id_{s} = \"{s}\";\n", .{ short, entry.name });
                try w.print("pub const {s} = ComPtr(abi.IInspectable_Vtbl);\n", .{short});
            },
            .enum_type => {
                try w.print("pub const {s} = struct {{\n", .{short});
                try w.print("    pub const Value = i32;\n", .{});
                for (node.enumMembers orelse &.{}) |v|
                    try w.print("    pub const {s}: i32 = {d};\n", .{ v.name, v.value });
                try w.writeAll("};\n");
            },
        }
        try w.writeAll("\n");
    }

    // Struct value types encountered in signatures (Thickness, CornerRadius,
    // ...). They are plain ABI structs with the fields from the graph — doubles
    // and all — so callers can pass them by value without hand-written casts.
    var si: usize = 0;
    while (si < structs.items.items.len) : (si += 1) {
        const ref = structs.items.items[si];
        const node = resolver.find(ref.full) orelse return error.TypeNotFound;
        try w.print("pub const {s} = extern struct {{\n", .{ref.zig_name});
        for (node.structFields) |field| {
            const raw = try gir.decodeHex(allocator, field.sig);
            if (raw.len < 2 or raw[0] != 0x06) {
                std.debug.print("unsupported field signature in {s}.{s}: {x}\n", .{ ref.full, field.name, raw });
                return error.InvalidSignature;
            }
            var sr = SigReader{
                .blob = raw[1..],
                .resolver = &resolver,
                .assembly = node.assembly,
                .collector = &structs,
                .allocator = allocator,
                .generics = &generics,
            };
            const ty = sr.typeRef() catch |err| {
                std.debug.print("unsupported field type {s}.{s}\n", .{ ref.full, field.name });
                return err;
            };
            try w.print("    {s}: {s},\n", .{ sanitizeIdent(field.name), ty });
        }
        try w.writeAll("};\n\n");
    }

    // Parameterized interfaces discovered in signatures. The definition
    // node's methods carry VAR tokens; those are substituted with the concrete
    // arguments recorded on the instantiation, so IVector<IInspectable> gets
    // a real vtable + PIID instead of an opaque pointer with no callable API.
    var gi: usize = 0;
    while (gi < generics.items.items.len) : (gi += 1) {
        const inst = generics.items.items[gi];
        const node = resolver.find(inst.def) orelse return error.TypeNotFound;
        // Delegates derive IUnknown and use delegate.HandlerVtbl; emitting an
        // IInspectable-based vtable for them would be wrong. Their signature
        // position stays ?*anyopaque, which callers already bridge that way.
        if (!std.mem.eql(u8, node.kind, "interface")) continue;
        // Emit parent instantiations' IIDs/vtables; do not change this vtable's base layout.
        for (node.interfaces) |parent_full| {
            if (std.mem.indexOfScalar(u8, parent_full, '`') == null) continue;
            const parent_node = resolver.find(parent_full) orelse continue;
            if (parent_node.iid.len == 0) continue;
            var joined: std.ArrayListUnmanaged(u8) = .empty;
            for (inst.arg_frags, 0..) |frag, i| {
                if (i != 0) try joined.append(allocator, ';');
                try joined.appendSlice(allocator, frag);
            }
            const joined_s = try joined.toOwnedSlice(allocator);
            try generics.add(parent_full, parent_node.iid, joined_s, inst.arg_zig, inst.arg_frags, inst.arg_labels);
        }
        try w.print("pub const IID_{s} = piid.fromSignature(\"{s}\");\n", .{ inst.zig_name, inst.piid_sig });
        try w.print("pub const {s}_Vtbl = extern struct {{\n", .{inst.zig_name});
        try w.writeAll("    base: abi.IInspectable_Vtbl,\n");
        var used: std.StringHashMapUnmanaged(u32) = .empty;
        for (node.methods) |meth| {
            // Constructors (.ctor) are not vtable slots.
            if (std.mem.startsWith(u8, meth.name, ".")) continue;
            const raw = gir.decodeHex(allocator, meth.sig) catch |err| {
                std.debug.print("  in {s}.{s} sig={s} ({s})\n", .{ inst.def, meth.name, meth.sig, @errorName(err) });
                return err;
            };
            var sr = SigReader{
                .blob = raw,
                .resolver = &resolver,
                .assembly = node.assembly,
                .collector = &structs,
                .allocator = allocator,
                .generics = &generics,
                .generic_args = inst.arg_zig,
                .generic_frags = inst.arg_frags,
                .generic_labels = inst.arg_labels,
            };
            const sig = sr.decode(allocator, inst.def) catch |err| {
                std.debug.print("  in {s}.{s} sig={x}\n", .{ inst.def, meth.name, raw });
                return err;
            };
            const base_name = sanitizeIdent(meth.name);
            const gop = try used.getOrPut(allocator, base_name);
            if (!gop.found_existing) {
                gop.value_ptr.* = 1;
            } else {
                gop.value_ptr.* += 1;
            }
            const field_name = if (gop.value_ptr.* == 1)
                base_name
            else
                try std.fmt.allocPrint(allocator, "{s}_{d}", .{ base_name, gop.value_ptr.* });

            try w.print("    {s}: *const fn (", .{field_name});
            try w.writeAll("self: *anyopaque");
            for (sig.params) |pt| try w.print(", {s}", .{pt});
            if (!std.mem.eql(u8, sig.ret, "void"))
                try w.print(", *{s}", .{sig.ret});
            try w.writeAll(") callconv(.winapi) HRESULT,\n");
        }
        try w.writeAll("};\n");
        try w.print("pub const {s} = ComPtr({s}_Vtbl);\n", .{ inst.zig_name, inst.zig_name });
        try w.print("pub const {s}_iid = IID_{s};\n\n", .{ inst.zig_name, inst.zig_name });
    }
}

// All whitelisted WinRT names are currently valid Zig identifiers.
fn sanitizeIdent(name: []const u8) []const u8 {
    return name;
}

test "shortName" {
    const a = std.testing.allocator;
    const s = try shortName(a, "Microsoft.UI.Xaml.Controls.IButton");
    defer a.free(s);
    try std.testing.expectEqualStrings("IButton", s);
}

test "SigReader rejects an invalid method signature (negative case)" {
    // Parameter count claims 1 but no return/param bytes follow -> InvalidSignature.
    const blob = [_]u8{ 0x20, 0x01 };
    var sr = SigReader{ .blob = &blob };
    try std.testing.expectError(error.InvalidSignature, sr.decode(std.testing.allocator, "Demo.IBroken"));
}

test "generate writes a deterministic binding snapshot" {
    // Full-output golden: a minimal graph with one interface (IID + one method)
    // and one enum. Locks the whole emit layout, not just substrings.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture =
        \\{"version":"2.6.5.0","winmd_inputs":["Demo.winmd"],"type_refs":[],"types":[
        \\{"full":"Demo.IFoo","kind":"interface","assembly":"Demo","extends":"","iid":"00112233-4455-6677-8899-aabbccddeeff","activatable":false,"composable":false,"factory":"","interfaces":[],"methods_names":["get_Bar"],"methods":[{"name":"get_Bar","sig":"20000102"}],"structFields":[],"properties":[]},
        \\{"full":"Demo.Mode","kind":"enum_type","assembly":"Demo","extends":"System.Enum","iid":"","activatable":false,"composable":false,"factory":"","interfaces":[],"methods_names":[],"methods":[],"structFields":[],"properties":[],"enumMembers":[{"name":"Off","value":0},{"name":"On","value":1}]}
        \\]}
        \\
    ;
    const parsed = try std.json.parseFromSliceLeaky(gir.Graph, a, fixture, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed });
    const index = try gir.byFull(a, parsed);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var whitelist = [_]Entry{
        .{ .kind = .type, .name = "Demo.IFoo" },
        .{ .kind = .enum_type, .name = "Demo.Mode" },
    };
    try generate(a, .{
        .graph = parsed,
        .index = &index,
        .whitelist = &whitelist,
        .version = "2.6.5.0",
    }, &out.writer);
    try std.testing.expectEqualStrings(GOLDEN, out.written());
}

test "R-03: single projected COM parent becomes the vtable base" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture =
        \\{"version":"2.6.5.0","winmd_inputs":["Demo.winmd"],"type_refs":[],"types":[
        \\{"full":"Demo.IBase","kind":"interface","assembly":"Demo","extends":"","iid":"00112233-4455-6677-8899-aabbccddeeff","activatable":false,"composable":false,"factory":"","interfaces":[],"methods_names":["get_Base"],"methods":[{"name":"get_Base","sig":"20000102"}],"structFields":[],"properties":[]},
        \\{"full":"Demo.IDerived","kind":"interface","assembly":"Demo","extends":"","iid":"11223344-5566-7788-99aa-bbccddeeff00","activatable":false,"composable":false,"factory":"","interfaces":["Demo.IBase"],"methods_names":["get_Derived"],"methods":[{"name":"get_Derived","sig":"20000102"}],"structFields":[],"properties":[]},
        \\{"full":"Demo.IMulti","kind":"interface","assembly":"Demo","extends":"","iid":"22334455-6677-8899-aabb-ccddeeff0011","activatable":false,"composable":false,"factory":"","interfaces":["Demo.IBase","Demo.IOther"],"methods_names":["get_Multi"],"methods":[{"name":"get_Multi","sig":"20000102"}],"structFields":[],"properties":[]}
        \\]}
        \\
    ;
    const parsed = try std.json.parseFromSliceLeaky(gir.Graph, a, fixture, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed });
    const index = try gir.byFull(a, parsed);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var whitelist = [_]Entry{
        .{ .kind = .type, .name = "Demo.IBase" },
        .{ .kind = .type, .name = "Demo.IDerived" },
        .{ .kind = .type, .name = "Demo.IMulti" },
    };
    try generate(a, .{
        .graph = parsed,
        .index = &index,
        .whitelist = &whitelist,
        .version = "2.6.5.0",
    }, &out.writer);
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text,
        "pub const IBase_Vtbl = extern struct {\n    base: abi.IInspectable_Vtbl,\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text,
        "pub const IDerived_Vtbl = extern struct {\n    base: IBase_Vtbl,\n") != null);
    // Multiple parents have no single vtable prefix; keep IInspectable.
    try std.testing.expect(std.mem.indexOf(u8, text,
        "pub const IMulti_Vtbl = extern struct {\n    base: abi.IInspectable_Vtbl,\n") != null);
}

const GOLDEN =
    \\// Generated by zigwinrt-gen. DO NOT EDIT.
    \\// Regenerate with: zig build gen
    \\
    \\const std = @import("std");
    \\const abi = @import("zig_winrt").abi;
    \\const piid = @import("zig_winrt").piid;
    \\const Guid = abi.Guid;
    \\const HRESULT = abi.HRESULT;
    \\const HSTRING = abi.HSTRING;
    \\const ComPtr = abi.ComPtr;
    \\pub const WINAPPSDK_VERSION = "2.6.5.0";
    \\pub const WINMD_INPUTS = [_][]const u8{
    \\    "Demo.winmd",
    \\};
    \\
    \\pub const IID_IFoo = Guid.initString("00112233-4455-6677-8899-aabbccddeeff");
    \\pub const IFoo_Vtbl = extern struct {
    \\    base: abi.IInspectable_Vtbl,
    \\    get_Bar: *const fn (self: *anyopaque) callconv(.winapi) HRESULT,
    \\};
    \\pub const IFoo = ComPtr(IFoo_Vtbl);
    \\pub const IFoo_iid = IID_IFoo;
    \\
    \\pub const Mode = struct {
    \\    pub const Value = i32;
    \\    pub const Off: i32 = 0;
    \\    pub const On: i32 = 1;
    \\};
    \\
    \\
;

test "genericName keeps nested instantiations distinct" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const def = "Windows.Foundation.Collections.IVectorView`1";
    try std.testing.expectEqualStrings("IVectorView_String", try genericName(a, def, &.{"String"}));
    try std.testing.expectEqualStrings("IVectorView_IStorageItem", try genericName(a, def, &.{"IStorageItem"}));
    try std.testing.expectEqualStrings(
        "IAsyncOperation_IVectorView_String",
        try genericName(a, "Windows.Foundation.IAsyncOperation`1", &.{"IVectorView_String"}),
    );
}

test "GENERICINST emits a typed binding instead of an opaque pointer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Demo.IVector`1 is TypeDef rid 1 -> coded token (1 << 2) | 0 = 0x04.
    // IHost.get_Items returns GENERICINST IVector`1<object>; the definition's
    // Append method carries VAR 0, which must be substituted with ?*anyopaque.
    const fixture =
        \\{"version":"2.6.5.0","winmd_inputs":["Demo.winmd"],"type_refs":[],"types":[
        \\{"full":"Demo.IVector`1","kind":"interface","assembly":"Demo","extends":"","iid":"913337e9-11a1-4345-a3a2-4e7f956e222d","activatable":false,"composable":false,"factory":"","interfaces":[],"methods_names":["Append"],"methods":[{"name":"Append","sig":"2001011300"}],"structFields":[],"properties":[]},
        \\{"full":"Demo.IHost","kind":"interface","assembly":"Demo","extends":"","iid":"00112233-4455-6677-8899-aabbccddeeff","activatable":false,"composable":false,"factory":"","interfaces":[],"methods_names":["get_Items"],"methods":[{"name":"get_Items","sig":"2000151204011c"}],"structFields":[],"properties":[]}
        \\]}
        \\
    ;
    const parsed = try std.json.parseFromSliceLeaky(gir.Graph, a, fixture, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed });
    const index = try gir.byFull(a, parsed);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var whitelist = [_]Entry{.{ .kind = .type, .name = "Demo.IHost" }};
    try generate(a, .{
        .graph = parsed,
        .index = &index,
        .whitelist = &whitelist,
        .version = "2.6.5.0",
    }, &out.writer);
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text,
        "pub const IID_IVector_Inspectable = piid.fromSignature(\"pinterface({913337e9-11a1-4345-a3a2-4e7f956e222d};cinterface(IInspectable))\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "pub const IVector_Inspectable_Vtbl = extern struct {") != null);
    // VAR 0 was substituted with the concrete argument, not left as a token.
    try std.testing.expect(std.mem.indexOf(u8, text,
        "Append: *const fn (self: *anyopaque, ?*anyopaque) callconv(.winapi) HRESULT,") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "pub const IVector_Inspectable = ComPtr(IVector_Inspectable_Vtbl);") != null);
}

test "GENERICINST with an interface argument encodes its PIID as bare {iid}" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture =
        \\{"version":"2.6.5.0","winmd_inputs":["Demo.winmd"],"type_refs":[],"types":[
        \\{"full":"Demo.IVector`1","kind":"interface","assembly":"Demo","extends":"","iid":"913337e9-11a1-4345-a3a2-4e7f956e222d","activatable":false,"composable":false,"factory":"","interfaces":[],"methods_names":["Append"],"methods":[{"name":"Append","sig":"2001011300"}],"structFields":[],"properties":[]},
        \\{"full":"Demo.IElement","kind":"interface","assembly":"Demo","extends":"","iid":"11112222-3333-4444-5555-666677778888","activatable":false,"composable":false,"factory":"","interfaces":[],"methods_names":[],"methods":[],"structFields":[],"properties":[]},
        \\{"full":"Demo.IHost","kind":"interface","assembly":"Demo","extends":"","iid":"00112233-4455-6677-8899-aabbccddeeff","activatable":false,"composable":false,"factory":"","interfaces":[],"methods_names":["get_Items"],"methods":[{"name":"get_Items","sig":"2000151204011208"}],"structFields":[],"properties":[]}
        \\]}
        \\
    ;
    const parsed = try std.json.parseFromSliceLeaky(gir.Graph, a, fixture, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed });
    const index = try gir.byFull(a, parsed);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var whitelist = [_]Entry{.{ .kind = .type, .name = "Demo.IHost" }};
    try generate(a, .{
        .graph = parsed,
        .index = &index,
        .whitelist = &whitelist,
        .version = "2.6.5.0",
    }, &out.writer);
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text,
        "IID_IVector_Demo_IElement = piid.fromSignature(\"pinterface({913337e9-11a1-4345-a3a2-4e7f956e222d};{11112222-3333-4444-5555-666677778888})\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "rc(Demo.IElement") == null);
}

test "StructCollector falls back to full name on short-name conflicts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var collector = StructCollector{ .allocator = a };

    // Two structs in different namespaces share the short name "Point".
    const first = try collector.add("Demo.A.Point");
    try std.testing.expectEqualStrings("Point", first);
    const second = try collector.add("Demo.B.Point");
    try std.testing.expectEqualStrings("Demo_B_Point", second);

    // A name reserved by a whitelist type cannot be reused by a struct.
    try collector.reserve(a, "Reserved");
    const third = try collector.add("Demo.C.Reserved");
    try std.testing.expectEqualStrings("Demo_C_Reserved", third);

    // Re-adding the same full name returns the same identifier (memoized).
    try std.testing.expectEqualStrings("Point", try collector.add("Demo.A.Point"));
}
