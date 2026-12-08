//! ECMA-335 / CLI metadata reader for WinMD files.
//!
//! A `.winmd` is a PE32 image whose data directory 14 (CLI header) points at a
//! `BSJB` metadata root. The `#~` stream holds the compressed metadata tables.
//! This module implements just enough of ECMA-335 II.24 to read TypeDef,
//! TypeRef, MethodDef, InterfaceImpl, CustomAttribute and GuidAttribute blobs.
//!
//! Verified against Microsoft.UI.Xaml.winmd (originally the 2.6.4 metadata, now
//! the pinned 2.6.5.0 framework WinMD — see build.zig `defaultWinmdPath`):
//!   - 19 tables, `#~` table-data end matches the stream length (6-byte pad)
//!   - extracted IIDs match microsoft/windows-rs `native/bindings.rs` exactly

const std = @import("std");

pub const Error = error{
    InvalidPe,
    InvalidCli,
    InvalidMetadataRoot,
    MissingStream,
    UnsupportedTable,
    Truncated,
    InvalidBlob,
    OutOfMemory,
};

pub const TableId = enum(u8) {
    Module = 0x00,
    TypeRef = 0x01,
    TypeDef = 0x02,
    FieldPtr = 0x03,
    Field = 0x04,
    MethodPtr = 0x05,
    MethodDef = 0x06,
    ParamPtr = 0x07,
    Param = 0x08,
    InterfaceImpl = 0x09,
    MemberRef = 0x0A,
    Constant = 0x0B,
    CustomAttribute = 0x0C,
    FieldMarshal = 0x0D,
    DeclSecurity = 0x0E,
    ClassLayout = 0x0F,
    FieldLayout = 0x10,
    StandAloneSig = 0x11,
    EventMap = 0x12,
    EventPtr = 0x13,
    Event = 0x14,
    PropertyMap = 0x15,
    PropertyPtr = 0x16,
    Property = 0x17,
    MethodSemantics = 0x18,
    MethodImpl = 0x19,
    ModuleRef = 0x1A,
    TypeSpec = 0x1B,
    ImplMap = 0x1C,
    FieldRVA = 0x1D,
    Assembly = 0x20,
    AssemblyRef = 0x23,
    File = 0x26,
    ExportedType = 0x27,
    ManifestResource = 0x28,
    NestedClass = 0x29,
    GenericParam = 0x2A,
    MethodSpec = 0x2B,
    GenericParamConstraint = 0x2C,
};

pub const table_count = 64;

pub const Stream = struct { offset: usize, size: usize };

pub const Tag = enum {
    TypeDefOrRef,
    HasCustomAttribute,
    CustomAttributeType,
    HasConstant,
    Implementation,
    MemberRefParent,
    ResolutionScope,
    HasSemantics,
    MethodDefOrRef,
    MemberForwarded,
    TypeOrMethodDef,
};

/// Coded-index target table lists (ECMA-335 II.24.2.6).
/// `null` marks an unused tag value.
fn tagTargets(tag: Tag) struct { bits: u4, targets: []const ?u8 } {
    return switch (tag) {
        .TypeDefOrRef => .{ .bits = 2, .targets = &.{ 2, 1, 27 } },
        .HasCustomAttribute => .{ .bits = 5, .targets = &.{ 6, 4, 1, 2, 8, 9, 10, 0, 14, 23, 20, 17, 26, 27, 32, 35, 38, 39, 40, 42, 44, 43 } },
        .CustomAttributeType => .{ .bits = 3, .targets = &.{ null, null, 6, 10, null } },
        .HasConstant => .{ .bits = 2, .targets = &.{ 4, 8, 23 } },
        .Implementation => .{ .bits = 2, .targets = &.{ 38, 39, 40 } },
        .MemberRefParent => .{ .bits = 3, .targets = &.{ 2, 1, 26, 6, 27 } },
        .ResolutionScope => .{ .bits = 2, .targets = &.{ 0, 26, 35, 1 } },
        .HasSemantics => .{ .bits = 1, .targets = &.{ 20, 23 } },
        .MethodDefOrRef => .{ .bits = 1, .targets = &.{ 6, 10 } },
        .MemberForwarded => .{ .bits = 1, .targets = &.{ 4, 6 } },
        .TypeOrMethodDef => .{ .bits = 1, .targets = &.{ 2, 6 } },
    };
}

fn readU16At(d: []const u8, o: usize) Error!u16 {
    if (o + 2 > d.len) return error.Truncated;
    return std.mem.readInt(u16, d[o..][0..2], .little);
}
fn readU32At(d: []const u8, o: usize) Error!u32 {
    if (o + 4 > d.len) return error.Truncated;
    return std.mem.readInt(u32, d[o..][0..4], .little);
}
fn readU64At(d: []const u8, o: usize) Error!u64 {
    if (o + 8 > d.len) return error.Truncated;
    return std.mem.readInt(u64, d[o..][0..8], .little);
}

pub const Section = struct {
    vaddr: u32,
    vsize: u32,
    raw_ptr: u32,
    raw_size: u32,
};

pub const Reader = struct {
    data: []const u8,
    sections: []Section,
    md_root: usize,
    streams: std.StringHashMapUnmanaged(Stream) = .empty,
    heap_sizes: u8 = 0,
    str_idx_size: u8 = 2,
    guid_idx_size: u8 = 2,
    blob_idx_size: u8 = 2,
    rows: [table_count]u32 = @splat(0),
    row_size: [table_count]u32 = @splat(0),
    table_offset: [table_count]usize = @splat(0),
    table_data_end: usize = 0,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, data: []const u8) Error!Reader {
        var self = Reader{
            .data = data,
            .sections = &.{},
            .md_root = 0,
            .allocator = allocator,
        };

        const pe = try readU32At(data, 0x3c);
        if (pe + 24 > data.len or !std.mem.eql(u8, data[pe..][0..4], "PE\x00\x00"))
            return error.InvalidPe;
        const nsec = try readU16At(data, pe + 6);
        const opt_size = try readU16At(data, pe + 20);
        const opt = pe + 24;
        const magic = try readU16At(data, opt);
        // PE32: NumberOfRvaAndSizes at opt+92, data directory at opt+96.
        // PE32+: opt+108 / opt+112. WinMD is PE32 (verified).
        const dd = opt + (if (magic == 0x10b) @as(usize, 96) else 112);
        const cli_rva = try readU32At(data, dd + 14 * 8);

        const sec_base = opt + opt_size;
        const secs = try allocator.alloc(Section, nsec);
        for (secs, 0..) |*s, i| {
            // IMAGE_SECTION_HEADER: name(8) VirtualSize(+8) VirtualAddress(+12)
            // SizeOfRawData(+16) PointerToRawData(+20)
            const o = sec_base + i * 40;
            if (o + 40 > data.len) return error.Truncated;
            s.vsize = try readU32At(data, o + 8);
            s.vaddr = try readU32At(data, o + 12);
            s.raw_size = try readU32At(data, o + 16);
            s.raw_ptr = try readU32At(data, o + 20);
        }
        self.sections = secs;

        const cli = self.rvaToOffset(cli_rva) orelse return error.InvalidCli;
        // CLI header: cb(4) major(2) minor(2) MetaData RVA(4) size(4) ...
        const md_rva = try readU32At(data, cli + 8);
        self.md_root = self.rvaToOffset(md_rva) orelse return error.InvalidMetadataRoot;
        if (self.md_root + 4 > data.len or !std.mem.eql(u8, data[self.md_root..][0..4], "BSJB"))
            return error.InvalidMetadataRoot;

        // BSJB root: signature(4) major(2) minor(2) reserved(4) length(4)
        // version-string(length) flags(2) streams(2) ...
        var p = self.md_root + 4;
        p += 4; // major, minor
        const vlen = try readU32At(data, p + 4); // length at md_root+12
        p += 8 + vlen; // reserved(4) + version string -> md_root+16+vlen
        p += 2; // flags
        const nstreams = try readU16At(data, p);
        p += 2;
        for (0..nstreams) |_| {
            const off = try readU32At(data, p);
            const size = try readU32At(data, p + 4);
            p += 8;
            const end = std.mem.indexOfScalarPos(u8, data, p, 0) orelse return error.Truncated;
            const name = data[p..end];
            p = (end + 1 + 3) & ~@as(usize, 3);
            try self.streams.put(allocator, try allocator.dupe(u8, name), .{
                .offset = self.md_root + off,
                .size = size,
            });
        }

        try self.parseTables();
        return self;
    }

    fn rvaToOffset(self: *const Reader, rva: u32) ?usize {
        for (self.sections) |s| {
            const span = @max(s.vsize, s.raw_size);
            if (rva >= s.vaddr and rva < s.vaddr + span)
                return s.raw_ptr + (rva - s.vaddr);
        }
        return null;
    }

    pub fn stream(self: *const Reader, name: []const u8) Error!Stream {
        return self.streams.get(name) orelse error.MissingStream;
    }

    fn parseTables(self: *Reader) Error!void {
        const t = try self.stream("#~");
        var p = t.offset;
        p += 4; // reserved
        p += 2; // major, minor
        self.heap_sizes = self.data[p];
        p += 1;
        p += 1; // reserved
        const valid = try readU64At(self.data, p);
        p += 8;
        _ = try readU64At(self.data, p); // sorted
        p += 8;
        for (0..table_count) |i| {
            if ((valid >> @intCast(i)) & 1 != 0) {
                self.rows[i] = try readU32At(self.data, p);
                p += 4;
            }
        }
        self.str_idx_size = if (self.heap_sizes & 1 != 0) 4 else 2;
        self.guid_idx_size = if (self.heap_sizes & 2 != 0) 4 else 2;
        self.blob_idx_size = if (self.heap_sizes & 4 != 0) 4 else 2;

        for (0..table_count) |i| {
            if (self.rows[i] == 0) continue;
            self.row_size[i] = try self.computeRowSize(@intCast(i));
            self.table_offset[i] = p;
            p += self.row_size[i] * self.rows[i];
        }
        self.table_data_end = p;
    }

    fn tableIndexSize(self: *const Reader, table: u8) u8 {
        return if (self.rows[table] >= (1 << 16)) 4 else 2;
    }

    fn codedIndexSize(self: *const Reader, tag: Tag) u8 {
        const info = tagTargets(tag);
        var max_rows: u32 = 0;
        for (info.targets) |t| {
            if (t) |id| max_rows = @max(max_rows, self.rows[id]);
        }
        const threshold: u32 = @as(u32, 1) << @intCast(@as(u8, 16) - @as(u8, info.bits));
        return if (max_rows >= threshold) 4 else 2;
    }

    /// Row byte size for the tables we consume. Unknown tables are an error,
    /// never a silent wrong offset (R-03).
    fn computeRowSize(self: *const Reader, tid: u8) Error!u32 {
        const rs = struct {
            fn of(r: *const Reader, t: u8) u32 {
                return r.tableIndexSize(t);
            }
        }.of;
        const si: u32 = self.str_idx_size;
        const gi: u32 = self.guid_idx_size;
        const bi: u32 = self.blob_idx_size;
        const ci = struct {
            fn of(r: *const Reader, t: Tag) u32 {
                return r.codedIndexSize(t);
            }
        }.of;
        return switch (tid) {
            0x00 => 2 + si + gi * 3, // Module
            0x01 => ci(self, .ResolutionScope) + si * 2, // TypeRef
            0x02 => 4 + si * 2 + ci(self, .TypeDefOrRef) + rs(self, 4) + rs(self, 6), // TypeDef
            0x04 => 2 + si + bi, // Field
            0x06 => 4 + 2 + 2 + si + bi + rs(self, 8), // MethodDef
            0x08 => 2 + 2 + si, // Param
            0x09 => rs(self, 2) + ci(self, .TypeDefOrRef), // InterfaceImpl
            0x0A => ci(self, .MemberRefParent) + si + bi, // MemberRef
            0x0B => 2 + ci(self, .HasConstant) + bi, // Constant
            0x0C => ci(self, .HasCustomAttribute) + ci(self, .CustomAttributeType) + bi, // CustomAttribute
            0x0F => 2 + 4 + rs(self, 2), // ClassLayout
            0x11 => bi, // StandAloneSig
            0x12 => rs(self, 2) + rs(self, 20), // EventMap
            0x14 => 2 + si + ci(self, .TypeDefOrRef), // Event
            0x15 => rs(self, 2) + rs(self, 23), // PropertyMap
            0x17 => 2 + si + bi, // Property
            0x18 => 2 + rs(self, 6) + ci(self, .HasSemantics), // MethodSemantics
            0x19 => rs(self, 2) + ci(self, .MethodDefOrRef) * 2, // MethodImpl
            0x1A => si, // ModuleRef
            0x1B => bi, // TypeSpec
            0x1C => ci(self, .MemberForwarded) + si + rs(self, 26), // ImplMap
            0x1D => 4 + rs(self, 4), // FieldRVA
            0x20 => 4 + 4 * 2 + 4 + bi + si * 2, // Assembly: HashAlgId(4)+Version(4×u16)+Flags(4)+PublicKey(blob)+Name+Culture
            0x23 => 2 * 4 + bi + si * 3 + bi, // AssemblyRef
            0x26 => 4 + si + bi, // File
            0x27 => 4 + 4 + si + si + ci(self, .Implementation), // ExportedType
            0x28 => 4 + 4 + si + ci(self, .Implementation), // ManifestResource
            0x29 => rs(self, 2) * 2, // NestedClass
            0x2A => 2 + 2 + ci(self, .TypeOrMethodDef) + si, // GenericParam
            0x2B => ci(self, .MethodDefOrRef) + bi, // MethodSpec
            0x2C => rs(self, 42) + ci(self, .TypeDefOrRef), // GenericParamConstraint
            else => error.UnsupportedTable,
        };
    }

    pub fn rowOffset(self: *const Reader, tid: u8, rid: u32) Error!usize {
        if (tid >= table_count or rid == 0 or rid > self.rows[tid]) return error.Truncated;
        return self.table_offset[tid] + (@as(usize, rid) - 1) * self.row_size[tid];
    }

    pub fn row(self: *const Reader, tid: u8, rid: u32) Error!Cursor {
        return .{ .r = self, .p = try self.rowOffset(tid, rid) };
    }

    pub const Cursor = struct {
        r: *const Reader,
        p: usize,

        pub fn readU16(c: *Cursor) Error!u16 {
            const v = try readU16At(c.r.data, c.p);
            c.p += 2;
            return v;
        }
        pub fn readU32(c: *Cursor) Error!u32 {
            const v = try readU32At(c.r.data, c.p);
            c.p += 4;
            return v;
        }
        pub fn tableIndex(c: *Cursor, table: u8) Error!u32 {
            return c.raw(c.r.tableIndexSize(table));
        }
        pub fn string(c: *Cursor) Error![]const u8 {
            const idx = try c.raw(c.r.str_idx_size);
            return c.r.stringAt(idx);
        }
        pub fn guidIndex(c: *Cursor) Error!u32 {
            return c.raw(c.r.guid_idx_size);
        }
        pub fn blobIndex(c: *Cursor) Error!u32 {
            return c.raw(c.r.blob_idx_size);
        }
        pub fn coded(c: *Cursor, tag: Tag) Error!u32 {
            return c.raw(c.r.codedIndexSize(tag));
        }
        fn raw(c: *Cursor, size: u8) Error!u32 {
            const v: u32 = switch (size) {
                2 => @as(u32, try readU16At(c.r.data, c.p)),
                4 => try readU32At(c.r.data, c.p),
                else => unreachable,
            };
            c.p += size;
            return v;
        }
    };

    pub fn stringAt(self: *const Reader, idx: u32) Error![]const u8 {
        const s = (try self.stream("#Strings")).offset + idx;
        if (s >= self.data.len) return error.Truncated;
        const end = std.mem.indexOfScalarPos(u8, self.data, s, 0) orelse return error.Truncated;
        return self.data[s..end];
    }

    /// Decompress a #Blob heap entry (ECMA-335 II.23.2 blob length encoding).
    pub fn blobAt(self: *const Reader, idx: u32) Error![]const u8 {
        const base = (try self.stream("#Blob")).offset + idx;
        if (base >= self.data.len) return error.InvalidBlob;
        const first = self.data[base];
        var len: usize = 0;
        var p: usize = base;
        if (first & 0x80 == 0) {
            len = first;
            p += 1;
        } else if (first & 0xC0 == 0x80) {
            if (p + 2 > self.data.len) return error.InvalidBlob;
            len = (@as(usize, first & 0x3f) << 8) | self.data[p + 1];
            p += 2;
        } else if (first & 0xE0 == 0xC0) {
            if (p + 4 > self.data.len) return error.InvalidBlob;
            len = (@as(usize, first & 0x1f) << 24) |
                (@as(usize, self.data[p + 1]) << 16) |
                (@as(usize, self.data[p + 2]) << 8) |
                self.data[p + 3];
            p += 4;
        } else return error.InvalidBlob;
        if (p + len > self.data.len) return error.InvalidBlob;
        return self.data[p .. p + len];
    }

    /// Decode a coded index into (table id, rid). Returns null for unused tags.
    pub fn decodeTag(tag: Tag, value: u32) ?struct { table: u8, rid: u32 } {
        const info = tagTargets(tag);
        const sel: usize = @intCast(value & ((@as(u32, 1) << @intCast(info.bits)) - 1));
        if (sel >= info.targets.len) return null;
        const t = info.targets[sel] orelse return null;
        return .{ .table = t, .rid = value >> @intCast(info.bits) };
    }
};

// --------------------------------------------------------------------- tests

test "decodeTag maps HasCustomAttribute tag 3 to TypeDef" {
    const d = Reader.decodeTag(.HasCustomAttribute, (6 << 5) | 3).?;
    try std.testing.expectEqual(@as(u8, 2), d.table);
    try std.testing.expectEqual(@as(u32, 6), d.rid);
}
