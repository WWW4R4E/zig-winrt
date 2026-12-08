//! Log gating for the GUI examples.
//!
//! The examples ship as `windows`-subsystem exes (no console window on
//! double-click, like C# WinExe) and attach to the parent terminal when
//! launched from one (runtime/host.zig). That makes stdout/stderr *visible*,
//! so the startup trace would spam a user's terminal on every normal run.
//!
//! Three levels, matching the risk lessons in docs/13:
//!   - **errors**: always printed (P1 was undiagnosable for months precisely
//!     because a `catch {}` swallowed them);
//!   - **status**: one line per milestone (bootstrap resolved, window up,
//!     exit) — printed by default, small and useful;
//!   - **trace**: per-call chatter (`overrides: delegate GetXamlType`,
//!     resources step confirmations, adapter move hr logs) — suppressed
//!     unless `--verbose` is passed or `ZIGWINRT_VERBOSE` is set.
//!
//! `initFromArgs` is called from each example main; unit tests can flip the
//! global directly.

const std = @import("std");

pub var verbose: bool = false;

/// Decide the flag from argv (first match wins) and, failing that, the
/// environment. `environ_map` may be null (e.g. tests, or a Minimal init
/// without a parsed map).
pub fn initFromArgs(args: []const [:0]const u8, environ_map: ?*std.process.Environ.Map) void {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--verbose")) {
            verbose = true;
            return;
        }
    }
    const map = environ_map orelse return;
    if (map.get("ZIGWINRT_VERBOSE")) |v| {
        verbose = v.len > 0 and !std.mem.eql(u8, v, "0");
    }
}

/// Error-level: prints unconditionally. Use for anything a user would need
/// to file a bug about; the call site usually already knows the HRESULT.
pub fn err(comptime fmt: []const u8, args: anytype) void {
    std.debug.print(fmt, args);
}

/// Status-level: prints unconditionally. Keep the count of these small
/// (startup chain landmarks only).
pub fn status(comptime fmt: []const u8, args: anytype) void {
    std.debug.print(fmt, args);
}

/// Trace-level: only with `--verbose` / `ZIGWINRT_VERBOSE`.
pub fn trace(comptime fmt: []const u8, args: anytype) void {
    if (!verbose) return;
    std.debug.print(fmt, args);
}

test "initFromArgs: --verbose flips the flag" {
    const old = verbose;
    defer verbose = old;

    verbose = false;
    var argv = [_][:0]const u8{ "prog" };
    initFromArgs(&argv, null);
    try std.testing.expect(!verbose);

    var argv2 = [_][:0]const u8{ "prog", "--verbose" };
    initFromArgs(&argv2, null);
    try std.testing.expect(verbose);
}
