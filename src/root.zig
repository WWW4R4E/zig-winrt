//! zigwinrt — generic WinRT projection generator + COM primitives.
//!
//! This package owns the generator implementations (`gen/`) and the
//! low-level WinRT projection primitives (`src/winrt/`). It owns ZERO
//! project manifests and ZERO generated artifacts: whitelists, control
//! rosters and the generated `generated.zig` / `generated_*.zig` files
//! belong to the consumer package (zigwinui-reactor).

const std = @import("std");

pub const abi = @import("winrt/abi.zig");
pub const hstring = @import("winrt/hstring.zig");
pub const activation = @import("winrt/activation.zig");
pub const delegate = @import("winrt/delegate.zig");
pub const piid = @import("winrt/piid.zig");
pub const async_op = @import("winrt/async_op.zig");
pub const string_vector = @import("winrt/string_vector.zig");
pub const collections = @import("winrt/collections.zig");
pub const extras = @import("winrt/extras.zig");
pub const log = @import("log.zig");

/// WinAppSDK version pinned together with the WinMD used by the generator.
/// The consumer package must keep its own identical pin.
pub const WINAPPSDK_VERSION = "2.6.5.0";

pub const Guid = abi.Guid;
pub const HRESULT = abi.HRESULT;
pub const HSTRING = abi.HSTRING;
pub const ComPtr = abi.ComPtr;
pub const HString = hstring.HString;

// Zig only collects `test` declarations from files that are actually
// referenced by the test graph — a bare `pub const` whose value is never used
// gets discarded. Pull each primitive in explicitly so their unit tests run.
// Generator files are NOT imported here: they live in ../gen/, which is
// outside this module's root and therefore cannot be @import-ed from src/.
// build.zig registers each gen/*.zig as its own test module instead.
test {
    _ = @import("winrt/abi.zig");
    _ = @import("winrt/hstring.zig");
    _ = @import("winrt/activation.zig");
    _ = @import("winrt/delegate.zig");
    _ = @import("winrt/piid.zig");
    _ = @import("winrt/async_op.zig");
    _ = @import("winrt/string_vector.zig");
    _ = @import("winrt/collections.zig");
    _ = @import("winrt/extras.zig");
    _ = @import("log.zig");
}
