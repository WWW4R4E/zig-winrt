//! WinRT / COM ABI core.
//!
//! Reuses the exact primitive types from `zigwin32` so every declaration uses
//! the same layout and `callconv(.winapi)` convention as the generated Win32
//! bindings. No XAML/WinAppSDK dependency at this layer.

const std = @import("std");
const w = @import("win32");
const log = @import("../log.zig");

// ----------------------------------------------------------------- primitives
pub const Guid = w.zig.Guid;
pub const HRESULT = w.zig.HRESULT;
pub const HSTRING = w.system.win_rt.HSTRING;
pub const IID_IInspectable = w.system.win_rt.IID_IInspectable;
pub const TrustLevel = w.system.win_rt.TrustLevel;

pub const S_OK: u32 = 0;
pub const S_FALSE: u32 = 1;
pub const E_NOINTERFACE: u32 = 0x80004002;
pub const E_FAIL: u32 = 0x80004005;
pub const REGDB_E_CLASSNOTREG: u32 = 0x80040154;
pub const RPC_E_CHANGED_MODE: u32 = 0x80010106;
pub const E_INVALIDARG: u32 = 0x80070057;

/// HRESULT is a `packed struct(u32)` in zigwin32; get its integer form.
pub inline fn hrBits(hr: HRESULT) u32 {
    return @bitCast(hr);
}

pub fn hrFromBits(bits: u32) HRESULT {
    return @bitCast(bits);
}

pub const Error = error{
    WinRtFailed,
    ClassNotRegistered,
    NoInterface,
    InvalidArgument,
    ChangedMode,
    OutOfMemory,
};

/// Convert a WinRT HRESULT into a Zig error, preserving the numeric code for
/// diagnostics via `lastHresult()`.
threadlocal var last_hr_tls: u32 = S_OK;

pub fn lastHresult() u32 {
    return last_hr_tls;
}

pub fn check(hr: HRESULT) Error!void {
    const bits = hrBits(hr);
    last_hr_tls = bits;
    if (bits == S_OK or bits == S_FALSE) return;
    return switch (bits) {
        REGDB_E_CLASSNOTREG => error.ClassNotRegistered,
        E_NOINTERFACE => error.NoInterface,
        E_INVALIDARG => error.InvalidArgument,
        RPC_E_CHANGED_MODE => error.ChangedMode,
        else => error.WinRtFailed,
    };
}

/// Contextual variant used by activation code so failures name the class.
pub fn checkWith(hr: HRESULT, what: []const u8) Error!void {
    check(hr) catch |e| {
        log.err("WinRT failure in {s}: HRESULT=0x{X:0>8}\n", .{ what, hrBits(hr) });
        return e;
    };
}

// ------------------------------------------------------------------- vtables
pub const IUnknown_Vtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, *const Guid, **anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*anyopaque) callconv(.winapi) u32,
    Release: *const fn (*anyopaque) callconv(.winapi) u32,
};

pub const IInspectable_Vtbl = extern struct {
    base: IUnknown_Vtbl,
    GetIids: *const fn (*anyopaque, ?*u32, [*]?*Guid) callconv(.winapi) HRESULT,
    GetRuntimeClassName: *const fn (*anyopaque, *?HSTRING) callconv(.winapi) HRESULT,
    GetTrustLevel: *const fn (*anyopaque, *?TrustLevel) callconv(.winapi) HRESULT,
};

/// COM interface pointer with explicit lifetime management.
///
/// Zig has no RAII: every `clone()` must be paired with `deinit()`, typically
/// via `defer`. Debug builds assert that calls happen on the thread that
/// created the object (XAML objects are STA-affine; R-06).
pub fn ComPtr(comptime Vtbl: type) type {
    return struct {
        const Self = @This();
        ptr: *anyopaque,
        vtbl: *const Vtbl,
        owner_thread: u32 = 0,

        /// `ptr` is a COM interface pointer: its first machine word is the
        /// vtable pointer. Dereference once to get the actual Vtbl.
        pub fn init(ptr: *anyopaque, owner_thread: u32) Self {
            const vtable_slot: *const *const Vtbl = @ptrCast(@alignCast(ptr));
            return .{ .ptr = ptr, .vtbl = vtable_slot.*, .owner_thread = owner_thread };
        }

        pub fn deinit(self: *Self) void {
            self.assertThread();
            // Every WinRT/COM interface starts with the three IUnknown slots,
            // whether Vtbl has a `base` field of IUnknown_Vtbl (our own) or
            // IInspectable_Vtbl (generated bindings).
            const unknown: *const IUnknown_Vtbl = @ptrCast(self.vtbl);
            _ = unknown.Release(self.ptr);
            self.* = undefined;
        }

        pub fn clone(self: Self) Self {
            self.assertThread();
            const unknown: *const IUnknown_Vtbl = @ptrCast(self.vtbl);
            _ = unknown.AddRef(self.ptr);
            return self;
        }

        pub fn query(self: Self, iid: *const Guid, comptime U: type) Error!ComPtr(U) {
            self.assertThread();
            var out: *anyopaque = undefined;
            const unknown: *const IUnknown_Vtbl = @ptrCast(self.vtbl);
            try check(unknown.QueryInterface(self.ptr, iid, &out));
            return ComPtr(U).init(out, self.owner_thread);
        }

        /// Cast to `IInspectable` (the universal WinRT base interface).
        pub fn asInspectable(self: Self) Error!ComPtr(IInspectable_Vtbl) {
            return self.query(IID_IInspectable, IInspectable_Vtbl);
        }

        /// Direct vtable access. Call sites use:
        ///   `try check(ptr.vtbl.SomeMethod(ptr.ptr, args...));`
        /// (Zig has no uniform way to forward an arbitrary tuple through a
        /// generated function pointer while preserving HRESULT diagnostics.)
        pub inline fn raw(self: Self) *anyopaque {
            self.assertThread();
            return self.ptr;
        }

        inline fn assertThread(self: Self) void {
            if (comptime std.debug.runtime_safety) {
                if (self.owner_thread != 0 and self.owner_thread != currentThreadId()) {
                    std.debug.panic(
                        "ComPtr accessed from thread {d}, owned by {d} (XAML objects are STA-affine)",
                        .{ currentThreadId(), self.owner_thread },
                    );
                }
            }
        }

        pub fn isNull(self: Self) bool {
            return @intFromPtr(self.ptr) == 0;
        }
    };
}

pub fn currentThreadId() u32 {
    return w.kernel32.GetCurrentThreadId();
}

// --------------------------------------------------------------------- tests
test "check maps known HRESULTs" {
    try check(hrFromBits(S_OK));
    try std.testing.expectError(error.ClassNotRegistered, check(hrFromBits(REGDB_E_CLASSNOTREG)));
    try std.testing.expectError(error.NoInterface, check(hrFromBits(E_NOINTERFACE)));
    try std.testing.expectError(error.WinRtFailed, check(hrFromBits(E_FAIL)));
}

test "vtable layouts match COM" {
    try std.testing.expectEqual(@as(usize, 3 * @sizeOf(usize)), @sizeOf(IUnknown_Vtbl));
    try std.testing.expectEqual(@as(usize, 6 * @sizeOf(usize)), @sizeOf(IInspectable_Vtbl));
}
