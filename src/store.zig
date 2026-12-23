//! Sidecar annotation store. Annotations and bookmarks made in zpdf are kept
//! in one JSON file per document, named after the SHA-256 of the file's bytes,
//! so they follow the content when the file is moved, renamed or copied. The
//! PDF itself only changes on `:w`.
const std = @import("std");
const config = @import("config.zig");
const bmarks = @import("bookmarks.zig");

pub const version: u32 = 3;

/// A stored annotation, in PDF coordinates (points, origin bottom-left).
pub const Entry = struct {
    page: u32,
    type: Type,
    /// x1, y1, x2, y2.
    rect: [4]f64,
    /// Text-markup quadrilaterals as p1.x, p1.y, p2.x, p2.y, p3.x, p3.y, p4.x, p4.y.
    quads: []const [8]f64 = &.{},
    /// "#rrggbb".
    color: ?[]const u8 = null,
    contents: []const u8 = "",
    author: []const u8 = "",
    /// Free text only: font family, PopplerWeight, size in points and text color.
    font: []const u8 = "",
    weight: i32 = 400,
    size: f64 = 12,
    font_color: ?[]const u8 = null,
    /// Ink only: the strokes, each a list of x, y points.
    paths: []const []const [2]f64 = &.{},
    /// Ink, square and circle: line width in points.
    width: ?f64 = null,
    /// Square and circle: fill color "#rrggbb".
    interior: ?[]const u8 = null,

    pub const Type = enum { highlight, underline, strikeout, note, free_text, ink, square, circle };
};

pub const File = struct {
    version: u32 = version,
    /// Where the document was last opened. Informational only.
    path: []const u8 = "",
    annotations: []const Entry = &.{},
    bookmarks: []const bmarks.Bookmark = &.{},
};

/// Lower-case hex SHA-256 of `data`.
pub fn digest(data: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

/// `{data_dir}/zpdf/annotations`.
pub fn dirPath(buf: []u8, data_dir: []const u8) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/zpdf/annotations", .{data_dir}, 0);
}

/// `{data_dir}/zpdf/annotations/{hex}.json`.
pub fn filePath(buf: []u8, data_dir: []const u8, hex: []const u8) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/zpdf/annotations/{s}.json", .{ data_dir, hex }, 0);
}

/// Where reading a document stopped: the top of the view, in points below the
/// top of `page` (0-based).
pub const Position = struct { page: u32, offset: f64 };

/// `{state_dir}/zpdf/positions`. Positions have their own files so that saving
/// one never rewrites annotations.
pub fn positionDir(buf: []u8, state_dir: []const u8) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/zpdf/positions", .{state_dir}, 0);
}

/// `{state_dir}/zpdf/positions/{hex}.json`.
pub fn positionPath(buf: []u8, state_dir: []const u8, hex: []const u8) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/zpdf/positions/{s}.json", .{ state_dir, hex }, 0);
}

pub fn encodePosition(buf: []u8, p: Position) ![]u8 {
    return std.fmt.bufPrint(buf, "{{\"page\":{d},\"offset\":{d:.2}}}\n", .{ p.page, p.offset });
}

/// Null when `text` is damaged or does not fit a document of `pages` pages.
pub fn decodePosition(gpa: std.mem.Allocator, text: []const u8, pages: usize) ?Position {
    const p = std.json.parseFromSlice(Position, gpa, text, .{ .ignore_unknown_fields = true }) catch return null;
    defer p.deinit();
    return if (p.value.page < pages and std.math.isFinite(p.value.offset)) p.value else null;
}

pub fn encode(gpa: std.mem.Allocator, f: File) ![]u8 {
    return std.json.Stringify.valueAlloc(gpa, f, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
}

pub fn decode(gpa: std.mem.Allocator, text: []const u8) !std.json.Parsed(File) {
    const p = try std.json.parseFromSlice(File, gpa, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    if (p.value.version > version) {
        p.deinit();
        return error.UnsupportedVersion;
    }
    return p;
}

pub fn formatColor(rgb: [3]u8, buf: *[7]u8) []const u8 {
    return std.fmt.bufPrint(buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ rgb[0], rgb[1], rgb[2] }) catch unreachable;
}

pub fn parseColor(s: ?[]const u8) ?[3]u8 {
    return config.parseColor(s orelse return null);
}

const t = std.testing;

test "digest" {
    try t.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &digest("abc"));
}

test "round trip" {
    const quads = [_][8]f64{.{ 1, 2, 3, 4, 5, 6, 7, 8.5 }};
    const entries = [_]Entry{
        .{ .page = 2, .type = .highlight, .rect = .{ 1, 2, 3, 4 }, .quads = &quads, .color = "#ffd84d", .contents = "a \"quoted\"\nline" },
        .{ .page = 0, .type = .free_text, .rect = .{ 10, 20, 30, 40 }, .contents = "hi", .font = "Helvetica", .weight = 700, .size = 14, .font_color = "#d93025" },
    };
    const text = try encode(t.allocator, .{ .path = "/tmp/x.pdf", .annotations = &entries });
    defer t.allocator.free(text);
    const p = try decode(t.allocator, text);
    defer p.deinit();
    try t.expectEqual(@as(usize, 2), p.value.annotations.len);
    const a = p.value.annotations[0];
    try t.expectEqual(Entry.Type.highlight, a.type);
    try t.expectEqual(@as(f64, 8.5), a.quads[0][7]);
    try t.expectEqualStrings("a \"quoted\"\nline", a.contents);
    try t.expectEqual(@as(?[3]u8, .{ 0xff, 0xd8, 0x4d }), parseColor(a.color));
    const b = p.value.annotations[1];
    try t.expectEqual(Entry.Type.free_text, b.type);
    try t.expectEqual(@as(i32, 700), b.weight);
    try t.expectEqual(@as(?[]const u8, null), b.color);
    try t.expectEqualStrings("/tmp/x.pdf", p.value.path);
}

test "ink round trip" {
    const p0 = [_][2]f64{ .{ 1, 2 }, .{ 3, 4.5 } };
    const paths = [_][]const [2]f64{&p0};
    const entries = [_]Entry{
        .{ .page = 0, .type = .ink, .rect = .{ 0, 0, 5, 5 }, .paths = &paths, .width = 2.5, .color = "#1f5fd6" },
        .{ .page = 1, .type = .square, .rect = .{ 0, 0, 5, 5 }, .width = 1, .interior = "#ffeeee" },
    };
    const text = try encode(t.allocator, .{ .annotations = &entries });
    defer t.allocator.free(text);
    const p = try decode(t.allocator, text);
    defer p.deinit();
    try t.expectEqual(@as(f64, 4.5), p.value.annotations[0].paths[0][1][1]);
    try t.expectEqual(@as(?f64, 2.5), p.value.annotations[0].width);
    try t.expectEqual(Entry.Type.square, p.value.annotations[1].type);
    try t.expectEqualStrings("#ffeeee", p.value.annotations[1].interior.?);
}

test "bookmarks round trip" {
    const marks = [_]bmarks.Bookmark{
        .{ .name = "a", .page = 0, .offset = -3.5 },
        .{ .name = "chapter \"2\"", .page = 41, .offset = 120 },
    };
    const text = try encode(t.allocator, .{ .bookmarks = &marks });
    defer t.allocator.free(text);
    const p = try decode(t.allocator, text);
    defer p.deinit();
    try t.expectEqual(@as(usize, 0), p.value.annotations.len);
    try t.expectEqual(@as(usize, 2), p.value.bookmarks.len);
    try t.expectEqualStrings("a", p.value.bookmarks[0].name);
    try t.expectEqual(@as(f64, -3.5), p.value.bookmarks[0].offset);
    try t.expectEqualStrings("chapter \"2\"", p.value.bookmarks[1].name);
    try t.expectEqual(@as(u32, 41), p.value.bookmarks[1].page);
}

test "position round trip" {
    var buf: [128]u8 = undefined;
    const text = try encodePosition(&buf, .{ .page = 11, .offset = -230.5 });
    const p = decodePosition(t.allocator, text, 12).?;
    try t.expectEqual(@as(u32, 11), p.page);
    try t.expectEqual(@as(f64, -230.5), p.offset);
    try t.expectEqual(@as(?Position, null), decodePosition(t.allocator, text, 11));
    try t.expectEqual(@as(?Position, null), decodePosition(t.allocator, "{\"page\":", 12));
}

test "defaults and unknown fields" {
    const p = try decode(t.allocator,
        \\{"annotations":[{"page":1,"type":"note","rect":[0,0,20,20],"future":true}]}
    );
    defer p.deinit();
    try t.expectEqual(Entry.Type.note, p.value.annotations[0].type);
    try t.expectEqualStrings("", p.value.annotations[0].contents);
    try t.expectEqual(@as(usize, 0), p.value.bookmarks.len);
    try t.expectError(error.UnsupportedVersion, decode(t.allocator, "{\"version\":99}"));
}

test "color" {
    var buf: [7]u8 = undefined;
    try t.expectEqualStrings("#0a0bff", formatColor(.{ 10, 11, 255 }, &buf));
}
