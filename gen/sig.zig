//! gen/sig.zig — shared ECMA-335 signature blob primitives.
//!
//! Decoder-only layer: reads raw bytes from WinMD MethodDef/Field signature
//! blobs; translating them to Zig types (emit.zig) or classifying manifest
//! shapes stays local to each consumer.
//!
//! Key ABI fact: WinMD MethodDefSig has NO sentinel byte after
//! ELEMENT_TYPE_VALUETYPE's coded token (20 §2.1⑥).

const std = @import("std");
const model_mod = @import("model.zig");
const Model = model_mod.Model;
const compressed_mod = @import("compressed.zig");

/// ECMA-335 element type codes found in signature blobs.
/// `sentinel` exists as a constant but is NEVER consumed after ELEMENT_TYPE_VALUETYPE
/// in WinMD MethodDefSig — see `readCodedToken` / 20 §2.1⑥.
pub const Element = enum(u8) {
    end = 0x00,
    void_ = 0x01,
    boolean = 0x02,
    char_ = 0x03,
    i1 = 0x04,
    u1 = 0x05,
    i2 = 0x06,
    u2 = 0x07,
    i4 = 0x08,
    u4 = 0x09,
    i8 = 0x0a,
    u8 = 0x0b,
    r4 = 0x0c,
    r8 = 0x0d,
    string = 0x0e,
    ptr = 0x0f,
    byref = 0x10,
    valuetype = 0x11,
    class_ = 0x12,
    var_ = 0x13,
    array = 0x14,
    genericinst = 0x15,
    typedbyref = 0x16,
    i = 0x18,
    u = 0x19,
    object = 0x1c,
    szarray = 0x1d,
    cmod_reqd = 0x1f,
    cmod_opt = 0x20,
    internal = 0x21,
    modifier = 0x40,
    sentinel = 0x41,
    pinned = 0x45,
    _,
};

/// A byte cursor over a signature blob. All decoders share these primitives.
pub const Cursor = struct {
    blob: []const u8,
    p: usize = 0,

    /// One byte with bounds check; null on out-of-bounds.
    pub fn byte(c: *Cursor) ?u8 {
        if (c.p >= c.blob.len) return null;
        const v = c.blob[c.p];
        c.p += 1;
        return v;
    }

    /// Compressed unsigned integer (ECMA-335 II.23.2): 1/2/4-byte forms.
    /// Bounds-checked per byte (correct p+4 semantics; no p+5 off-by-one).
    pub fn compressed(c: *Cursor) ?u32 {
        return compressed_mod.read(c.blob, &c.p);
    }
};

/// Decoded MethodDefSig / field-sig header.
pub const MethodHeader = struct {
    has_this: bool,
    explicit_this: bool,
    generic: bool,
    param_count: u32,
};

/// Read the MethodDefSig calling-convention byte + optional generic count +
/// param count. `c.p` ends at the return-type byte on success.
pub fn methodHeader(c: *Cursor) ?MethodHeader {
    const cc = c.byte() orelse return null;
    const generic = cc & 0x10 != 0;
    if (generic) _ = c.compressed() orelse return null;
    const param_count = c.compressed() orelse return null;
    return .{
        .has_this = cc & 0x20 != 0,
        .explicit_this = cc & 0x40 != 0,
        .generic = generic,
        .param_count = param_count,
    };
}

/// Return element byte of a MethodDefSig (the byte right after the header).
pub fn returnElementByte(sig: []const u8) ?u8 {
    var c = Cursor{ .blob = sig };
    _ = methodHeader(&c) orelse return null;
    return c.byte();
}

/// A coded TypeDefOrRef token: low 2 bits = table tag, upper bits = rid.
pub const CodedToken = struct {
    tag: u32,
    rid: u32,
};

/// Read exactly one compressed coded token from `c`.
///
/// IMPORTANT (20 §2.1⑥): after ELEMENT_TYPE_VALUETYPE (0x11), the token follows
/// DIRECTLY — there is NO separate sentinel byte. Do NOT consume 0x00 / 0x41
/// here; that mistake made all enum projections fail in the past.
pub fn readCodedToken(c: *Cursor) ?CodedToken {
    const tok = c.compressed() orelse return null;
    return .{ .tag = tok & 3, .rid = tok >> 2 };
}

/// Convenience: header + expect 0x11 at return position + read the VALUETYPE
/// coded token. Returns null if the return type is not a real WinRTVALUETYPE.
pub fn valuetypeToken(sig: []const u8) ?CodedToken {
    var c = Cursor{ .blob = sig };
    _ = methodHeader(&c) orelse return null;
    const elem = c.byte() orelse return null;
    if (elem != @intFromEnum(Element.valuetype)) return null;
    return readCodedToken(&c);
}

/// Skip CMOD_REQD / CMOD_OPT custom modifiers plus their tokens.
pub fn skipCustomMods(c: *Cursor) ?void {
    while (c.p < c.blob.len) {
        const b = c.blob[c.p];
        if (b == @intFromEnum(Element.cmod_reqd) or b == @intFromEnum(Element.cmod_opt)) {
            c.p += 1;
            _ = c.compressed() orelse return null;
        } else break;
    }
    return;
}

/// Resolve a coded token to a full type name in one model.
/// tag 0 = TypeDef (`types[rid-1].full`), tag 1 = TypeRef (`typeRefName`),
/// tag 2 (TypeSpec) / tag 3 = null. Callers decide their own `orelse` fallback
/// (emit.zig → "anyopaque"; controls/probe → null).
pub fn resolveCodedToken(m: *const Model, tok: CodedToken) ?[]const u8 {
    if (tok.rid == 0) return null;
    return switch (tok.tag) {
        0 => if (tok.rid <= m.types.len) m.types[tok.rid - 1].full else null,
        1 => m.typeRefName(tok.rid),
        else => null,
    };
}

test "compressed integers: 1/2/4-byte forms and bounds" {
    // 1-byte
    {
        var c = Cursor{ .blob = &.{0x05} };
        try std.testing.expectEqual(@as(u32, 5), c.compressed().?);
        try std.testing.expectEqual(@as(usize, 1), c.p);
    }
    // 2-byte: 0x80 | (hi<<8 | lo); value 0x123 -> 0x81 0x23
    {
        const blob = [_]u8{ 0x81, 0x23 };
        var c = Cursor{ .blob = &blob };
        try std.testing.expectEqual(@as(u32, 0x123), c.compressed().?);
        try std.testing.expectEqual(@as(usize, 2), c.p);
    }
    // 4-byte: 0xC0 | (v>>24) then 3 bytes; value 0x1234567 -> 0xC1 0x23 0x45 0x67
    {
        const blob = [_]u8{ 0xC1, 0x23, 0x45, 0x67 };
        var c = Cursor{ .blob = &blob };
        try std.testing.expectEqual(@as(u32, 0x1234567), c.compressed().?);
        try std.testing.expectEqual(@as(usize, 4), c.p);
    }
    // truncated 4-byte form must fail, not read OOB
    {
        const blob = [_]u8{ 0xC1, 0x23 };
        var c = Cursor{ .blob = &blob };
        try std.testing.expect(c.compressed() == null);
    }
}

test "methodHeader on IButton.put_Flyout (20 01 01 12 88 e9)" {
    const blob = [_]u8{ 0x20, 0x01, 0x01, 0x12, 0x88, 0xe9 };
    var c = Cursor{ .blob = &blob };
    const h = methodHeader(&c).?;
    try std.testing.expect(h.has_this);
    try std.testing.expect(!h.explicit_this);
    try std.testing.expect(!h.generic);
    try std.testing.expectEqual(@as(u32, 1), h.param_count);
    try std.testing.expectEqual(@as(u8, 0x01), c.byte().?); // void return
}

test "returnElementByte matches method header skip" {
    // generic method: 0x10 | HASTHIS, generic count 2, param count 0, return bool
    const blob = [_]u8{ 0x30, 0x02, 0x00, 0x02 };
    try std.testing.expectEqual(@as(u8, 0x02), returnElementByte(&blob).?);
    // too short
    try std.testing.expect(returnElementByte(&.{0x20}) == null);
}

test "valuetypeToken: no sentinel after 0x11, token at blob end" {
    // HASTHIS, 0 params, VALUETYPE(0x11), token 0x09 (tag 1, rid 2).
    // Token is the LAST byte — this is the p+5 vs p+4 case.
    const blob = [_]u8{ 0x20, 0x00, 0x11, 0x09 };
    const tok = valuetypeToken(&blob).?;
    try std.testing.expectEqual(@as(u32, 1), tok.tag);
    try std.testing.expectEqual(@as(u32, 2), tok.rid);
    // A non-VALUETYPE return does not produce a token.
    const prim = [_]u8{ 0x20, 0x00, 0x02 };
    try std.testing.expect(valuetypeToken(&prim) == null);
    // Truncated token fails loudly.
    const trunc = [_]u8{ 0x20, 0x00, 0x11 };
    try std.testing.expect(valuetypeToken(&trunc) == null);
}

test "signature decoders reject truncated / invalid blobs (negative cases)" {
    // methodHeader: empty blob and header with missing param count.
    var c = Cursor{ .blob = &.{} };
    try std.testing.expect(methodHeader(&c) == null);
    c = Cursor{ .blob = &.{0x20} }; // HASTHIS but no param count
    try std.testing.expect(methodHeader(&c) == null);
    // generic header (0x30) missing its generic arg count.
    c = Cursor{ .blob = &.{0x30} };
    try std.testing.expect(methodHeader(&c) == null);

    // returnElementByte: header-only blob has no return element byte.
    try std.testing.expect(returnElementByte(&.{ 0x20, 0x00 }) == null);
    try std.testing.expect(returnElementByte(&.{}) == null);

    // valuetypeToken: VALUETYPE marker with a truncated coded token.
    try std.testing.expect(valuetypeToken(&.{ 0x20, 0x00, 0x11, 0x80 }) == null);
}
