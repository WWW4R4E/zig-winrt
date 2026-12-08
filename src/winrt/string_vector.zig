//! Self-hosted WinRT `IVector<IInspectable>` / `IIterable<IInspectable>`
//! collection for `IItemsControl.put_ItemsSource`.
//!
//! WinRT offers NO activatable standard IVector<IInspectable> collection
//! (single_threaded_vector is a C++/WinRT language-projection helper, not an
//! OS coclass), and ComboBox's built-in `ItemCollection` exposes a private
//! IID whose IVector.Append faults. So we hand XAML our own COM object that
//! answers both interfaces and owns boxed strings (IInspectable* items).
//!
//! Interface-pointer scheme: the object stores one vtable-pointer field per
//! interface. A COM interface pointer is `&field`; thunks recover the owning
//! object by subtracting that field's byte offset. Each interface therefore
//! needs its OWN IInspectable/IUnknown thunks with that offset — reusing one
//! base vtable across interfaces recovers the wrong object on Release/QI.

const std = @import("std");
const abi = @import("abi.zig");
const hstring = @import("hstring.zig");

const HRESULT = abi.HRESULT;
const Guid = abi.Guid;

/// piid({IVector}; IInspectable) — SHA-1(namespace-guid + signature), version 5.
pub const IID_IVector_IInspectable = Guid.initString("b32bdca4-5e52-5b27-bc5d-d66a1a268c2a");
/// piid({IVectorView}; IInspectable) — returned by IVector.GetView(). Distinct
/// vtable layout (GetAt/Size/IndexOf/GetMany); must not be an IVector.
pub const IID_IVectorView_IInspectable = Guid.initString("a6487363-b074-5c60-ab16-866dce4ee54d");
/// piid({IIterable}; IInspectable).
pub const IID_IIterable_IInspectable = Guid.initString("092b849b-60b1-52be-a44a-6fe8e933cbe4");
/// piid({IIterator}; IInspectable) — the object returned by IIterable.First.
pub const IID_IIterator_IInspectable = Guid.initString("cfd1b82a-6043-5e08-8597-5be2ff81681a");

const IID_IUnknown = Guid.initString("00000000-0000-0000-c000-000000000046");
const IID_IInspectable = abi.IID_IInspectable;
const IID_IAgileObject = Guid.initString("94ea2b94-e9cc-49e0-c0ff-ee64ca8f5b90");
const E_BOUNDS: u32 = 0x8000000B;
const E_OUTOFMEMORY: u32 = 0x8007000E;

fn sok() HRESULT { return abi.hrFromBits(abi.S_OK); }
fn fail(bits: u32) HRESULT { return abi.hrFromBits(bits); }
fn guidEq(a: *const Guid, b: *const Guid) bool {
    return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
}

// ------------------------------------------------------------- vtables
const IVectorVtbl = extern struct {
    base: abi.IInspectable_Vtbl,
    GetAt: *const fn (*anyopaque, u32, *?*anyopaque) callconv(.winapi) HRESULT,
    get_Size: *const fn (*anyopaque, *u32) callconv(.winapi) HRESULT,
    GetView: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
    IndexOf: *const fn (*anyopaque, ?*anyopaque, *u32, *bool) callconv(.winapi) HRESULT,
    SetAt: *const fn (*anyopaque, u32, ?*anyopaque) callconv(.winapi) HRESULT,
    InsertAt: *const fn (*anyopaque, u32, ?*anyopaque) callconv(.winapi) HRESULT,
    RemoveAt: *const fn (*anyopaque, u32) callconv(.winapi) HRESULT,
    Append: *const fn (*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT,
    RemoveAtEnd: *const fn (*anyopaque) callconv(.winapi) HRESULT,
    Clear: *const fn (*anyopaque) callconv(.winapi) HRESULT,
};
const IIterableVtbl = extern struct {
    base: abi.IInspectable_Vtbl,
    First: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
};
/// IVectorView<T>: GetAt / Size / IndexOf / GetMany (after 6 IInspectable slots).
/// This is a DISTINCT interface from IVector — GetView() must return one of
/// these, never an IVector (their method slots do not line up).
const IVectorViewVtbl = extern struct {
    base: abi.IInspectable_Vtbl,
    GetAt: *const fn (*anyopaque, u32, *?*anyopaque) callconv(.winapi) HRESULT,
    Size: *const fn (*anyopaque, *u32) callconv(.winapi) HRESULT,
    IndexOf: *const fn (*anyopaque, ?*anyopaque, *u32, *bool) callconv(.winapi) HRESULT,
    GetMany: *const fn (*anyopaque, u32, u32, [*]?*anyopaque, *u32) callconv(.winapi) HRESULT,
};
const IIteratorVtbl = extern struct {
    base: abi.IInspectable_Vtbl,
    get_Current: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
    get_HasCurrent: *const fn (*anyopaque, *bool) callconv(.winapi) HRESULT,
    MoveNext: *const fn (*anyopaque, *bool) callconv(.winapi) HRESULT,
    GetMany: *const fn (*anyopaque, u32, [*]?*anyopaque, *u32) callconv(.winapi) HRESULT,
};

// ------------------------------------------------------------- object
pub const StringVector = struct {
    allocator: std.mem.Allocator,
    ivector_vtbl: *const IVectorVtbl = &vector_vtbl,
    iiterable_vtbl: *const IIterableVtbl = &iterable_vtbl,
    refcount: u32 = 1,
    items: std.ArrayListUnmanaged(*anyopaque) = .empty,

    pub fn create(allocator: std.mem.Allocator) !*StringVector {
        const p = try allocator.create(StringVector);
        p.* = .{ .allocator = allocator };
        return p;
    }

    /// IVector<IInspectable> interface pointer for put_ItemsSource.
    pub fn asIVector(self: *StringVector) *anyopaque {
        return @ptrCast(&self.ivector_vtbl);
    }

    fn deinit(self: *StringVector) void {
        for (self.items.items) |item| releaseItem(item);
        self.items.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// QI through either interface returns the matching vtable pointer, with
    /// IUnknown / IInspectable resolving to the canonical IVector pointer.
    fn queryInterface(self: *StringVector, riid: *const Guid, out: **anyopaque) HRESULT {
        if (guidEq(riid, &IID_IIterable_IInspectable)) {
            out.* = @ptrCast(&self.iiterable_vtbl);
        } else if (guidEq(riid, &IID_IVector_IInspectable) or
            guidEq(riid, &IID_IUnknown) or guidEq(riid, IID_IInspectable) or guidEq(riid, &IID_IAgileObject))
        {
            out.* = @ptrCast(&self.ivector_vtbl);
        } else {
            @as(*?*anyopaque, @ptrCast(out)).* = null;
            return fail(abi.E_NOINTERFACE);
        }
        _ = self.addRefRaw();
        return sok();
    }
    fn addRefRaw(self: *StringVector) u32 { self.refcount += 1; return self.refcount; }
    fn releaseRaw(self: *StringVector) u32 {
        self.refcount -= 1;
        const n = self.refcount;
        if (n == 0) self.deinit();
        return n;
    }

    fn getIids(_: *StringVector, count: ?*u32, iids: [*]?*Guid) HRESULT {
        const ids = [_]*const Guid{ &IID_IVector_IInspectable, &IID_IIterable_IInspectable, IID_IInspectable };
        if (count) |c| c.* = @intCast(ids.len);
        for (ids, 0..) |id, i| iids[i] = @constCast(id);
        return sok();
    }
    fn getRuntimeClassName(self: *StringVector, out: *?abi.HSTRING) HRESULT {
        var hs = hstring.HString.initUtf8(self.allocator, "Windows.Foundation.Collections.IVector`1") catch return fail(abi.E_FAIL);
        out.* = hs.handle;
        hs.handle = null;
        return sok();
    }
    fn getTrustLevel(_: *StringVector, out: *?abi.TrustLevel) HRESULT {
        out.* = @enumFromInt(0); // BaseTrust
        return sok();
    }

    fn getAt(self: *StringVector, index: u32, out: *?*anyopaque) HRESULT {
        if (index >= self.items.items.len) return fail(E_BOUNDS);
        // WinRT contract: GetAt returns a NEW caller-owned reference — AddRef
        // here, the caller (XAML) Releases. Missing this let every enumeration
        // over-release our boxed strings → delayed 0xc0000374 heap corruption
        // (FlipView ItemsSource, 2026-11-21; see 20 §5.3.10).
        out.* = self.items.items[index];
        _ = addRefItem(self.items.items[index]);
        return sok();
    }
    fn getSize(self: *StringVector, out: *u32) HRESULT {
        out.* = @intCast(self.items.items.len);
        return sok();
    }
    fn getView(self: *StringVector, out: *?*anyopaque) HRESULT {
        // WinRT contract: IVector.GetView() returns an IVectorView SNAPSHOT.
        // It must NOT alias the mutable vector — XAML holds the view while we
        // Clear()+Append() the source on each keystroke; an aliasing view sees
        // its items yanked mid-enumeration (0xC000027B stowed fail-fast).
        // Build an immutable, refcounted snapshot that AddRef's each item.
        const view = VectorView.create(self.allocator, self.items.items) catch
            return fail(E_OUTOFMEMORY);
        out.* = @ptrCast(&view.vtbl_ptr);
        return sok();
    }
    fn indexOf(self: *StringVector, value: ?*anyopaque, index: *u32, found: *bool) HRESULT {
        index.* = 0;
        found.* = false;
        const v = value orelse return sok();
        for (self.items.items, 0..) |item, i| {
            if (item == v) { index.* = @intCast(i); found.* = true; break; }
        }
        return sok();
    }
    fn setAt(self: *StringVector, index: u32, value: ?*anyopaque) HRESULT {
        if (index >= self.items.items.len) return fail(E_BOUNDS);
        const v = value orelse return fail(abi.E_INVALIDARG);
        releaseItem(self.items.items[index]);
        self.items.items[index] = v;
        _ = addRefItem(v);
        return sok();
    }
    fn insertAt(self: *StringVector, index: u32, value: ?*anyopaque) HRESULT {
        if (index > self.items.items.len) return fail(E_BOUNDS);
        const v = value orelse return fail(abi.E_INVALIDARG);
        self.items.insert(self.allocator, index, v) catch return fail(E_OUTOFMEMORY);
        _ = addRefItem(v);
        return sok();
    }
    fn removeAt(self: *StringVector, index: u32) HRESULT {
        if (index >= self.items.items.len) return fail(E_BOUNDS);
        releaseItem(self.items.orderedRemove(index));
        return sok();
    }
    pub fn append(self: *StringVector, value: ?*anyopaque) HRESULT {
        const v = value orelse return fail(abi.E_INVALIDARG);
        self.items.append(self.allocator, v) catch return fail(E_OUTOFMEMORY);
        _ = addRefItem(v);
        return sok();
    }
    fn removeAtEnd(self: *StringVector) HRESULT {
        if (self.items.items.len == 0) return fail(E_BOUNDS);
        releaseItem(self.items.pop().?);
        return sok();
    }
    pub fn clear(self: *StringVector) HRESULT {
        for (self.items.items) |item| releaseItem(item);
        self.items.clearRetainingCapacity();
        return sok();
    }
};

fn releaseItem(ptr: *anyopaque) void {
    const slot: *const *const abi.IUnknown_Vtbl = @ptrCast(@alignCast(ptr));
    _ = slot.*.Release(ptr);
}
fn addRefItem(ptr: *anyopaque) u32 {
    const slot: *const *const abi.IUnknown_Vtbl = @ptrCast(@alignCast(ptr));
    return slot.*.AddRef(ptr);
}

// ------------------------------------------------------------- iterator
const Iterator = struct {
    allocator: std.mem.Allocator,
    vtbl_ptr: *const IIteratorVtbl = &iterator_vtbl,
    owner: *StringVector,
    index: usize = 0,
    refcount: u32 = 1,

    fn create(a: std.mem.Allocator, owner: *StringVector) !*Iterator {
        const p = try a.create(Iterator);
        p.* = .{ .allocator = a, .owner = owner };
        _ = owner.addRefRaw();
        return p;
    }
    fn queryInterface(self: *Iterator, riid: *const Guid, out: **anyopaque) HRESULT {
        if (guidEq(riid, &IID_IUnknown) or guidEq(riid, IID_IInspectable) or
            guidEq(riid, &IID_IIterator_IInspectable) or guidEq(riid, &IID_IAgileObject))
        {
            out.* = @ptrCast(&self.vtbl_ptr);
            self.refcount += 1;
            return sok();
        }
        @as(*?*anyopaque, @ptrCast(out)).* = null;
        return fail(abi.E_NOINTERFACE);
    }
    fn deinit(self: *Iterator) void {
        const owner = self.owner;
        const a = self.allocator;
        a.destroy(self);
        _ = owner.releaseRaw();
    }
    fn getCurrent(self: *Iterator, out: *?*anyopaque) HRESULT {
        if (self.index >= self.owner.items.items.len) return fail(E_BOUNDS);
        // Caller-owned reference: AddRef (same contract as IVector.GetAt).
        out.* = self.owner.items.items[self.index];
        _ = addRefItem(self.owner.items.items[self.index]);
        return sok();
    }
    fn getHasCurrent(self: *Iterator, out: *bool) HRESULT {
        out.* = self.index < self.owner.items.items.len;
        return sok();
    }
    fn moveNext(self: *Iterator, out: *bool) HRESULT {
        if (self.index < self.owner.items.items.len) self.index += 1;
        out.* = self.index < self.owner.items.items.len;
        return sok();
    }
    fn getMany(self: *Iterator, capacity: u32, values: [*]?*anyopaque, actual: *u32) HRESULT {
        var n: u32 = 0;
        while (n < capacity and self.index < self.owner.items.items.len) : (n += 1) {
            // Each returned slot is a caller-owned reference: AddRef.
            values[n] = self.owner.items.items[self.index];
            _ = addRefItem(self.owner.items.items[self.index]);
            self.index += 1;
        }
        actual.* = n;
        return sok();
    }
};

// ------------------------------------------------------------- owner recovery
fn vecOwner(p: *anyopaque) *StringVector {
    return @ptrFromInt(@intFromPtr(p) - @offsetOf(StringVector, "ivector_vtbl"));
}
fn iterOwner(p: *anyopaque) *StringVector {
    return @ptrFromInt(@intFromPtr(p) - @offsetOf(StringVector, "iiterable_vtbl"));
}
fn itOwner(p: *anyopaque) *Iterator {
    return @ptrFromInt(@intFromPtr(p) - @offsetOf(Iterator, "vtbl_ptr"));
}

// ------------------------------------------------------------- IVector thunks
fn v_qi(p: *anyopaque, r: *const Guid, o: **anyopaque) callconv(.winapi) HRESULT { return vecOwner(p).queryInterface(r, o); }
fn v_add(p: *anyopaque) callconv(.winapi) u32 { return vecOwner(p).addRefRaw(); }
fn v_release(p: *anyopaque) callconv(.winapi) u32 { return vecOwner(p).releaseRaw(); }
fn v_getIids(p: *anyopaque, c: ?*u32, i: [*]?*Guid) callconv(.winapi) HRESULT { return vecOwner(p).getIids(c, i); }
fn v_getRCN(p: *anyopaque, o: *?abi.HSTRING) callconv(.winapi) HRESULT { return vecOwner(p).getRuntimeClassName(o); }
fn v_getTrust(p: *anyopaque, o: *?abi.TrustLevel) callconv(.winapi) HRESULT { return vecOwner(p).getTrustLevel(o); }
fn v_getAt(p: *anyopaque, i: u32, o: *?*anyopaque) callconv(.winapi) HRESULT { return vecOwner(p).getAt(i, o); }
fn v_getSize(p: *anyopaque, o: *u32) callconv(.winapi) HRESULT { return vecOwner(p).getSize(o); }
fn v_getView(p: *anyopaque, o: *?*anyopaque) callconv(.winapi) HRESULT { return vecOwner(p).getView(o); }
fn v_indexOf(p: *anyopaque, v: ?*anyopaque, i: *u32, f: *bool) callconv(.winapi) HRESULT { return vecOwner(p).indexOf(v, i, f); }
fn v_setAt(p: *anyopaque, i: u32, v: ?*anyopaque) callconv(.winapi) HRESULT { return vecOwner(p).setAt(i, v); }
fn v_insertAt(p: *anyopaque, i: u32, v: ?*anyopaque) callconv(.winapi) HRESULT { return vecOwner(p).insertAt(i, v); }
fn v_removeAt(p: *anyopaque, i: u32) callconv(.winapi) HRESULT { return vecOwner(p).removeAt(i); }
fn v_append(p: *anyopaque, v: ?*anyopaque) callconv(.winapi) HRESULT { return vecOwner(p).append(v); }
fn v_removeAtEnd(p: *anyopaque) callconv(.winapi) HRESULT { return vecOwner(p).removeAtEnd(); }
fn v_clear(p: *anyopaque) callconv(.winapi) HRESULT { return vecOwner(p).clear(); }

const vector_inspect = abi.IInspectable_Vtbl{
    .base = .{ .QueryInterface = v_qi, .AddRef = v_add, .Release = v_release },
    .GetIids = v_getIids,
    .GetRuntimeClassName = v_getRCN,
    .GetTrustLevel = v_getTrust,
};
const vector_vtbl = IVectorVtbl{
    .base = vector_inspect,
    .GetAt = v_getAt,
    .get_Size = v_getSize,
    .GetView = v_getView,
    .IndexOf = v_indexOf,
    .SetAt = v_setAt,
    .InsertAt = v_insertAt,
    .RemoveAt = v_removeAt,
    .Append = v_append,
    .RemoveAtEnd = v_removeAtEnd,
    .Clear = v_clear,
};

// ------------------------------------------------------------- IIterable thunks
// Separate IInspectable base with the IIterable offset.
fn itb_qi(p: *anyopaque, r: *const Guid, o: **anyopaque) callconv(.winapi) HRESULT { return iterOwner(p).queryInterface(r, o); }
fn itb_add(p: *anyopaque) callconv(.winapi) u32 { return iterOwner(p).addRefRaw(); }
fn itb_release(p: *anyopaque) callconv(.winapi) u32 { return iterOwner(p).releaseRaw(); }
fn itb_getIids(p: *anyopaque, c: ?*u32, i: [*]?*Guid) callconv(.winapi) HRESULT { return iterOwner(p).getIids(c, i); }
fn itb_getRCN(p: *anyopaque, o: *?abi.HSTRING) callconv(.winapi) HRESULT { return iterOwner(p).getRuntimeClassName(o); }
fn itb_getTrust(p: *anyopaque, o: *?abi.TrustLevel) callconv(.winapi) HRESULT { return iterOwner(p).getTrustLevel(o); }
fn it_first(p: *anyopaque, out: *?*anyopaque) callconv(.winapi) HRESULT {
    const s = iterOwner(p);
    const it = Iterator.create(s.allocator, s) catch return fail(E_OUTOFMEMORY);
    out.* = @ptrCast(&it.vtbl_ptr);
    return sok();
}
const iterable_inspect = abi.IInspectable_Vtbl{
    .base = .{ .QueryInterface = itb_qi, .AddRef = itb_add, .Release = itb_release },
    .GetIids = itb_getIids,
    .GetRuntimeClassName = itb_getRCN,
    .GetTrustLevel = itb_getTrust,
};
const iterable_vtbl = IIterableVtbl{ .base = iterable_inspect, .First = it_first };

// ------------------------------------------------------------- IVectorView snapshot
// Immutable snapshot: AddRef's its own copy of each item, released at refcount 0.
const VectorView = struct {
    allocator: std.mem.Allocator,
    vtbl_ptr: *const IVectorViewVtbl = &vector_view_vtbl,
    items: []?*anyopaque,
    refcount: u32 = 1,

    fn create(a: std.mem.Allocator, src: []const *anyopaque) !*VectorView {
        const copy = try a.alloc(?*anyopaque, src.len);
        for (src, 0..) |item, i| {
            copy[i] = item;
            _ = addRefItem(item);
        }
        const p = try a.create(VectorView);
        p.* = .{ .allocator = a, .items = copy };
        return p;
    }
    fn qi(self: *VectorView, r: *const Guid, o: **anyopaque) HRESULT {
        if (guidEq(r, &IID_IVectorView_IInspectable) or guidEq(r, IID_IInspectable) or
            guidEq(r, &IID_IUnknown) or guidEq(r, &IID_IAgileObject))
        {
            o.* = @ptrCast(&self.vtbl_ptr);
            self.refcount += 1;
            return sok();
        }
        @as(*?*anyopaque, @ptrCast(o)).* = null;
        return fail(abi.E_NOINTERFACE);
    }
    fn deinit(self: *VectorView) void {
        for (self.items) |item| if (item) |it| releaseItem(it);
        self.allocator.free(self.items);
        self.allocator.destroy(self);
    }
};
fn vvOwner(p: *anyopaque) *VectorView {
    return @ptrFromInt(@intFromPtr(p) - @offsetOf(VectorView, "vtbl_ptr"));
}
fn vw_qi(p: *anyopaque, r: *const Guid, o: **anyopaque) callconv(.winapi) HRESULT { return vvOwner(p).qi(r, o); }
fn vw_add(p: *anyopaque) callconv(.winapi) u32 { const s = vvOwner(p); s.refcount += 1; return s.refcount; }
fn vw_release(p: *anyopaque) callconv(.winapi) u32 {
    const s = vvOwner(p);
    s.refcount -= 1;
    const n = s.refcount;
    if (n == 0) s.deinit();
    return n;
}
fn vw_getIids(_: *anyopaque, c: ?*u32, iids: [*]?*Guid) callconv(.winapi) HRESULT {
    if (c) |x| x.* = 1;
    iids[0] = @constCast(&IID_IVectorView_IInspectable);
    return sok();
}
fn vw_getRCN(_: *anyopaque, o: *?abi.HSTRING) callconv(.winapi) HRESULT {
    o.* = null;
    return sok();
}
fn vw_getTrust(_: *anyopaque, o: *?abi.TrustLevel) callconv(.winapi) HRESULT {
    o.* = @enumFromInt(0);
    return sok();
}
fn vw_getAt(p: *anyopaque, i: u32, o: *?*anyopaque) callconv(.winapi) HRESULT {
    const s = vvOwner(p);
    if (i >= s.items.len) return fail(E_BOUNDS);
    // Caller-owned reference: AddRef (the snapshot holds its own refs, but
    // each returned reference is the caller's to Release).
    o.* = s.items[i];
    if (s.items[i]) |it| _ = addRefItem(it);
    return sok();
}
fn vw_size(p: *anyopaque, o: *u32) callconv(.winapi) HRESULT {
    o.* = @intCast(vvOwner(p).items.len);
    return sok();
}
fn vw_indexOf(p: *anyopaque, v: ?*anyopaque, i: *u32, f: *bool) callconv(.winapi) HRESULT {
    const s = vvOwner(p);
    i.* = 0;
    f.* = false;
    const val = v orelse return sok();
    for (s.items, 0..) |item, idx| {
        if (item == val) { i.* = @intCast(idx); f.* = true; break; }
    }
    return sok();
}
fn vw_getMany(p: *anyopaque, start: u32, cap: u32, vals: [*]?*anyopaque, actual: *u32) callconv(.winapi) HRESULT {
    const s = vvOwner(p);
    var n: u32 = 0;
    while (n < cap and start + n < s.items.len) : (n += 1) {
        // Each returned slot is a caller-owned reference: AddRef.
        vals[n] = s.items[start + n];
        if (s.items[start + n]) |it| _ = addRefItem(it);
    }
    actual.* = n;
    return sok();
}
const vector_view_inspect = abi.IInspectable_Vtbl{
    .base = .{ .QueryInterface = vw_qi, .AddRef = vw_add, .Release = vw_release },
    .GetIids = vw_getIids,
    .GetRuntimeClassName = vw_getRCN,
    .GetTrustLevel = vw_getTrust,
};
const vector_view_vtbl = IVectorViewVtbl{
    .base = vector_view_inspect,
    .GetAt = vw_getAt,
    .Size = vw_size,
    .IndexOf = vw_indexOf,
    .GetMany = vw_getMany,
};

// ------------------------------------------------------------- IIterator thunks
fn it_qi(p: *anyopaque, r: *const Guid, o: **anyopaque) callconv(.winapi) HRESULT { return itOwner(p).queryInterface(r, o); }
fn it_add(p: *anyopaque) callconv(.winapi) u32 { const s = itOwner(p); s.refcount += 1; return s.refcount; }
fn it_release(p: *anyopaque) callconv(.winapi) u32 { const s = itOwner(p); s.refcount -= 1; const n = s.refcount; if (n == 0) s.deinit(); return n; }
fn it_getIids(_: *anyopaque, _: ?*u32, _: [*]?*Guid) callconv(.winapi) HRESULT { return fail(abi.E_NOINTERFACE); }
fn it_getRCN(_: *anyopaque, _: *?abi.HSTRING) callconv(.winapi) HRESULT { return fail(abi.E_NOINTERFACE); }
fn it_getTrust(_: *anyopaque, _: *?abi.TrustLevel) callconv(.winapi) HRESULT { return fail(abi.E_NOINTERFACE); }
fn it_current(p: *anyopaque, o: *?*anyopaque) callconv(.winapi) HRESULT { return itOwner(p).getCurrent(o); }
fn it_has(p: *anyopaque, o: *bool) callconv(.winapi) HRESULT { return itOwner(p).getHasCurrent(o); }
fn it_next(p: *anyopaque, o: *bool) callconv(.winapi) HRESULT { return itOwner(p).moveNext(o); }
fn it_many(p: *anyopaque, cap: u32, v: [*]?*anyopaque, a: *u32) callconv(.winapi) HRESULT { return itOwner(p).getMany(cap, v, a); }
const iterator_vtbl = IIteratorVtbl{
    .base = .{
        .base = .{ .QueryInterface = it_qi, .AddRef = it_add, .Release = it_release },
        .GetIids = it_getIids,
        .GetRuntimeClassName = it_getRCN,
        .GetTrustLevel = it_getTrust,
    },
    .get_Current = it_current,
    .get_HasCurrent = it_has,
    .MoveNext = it_next,
    .GetMany = it_many,
};

// ------------------------------------------------------------- tests
test "StringVector vtable slot offsets" {
    try std.testing.expectEqual(@as(usize, 16 * @sizeOf(usize)), @sizeOf(IVectorVtbl));
    try std.testing.expectEqual(@as(usize, 13 * @sizeOf(usize)), @offsetOf(IVectorVtbl, "Append"));
}
