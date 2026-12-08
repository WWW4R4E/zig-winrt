//! Minimal WinRT `IVector<T>` (and `IVectorView<T>`) ABI for opaque pointers.
//!
//! `MergedDictionaries` / `Panel.Children` are `IVector<...>` / `UIElementCollection`.
//! The generator currently emits these as `?*anyopaque` (docs/02 §2 第 1 项), so this
//! module supplies the hand-written vtable needed to Append.

const std = @import("std");
const abi = @import("abi.zig");

/// IVector<T> vtable. T is always an interface pointer in our usage.
/// Layout per Windows.Foundation.Collections.IVector`1:
///   GetAt, get_Size, GetView, IndexOf, SetAt, InsertAt, RemoveAt, Append,
///   RemoveAtEnd, Clear  (after the 6 IInspectable slots)
pub const IVector_Vtbl = extern struct {
    base: abi.IInspectable_Vtbl,
    GetAt: *const fn (*anyopaque, u32, *?*anyopaque) callconv(.winapi) abi.HRESULT,
    get_Size: *const fn (*anyopaque, *u32) callconv(.winapi) abi.HRESULT,
    GetView: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) abi.HRESULT,
    IndexOf: *const fn (*anyopaque, ?*anyopaque, *u32, *bool) callconv(.winapi) abi.HRESULT,
    SetAt: *const fn (*anyopaque, u32, ?*anyopaque) callconv(.winapi) abi.HRESULT,
    InsertAt: *const fn (*anyopaque, u32, ?*anyopaque) callconv(.winapi) abi.HRESULT,
    RemoveAt: *const fn (*anyopaque, u32) callconv(.winapi) abi.HRESULT,
    Append: *const fn (*anyopaque, ?*anyopaque) callconv(.winapi) abi.HRESULT,
    RemoveAtEnd: *const fn (*anyopaque) callconv(.winapi) abi.HRESULT,
    Clear: *const fn (*anyopaque) callconv(.winapi) abi.HRESULT,
};

pub const IVector = abi.ComPtr(IVector_Vtbl);

/// Cast an opaque object (already a COM interface pointer) to IVector.
pub fn fromOpaque(ptr: *anyopaque) IVector {
    return IVector.init(ptr, abi.currentThreadId());
}

test "IVector vtable slot count" {
    // 6 IInspectable + 10 IVector methods
    try std.testing.expectEqual(@as(usize, 16 * @sizeOf(usize)), @sizeOf(IVector_Vtbl));
    try std.testing.expectEqual(@as(usize, 13 * @sizeOf(usize)), @offsetOf(IVector_Vtbl, "Append"));
}

/// IMap<Object,Object> vtable for `Application.Resources` (and any
/// ResourceDictionary, which implements the same parameterized interface).
/// PIID f5f69427-55ed-5512-8429-d4f6626dfcdd — QI-verified (20 §3.1 事实 1;
/// note IMap<String,Object> is a *different* interface and QIs E_NOINTERFACE).
/// Method order per WinMD (the 05 note omits TryGetValue/Clear):
///   base(6) → Lookup, TryGetValue, get_Size, HasKey, GetView, Insert,
///             Remove, Clear
/// Key/value are boxed IInspectables: strings must be boxed via
/// PropertyValue.CreateString (20 §3.1 事实 2).
pub const IMapObjectObject_Vtbl = extern struct {
    base: abi.IInspectable_Vtbl,
    Lookup: *const fn (*anyopaque, ?*anyopaque, *?*anyopaque) callconv(.winapi) abi.HRESULT,
    TryGetValue: *const fn (*anyopaque, ?*anyopaque, *?*anyopaque, *bool) callconv(.winapi) abi.HRESULT,
    get_Size: *const fn (*anyopaque, *u32) callconv(.winapi) abi.HRESULT,
    HasKey: *const fn (*anyopaque, ?*anyopaque, *bool) callconv(.winapi) abi.HRESULT,
    GetView: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) abi.HRESULT,
    Insert: *const fn (*anyopaque, ?*anyopaque, ?*anyopaque, *bool) callconv(.winapi) abi.HRESULT,
    Remove: *const fn (*anyopaque, ?*anyopaque, *bool) callconv(.winapi) abi.HRESULT,
    Clear: *const fn (*anyopaque) callconv(.winapi) abi.HRESULT,
};

pub const IMapObjectObject = abi.ComPtr(IMapObjectObject_Vtbl);

/// PIID of `Windows.Foundation.Collections.IMap<Object,Object>` — QI-verified
/// on a real device (20 §3.1 事实 1). The byte-order in the string is the
/// canonical GUID form; `abi.Guid.initString` handles the layout.
pub const IID_IMapObjectObject = abi.Guid.initString("f5f69427-55ed-5512-8429-d4f6626dfcdd");

test "IMap vtable slot count" {
    // 6 IInspectable + 8 IMap methods; HasKey sits after Lookup/TryGetValue/get_Size.
    try std.testing.expectEqual(@as(usize, 14 * @sizeOf(usize)), @sizeOf(IMapObjectObject_Vtbl));
    try std.testing.expectEqual(@as(usize, 9 * @sizeOf(usize)), @offsetOf(IMapObjectObject_Vtbl, "HasKey"));
}
