//! The tabs and panes of a window, saved when it closes. Pure, no GTK.

const std = @import("std");
const L = @import("layout.zig");

pub const Zoom = enum { fit_width, fit_page, fit_column, custom };

/// The column or figure that column zoom shows.
pub const Column = struct { page: usize, idx: usize, rect: L.Rect };

pub const Pane = struct {
    path: []const u8,
    page: usize = 0,
    /// The top of the view, in points below the top of the page.
    offset: f64 = 0,
    zoom: Zoom = .fit_width,
    pct: f64 = 100,
    /// Quarter turns clockwise.
    rot: u2 = 0,
    spread: L.Spread = .single,
    column: ?Column = null,
    column_w: f64 = 0,
    focus: bool = false,
};

pub const Split = struct { cols: bool, ratio: f64, a: Node, b: Node };

pub const Node = union(enum) { pane: Pane, split: *const Split };

pub const Session = struct {
    version: u32 = version,
    /// Index of the selected tab.
    tab: usize = 0,
    tabs: []const Node = &.{},
};

pub const version: u32 = 1;

/// `{state_dir}/zpdf/session.json`.
pub fn filePath(buf: []u8, state_dir: []const u8) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/zpdf/session.json", .{state_dir}, 0);
}

pub fn encode(gpa: std.mem.Allocator, s: Session) ![]u8 {
    return std.json.Stringify.valueAlloc(gpa, s, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
}

pub fn decode(gpa: std.mem.Allocator, text: []const u8) !std.json.Parsed(Session) {
    const p = try std.json.parseFromSlice(Session, gpa, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    errdefer p.deinit();
    if (p.value.version > version) return error.UnsupportedVersion;
    return p;
}

pub fn countPanes(n: Node) usize {
    return switch (n) {
        .pane => 1,
        .split => |sp| countPanes(sp.a) + countPanes(sp.b),
    };
}

const t = std.testing;

test "nested splits survive a round trip" {
    const inner: Split = .{
        .cols = false,
        .ratio = 0.25,
        .a = .{ .pane = .{ .path = "/b \"x\".pdf", .page = 3, .offset = -12.5, .zoom = .custom, .pct = 140, .rot = 3, .spread = .cover, .focus = true } },
        .b = .{ .pane = .{ .path = "/c.pdf", .zoom = .fit_column, .column = .{ .page = 1, .idx = 2, .rect = .{ .x = 1, .y = 2, .w = 3, .h = 4 } }, .column_w = 200 } },
    };
    const outer: Split = .{ .cols = true, .ratio = 0.5, .a = .{ .pane = .{ .path = "/a.pdf" } }, .b = .{ .split = &inner } };
    const s: Session = .{ .tab = 1, .tabs = &.{ .{ .pane = .{ .path = "/a.pdf" } }, .{ .split = &outer } } };
    try t.expectEqual(@as(usize, 3), countPanes(s.tabs[1]));

    const text = try encode(t.allocator, s);
    defer t.allocator.free(text);
    const p = try decode(t.allocator, text);
    defer p.deinit();
    try t.expectEqualDeep(s, p.value);
}

test "damaged and newer files are refused" {
    try t.expectError(error.UnexpectedEndOfInput, decode(t.allocator, "{\"tabs\":["));
    try t.expectError(error.UnsupportedVersion, decode(t.allocator, "{\"version\":2}"));
}
