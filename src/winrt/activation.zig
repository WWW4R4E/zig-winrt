//! WinRT activation: apartment init and activation-factory lookup.
//!
//! Uses zigwin32's `api-ms-win-core-winrt-*` bindings directly. Class ids are
//! UTF-16 HSTRINGs (see hstring.zig). No WinAppSDK dependency at this layer.

const std = @import("std");
const w = @import("win32");
const abi = @import("abi.zig");
const hstring = @import("hstring.zig");
const check = abi.check;
const checkWith = abi.checkWith;

const core = w.api_ms_win.core_winrt;

pub fn initialize(_: std.mem.Allocator) !void {
    const hr = core.RoInitialize(w.system.win_rt.RO_INIT_MULTITHREADED);
    // RPC_E_CHANGED_MODE means the thread already joined a different apartment;
    // checkWith surfaces it as error.ChangedMode.
    try checkWith(hr, "RoInitialize(RO_INIT_MULTITHREADED)");
}

pub fn uninitialize() void {
    core.RoUninitialize();
}

/// Worker-thread apartment init for `spawnBackground` (runtime/dispatcher.zig
/// consumers). The completion path calls `DispatcherQueue.TryEnqueue`, a COM
/// method: calling it from a thread with no apartment crashes inside combase
/// (observed as a segfault in TryEnqueue on 2026-11-17). An MTA apartment is
/// the correct choice — the worker never touches XAML objects, so it must not
/// join the UI thread's STA.
pub fn initApartmentForWorker() void {
    // S_FALSE / RPC_E_CHANGED_MODE both mean "already initialized some way" —
    // either is fine for a worker that only calls TryEnqueue, so discard the HR.
    _ = core.RoInitialize(w.system.win_rt.RO_INIT_MULTITHREADED);
}

/// Balance `initApartmentForWorker` on the same thread.
pub fn uninitializeApartmentForWorker() void {
    core.RoUninitialize();
}

/// Look up a WinRT activation factory by runtime class name.
///
/// `class_id` is a fully-qualified WinRT name such as
/// "Windows.Foundation.Uri" or "Microsoft.UI.Xaml.Controls.Button".
/// The returned ComPtr owns one reference; call `deinit()`.
pub fn activationFactory(
    allocator: std.mem.Allocator,
    class_id: []const u8,
    iid: *const abi.Guid,
    comptime Vtbl: type,
) !abi.ComPtr(Vtbl) {
    var hs = try hstring.HString.initUtf8(allocator, class_id);
    defer hs.deinit();

    var raw: *anyopaque = undefined;
    try checkWith(core.RoGetActivationFactory(hs.handle, iid, &raw), class_id);
    return abi.ComPtr(Vtbl).init(raw, abi.currentThreadId());
}

/// Activate a default-constructible runtime class, returning IInspectable.
/// Most XAML controls are *composable*, so prefer the generated factory's
/// `CreateInstance(base, inner, out)` instead (R-04).
pub fn activateInstance(
    allocator: std.mem.Allocator,
    class_id: []const u8,
) !abi.ComPtr(abi.IInspectable_Vtbl) {
    var hs = try hstring.HString.initUtf8(allocator, class_id);
    defer hs.deinit();

    var raw: *w.system.win_rt.IInspectable = undefined;
    try checkWith(core.RoActivateInstance(hs.handle, &raw), class_id);
    return abi.ComPtr(abi.IInspectable_Vtbl).init(@ptrCast(raw), abi.currentThreadId());
}

/// A generated composable factory's CreateInstance signature.
/// WinRT composable classes take (outer, inner, out) and return HRESULT.
pub const ComposableCreateInstance = *const fn (
    self: *anyopaque,
    outer: ?*anyopaque,
    inner: *?*anyopaque,
    out: *?*anyopaque,
) callconv(.winapi) abi.HRESULT;

/// Create a composable XAML class instance through its activation factory.
/// `inner` receives the non-delegating inner interface (needed when composing
/// Application); `out` receives the created instance.
pub fn createComposable(
    factory: anytype,
    inner: *?*anyopaque,
    out: *?*anyopaque,
) !void {
    const f = factory.vtbl.CreateInstance;
    try check(f(factory.ptr, null, inner, out));
}

