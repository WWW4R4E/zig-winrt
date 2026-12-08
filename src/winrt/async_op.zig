//! WinRT IAsyncOperation<T> completion bridge.
//!
//! The framework previously only fired async WinRT calls fire-and-forget
//! (`ContentDialog.ShowAsync`, see dialog_support.zig). Storage pickers and
//! Clipboard.GetTextAsync need the RESULT, delivered back on the UI thread —
//! this module provides that missing pipe.
//!
//! ## ABI facts (probed from the pinned 10.0.26100.0 Windows.winmd)
//!
//! `IAsyncOperation<T>` is a *parameterized* interface (Windows.Foundation.
//! IAsyncOperation`1, def GUID 9fc2b0bb-e446-44e2-aa61-9cab8f636af2). Its
//! vtable, after the IInspectable base, is:
//!
//!   put_Completed(AsyncOperationCompletedHandler<T>)
//!   get_Completed(*handler)
//!   GetResults(*T)
//!   ... then IAsyncInfo: get_Id/get_Status/get_ErrorCode/Cancel/Close
//!
//! We only ever call `put_Completed` and `GetResults`; `GetResults` is legal
//! from inside the completion callback (WinRT async contract), and the
//! extracted value (a path HSTRING or a lightweight result object) is not
//! XAML-affine, so re-reading it on the STA is safe.
//!
//! `AsyncOperationCompletedHandler<T>` is a WinRT delegate (derives IUnknown,
//! Invoke is slot 3) whose `Invoke(op, status)` we implement with the
//! `delegate.TypedEventHandler` factory. Its parameterized IID is derived with
//! `piid.fromSignature` exactly like WindowClosed / ThemeSettings.Changed —
//! the derivation was cross-checked with Python hashlib (same namespace) and
//! the strings below are asserted byte-for-byte at compile time.
//!
//! ## Threading
//!
//! `Invoke` may run on an arbitrary WinRT thread pool thread. It allocates a
//! pending block, posts it through the M1 DispatcherQueue (`enqueue_fn`), and
//! the STA thunk calls `GetResults` and hands the result to the caller. No COM
//! other than the enqueue happens in `Invoke`; no Zig error may cross the ABI.

const std = @import("std");
const abi = @import("abi.zig");
const piid = @import("piid.zig");
const delegate = @import("delegate.zig");
const log = @import("../log.zig");

/// IAsyncOperation<T> definition IID (Windows.Foundation.IAsyncOperation`1).
pub const def_iid_IAsyncOperation = abi.Guid.initString("9fc2b0bb-e446-44e2-aa61-9cab8f636af2");
/// AsyncOperationCompletedHandler<T> definition IID (…CompletedHandler`1).
pub const def_iid_CompletedHandler = abi.Guid.initString("fcdcf02c-e5d8-4478-915a-4d90b74b83a5");

/// Generic-type signature fragments for the T values this module supports.
/// A runtime class is `rc(FullName;{default-interface-iid})`; HSTRING is `string`.
pub const sig_PickFileResult = "rc(Microsoft.Windows.Storage.Pickers.PickFileResult;{e6f2e3d6-7bb0-5d81-9e7d-6fd35a1f25ab})";
pub const sig_PickFolderResult = "rc(Microsoft.Windows.Storage.Pickers.PickFolderResult;{6f7fd316-fe29-59d1-9343-c49cf5cde680})";
pub const sig_String = "string";

pub fn iidAsyncOperation(comptime t_sig: []const u8) abi.Guid {
    return piid.fromSignature("pinterface({9fc2b0bb-e446-44e2-aa61-9cab8f636af2};" ++ t_sig ++ ")");
}

pub fn iidCompletedHandler(comptime t_sig: []const u8) abi.Guid {
    return piid.fromSignature("pinterface({fcdcf02c-e5d8-4478-915a-4d90b74b83a5};" ++ t_sig ++ ")");
}

// Cross-checked against Python hashlib (same SHA-1 namespace as piid.zig),
// 2026-11-22. Guards against a typo in the definition IIDs / signature text.
comptime {
    if (!std.mem.eql(u8, std.mem.asBytes(&iidAsyncOperation(sig_PickFileResult)), std.mem.asBytes(&abi.Guid.initString("98316bd9-5a80-5c8a-8f99-2efbe1e70233"))))
        @compileError("IAsyncOperation<PickFileResult> IID mismatch");
    if (!std.mem.eql(u8, std.mem.asBytes(&iidCompletedHandler(sig_PickFileResult)), std.mem.asBytes(&abi.Guid.initString("4689da0a-d31d-5be4-8722-bfdb60893026"))))
        @compileError("CompletedHandler<PickFileResult> IID mismatch");
    if (!std.mem.eql(u8, std.mem.asBytes(&iidAsyncOperation(sig_PickFolderResult)), std.mem.asBytes(&abi.Guid.initString("f5ef0362-d68a-5d05-a166-fe608b68c278"))))
        @compileError("IAsyncOperation<PickFolderResult> IID mismatch");
    if (!std.mem.eql(u8, std.mem.asBytes(&iidCompletedHandler(sig_PickFolderResult)), std.mem.asBytes(&abi.Guid.initString("a429a329-573b-52b9-883f-3ccfb310f143"))))
        @compileError("CompletedHandler<PickFolderResult> IID mismatch");
    if (!std.mem.eql(u8, std.mem.asBytes(&iidAsyncOperation(sig_String)), std.mem.asBytes(&abi.Guid.initString("3e1fe603-f897-5263-b328-0806426b8a79"))))
        @compileError("IAsyncOperation<String> IID mismatch");
    if (!std.mem.eql(u8, std.mem.asBytes(&iidCompletedHandler(sig_String)), std.mem.asBytes(&abi.Guid.initString("b79a741f-7fb5-50ae-9e99-911201ec3d41"))))
        @compileError("CompletedHandler<String> IID mismatch");
}

/// Minimal IAsyncOperation<T> vtable (the prefix we touch). The full interface
/// has IAsyncInfo methods after GetResults; we never call them, so the shorter
/// struct is ABI-compatible for put_Completed / GetResults.
pub fn AsyncOperationVtbl(comptime T: type) type {
    return extern struct {
        base: abi.IInspectable_Vtbl,
        put_Completed: *const fn (self: *anyopaque, ?*anyopaque) callconv(.winapi) abi.HRESULT,
        get_Completed: *const fn (self: *anyopaque, *?*anyopaque) callconv(.winapi) abi.HRESULT,
        GetResults: *const fn (self: *anyopaque, *T) callconv(.winapi) abi.HRESULT,
    };
}

pub const AsyncStatus = enum(i32) {
    started = 0,
    completed = 1,
    canceled = 2,
    @"error" = 3,
};

/// How the completion result reaches the UI thread. Mirrors the
/// ComponentHost↔Dispatcher bridge used by high_contrast / window_size / async.
pub const Delivery = struct {
    enqueue_ctx: *anyopaque,
    enqueue_fn: *const fn (*anyopaque, *anyopaque, *const fn (*anyopaque) callconv(.c) void) bool,
    /// Runs ON the UI thread. `result` is the value read via GetResults;
    /// `status` is the operation's final AsyncStatus. Only call this while
    /// status == .completed — cancel/error are surfaced as status without a
    /// valid result.
    on_sta: *const fn (result: *anyopaque, status: AsyncStatus, user: *anyopaque) void,
    user: *anyopaque,
};

/// The generic piece: bind one IAsyncOperation<T> to a completion callback.
/// `T` is the GetResults out-parameter type (`?*anyopaque` for result objects,
/// `?abi.HSTRING` for strings). The returned Waiter owns the operation and the
/// delegate until the STA thunk runs, then frees both — callers must not keep
/// the Waiter after `on_sta`.
pub fn Waiter(comptime T: type, comptime t_sig: []const u8) type {
    return struct {
        const Self = @This();
        const Vtbl = AsyncOperationVtbl(T);

        allocator: std.mem.Allocator,
        operation: abi.ComPtr(Vtbl),
        delivery: Delivery,
        /// Kept alive while the operation holds the delegate registration.
        handler: *anyopaque,

        fn step(what: []const u8, hr: abi.HRESULT) !void {
            abi.check(hr) catch |e| {
                log.err("async_op: {s} = 0x{X:0>8} ({s})\n", .{ what, abi.hrBits(hr), @errorName(e) });
                return e;
            };
            log.trace("async_op: {s} ok\n", .{what});
        }

        /// Attach a completion handler to `operation` (raw IAsyncOperation<T>
        /// pointer). The operation's creator reference is transferred to the
        /// Waiter: deinit/destroy happens on the STA thunk.
        pub fn start(
            allocator: std.mem.Allocator,
            op_raw: *anyopaque,
            delivery: Delivery,
        ) !*Self {
            const self = try allocator.create(Self);
            self.* = .{
                .allocator = allocator,
                .operation = abi.ComPtr(Vtbl).init(op_raw, abi.currentThreadId()),
                .delivery = delivery,
                .handler = undefined,
            };

            const Handler = delegate.TypedEventHandler(
                ?*anyopaque,
                i32, // AsyncStatus (valuetype, i32 ABI)
                Self,
                onForeignInvoke,
                iidCompletedHandler(t_sig),
            );
            const handler = try Handler.create(allocator, self);
            // Completion may be raised from an MTA thread pool thread; the FTM
            // makes cross-apartment QI on the delegate succeed.
            handler.enableAgileMarshal() catch |e| {
                log.err("async_op: FTM failed: {s}\n", .{@errorName(e)});
            };
            const raw_handler: *anyopaque = @ptrCast(handler);
            try step("put_Completed", self.operation.vtbl.put_Completed(self.operation.ptr, raw_handler));
            self.handler = raw_handler;
            log.status("async_op: attached completion handler for {s}\n", .{t_sig});
            return self;
        }

        /// Delegate Invoke — arbitrary thread, NO COM except enqueue.
        fn onForeignInvoke(self: *Self, _: ?*anyopaque, status: i32) void {
            log.trace("async_op: Invoke status={d}\n", .{status});
            const pending = self.allocator.create(Pending) catch return;
            pending.* = .{ .waiter = self, .status = @enumFromInt(status) };
            if (!self.delivery.enqueue_fn(self.delivery.enqueue_ctx, pending, staThunk)) {
                self.allocator.destroy(pending); // queue shutting down
            }
        }

        const Pending = struct { waiter: *Self, status: AsyncStatus };

        /// STA thunk: read GetResults and deliver. Then release the operation
        /// and the delegate (the operation holds its own reference to the
        /// handler; releasing the op here drops that and the delegate refcount
        /// reaches zero only if we also drop the creator's reference below).
        fn staThunk(raw: *anyopaque) callconv(.c) void {
            const pending: *Pending = @ptrCast(@alignCast(raw));
            const self = pending.waiter;
            const status = pending.status;
            self.allocator.destroy(pending);

            var result: T = undefined;
            if (status == .completed) {
                step("GetResults", self.operation.vtbl.GetResults(self.operation.ptr, &result)) catch {
                    self.destroy();
                    return;
                };
            }
            self.delivery.on_sta(@ptrCast(&result), status, self.delivery.user);
            self.destroy();
        }

        fn destroy(self: *Self) void {
            const a = self.allocator;
            self.operation.deinit();
            // Delegate was created with refcount 1; put_Completed AddRef'd it
            // and the operation's Release above dropped that. Remaining 1 is
            // ours — release via the IUnknown base.
            const unk: *const abi.IUnknown_Vtbl = @ptrCast(@alignCast(
                @as(*const *const abi.IUnknown_Vtbl, @ptrCast(@alignCast(self.handler))).*,
            ));
            _ = unk.Release(self.handler);
            a.destroy(self);
        }
    };
}

// --------------------------------------------------------------------- tests

test "negative ABI: wrong T signature derives a different IID" {
    // An unrelated class fragment must produce a distinct IID — a mismatched
    // handler IID is rejected by put_Completed with E_NOINTERFACE (the
    // deliberate-failure channel, cf. high_contrast candidate probing).
    const wrong = iidCompletedHandler("rc(Microsoft.UI.System.ThemeSettings;{2228ee7e-6d15-563c-8f3c-e8783ba13846})");
    try std.testing.expect(!std.mem.eql(u8, std.mem.asBytes(&wrong), std.mem.asBytes(&iidCompletedHandler(sig_PickFileResult))));
}

test "AsyncOperationVtbl has the expected IAsyncOperation<T> prefix layout" {
    const V = AsyncOperationVtbl(?*anyopaque);
    // IInspectable (6 slots) + put_Completed + get_Completed + GetResults.
    try std.testing.expectEqual(@as(usize, 9 * @sizeOf(usize)), @sizeOf(V));
    try std.testing.expectEqual(@as(usize, 8 * @sizeOf(usize)), @offsetOf(V, "GetResults"));
}
