//! Compile-time derivation of parameterized WinRT interface/delegate IIDs.
//!
//! These IIDs are not static GUIDs in the WinMD — they are derived from the
//! signature string exactly like `windows-core`'s `GUID::from_signature`
//! (RFC 4122 v5-style SHA-1 over a fixed namespace GUID + the signature text).
//! Used for `TypedEventHandler<IInspectable, ...>` such as `Window.Closed`.

const std = @import("std");
const abi = @import("abi.zig");

pub const Guid = abi.Guid;

/// Namespace GUID used by every Windows projection for derived IIDs
/// (`GUID::from_signature` prefix in windows-core).
const namespace_guid = [16]u8{
    0x11, 0xf4, 0x7a, 0xd5, 0x7b, 0x73, 0x42, 0xc0,
    0xab, 0xae, 0x87, 0x8b, 0x1e, 0x16, 0xad, 0xee,
};

/// Compute the IID of a parameterized interface/delegate from its WinRT
/// signature string, matching `windows_core::GUID::from_signature`.
pub fn fromSignature(sig: []const u8) Guid {
    @setEvalBranchQuota(100_000);
    var hash: [20]u8 = undefined;
    var h = std.crypto.hash.Sha1.init(.{});
    h.update(&namespace_guid);
    h.update(sig);
    h.final(&hash);

    // windows-core: data1/data2/data3 are big-endian reads of the digest,
    // then converted to the GUID's little-endian wire form via from_values.
    const d1 = std.mem.readInt(u32, hash[0..4], .big);
    const d2 = std.mem.readInt(u16, hash[4..6], .big);
    var d3 = std.mem.readInt(u16, hash[6..8], .big);
    d3 = (d3 & 0x0fff) | (5 << 12); // version 5
    var d4: [8]u8 = undefined;
    @memcpy(&d4, hash[8..16]);
    d4[0] = (d4[0] & 0x3f) | 0x80; // variant 10xx

    // zigwin32's Guid is an extern union with .Ints {a,b,c,d} / .Bytes.
    return .{ .Ints = .{
        .a = d1,
        .b = d2,
        .c = d3,
        .d = d4,
    } };
}

/// IID for `TypedEventHandler<IInspectable, Microsoft.UI.Xaml.WindowEventArgs>`
/// — the handler type expected by `IWindow.add_Closed`.
/// Signature (windows-core):
///   pinterface({9de1c534-6ae1-11e0-84e1-18a905bcc53f};cinterface(IInspectable);rc(Microsoft.UI.Xaml.WindowEventArgs;{1140827c-fe0a-5268-bc2b-f4492c2ccb49}))
pub const IID_TypedEventHandler_WindowClosed = fromSignature(
    "pinterface({9de1c534-6ae1-11e0-84e1-18a905bcc53f};cinterface(IInspectable);rc(Microsoft.UI.Xaml.WindowEventArgs;{1140827c-fe0a-5268-bc2b-f4492c2ccb49}))",
);

/// IID for `TypedEventHandler<IInspectable, Microsoft.UI.Xaml.WindowSizeChangedEventArgs>`
/// — the handler type expected by `IWindow.add_SizeChanged` (runtime/window_size.zig).
/// IWindowSizeChangedEventArgs' IID (542f6f2c-… ) was extracted from the pinned
/// WinMD (Microsoft.UI.Xaml.winmd 2.6.5.0) GuidAttribute via gen/model.zig; the
/// runtime class WindowSizeChangedEventArgs has no GuidAttribute, so — exactly
/// as for Closed — its default-interface IID goes into `rc(...)`. Signature
/// derivation is identical to the Closed delegate (cross-checked with Python
/// hashlib 2026-11-20: swapping in the args IID yields 5ac3fe68-…).
pub const IID_TypedEventHandler_WindowSizeChanged = fromSignature(
    "pinterface({9de1c534-6ae1-11e0-84e1-18a905bcc53f};cinterface(IInspectable);rc(Microsoft.UI.Xaml.WindowSizeChangedEventArgs;{542f6f2c-4b64-5c72-a7a5-3a7e0664b8ff}))",
);

test "fromSignature: SHA-1 namespace derivation matches RFC layout" {
    const g = IID_TypedEventHandler_WindowClosed;
    // Version nibble of Ints.c must be 5 (SHA-1 name-based UUID).
    try std.testing.expectEqual(@as(u16, 5), (g.Ints.c >> 12) & 0xf);
    // Variant bits of Ints.d[0] must be 10xx.
    try std.testing.expectEqual(@as(u8, 0x80), g.Ints.d[0] & 0xc0);
}

test "IID_TypedEventHandler_WindowClosed exact value" {
    // Cross-validated 2026-11-16 with Python hashlib against the windows-core
    // ConstBuffer byte string for TypedEventHandler<IInspectable,
    // WindowEventArgs> (verified byte-identical to the literal above, and the
    // IWindowEventArgs IID 0x1140827c... matches windows-rs bindings.rs).
    const expected = Guid.initString("2a954d28-7f8b-5479-8ce9-900424a0409f");
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(&IID_TypedEventHandler_WindowClosed));
}

test "IID_TypedEventHandler_WindowSizeChanged exact value" {
    // Cross-validated 2026-11-20 with Python hashlib: same SHA-1 signature
    // derivation as WindowClosed, with IWindowSizeChangedEventArgs'
    // GuidAttribute IID (extracted from pinned 2.6.5.0 WinMD) in rc(...).
    const expected = Guid.initString("5ac3fe68-1312-5598-b097-5c789fe72fba");
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(&IID_TypedEventHandler_WindowSizeChanged));
}

test "Window.SizeChanged negative ABI: wrong args IID derives a different delegate IID" {
    // Negative case for the SizeChanged delegate path: putting the *base*
    // IWindowEventArgs IID (from the Closed delegate) into rc(...) instead of
    // IWindowSizeChangedEventArgs must produce a DIFFERENT IID. At runtime the
    // handler then QI-mismatches and `add_SizeChanged` rejects it (the intended
    // deliberate-failure channel, cf. high_contrast handler_candidates).
    const wrong = fromSignature(
        "pinterface({9de1c534-6ae1-11e0-84e1-18a905bcc53f};cinterface(IInspectable);rc(Microsoft.UI.Xaml.WindowSizeChangedEventArgs;{1140827c-fe0a-5268-bc2b-f4492c2ccb49}))",
    );
    try std.testing.expect(!std.mem.eql(u8, std.mem.asBytes(&wrong), std.mem.asBytes(&IID_TypedEventHandler_WindowSizeChanged)));
    // Also distinct from the Closed delegate itself (different args class name).
    try std.testing.expect(!std.mem.eql(u8, std.mem.asBytes(&wrong), std.mem.asBytes(&IID_TypedEventHandler_WindowClosed)));
}

test "ItemsView.SelectionChanged negative ABI: wrong args IID derives a different delegate IID" {
    // Deliberate-failure channel for 20 §4.1: putting a different args IID into
    // rc(...) (here the ItemInvoked args instead of SelectionChanged args) must
    // derive a DIFFERENT delegate IID. At runtime XAML QI-mismatches the handler
    // and add_SelectionChanged rejects it — i.e. a wrong delegate IID is not
    // silently accepted. Pin the correct derivation too.
    const correct = fromSignature(
        "pinterface({9de1c534-6ae1-11e0-84e1-18a905bcc53f};rc(Microsoft.UI.Xaml.Controls.ItemsView;{bbb195d8-6a7f-5a42-9866-25fd5a4473ab});rc(Microsoft.UI.Xaml.Controls.ItemsViewSelectionChangedEventArgs;{9cd1690f-6c9d-543c-82f2-30cd37d765b3}))",
    );
    const wrong = fromSignature(
        "pinterface({9de1c534-6ae1-11e0-84e1-18a905bcc53f};rc(Microsoft.UI.Xaml.Controls.ItemsView;{bbb195d8-6a7f-5a42-9866-25fd5a4473ab});rc(Microsoft.UI.Xaml.Controls.ItemsViewItemInvokedEventArgs;{5a2386e8-15b8-5f25-874b-7912f633ce21}))",
    );
    try std.testing.expect(!std.mem.eql(u8, std.mem.asBytes(&wrong), std.mem.asBytes(&correct)));
    const expected = abi.Guid.initString("1f3f8c10-41be-574a-9fdc-2210f0d9d0fc");
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(&correct));
}
