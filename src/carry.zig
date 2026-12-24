//! Finds the place of an annotation or bookmark in a new version of its
//! document by the text it was on. Pure, no GTK.

const std = @import("std");
const text = @import("text.zig");
const Char = text.Char;
const Rect = @import("layout.zig").Rect;
const Entry = @import("store.zig").Entry;
const Bookmark = @import("bookmarks.zig").Bookmark;

/// The text at an annotation or a bookmark, kept in the store because the
/// old version of the document is gone when a new one has to be searched.
pub const Anchor = struct {
    /// Id of the annotation or name of the bookmark.
    id: []const u8,
    /// Where the item was when the anchor was made (a bookmark's offset comes
    /// first in `rect`). An item that is elsewhere now needs a new anchor.
    page: u32,
    rect: [4]f64,
    /// The marked text, or the closest line for items that mark no text.
    /// Empty on a page without text.
    text: []const u8 = "",
    before: []const u8 = "",
    after: []const u8 = "",
    /// Top left of the closest line, in the coordinates of the item. Not
    /// used for marked text.
    at: [2]f64 = .{ 0, 0 },

    pub fn fits(an: Anchor, page: u32, rect: [4]f64) bool {
        if (an.page != page) return false;
        // Poppler returns slightly different numbers than it was given.
        for (an.rect, rect) |x, y| if (@abs(x - y) > 0.5) return false;
        return true;
    }
};

pub fn find(anchors: []const Anchor, id: []const u8) ?Anchor {
    for (anchors) |an| if (std.mem.eql(u8, an.id, id)) return an;
    return null;
}

/// Characters of context kept on each side.
const context = 32;
/// Matching characters, context included, that tell a place from a chance match.
const enough = 16;

/// Chars `from..to` (end exclusive).
pub const Range = struct { from: usize, to: usize };

fn marksText(e: Entry) bool {
    return e.type == .highlight or e.type == .underline or e.type == .strikeout;
}

/// The anchor of `e`, which is on a page with text `pt` and height `h`.
pub fn ofAnnot(a: std.mem.Allocator, pt: text.PageText, h: f64, e: Entry) !Anchor {
    var an: Anchor = .{ .id = e.id, .page = e.page, .rect = e.rect };
    if (marksText(e)) {
        const rects = try a.alloc(Rect, e.quads.len);
        for (e.quads, rects) |q, *r| {
            const x = @min(q[0], q[2], q[4], q[6]);
            const top = @max(q[1], q[3], q[5], q[7]);
            r.* = .{ .x = x, .y = h - top, .w = @max(q[0], q[2], q[4], q[6]) - x, .h = top - @min(q[1], q[3], q[5], q[7]) };
        }
        if (covered(pt.chars, rects)) |r| try describe(a, pt.chars, r, &an);
        return an;
    }
    const near = pt.nearest((e.rect[0] + e.rect[2]) / 2, h - (e.rect[1] + e.rect[3]) / 2) orelse return an;
    const ln = writtenLine(pt, pt.line_of[near]) orelse return an;
    try describe(a, pt.chars, .{ .from = ln.start, .to = ln.end }, &an);
    an.at = .{ ln.rect.x, h - ln.rect.y };
    return an;
}

/// The anchor of `m`, which is on a page with text `pt`.
pub fn ofMark(a: std.mem.Allocator, pt: text.PageText, m: Bookmark) !Anchor {
    var an: Anchor = .{ .id = m.name, .page = m.page, .rect = markRect(m) };
    if (pt.chars.len == 0) return an;
    const ln = writtenLine(pt, pt.line_of[pt.firstBelow(m.offset)]) orelse return an;
    try describe(a, pt.chars, .{ .from = ln.start, .to = ln.end }, &an);
    an.at = .{ ln.rect.x, ln.rect.y };
    return an;
}

pub fn markRect(m: Bookmark) [4]f64 {
    return .{ m.offset, 0, 0, 0 };
}

/// Line `first` or the next one that is not blank.
fn writtenLine(pt: text.PageText, first: usize) ?text.Line {
    for (pt.lines[first..]) |ln| {
        for (pt.chars[ln.start..ln.end]) |ch| if (counts(ch.cp)) return ln;
    }
    return null;
}

/// Moves `e` to `to`, the place of its anchor `an`, on a page with text `pt`
/// and size `w` by `h`. Returns the anchor there, which is for the same text.
pub fn moveAnnot(a: std.mem.Allocator, pt: text.PageText, w: f64, h: f64, e: *Entry, an: Anchor, to: Hit) !Anchor {
    e.page = @intCast(to.page);
    var new: Anchor = .{ .id = e.id, .page = e.page, .rect = e.rect };
    try describe(a, pt.chars, to.range, &new);
    if (marksText(e.*)) {
        var rects: std.ArrayList(Rect) = .empty;
        try pt.selectionRects(a, to.range.from, to.range.to - 1, &rects);
        const quads = try a.alloc([8]f64, rects.items.len);
        var box: ?Rect = null;
        for (rects.items, quads) |r, *q| {
            const top = h - r.y;
            const bottom = top - r.h;
            q.* = .{ r.x, top, r.x + r.w, top, r.x, bottom, r.x + r.w, bottom };
            box = text.unite(box, r);
        }
        e.quads = quads;
        if (box) |b| e.rect = .{ b.x, h - b.y - b.h, b.x + b.w, h - b.y };
        new.rect = e.rect;
        return new;
    }
    const ln = pt.lines[pt.line_of[to.range.from]].rect;
    const dx = within(ln.x - an.at[0], e.rect[0], e.rect[2], w);
    const dy = within(h - ln.y - an.at[1], e.rect[1], e.rect[3], h);
    e.rect = .{ e.rect[0] + dx, e.rect[1] + dy, e.rect[2] + dx, e.rect[3] + dy };
    const paths = try a.alloc([]const [2]f64, e.paths.len);
    for (e.paths, paths) |old, *path| {
        const pts = try a.dupe([2]f64, old);
        for (pts) |*p| p.* = .{ p[0] + dx, p[1] + dy };
        path.* = pts;
    }
    e.paths = paths;
    new.rect = e.rect;
    new.at = .{ ln.x, h - ln.y };
    return new;
}

/// `d`, limited so that `lo..hi` moved by it stays inside `0..size`.
fn within(d: f64, lo: f64, hi: f64, size: f64) f64 {
    return @max(@min(d, size - hi), -lo);
}

/// Moves `m` to `to`, the place of its anchor `an`, on a page with text `pt`.
/// Returns the anchor there, which is for the same text.
pub fn moveMark(a: std.mem.Allocator, pt: text.PageText, m: *Bookmark, an: Anchor, to: Hit) !Anchor {
    const ln = pt.lines[pt.line_of[to.range.from]].rect;
    m.page = @intCast(to.page);
    m.offset += ln.y - an.at[1];
    var new: Anchor = .{ .id = m.name, .page = m.page, .rect = markRect(m.*), .at = .{ ln.x, ln.y } };
    try describe(a, pt.chars, to.range, &new);
    return new;
}

/// From the first to the last char whose center lies in one of `rects`.
fn covered(chars: []const Char, rects: []const Rect) ?Range {
    var out: ?Range = null;
    for (chars, 0..) |ch, i| {
        if (text.isSpace(ch.cp)) continue;
        const x = ch.rect.x + ch.rect.w / 2;
        const y = ch.rect.y + ch.rect.h / 2;
        for (rects) |r| {
            if (x < r.x or x > r.x + r.w or y < r.y or y > r.y + r.h) continue;
            const from = if (out) |o| o.from else i;
            out = .{ .from = from, .to = i + 1 };
            break;
        }
    }
    return out;
}

/// Fills in the text of `an`, which is at `r`.
fn describe(a: std.mem.Allocator, chars: []const Char, r: Range, an: *Anchor) !void {
    an.text = try utf8(a, chars[r.from..r.to]);
    var lo = r.from;
    var n: usize = 0;
    while (lo > 0 and n < context) : (lo -= 1) n += @intFromBool(counts(chars[lo - 1].cp));
    an.before = try utf8(a, chars[lo..r.from]);
    var hi = r.to;
    n = 0;
    while (hi < chars.len and n < context) : (hi += 1) n += @intFromBool(counts(chars[hi].cp));
    an.after = try utf8(a, chars[r.to..hi]);
}

fn utf8(a: std.mem.Allocator, chars: []const Char) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (chars) |ch| {
        const cp = if (text.isSpace(ch.cp)) ' ' else ch.cp;
        if (cp < ' ' or (cp == ' ' and out.items.len > 0 and out.items[out.items.len - 1] == ' ')) continue;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch continue;
        try out.appendSlice(a, buf[0..n]);
    }
    return out.items;
}

/// Spaces and hyphens move with the line breaks, so they are not compared.
fn counts(cp: u21) bool {
    return cp > ' ' and !text.isSpace(cp) and cp != '-' and cp != 0xad and cp != 0x2010 and cp != 0x2011;
}

/// The characters of a page that count, and their index among all chars.
pub const Flat = struct {
    cps: []const u21 = &.{},
    index: []const u32 = &.{},

    pub fn init(a: std.mem.Allocator, chars: []const Char) !Flat {
        var cps: std.ArrayList(u21) = try .initCapacity(a, chars.len);
        var index: std.ArrayList(u32) = try .initCapacity(a, chars.len);
        for (chars, 0..) |ch, i| if (counts(ch.cp)) {
            cps.appendAssumeCapacity(ch.cp);
            index.appendAssumeCapacity(@intCast(i));
        };
        return .{ .cps = cps.items, .index = index.items };
    }
};

fn flatten(a: std.mem.Allocator, s: []const u8) ![]const u21 {
    var out: std.ArrayList(u21) = .empty;
    var it = (try std.unicode.Utf8View.init(s)).iterator();
    while (it.nextCodepoint()) |cp| if (counts(cp)) try out.append(a, cp);
    return out.items;
}

pub const Hit = struct { page: usize, range: Range };

/// Where the text of `an` is in a document of `count` pages, or null.
/// `pages.flat(i)` returns the `Flat` of page `i`; pages close to the old
/// one are asked for first. Text that was edited in the middle or continues
/// on the next page is found by its start and its end.
pub fn locate(a: std.mem.Allocator, pages: anytype, count: usize, an: Anchor) !?Hit {
    const needle = try flatten(a, an.text);
    const before = try flatten(a, an.before);
    const after = try flatten(a, an.after);
    if (needle.len == 0 or count == 0) return null;
    const start = @min(an.page, count - 1);
    if (try search(pages, count, start, before, needle, after)) |s| return hit(try pages.flat(s.page), s.page, s.at, s.at + needle.len);

    if (needle.len < 2 * enough) return null;
    const part = std.math.clamp(needle.len / 4, enough, context);
    const head = try search(pages, count, start, before, needle[0..part], &.{});
    const tail = try search(pages, count, start, &.{}, needle[needle.len - part ..], after);
    if (head) |h| {
        const f = try pages.flat(h.page);
        if (tail) |e| if (e.page == h.page and e.at > h.at and e.at + part - h.at <= 2 * needle.len)
            return hit(f, h.page, h.at, e.at + part);
        return hit(f, h.page, h.at, h.at + commonStart(f.cps[h.at..], needle));
    }
    const e = tail orelse return null;
    const f = try pages.flat(e.page);
    const end = e.at + part;
    return hit(f, e.page, end - commonEnd(f.cps[0..end], needle), end);
}

fn hit(f: Flat, page: usize, from: usize, to: usize) Hit {
    return .{ .page = page, .range = .{ .from = f.index[from], .to = f.index[to - 1] + 1 } };
}

const Spot = struct { page: usize, at: usize, same: usize };

/// The occurrence of `needle` with the most matching context, the closest to
/// `start` among equals.
fn search(pages: anytype, count: usize, start: usize, before: []const u21, needle: []const u21, after: []const u21) !?Spot {
    const all = before.len + after.len;
    var best: ?Spot = null;
    var d: usize = 0;
    scan: while (d < count) : (d += 1) {
        for ([_]?usize{ if (start + d < count) start + d else null, if (d > 0 and d <= start) start - d else null }) |p| {
            const page = p orelse continue;
            const f: Flat = try pages.flat(page);
            var from: usize = 0;
            while (std.mem.indexOfPos(u21, f.cps, from, needle)) |at| : (from = at + 1) {
                const same = commonEnd(f.cps[0..at], before) + commonStart(f.cps[at + needle.len ..], after);
                if (best == null or same > best.?.same) best = .{ .page = page, .at = at, .same = same };
            }
            if (best) |b| if (needle.len + b.same >= enough and (b.same == all or b.same >= enough)) break :scan;
        }
    }
    const b = best orelse return null;
    // Little text is still certain when its page is as it was.
    return if (needle.len + b.same >= enough or (b.page == start and b.same == all)) b else null;
}

fn commonStart(x: []const u21, y: []const u21) usize {
    return std.mem.indexOfDiff(u21, x, y) orelse x.len;
}

fn commonEnd(x: []const u21, y: []const u21) usize {
    var n: usize = 0;
    while (n < x.len and n < y.len and x[x.len - 1 - n] == y[y.len - 1 - n]) n += 1;
    return n;
}

const t = std.testing;

const TestPages = struct {
    a: std.mem.Allocator,
    texts: []const []const u8,

    fn flat(self: TestPages, i: usize) !Flat {
        return Flat.init(self.a, try testChars(self.a, self.texts[i]));
    }
};

/// One point per char, ten per line.
fn testChars(a: std.mem.Allocator, s: []const u8) ![]Char {
    const out = try a.alloc(Char, s.len);
    var x: f64 = 0;
    var y: f64 = 0;
    for (s, out) |ch, *o| {
        o.* = .{ .cp = ch, .rect = .{ .x = x, .y = y, .w = 1, .h = 10 } };
        x += 1;
        if (ch == '\n') {
            x = 0;
            y += 10;
        }
    }
    return out;
}

/// Anchors `marked` on page `page` of `old` and expects `want` on `want_page`
/// of `new`, or nothing when `want` is null.
fn expectCarried(old: []const []const u8, page: u32, marked: []const u8, new: []const []const u8, want_page: usize, want: ?[]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const from = std.mem.indexOf(u8, old[page], marked).?;
    var an: Anchor = .{ .id = "x", .page = page, .rect = @splat(0) };
    try describe(a, try testChars(a, old[page]), .{ .from = from, .to = from + marked.len }, &an);
    const got = try locate(a, TestPages{ .a = a, .texts = new }, new.len, an);
    const w = want orelse return t.expectEqual(@as(?Hit, null), got);
    const h = got orelse return error.NotFound;
    try t.expectEqual(want_page, h.page);
    try t.expectEqualStrings(w, new[h.page][h.range.from..h.range.to]);
}

const intro = "We study how models learn.\nThe results are clear and strong.\n";
const other = "Unrelated words fill this page, nothing else.\n";

test "text that moved to another page is found" {
    try expectCarried(&.{ intro, other }, 0, "results are clear", &.{ other, other, intro }, 2, "results are clear");
}

test "new line breaks and hyphens do not matter" {
    try expectCarried(&.{intro}, 0, "results are clear and strong", &.{"We study how models learn. The re-\nsults are\nclear and strong."}, 0, "re-\nsults are\nclear and strong");
}

test "context tells repeated words apart" {
    const old = "First the model is trained on text.\nThen the model is tested on images.\n";
    const new = "Before all, the model is made.\nFirst the model is trained on text.\nThen the model is tested on images.\n";
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var an: Anchor = .{ .id = "x", .page = 0, .rect = @splat(0) };
    const from = std.mem.indexOf(u8, old, "model is tested").?;
    try describe(a, try testChars(a, old), .{ .from = from, .to = from + 5 }, &an);
    try t.expectEqualStrings("model", an.text);
    const h = (try locate(a, TestPages{ .a = a, .texts = &.{new} }, 1, an)).?;
    try t.expectEqual(std.mem.indexOf(u8, new, "model is tested").?, h.range.from);
}

test "a repeated line stays on the page with its context" {
    const head = "A Study of Models, Learning and Results\n";
    try expectCarried(&.{ head ++ other, head ++ intro }, 1, "A Study of Models, Learning and Results", &.{ head ++ other, head ++ other, head ++ intro }, 2, "A Study of Models, Learning and Results");
}

test "an edited sentence is found by its start and end" {
    const old = "Zero. The large results of this study are clear and strong today. End.";
    const new = "Zero. The large results of this new study are very clear and strong today. End.";
    try expectCarried(&.{old}, 0, "The large results of this study are clear and strong today.", &.{new}, 0, "The large results of this new study are very clear and strong today.");
}

test "text split by a page break keeps its first part" {
    const s = "The large results of this study are clear and strong today.";
    try expectCarried(&.{s}, 0, s, &.{ "The large results of this study", "are clear and strong today." }, 0, "The large results of this study");
}

test "text that is gone is not found" {
    try expectCarried(&.{ intro, other }, 0, "results are clear", &.{other}, 0, null);
    // The word alone is no proof.
    try expectCarried(&.{intro}, 0, "clear", &.{"It is not clear."}, 0, null);
}

test "covered spans the marked chars" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const chars = try testChars(arena.allocator(), "one two\nthree four");
    const r = covered(chars, &.{ .{ .x = 4, .y = 0, .w = 3, .h = 10 }, .{ .x = 0, .y = 10, .w = 5, .h = 10 } }).?;
    try t.expectEqual(Range{ .from = 4, .to = 13 }, r);
    try t.expectEqual(@as(?Range, null), covered(chars, &.{.{ .x = 50, .y = 0, .w = 3, .h = 10 }}));
}

test "annotations move with their text" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = "The results are clear and strong.\n";
    const old = try text.PageText.init(a, try testChars(a, lines ++ other));
    const new = try text.PageText.init(a, try testChars(a, other ++ lines));
    const pages: TestPages = .{ .a = a, .texts = &.{other ++ lines} };

    var hl: Entry = .{ .id = "h", .page = 0, .type = .highlight, .rect = .{ 4, 90, 11, 100 }, .quads = &.{.{ 4, 100, 11, 100, 4, 90, 11, 90 }} };
    const hl_an = try ofAnnot(a, old, 100, hl);
    try t.expectEqualStrings("results", hl_an.text);
    try t.expect(hl_an.fits(hl.page, hl.rect));
    const hl_new = try moveAnnot(a, new, 100, 100, &hl, hl_an, (try locate(a, pages, 1, hl_an)).?);
    try t.expectEqualStrings("results", hl_new.text);
    try t.expect(hl_new.fits(hl.page, hl.rect));
    try t.expectEqual([4]f64{ 4, 80, 11, 90 }, hl.rect);
    try t.expectEqual([8]f64{ 4, 90, 11, 90, 4, 80, 11, 80 }, hl.quads[0]);
    try t.expect(!hl_an.fits(hl.page, hl.rect));

    var ink: Entry = .{ .id = "i", .page = 0, .type = .ink, .rect = .{ 40, 92, 50, 98 }, .paths = &.{&.{ .{ 40, 92 }, .{ 50, 98 } }} };
    const ink_an = try ofAnnot(a, old, 100, ink);
    const ink_new = try moveAnnot(a, new, 100, 100, &ink, ink_an, (try locate(a, pages, 1, ink_an)).?);
    try t.expectEqualStrings("The results are clear and strong.", ink_new.text);
    try t.expect(ink_new.fits(ink.page, ink.rect));
    try t.expectEqual([4]f64{ 40, 82, 50, 88 }, ink.rect);
    try t.expectEqual([2]f64{ 50, 88 }, ink.paths[0][1]);

    var m: Bookmark = .{ .name = "m", .page = 0, .offset = -3 };
    const m_an = try ofMark(a, old, m);
    const m_new = try moveMark(a, new, &m, m_an, (try locate(a, pages, 1, m_an)).?);
    try t.expectEqual(@as(f64, 7), m.offset);
    // Offset 7 is inside the line above, but the anchor stays with its text.
    try t.expectEqualStrings("The results are clear and strong.", m_new.text);
    try t.expect(m_new.fits(m.page, markRect(m)));
}

test "a moved annotation stays on the page" {
    try t.expectEqual(@as(f64, -5), within(-20, 5, 10, 100));
    try t.expectEqual(@as(f64, 90), within(200, 5, 10, 100));
    try t.expectEqual(@as(f64, 3), within(3, 5, 10, 100));
}
