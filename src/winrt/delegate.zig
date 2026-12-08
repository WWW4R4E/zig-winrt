//! WinRT delegate (event handler) COM objects.
//!
//! `add_Click`, `add_SizeChanged`, `add_Tick`, ... all take a WinRT delegate
//! object. There is no built-in Zig equivalent, so this module provides a
//! generic `TypedEventHandler(Sender, Args, Ctx)` with a hand-written vtable,
//! reference counting, QueryInterface, and an `EventRevoker` that pairs
//! `remove_Event(token)` with `add_Event`.
//!
//! `Invoke` callbacks are `void` and must not panic — no Zig error value is
//! passed back across the ABI boundary (R-15).

const std = @import("std");
const abi = @import("abi.zig");
const w = @import("win32");

pub const HRESULT = abi.HRESULT;
pub const Guid = abi.Guid;

/// Standard IUnknown + IDispatch-free delegate vtable.
/// WinRT delegates derive from IUnknown (not IInspectable), with Invoke as the
/// 4th slot.
pub fn HandlerVtbl(comptime Sender: type, comptime Args: type) type {
    return struct {
        // Bare IUnknown base (3 slots) — WinRT delegates derive from IUnknown,
        // NOT IInspectable, so Invoke is slot 3. An IInspectable base nudges
        // Invoke to slot 6 and the event source then calls slot 3 (our GetIids)
        // with Invoke's args → crash inside the framework before our handler
        // (probed 2026-11-22: ThemeSettings.Changed crashed in Windowing.Core;
        // reverting to IUnknown fixed it end-to-end). See docs/20 §20.5.
        base: abi.IUnknown_Vtbl,
        Invoke: *const fn (
            self: *anyopaque,
            sender: Sender,
            args: Args,
        ) callconv(.winapi) HRESULT,
    };
}

/// Creates a delegate COM object type. `Ctx` is caller state (typically a
/// message queue sender + an enum value). `invoke` runs inside a catch-all.
pub fn TypedEventHandler(
    comptime Sender: type,
    comptime Args: type,
    comptime Ctx: type,
    comptime invoke: fn (*Ctx, Sender, Args) void,
    iid: Guid,
) type {
    return struct {
        const Self = @This();
        pub const Vtbl = HandlerVtbl(Sender, Args);

        vtbl: *const Vtbl = &static_vtbl,
        refcount: u32 = 1,
        ctx: *Ctx,
        allocator: std.mem.Allocator,
        /// Aggregated free-threaded marshaler (optional). Cross-apartment event
        /// sources (e.g. ThemeSettings.Changed) may QI IMarshal on the handler;
        /// the FTM answers that on any thread. Enabled via `enableAgileMarshal`.
        ftm: ?*anyopaque = null,

        const iid_aligned: Guid = iid;

        const static_vtbl: Vtbl = .{
            .base = .{
                .QueryInterface = qi,
                .AddRef = addRef,
                .Release = release,
            },
            .Invoke = invokeThunk,
        };

        pub fn create(allocator: std.mem.Allocator, ctx: *Ctx) !*Self {
            const p = try allocator.create(Self);
            p.* = .{ .ctx = ctx, .allocator = allocator };
            return p;
        }

        /// Aggregate the system free-threaded marshaler onto this handler so
        /// out-of-apartment QIs for IMarshal succeed. The FTM holds a
        /// reference through the handler's non-delegating IUnknown; handler
        /// lifetime is process in current uses, so teardown ordering is moot.
        pub fn enableAgileMarshal(self: *Self) !void {
            if (self.ftm != null) return;
            var ftm: ?*anyopaque = null;
            try abi.check(w.ole32.CoCreateFreeThreadedMarshaler(
                @ptrCast(self),
                @ptrCast(&ftm),
            ));
            self.ftm = ftm;
        }

        fn qi(self: *anyopaque, riid: *const Guid, out: **anyopaque) callconv(.winapi) HRESULT {
            const s: *Self = @ptrCast(@alignCast(self));
            if (std.mem.eql(u8, std.mem.asBytes(riid), std.mem.asBytes(&IID_IMarshal))) {
                if (s.ftm) |ftm| {
                    const unk: *const abi.IUnknown_Vtbl = @ptrCast(@alignCast(
                        @as(*const *const abi.IUnknown_Vtbl, @ptrCast(@alignCast(ftm))).*,
                    ));
                    return unk.QueryInterface(ftm, riid, out);
                }
            }
            if (std.mem.eql(u8, std.mem.asBytes(riid), std.mem.asBytes(&iid_aligned)) or
                std.mem.eql(u8, std.mem.asBytes(riid), std.mem.asBytes(&IID_IUnknown)) or
                std.mem.eql(u8, std.mem.asBytes(riid), std.mem.asBytes(&IID_IInspectable)) or
                std.mem.eql(u8, std.mem.asBytes(riid), std.mem.asBytes(&IID_IAgileObject)))
            {
                _ = s.vtbl.base.AddRef(self);
                out.* = self;
                return abi.hrFromBits(abi.S_OK);
            }
            // COM contract: failing QueryInterface must null the out pointer.
            @as(*?*anyopaque, @ptrCast(out)).* = null;
            return abi.hrFromBits(abi.E_NOINTERFACE);
        }

        fn addRef(self: *anyopaque) callconv(.winapi) u32 {
            const s: *Self = @ptrCast(@alignCast(self));
            s.refcount += 1;
            return s.refcount;
        }

        fn release(self: *anyopaque) callconv(.winapi) u32 {
            const s: *Self = @ptrCast(@alignCast(self));
            s.refcount -= 1;
            const n = s.refcount;
            if (n == 0) {
                const a = s.allocator;
                a.destroy(s);
            }
            return n;
        }

        fn invokeThunk(self: *anyopaque, sender: Sender, args: Args) callconv(.winapi) HRESULT {
            const s: *Self = @ptrCast(@alignCast(self));
            invoke(s.ctx, sender, args);
            return abi.hrFromBits(abi.S_OK);
        }
    };
}

pub const IID_IInspectable = abi.Guid.initString("af86e2e0-b12d-4c6f-9c5a-607ba0cf5ee5");
pub const IID_IMarshal = abi.Guid.initString("00000003-0000-0000-c000-000000000046");
pub const IID_IUnknown = abi.Guid.initString("00000000-0000-0000-c000-000000000046");
pub const IID_IAgileObject = abi.Guid.initString("94ea2b94-e9cc-49e0-c0ff-ee64ca8f5b90");

/// Token returned by `add_Event`; keep it to call `remove_Event` on unmount.
pub const EventRevoker = struct {
    token: i64,
    remove: *const fn (*anyopaque, i64) callconv(.winapi) HRESULT,
    target: *anyopaque,

    pub fn revoke(self: EventRevoker) void {
        _ = self.remove(self.target, self.token);
    }
};

// --------------------------------------------------------------------- tests
test "HandlerVtbl has IUnknown + Invoke layout (WinRT delegate: Invoke at slot 3)" {
    const V = HandlerVtbl(?*anyopaque, ?*anyopaque);
    try std.testing.expectEqual(@as(usize, 4 * @sizeOf(usize)), @sizeOf(V));
    try std.testing.expectEqual(@as(usize, 3 * @sizeOf(usize)), @offsetOf(V, "Invoke"));
}

test "delegate refcount and QueryInterface" {
    const Ctx = struct { hits: u32 = 0 };
    const Handler = TypedEventHandler(?*anyopaque, ?*anyopaque, Ctx, struct {
        fn go(c: *Ctx, _: ?*anyopaque, _: ?*anyopaque) void {
            c.hits += 1;
        }
    }.go, abi.Guid.initString("11111111-2222-3333-4444-555555555555"));

    const a = std.testing.allocator;
    var ctx = Ctx{};
    const h = try Handler.create(a, &ctx);
    try std.testing.expectEqual(@as(u32, 1), h.refcount);
    var out: *anyopaque = undefined;
    const hr = h.vtbl.base.QueryInterface(@ptrCast(h), &IID_IUnknown, &out);
    try abi.check(hr);
    try std.testing.expectEqual(@as(u32, 2), h.refcount);
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(h)), out);

    try abi.check(h.vtbl.Invoke(@ptrCast(h), null, null));
    try std.testing.expectEqual(@as(u32, 1), ctx.hits);

    try std.testing.expectEqual(@as(u32, 1), h.vtbl.base.Release(@ptrCast(h)));
    const final: u32 = @call(.auto, h.vtbl.base.Release, .{@as(*anyopaque, @ptrCast(h))});
    try std.testing.expectEqual(@as(u32, 0), final);
}
