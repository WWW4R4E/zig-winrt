//! zigwinrt-graph-gen — build a queryable WinUI 3 type graph (docs/generator/15-generators.md §3).
//!
//! Usage:
//!   zigwinrt-graph-gen [--winmd <p1,p2,...>] [--out <out.json>] [--version <v>]
//!   zigwinrt-graph-gen [--winmd <...>] --query <TypeName> [--properties]
//!
//! Default output: docs/winmd-graph.json (DO NOT EDIT; regenerate with
//! `zig build graph`). With --query, prints the type's summary to stdout
//! instead of writing JSON (the "WinUI 3 辅助工具" query view).

const std = @import("std");
const winmd = @import("winmd.zig");
const model_mod = @import("model.zig");
const graph = @import("winmd_graph.zig");
const shortOf = @import("name_util.zig").shortName;
const Model = model_mod.Model;

const default_winmd = "C:/Program Files/WindowsApps/Microsoft.WindowsAppRuntime.2_2.6.5.0_x64__8wekyb3d8bbwe/Microsoft.UI.Xaml.winmd," ++
    "C:/Program Files/WindowsApps/Microsoft.WindowsAppRuntime.2_2.6.5.0_x64__8wekyb3d8bbwe/Microsoft.UI.winmd," ++
    "C:/Program Files (x86)/Windows Kits/10/UnionMetadata/10.0.26100.0/Windows.winmd," ++
    "C:/Program Files/WindowsApps/Microsoft.WindowsAppRuntime.2_2.6.5.0_x64__8wekyb3d8bbwe/Microsoft.Windows.Storage.Pickers.winmd";

const Error = graph.Error || error{BadArguments};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(a);
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    var winmd_paths: []const u8 = default_winmd;
    var out_path: []const u8 = "docs/winmd-graph.json";
    var version: []const u8 = "2.6.5.0";
    var query: ?[]const u8 = null;
    var show_props = false;
    var show_events = false;

    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--winmd")) {
            if (i + 1 >= argv.len) return error.BadArguments;
            i += 1;
            winmd_paths = argv[i];
        } else if (std.mem.startsWith(u8, arg, "--winmd=")) {
            winmd_paths = arg[8..];
        } else if (std.mem.eql(u8, arg, "--out")) {
            if (i + 1 >= argv.len) return error.BadArguments;
            i += 1;
            out_path = argv[i];
        } else if (std.mem.startsWith(u8, arg, "--out=")) {
            out_path = arg[6..];
        } else if (std.mem.eql(u8, arg, "--version")) {
            if (i + 1 >= argv.len) return error.BadArguments;
            i += 1;
            version = argv[i];
        } else if (std.mem.eql(u8, arg, "--query")) {
            if (i + 1 >= argv.len) return error.BadArguments;
            i += 1;
            query = argv[i];
        } else if (std.mem.eql(u8, arg, "--properties")) {
            show_props = true;
        } else if (std.mem.eql(u8, arg, "--events")) {
            show_events = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print(
                \\zigwinrt-graph-gen — WinUI 3 类型关系图谱生成器 (docs/28)
                \\
                \\用法:
                \\  zigwinrt-graph-gen [--winmd <p1,p2,...>] [--out <out.json>] [--version <v>]
                \\  zigwinrt-graph-gen [--winmd <...>] --query <TypeName> [--properties] [--events]
                \\
                \\默认输出 docs/winmd-graph.json；--query 打印某类型的继承/接口/属性/事件。
                \\
            , .{});
            return;
        } else return error.BadArguments;
    }

    // Load all WinMDs into per-file models.
    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    var pit = std.mem.splitScalar(u8, winmd_paths, ',');
    while (pit.next()) |p| if (p.len != 0) try paths.append(a, p);

    var readers = try a.alloc(winmd.Reader, paths.items.len);
    var models = try a.alloc(Model, paths.items.len);
    for (paths.items, 0..) |p, pi| {
        const blob = try cwd.readFileAlloc(io, p, a, .limited(64 * 1024 * 1024));
        readers[pi] = try winmd.Reader.init(a, blob);
        models[pi] = try Model.init(a, &readers[pi]);
    }

    // WinMD inputs are serialized so generator① can emit WINMD_INPUTS from the
    // graph alone (it no longer takes the WinMD paths on its own CLI).
    const g = try graph.buildGraph(a, models, version, paths.items);

    if (query) |q| {
        try printQuery(g, q, show_props, show_events, io);
        return;
    }

    try writeJson(g, out_path, io, cwd, a);
    std.debug.print("graph: wrote {s} ({d} types)\n", .{ out_path, g.types.len });
}

fn printQuery(g: graph.Graph, q: []const u8, show_props: bool, show_events: bool, io: std.Io) !void {
    var found = false;
    var buf: [4096]u8 = undefined;
    var re_buf: [16]u8 = undefined;
    var fw = std.Io.File.Writer.init(.stdout(), io, &buf);
    const out = &fw.interface;
    for (g.types) |t| {
        // Match by full name (exact) or short name suffix.
        const short = shortOf(t.full);
        if (!std.mem.eql(u8, t.full, q) and !std.mem.eql(u8, short, q)) continue;
        found = true;
        try out.print("TYPE {s}\n  kind={s} assembly={s}\n  extends={s}\n  factory={s}\n", .{
            t.full, @tagName(t.kind), t.assembly,
            if (t.extends.len != 0) t.extends else "(none)",
            if (t.factory.len != 0) t.factory else "(none)",
        });
        try out.writeAll("  interfaces:\n");
        for (t.interfaces) |iface| try out.print("    - {s}\n", .{iface});
        if (show_props) {
            try out.print("  properties ({d}):\n", .{t.properties.len});
            for (t.properties) |p| {
                const re = if (p.return_elem) |e| std.fmt.bufPrint(&re_buf, "{x}", .{e}) catch "?" else "?";
                try out.print("    {s} [iface={s}] get={s} put={s} ret=0x{s} typeRef={s}\n", .{
                    p.name,
                    if (p.iface.len != 0) p.iface else "(self)",
                    p.get orelse "-", p.put orelse "-", re,
                    if (p.type_ref.len != 0) p.type_ref else "-",
                });
            }
        }
        if (show_events) {
            try out.print("  events ({d}):\n", .{t.events.len});
            for (t.events) |e| {
                try out.print("    {s} [iface={s}] add={s} remove={s} delegate={s}\n", .{
                    e.name,
                    if (e.iface.len != 0) e.iface else "(self)",
                    if (e.add.len != 0) e.add else "-",
                    if (e.remove.len != 0) e.remove else "-",
                    if (e.delegate.len != 0) e.delegate else "-",
                });
            }
        }
        try out.flush();
    }
    if (!found) {
        try out.print("NOT FOUND: {s}\n", .{q});
        try out.flush();
    }
}

fn writeJson(g: graph.Graph, path: []const u8, io: std.Io, cwd: std.Io.Dir, a: std.mem.Allocator) !void {
    var file = try cwd.createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    var buf: [16384]u8 = undefined;
    var fw = file.writer(io, &buf);
    const w = &fw.interface;

    try w.writeAll("{\n  \"GENERATED\": \"DO NOT EDIT — regenerate with: zig build graph\",\n  \"version\": ");
    try std.json.Stringify.value(g.version, .{}, w);
    try writeStrArray(w, "winmd_inputs", g.winmd_inputs);
    try w.writeAll(",\n  \"type_refs\": [");
    for (g.type_refs, 0..) |tr, tri| {
        if (tri != 0) try w.writeAll(", ");
        try w.writeAll("{\"assembly\": ");
        try std.json.Stringify.value(tr.assembly, .{}, w);
        try writeStrArray(w, "names", tr.names);
        try w.writeAll("}");
    }
    try w.writeAll("],\n  \"types\": [\n");
    for (g.types, 0..) |t, idx| {
        try w.writeAll("    {\"full\": ");
        try std.json.Stringify.value(t.full, .{}, w);
        try w.print(", \"kind\": \"{s}\", \"assembly\": ", .{@tagName(t.kind)});
        try std.json.Stringify.value(t.assembly, .{}, w);
        try w.writeAll(", \"extends\": ");
        try std.json.Stringify.value(t.extends, .{}, w);
        try w.writeAll(", \"iid\": ");
        try std.json.Stringify.value(t.iid, .{}, w);
        try w.print(", \"activatable\": {}, \"composable\": {}, \"factory\": ", .{ t.activatable, t.composable });
        try std.json.Stringify.value(t.factory, .{}, w);
        try writeStrArray(w, "interfaces", t.interfaces);
        try writeStrArray(w, "methods_names", try methodsNames(a, t.methods));
        try writeMethods(w, t.methods);
        try writeStructFields(w, t.struct_fields);
        try writeProperties(w, t.properties);
        try writeEvents(w, t.events);
        try writeEnumMembers(w, t.enum_members);
        try w.writeAll("}");
        if (idx + 1 < g.types.len) try w.writeAll(",");
        try w.writeAll("\n");
    }
    try w.writeAll("  ]\n}\n");
    try w.flush();
}

fn methodsNames(a: std.mem.Allocator, methods: []const graph.MethodFact) ![]const []const u8 {
    var out = try a.alloc([]const u8, methods.len);
    for (methods, 0..) |m, i| out[i] = m.name;
    return out;
}

/// methods: full facts with raw sig hex (generator① needs the sig bytes;
/// methods_names above stays for generators②④).
fn writeMethods(w: anytype, methods: []const graph.MethodFact) !void {
    try w.writeAll(", \"methods\": [");
    for (methods, 0..) |m, i| {
        if (i != 0) try w.writeAll(", ");
        try w.writeAll("{\"name\": ");
        try std.json.Stringify.value(m.name, .{}, w);
        try w.writeAll(", \"sig\": ");
        try std.json.Stringify.value(m.sig_hex, .{}, w);
        try w.writeAll("}");
    }
    try w.writeAll("]");
}

/// structFields: raw FieldSig hex (includes the 0x06 FIELD prefix).
fn writeStructFields(w: anytype, fields: []const graph.FieldFact) !void {
    try w.writeAll(", \"structFields\": [");
    for (fields, 0..) |f, i| {
        if (i != 0) try w.writeAll(", ");
        try w.writeAll("{\"name\": ");
        try std.json.Stringify.value(f.name, .{}, w);
        try w.writeAll(", \"sig\": ");
        try std.json.Stringify.value(f.sig_hex, .{}, w);
        try w.writeAll("}");
    }
    try w.writeAll("]");
}

fn writeStrArray(w: anytype, key: []const u8, items: []const []const u8) !void {
    try w.print(", \"{s}\": [", .{key});
    for (items, 0..) |s, i| {
        if (i != 0) try w.writeAll(", ");
        try std.json.Stringify.value(s, .{}, w);
    }
    try w.writeAll("]");
}

fn writeProperties(w: anytype, props: []const graph.PropertyFact) !void {
    try w.writeAll(", \"properties\": [");
    for (props, 0..) |p, i| {
        if (i != 0) try w.writeAll(", ");
        try w.writeAll("{\"name\": ");
        try std.json.Stringify.value(p.name, .{}, w);
        try w.writeAll(", \"iface\": ");
        try std.json.Stringify.value(p.iface, .{}, w);
        try w.writeAll(", \"get\": ");
        try std.json.Stringify.value(p.get orelse "", .{}, w);
        try w.writeAll(", \"put\": ");
        try std.json.Stringify.value(p.put orelse "", .{}, w);
        try w.print(", \"returnElem\": ", .{});
        if (p.return_elem) |e| try w.print("{d}", .{e}) else try w.writeAll("null");
        try w.writeAll(", \"typeRef\": ");
        try std.json.Stringify.value(p.type_ref, .{}, w);
        try w.writeAll("}");
    }
    try w.writeAll("]");
}

fn writeEvents(w: anytype, events: []const graph.EventFact) !void {
    try w.writeAll(", \"events\": [");
    for (events, 0..) |e, i| {
        if (i != 0) try w.writeAll(", ");
        try w.writeAll("{\"name\": ");
        try std.json.Stringify.value(e.name, .{}, w);
        try w.writeAll(", \"iface\": ");
        try std.json.Stringify.value(e.iface, .{}, w);
        try w.writeAll(", \"add\": ");
        try std.json.Stringify.value(e.add, .{}, w);
        try w.writeAll(", \"remove\": ");
        try std.json.Stringify.value(e.remove, .{}, w);
        try w.writeAll(", \"delegate\": ");
        try std.json.Stringify.value(e.delegate, .{}, w);
        try writeStrArray(w, "delegateArgs", e.delegate_args);
        try w.writeAll("}");
    }
    try w.writeAll("]");
}

fn writeEnumMembers(w: anytype, members: []const graph.EnumMember) !void {
    if (members.len == 0) return;
    try w.writeAll(", \"enumMembers\": [");
    for (members, 0..) |m, i| {
        if (i != 0) try w.writeAll(", ");
        try w.writeAll("{\"name\": ");
        try std.json.Stringify.value(m.name, .{}, w);
        try w.print(", \"value\": {d}}}", .{m.value});
    }
    try w.writeAll("]");
}
