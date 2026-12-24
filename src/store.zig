//! Sidecar annotation store. Annotations and bookmarks made in zpdf are kept
//! in one JSON file per document, named after the SHA-256 of the file's bytes,
//! so they follow the content when the file is moved, renamed or copied. A new
//! version of the file at the same path takes them over (see `carry.zig`). The
//! PDF itself only changes on `:w`.
const std = @import("std");
const config = @import("config.zig");
const bmarks = @import("bookmarks.zig");
const carry = @import("carry.zig");

pub const version: u32 = 3;

/// A stored annotation, in PDF coordinates (points, origin bottom-left).
pub const Entry = struct {
    /// Identifies the annotation in every window that has it. `decode` fills
    /// it in for files written before entries had one.
    id: []const u8 = "",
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
    /// Where the document was last opened. A new version of the document at
    /// this path takes the annotations and bookmarks over; `path` is then
    /// empty here.
    path: []const u8 = "",
    annotations: []const Entry = &.{},
    bookmarks: []const bmarks.Bookmark = &.{},
    /// The text at each annotation and bookmark, to find it in a new version.
    /// `merge` leaves these to the caller.
    anchors: []const carry.Anchor = &.{},
    bookmark_anchors: []const carry.Anchor = &.{},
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

/// `{state_dir}/zpdf/positions/path-{hex}.json`: the last position in any
/// version of the document at `path`, for a version without its own.
pub fn pathPositionPath(buf: []u8, state_dir: []const u8, path: []const u8) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/zpdf/positions/path-{s}.json", .{ state_dir, &digest(path) }, 0);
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
    var p = try std.json.parseFromSlice(File, gpa, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    errdefer p.deinit();
    if (p.value.version > version) return error.UnsupportedVersion;
    p.value.annotations = try fillIds(p.arena.allocator(), p.value.annotations);
    return p;
}

pub fn formatColor(rgb: [3]u8, buf: *[7]u8) []const u8 {
    return std.fmt.bufPrint(buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ rgb[0], rgb[1], rgb[2] }) catch unreachable;
}

pub fn parseColor(s: ?[]const u8) ?[3]u8 {
    return config.parseColor(s orelse return null);
}

pub const id_len = 16;

/// Gives entries without a usable id one made from their content, so that all
/// windows reading the same file agree on it.
fn fillIds(a: std.mem.Allocator, entries: []const Entry) ![]const Entry {
    const out = try a.dupe(Entry, entries);
    for (out, 0..) |*e, i| {
        if (e.id.len == id_len) continue;
        // Identical annotations are told apart by their order.
        var nth: usize = 0;
        for (entries[0..i]) |p| nth += @intFromBool(same(p, entries[i]));
        const text = try std.fmt.allocPrint(a, "{d}{s}", .{ nth, try std.json.Stringify.valueAlloc(a, entries[i], .{}) });
        e.id = try a.dupe(u8, digest(text)[0..id_len]);
    }
    return out;
}

/// Deep equality; slices compare by content.
fn same(a: anytype, b: @TypeOf(a)) bool {
    switch (@typeInfo(@TypeOf(a))) {
        .@"struct" => |s| {
            inline for (s.field_names) |f| if (!same(@field(a, f), @field(b, f))) return false;
            return true;
        },
        .pointer, .array => {
            if (a.len != b.len) return false;
            for (a, b) |x, y| if (!same(x, y)) return false;
            return true;
        },
        .optional => return if (a) |x| (if (b) |y| same(x, y) else false) else b == null,
        else => return a == b,
    }
}

/// What a window and the store file held when they were last in step. The two
/// are kept apart because an annotation read back from poppler can differ
/// slightly from the entry it was made from.
pub const Base = struct { mine: File = .{}, disk: File = .{} };

pub const Merged = struct {
    file: File,
    /// Entries of `file` that this window lacks or has an outdated version of.
    incoming: []const Entry,
};

/// Combines this window's state with a store file that other windows may have
/// written since `base`. Additions, edits and deletions from both sides are
/// kept. When both changed the same item, an edit beats a deletion by another
/// window, and this window's change wins otherwise.
pub fn merge(a: std.mem.Allocator, base: Base, mine: File, disk: File) !Merged {
    var incoming: std.ArrayList(Entry) = .empty;
    var marks: std.ArrayList(bmarks.Bookmark) = .empty;
    var out = mine;
    out.annotations = try mergeItems(Entry, "id", a, base.mine.annotations, base.disk.annotations, mine.annotations, disk.annotations, &incoming);
    out.bookmarks = try mergeItems(bmarks.Bookmark, "name", a, base.mine.bookmarks, base.disk.bookmarks, mine.bookmarks, disk.bookmarks, &marks);
    return .{ .file = out, .incoming = incoming.items };
}

fn mergeItems(
    comptime T: type,
    comptime key: []const u8,
    a: std.mem.Allocator,
    base_mine: []const T,
    base_disk: []const T,
    mine: []const T,
    disk: []const T,
    incoming: *std.ArrayList(T),
) ![]const T {
    const Index = struct {
        map: std.StringHashMapUnmanaged(T) = .empty,
        fn init(al: std.mem.Allocator, items: []const T) !@This() {
            var self: @This() = .{};
            for (items) |x| try self.map.put(al, @field(x, key), x);
            return self;
        }
        /// Whether `x` differs from the indexed item; true when there is none.
        fn changed(self: @This(), x: T) bool {
            return if (self.map.get(@field(x, key))) |y| !same(x, y) else true;
        }
    };
    const was_mine: Index = try .init(a, base_mine);
    const was_disk: Index = try .init(a, base_disk);
    const on_disk: Index = try .init(a, disk);
    const here: Index = try .init(a, mine);
    var out: std.ArrayList(T) = .empty;
    for (mine) |x| {
        const k = @field(x, key);
        const edited = was_mine.changed(x);
        if (on_disk.map.get(k)) |d| {
            const theirs = !edited and was_disk.changed(d);
            if (theirs) try incoming.append(a, d);
            try out.append(a, if (theirs) d else x);
        } else if (edited or !was_disk.map.contains(k)) try out.append(a, x);
    }
    for (disk) |d| {
        const k = @field(d, key);
        if (here.map.contains(k) or was_mine.map.contains(k)) continue;
        try incoming.append(a, d);
        try out.append(a, d);
    }
    return out.items;
}

const t = std.testing;

/// `spec` lists annotations as id letter and page digit, bookmarks as '\'',
/// name and page digit: "a1b2'm3".
fn testFile(a: std.mem.Allocator, spec: []const u8) !File {
    var es: std.ArrayList(Entry) = .empty;
    var ms: std.ArrayList(bmarks.Bookmark) = .empty;
    var i: usize = 0;
    while (i < spec.len) {
        const mark = spec[i] == '\'';
        if (mark) i += 1;
        const page = spec[i + 1] - '0';
        if (mark) try ms.append(a, .{ .name = spec[i..][0..1], .page = page }) else try es.append(a, .{ .id = spec[i..][0..1], .page = page, .type = .note, .rect = @splat(0) });
        i += 2;
    }
    return .{ .annotations = es.items, .bookmarks = ms.items };
}

fn testSpec(a: std.mem.Allocator, f: File) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (f.annotations) |e| try out.appendSlice(a, &.{ e.id[0], '0' + @as(u8, @intCast(e.page)) });
    for (f.bookmarks) |m| try out.appendSlice(a, &.{ '\'', m.name[0], '0' + @as(u8, @intCast(m.page)) });
    return out.items;
}

test "merge" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { base: []const u8, mine: []const u8, disk: []const u8, want: []const u8, incoming: []const u8 = "" }{
        // Nothing happened elsewhere.
        .{ .base = "a1", .mine = "a1b2", .disk = "a1", .want = "a1b2" },
        // Both windows added something.
        .{ .base = "", .mine = "a1'x1", .disk = "b2'y2", .want = "a1b2'x1'y2", .incoming = "b2" },
        .{ .base = "'x1", .mine = "'x1'y2", .disk = "'x1'z3", .want = "'x1'y2'z3" },
        // Deleted here, untouched there.
        .{ .base = "a1b2'x1", .mine = "b2", .disk = "a1b2'x1", .want = "b2" },
        // Deleted there, untouched here.
        .{ .base = "a1b2'x1", .mine = "a1b2'x1", .disk = "b2", .want = "b2" },
        // Edited there, untouched here.
        .{ .base = "a1'x1", .mine = "a1'x1", .disk = "a5'x5", .want = "a5'x5", .incoming = "a5" },
        // Edited here, untouched there.
        .{ .base = "a1'x1", .mine = "a5'x5", .disk = "a1'x1", .want = "a5'x5" },
        // Edited here and there: this window is the last writer.
        .{ .base = "a1", .mine = "a5", .disk = "a6", .want = "a5" },
        // Edited here, deleted there.
        .{ .base = "a1", .mine = "a5", .disk = "", .want = "a5" },
    };
    for (cases) |x| {
        errdefer std.debug.print("base {s} mine {s} disk {s}\n", .{ x.base, x.mine, x.disk });
        const base = try testFile(a, x.base);
        const m = try merge(a, .{ .mine = base, .disk = base }, try testFile(a, x.mine), try testFile(a, x.disk));
        try t.expectEqualStrings(x.want, try testSpec(a, m.file));
        try t.expectEqualStrings(x.incoming, try testSpec(a, .{ .annotations = m.incoming }));
    }
}

test "merge tolerates an inexact round trip through poppler" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The file says page 1; poppler reads it back as page 2.
    const mine = try testFile(a, "a2");
    const disk = try testFile(a, "a1");
    const m = try merge(a, .{ .mine = mine, .disk = disk }, mine, disk);
    try t.expectEqual(@as(usize, 0), m.incoming.len);
    // An entry that could not be shown here stays in the file.
    const n = try merge(a, .{ .mine = .{}, .disk = disk }, .{}, disk);
    try t.expectEqualStrings("a1", try testSpec(a, n.file));
}

test "entries without an id get a stable, distinct one" {
    const text =
        \\{"annotations":[{"page":1,"type":"note","rect":[0,0,2,2]},{"page":1,"type":"note","rect":[0,0,2,2]},{"id":"0123456789abcdef","page":1,"type":"note","rect":[0,0,2,2]}]}
    ;
    const p = try decode(t.allocator, text);
    defer p.deinit();
    const q = try decode(t.allocator, text);
    defer q.deinit();
    const x = p.value.annotations;
    try t.expectEqual(@as(usize, id_len), x[0].id.len);
    try t.expect(!std.mem.eql(u8, x[0].id, x[1].id));
    for (x, q.value.annotations) |i, j| try t.expectEqualStrings(i.id, j.id);
    try t.expectEqualStrings("0123456789abcdef", x[2].id);
}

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
