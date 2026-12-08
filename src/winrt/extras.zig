//! Hand-written COM interfaces that are NOT in WinMD.
//!
//! The generator only reads WinRT metadata. Plain COM interfaces such as
//! `IWindowNative` live in the WinAppSDK C++ headers (`microsoft.ui.xaml.window.h`)
//! and have no GuidAttribute row, so they cannot be produced by `zig build gen`.
//! This module is the single home for them (R-09).

const std = @import("std");
const w = @import("win32");
const abi = @import("abi.zig");

/// `IWindowNative` — retrieve the HWND behind a `Microsoft.UI.Xaml.Window`.
///
/// IID source (R-09 requires an explicit citation):
///   * Microsoft Learn, "IWindowNative interface":
///       https://learn.microsoft.com/en-us/windows/apps/winui/reference/iwindownative
///   * windows-rs / naui-winui3 native.rs:
///       define_interface!(IWindowNative, IWindowNative_Vtbl,
///                        0xeecdbf0e_bae9_4cb6_a68e_9598e1cb57bb)
/// It derives from `IUnknown` (NOT `IInspectable`) and has a single method.
pub const IID_IWindowNative = abi.Guid.initString("eecdbf0e-bae9-4cb6-a68e-9598e1cb57bb");

pub const IWindowNative_Vtbl = extern struct {
    base: abi.IUnknown_Vtbl,
    get_WindowHandle: *const fn (self: *anyopaque, hwnd: *w.foundation.HWND) callconv(.winapi) abi.HRESULT,
};

pub const IWindowNative = abi.ComPtr(IWindowNative_Vtbl);

test "IWindowNative layout: IUnknown base + one method slot" {
    try std.testing.expectEqual(@as(usize, 4 * @sizeOf(usize)), @sizeOf(IWindowNative_Vtbl));
    try std.testing.expectEqual(@as(usize, 3 * @sizeOf(usize)), @offsetOf(IWindowNative_Vtbl, "get_WindowHandle"));
}
