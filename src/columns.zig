//! Puts the lines of multi-column pages into reading order. Poppler often
//! returns the next column before the current one is finished. Pure, no GTK.

const std = @import("std");
const text = @import("text.zig");
const PageText = text.PageText;
const Line = text.Line;
const Area = text.Area;
const Rect = @import("layout.zig").Rect;

/// A copy of the page with the columns one after another and rotated text
/// last. Pages without clear columns keep their order.
pub fn readingOrder(gpa: std.mem.Allocator, pt: PageText) !PageText {
    var areas: std.ArrayList(Area) = .empty;
    errdefer areas.deinit(gpa);
    const order = try gpa.alloc(u32, pt.lines.len);
    defer gpa.free(order);
    var upright: usize = 0;
    var i: usize = 0;
    while (i < pt.lines.len) {
        const run = stacked(pt, i);
        if (run < 4) for (i..i + run) |li| {
            order[upright] = @intCast(li);
            upright += 1;
        };
        i += run;
    }
    if (upright > 0) try arrange(gpa, pt, order[0..upright], 0, extent(pt, order[0..upright]), &areas);
    var n = upright;
    i = 0;
    while (i < pt.lines.len) {
        const run = stacked(pt, i);
        if (run >= 4) {
            for (order[n..][0..run], i..) |*o, li| o.* = @intCast(li);
            try areas.append(gpa, .{ .start = n, .end = n + run, .rect = extent(pt, order[n..][0..run]), .part = .rotated });
            n += run;
        }
        i += run;
    }

    const chars = try gpa.alloc(text.Char, pt.chars.len);
    errdefer gpa.free(chars);
    const lines = try gpa.alloc(Line, order.len);
    errdefer gpa.free(lines);
    const line_of = try gpa.alloc(u32, chars.len);
    errdefer gpa.free(line_of);
    n = 0;
    for (order, lines, 0..) |o, *line, li| {
        const from = pt.lines[o];
        const end = n + from.end - from.start;
        @memcpy(chars[n..end], pt.chars[from.start..from.end]);
        @memset(line_of[n..end], @intCast(li));
        line.* = .{ .start = n, .end = end, .rect = from.rect };
        n = end;
    }
    return .{ .chars = chars, .lines = lines, .line_of = line_of, .areas = try areas.toOwnedSlice(gpa) };
}

/// How many lines from `first` on are single chars one above the other, as in
/// rotated text; at least 1. Vertical Chinese and Japanese text is not counted.
fn stacked(pt: PageText, first: usize) usize {
    var n: usize = 1;
    if (!single(pt, first)) return n;
    while (first + n < pt.lines.len and single(pt, first + n)) : (n += 1) {
        const a = pt.lines[first + n - 1].rect;
        const b = pt.lines[first + n].rect;
        const gap = @max(a.y, b.y) - @min(a.y + a.h, b.y + b.h);
        if (a.x >= b.x + b.w or b.x >= a.x + a.w or gap > @max(a.w, b.w)) break;
    }
    return n;
}

fn single(pt: PageText, li: usize) bool {
    var n: usize = 0;
    for (pt.chars[pt.lines[li].start..pt.lines[li].end]) |ch| {
        if (text.isSpace(ch.cp)) continue;
        if (ch.cp >= 0x2e80) return false;
        n += 1;
    }
    return n <= 2;
}

const Side = enum(u8) { left, right, across };

const Place = struct {
    line: u32,
    /// How many full-width lines are above.
    band: u32 = 0,
    side: Side,
    /// Sort key of the block of lines this one belongs to.
    y: f64 = 0,

    fn before(_: void, a: Place, b: Place) bool {
        if (a.band != b.band) return a.band < b.band;
        if (a.side != b.side) return @backingInt(a.side) < @backingInt(b.side);
        return a.y < b.y;
    }
};

/// Sorts `order`, the lines of a page or of one column, in place and appends
/// their areas. `first` is the final index of the first line; `region` is the
/// space the lines have.
fn arrange(gpa: std.mem.Allocator, pt: PageText, order: []u32, first: usize, region: Rect, areas: *std.ArrayList(Area)) std.mem.Allocator.Error!void {
    const x = gutter(pt, order) orelse
        return areas.append(gpa, .{ .start = first, .end = first + order.len, .rect = region });
    const places = try gpa.alloc(Place, order.len);
    defer gpa.free(places);
    const width = extent(pt, order).w;
    for (order, places) |o, *p| p.* = .{ .line = o, .side = sideOf(pt.lines[o].rect, x, width) };

    for (places) |*p| {
        const cy = middle(pt.lines[p.line].rect);
        for (places) |q| {
            if (q.side == .across and middle(pt.lines[q.line].rect) < cy) p.band += 1;
        }
    }
    // Lines that follow each other closely stay together, so that fractions
    // and superscripts keep their order; the blocks are sorted by position.
    for (places, 0..) |*p, i| {
        const r = pt.lines[p.line].rect;
        p.y = r.y + 0.02 * r.x;
        if (i == 0 or places[i - 1].side != p.side or places[i - 1].band != p.band) continue;
        const above = pt.lines[places[i - 1].line].rect;
        const gap = r.y - (above.y + above.h);
        if (gap > -1.2 * above.h and gap < above.h) p.y = places[i - 1].y;
    }
    std.mem.sort(Place, places, {}, Place.before);
    for (places, order) |p, *o| o.* = p.line;

    // A side can hold more columns. Both sides are as tall as the taller one,
    // so that the space below a short column belongs to that column.
    var start: usize = 0;
    var band: usize = 0;
    for (places, 0..) |p, i| {
        if (i > 0 and places[i - 1].band != p.band) band = i;
        const last = i + 1 == places.len or places[i + 1].side != p.side or places[i + 1].band != p.band;
        if (!last) continue;
        const part = order[start .. i + 1];
        if (p.side == .across) {
            try areas.append(gpa, .{ .start = first + start, .end = first + i + 1, .rect = extent(pt, part), .part = .across });
        } else {
            var end = i + 1;
            while (end < places.len and places[end].band == p.band and places[end].side != .across) end += 1;
            const tall = extent(pt, order[band..end]);
            const left = if (p.side == .left) region.x else x;
            const right = if (p.side == .left) x else region.x + region.w;
            try arrange(gpa, pt, part, first + start, .{ .x = left, .y = tall.y, .w = right - left, .h = tall.h }, areas);
        }
        start = i + 1;
    }
}

/// The most height in points that a header or footer of one row takes.
const row_h = 16;

/// The parts of a page to read one after another at a zoom that fits each to
/// the window: its columns, and the wide parts between them, such as a title
/// or a figure with its caption. `pt` comes from `readingOrder`. Empty when the
/// page has no text.
pub fn stops(gpa: std.mem.Allocator, pt: PageText) ![]Rect {
    var out: std.ArrayList(Rect) = .empty;
    errdefer out.deinit(gpa);
    var col_w: f64 = 0;
    for (pt.areas) |a| if (a.part == .column and running(pt, a)) {
        col_w = @max(col_w, tight(pt, a).w);
    };
    // The wide part being collected.
    var wide: ?Rect = null;
    var floor: f64 = 0;
    var i: usize = 0;
    while (i < pt.areas.len) {
        const from = i;
        const part = pt.areas[i].part;
        while (i < pt.areas.len and pt.areas[i].part == part) i += 1;
        const group = pt.areas[from..i];
        if (part == .rotated) continue;
        const text_columns = part == .column and for (group) |a| {
            if (running(pt, a)) break true;
        } else false;
        if (!text_columns) {
            // Few short lines side by side are the labels of a figure or a table.
            for (group) |a| {
                const r = tight(pt, a);
                wide = if (wide) |w| text.unite(w, r) else r;
            }
            continue;
        }
        if (wide) |w| {
            // A single row at the top is a running header.
            if (out.items.len > 0 or w.h > row_h) try out.append(gpa, raise(atLeast(w, col_w), floor));
            floor = w.y + w.h;
            wide = null;
        }
        var top = std.math.inf(f64);
        for (group) |a| top = @min(top, tight(pt, a).y);
        var bottom: f64 = 0;
        for (group) |a| {
            var r = tight(pt, a);
            bottom = @max(bottom, r.y + r.h);
            // A figure can be above the first line of a column.
            r.h += r.y - top;
            r.y = top;
            r.w = @max(r.w, col_w);
            try out.append(gpa, raise(r, floor));
        }
        floor = bottom;
    }
    // A single row at the bottom is the page number.
    if (wide) |w| if (out.items.len == 0 or w.h > row_h) try out.append(gpa, raise(atLeast(w, col_w), floor));
    return out.toOwnedSlice(gpa);
}

/// Whether the area holds a few lines of running text.
fn running(pt: PageText, a: Area) bool {
    const w = tight(pt, a).w;
    var n: usize = 0;
    for (pt.lines[a.start..a.end]) |ln| {
        if (ln.end - ln.start > 20 and ln.rect.w > 0.8 * w) n += 1;
    }
    return n >= 3;
}

/// The box around the lines of an area.
fn tight(pt: PageText, a: Area) Rect {
    var box = pt.lines[a.start].rect;
    for (pt.lines[a.start + 1 .. a.end]) |ln| box = text.unite(box, ln.rect);
    return box;
}

fn atLeast(r: Rect, w: f64) Rect {
    if (r.w >= w) return r;
    return .{ .x = r.x - (w - r.w) / 2, .y = r.y, .w = w, .h = r.h };
}

/// Extends `r` up over a gap below `floor` that is large enough for a figure,
/// except for a page margin.
fn raise(r: Rect, floor: f64) Rect {
    const top = if (floor > 0) floor else 36;
    if (r.y - top < 72) return r;
    return .{ .x = r.x, .y = top, .w = r.w, .h = r.y + r.h - top };
}

fn middle(r: Rect) f64 {
    return r.y + r.h / 2;
}

/// The box around the lines.
fn extent(pt: PageText, order: []const u32) Rect {
    var box = pt.lines[order[0]].rect;
    for (order[1..]) |o| box = text.unite(box, pt.lines[o].rect);
    return box;
}

/// A line is across the gutter when it reaches well into both columns, or is
/// centered on it like a page number. A slightly overfull line is not.
fn sideOf(r: Rect, x: f64, width: f64) Side {
    const reach = @min(x - r.x, r.x + r.w - x);
    const off = r.x + r.w / 2 - x;
    if (reach > 0.05 * width or (reach > 0 and @abs(off) < 0.03 * width)) return .across;
    return if (off < 0) .left else .right;
}

/// The x between two columns of running text, or null.
fn gutter(pt: PageText, order: []const u32) ?f64 {
    if (order.len < 6) return null;
    const box = extent(pt, order);
    const lo = box.x;
    const width = box.w;
    const hi = lo + width;
    // How many chars are in lines that cross each x in the middle half.
    const steps = 200;
    var crossing: [steps / 2 + 1]usize = @splat(0);
    for (&crossing, steps / 4..) |*n, k| {
        const x = lo + width * @as(f64, @floatFromInt(k)) / steps;
        for (order) |o| {
            const ln = pt.lines[o];
            if (ln.rect.x < x and ln.rect.x + ln.rect.w > x) n.* += ln.end - ln.start;
        }
    }
    // The middle of the widest strip that the fewest chars cross. A page
    // number in the gutter does not split the strip.
    const most = std.mem.min(usize, &crossing) + 4;
    var best_run: usize = 0;
    var best_end: usize = 0;
    var run: usize = 0;
    for (crossing, steps / 4..) |n, k| {
        run = if (n <= most) run + 1 else 0;
        if (run > best_run) {
            best_run = run;
            best_end = k;
        }
    }
    const mid = @as(f64, @floatFromInt(best_end)) - @as(f64, @floatFromInt(best_run - 1)) / 2;
    const x = lo + width * mid / steps;

    // Both sides must hold a fair share of the text, mostly in lines that fill
    // the column; the cells of a table do not.
    var total: usize = 0;
    var chars: [2]usize = .{ 0, 0 };
    var full: [2]usize = .{ 0, 0 };
    for (order) |o| {
        const ln = pt.lines[o];
        const n = ln.end - ln.start;
        total += n;
        const side = sideOf(ln.rect, x, width);
        if (side == .across) continue;
        const s = @backingInt(side);
        chars[s] += n;
        const column = if (side == .left) x - lo else hi - x;
        // Half the width, as this side may hold two columns.
        if (ln.rect.w > 0.4 * column) full[s] += n;
    }
    for (chars, full) |n, f| if (n * 10 < total or f * 2 < n) return null;
    return x;
}

const t = std.testing;

const Item = struct { s: []const u8, x: f64, y: f64 };

/// Lines of 10-point text with 5-point wide chars, in the order given.
fn expectOrder(items: []const Item, want: []const usize) !void {
    var chars: std.ArrayList(text.Char) = .empty;
    errdefer chars.deinit(t.allocator);
    for (items) |it| {
        for (it.s, 0..) |ch, i| try chars.append(t.allocator, .{ .cp = ch, .rect = .{ .x = it.x + 5 * @as(f64, @floatFromInt(i)), .y = it.y, .w = 5, .h = 10 } });
        try chars.append(t.allocator, .{ .cp = '\n', .rect = .{ .x = it.x, .y = it.y, .w = 0, .h = 10 } });
    }
    var pt = try PageText.init(t.allocator, try chars.toOwnedSlice(t.allocator));
    defer pt.deinit(t.allocator);
    var out = try readingOrder(t.allocator, pt);
    defer out.deinit(t.allocator);
    try t.expectEqual(want.len, out.lines.len);
    for (want, out.lines) |w, ln| {
        try t.expectEqual(items[w].x, ln.rect.x);
        try t.expectEqual(items[w].y, ln.rect.y);
        for (items[w].s, out.chars[ln.start..][0..items[w].s.len]) |a, b| try t.expectEqual(@as(u21, a), b.cp);
        for (out.line_of[ln.start..ln.end]) |li| try t.expectEqual(ln.start, out.lines[li].start);
    }
}

test "rotated text comes last" {
    try expectOrder(&.{
        .{ .s = "v", .x = 0, .y = 40 },  .{ .s = "i", .x = 0, .y = 30 },
        .{ .s = "X", .x = 0, .y = 20 },  .{ .s = "r", .x = 0, .y = 10 },
        .{ .s = body, .x = 20, .y = 0 }, .{ .s = "a", .x = 20, .y = 12 },
        .{ .s = "b", .x = 20, .y = 24 },
    }, &.{ 4, 5, 6, 0, 1, 2, 3 });
}

const body = "twenty chars of text";

test "the left column is finished before the right one" {
    try expectOrder(&.{
        .{ .s = "A title across both of the columns", .x = 20, .y = 0 },
        .{ .s = "Heading", .x = 0, .y = 30 },
        .{ .s = body, .x = 110, .y = 30 },
        .{ .s = body, .x = 110, .y = 42 },
        .{ .s = body, .x = 110, .y = 54 },
        .{ .s = body, .x = 0, .y = 54 },
        .{ .s = body, .x = 0, .y = 66 },
        .{ .s = "7", .x = 103, .y = 90 },
    }, &.{ 0, 1, 5, 6, 2, 3, 4, 7 });
}

test "a late heading moves above its text" {
    try expectOrder(&.{
        .{ .s = body, .x = 0, .y = 30 },
        .{ .s = body, .x = 0, .y = 42 },
        .{ .s = body, .x = 0, .y = 54 },
        .{ .s = body, .x = 110, .y = 10 },
        .{ .s = body, .x = 110, .y = 22 },
        .{ .s = "Abstract", .x = 30, .y = 10 },
    }, &.{ 5, 0, 1, 2, 3, 4 });
}

test "three columns" {
    try expectOrder(&.{
        .{ .s = body, .x = 220, .y = 0 }, .{ .s = body, .x = 220, .y = 12 }, .{ .s = body, .x = 220, .y = 24 },
        .{ .s = body, .x = 0, .y = 0 },   .{ .s = body, .x = 0, .y = 12 },   .{ .s = body, .x = 0, .y = 24 },
        .{ .s = body, .x = 110, .y = 0 }, .{ .s = body, .x = 110, .y = 12 }, .{ .s = body, .x = 110, .y = 24 },
    }, &.{ 3, 4, 5, 6, 7, 8, 0, 1, 2 });
}

test "one column and tables keep their order" {
    try expectOrder(&.{
        .{ .s = body ++ body, .x = 0, .y = 0 },  .{ .s = body ++ body, .x = 0, .y = 12 },
        .{ .s = "ab", .x = 0, .y = 30 },         .{ .s = "12", .x = 150, .y = 30 },
        .{ .s = "cd", .x = 0, .y = 42 },         .{ .s = "34", .x = 150, .y = 42 },
        .{ .s = body ++ body, .x = 0, .y = 60 },
    }, &.{ 0, 1, 2, 3, 4, 5, 6 });
    try expectOrder(&.{}, &.{});
}

test "the pointer stays in its column" {
    // The left column is short and its lines are 6 points lower.
    var chars: std.ArrayList(text.Char) = .empty;
    errdefer chars.deinit(t.allocator);
    for ([_]Item{
        .{ .s = body, .x = 110, .y = 0 },   .{ .s = body, .x = 110, .y = 14 },
        .{ .s = body, .x = 110, .y = 28 },  .{ .s = body, .x = 110, .y = 42 },
        .{ .s = body, .x = 110, .y = 56 },  .{ .s = body, .x = 0, .y = 6 },
        .{ .s = body, .x = 0, .y = 20 },    .{ .s = "short", .x = 0, .y = 34 },
        .{ .s = "7", .x = 102.5, .y = 90 },
    }) |it| {
        for (it.s, 0..) |ch, i| try chars.append(t.allocator, .{ .cp = ch, .rect = .{ .x = it.x + 5 * @as(f64, @floatFromInt(i)), .y = it.y, .w = 5, .h = 10 } });
        try chars.append(t.allocator, .{ .cp = '\n', .rect = .{ .x = it.x, .y = it.y, .w = 0, .h = 10 } });
    }
    var pt = try PageText.init(t.allocator, try chars.toOwnedSlice(t.allocator));
    defer pt.deinit(t.allocator);
    var out = try readingOrder(t.allocator, pt);
    defer out.deinit(t.allocator);
    // Between two lines, right of the short line, and below the column.
    try t.expectEqual(@as(u32, 0), out.line_of[out.nearest(50, 17.5).?]);
    try t.expectEqual(@as(u32, 2), out.line_of[out.nearest(95, 39).?]);
    try t.expectEqual(@as(u32, 2), out.line_of[out.nearest(20, 60).?]);
    try t.expectEqual(@as(u32, 7), out.line_of[out.nearest(120, 60).?]);
    // The page number in the gutter does not move its middle.
    try t.expectEqual(@as(u32, 1), out.line_of[out.nearest(104, 25).?]);
    try t.expectEqual(@as(u32, 4), out.line_of[out.nearest(106, 25).?]);
}

fn expectStops(items: []const Item, want: []const Rect) !void {
    var chars: std.ArrayList(text.Char) = .empty;
    errdefer chars.deinit(t.allocator);
    for (items) |it| {
        for (it.s, 0..) |ch, i| try chars.append(t.allocator, .{ .cp = ch, .rect = .{ .x = it.x + 5 * @as(f64, @floatFromInt(i)), .y = it.y, .w = 5, .h = 10 } });
        try chars.append(t.allocator, .{ .cp = '\n', .rect = .{ .x = it.x, .y = it.y, .w = 0, .h = 10 } });
    }
    var pt = try PageText.init(t.allocator, try chars.toOwnedSlice(t.allocator));
    defer pt.deinit(t.allocator);
    var ordered = try readingOrder(t.allocator, pt);
    defer ordered.deinit(t.allocator);
    const got = try stops(t.allocator, ordered);
    defer t.allocator.free(got);
    try t.expectEqualSlices(Rect, want, got);
}

test "stops: title, then each column with the figure above it" {
    const line = body ++ "abcd";
    try expectStops(&.{
        .{ .s = body ++ body, .x = 25, .y = 40 }, .{ .s = body ++ body, .x = 25, .y = 52 },
        .{ .s = line, .x = 0, .y = 80 },          .{ .s = line, .x = 0, .y = 92 },
        .{ .s = line, .x = 0, .y = 104 },         .{ .s = line, .x = 0, .y = 116 },
        .{ .s = line, .x = 130, .y = 92 },        .{ .s = line, .x = 130, .y = 104 },
        .{ .s = line, .x = 130, .y = 116 },       .{ .s = "7", .x = 122, .y = 140 },
    }, &.{
        .{ .x = 25, .y = 40, .w = 200, .h = 22 },
        .{ .x = 0, .y = 80, .w = 120, .h = 46 },
        .{ .x = 130, .y = 80, .w = 120, .h = 46 },
    });
}

test "stops: a page without text has none" {
    try expectStops(&.{}, &.{});
}
