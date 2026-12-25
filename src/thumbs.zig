//! Thumbnail geometry: the page grid and the side strip. Pure math, no GTK.

const std = @import("std");
const L = @import("layout.zig");

/// Width of a thumbnail box, in pixels.
pub const box_w: f64 = 150;
/// Width of the side strip, including its padding.
pub const strip_w: f64 = box_w + 2 * strip_pad;
pub const strip_pad: f64 = 16;
/// Space between grid cells and around the grid.
pub const gap: f64 = 22;
pub const pad: f64 = 28;
/// Height of the page number under each thumbnail.
pub const label_h: f64 = 24;

/// Box height for a document: its tallest page shape, clamped so odd pages
/// do not stretch every cell. `turned` swaps the sides of the pages.
pub fn boxHeight(sizes: []const L.Size, turned: bool) f64 {
    var r: f64 = 0;
    for (sizes) |s| r = @max(r, if (turned) s.w / @max(1, s.h) else s.h / @max(1, s.w));
    return @round(box_w * std.math.clamp(r, 0.5, 1.6));
}

/// Points-to-pixels scale that fits page `s` in a `w` x `h` box.
pub fn fitScale(s: L.Size, w: f64, h: f64) f64 {
    return @min(w / @max(1, s.w), h / @max(1, s.h));
}

/// The page's thumbnail rectangle, centered at the bottom of its box.
pub fn pageRect(s: L.Size, box_x: f64, box_y: f64, box_h: f64) L.Rect {
    const k = fitScale(s, box_w, box_h);
    const w = @round(s.w * k);
    const h = @round(s.h * k);
    return .{ .x = box_x + @round((box_w - w) / 2), .y = box_y + box_h - h, .w = w, .h = h };
}

/// Cells in rows of `cols`, centered in the available width.
pub const Grid = struct {
    n: usize,
    cols: usize,
    box_h: f64,
    x0: f64,

    pub fn init(n: usize, width: f64, box_h: f64) Grid {
        const fit = @floor((width - 2 * pad + gap) / (box_w + gap));
        const cols: usize = @intFromFloat(@max(1, fit));
        const used = @as(f64, @floatFromInt(cols)) * (box_w + gap) - gap;
        return .{ .n = n, .cols = cols, .box_h = box_h, .x0 = @max(pad, @round((width - used) / 2)) };
    }

    pub fn cellH(g: Grid) f64 {
        return g.box_h + label_h + gap;
    }

    pub fn rows(g: Grid) usize {
        return (g.n + g.cols - 1) / g.cols;
    }

    /// Content height, padding included.
    pub fn height(g: Grid) f64 {
        return 2 * pad + @as(f64, @floatFromInt(g.rows())) * g.cellH() - gap;
    }

    /// Top-left of cell `i`'s box, in content coordinates.
    pub fn cell(g: Grid, i: usize) [2]f64 {
        const col: f64 = @floatFromInt(i % g.cols);
        const row: f64 = @floatFromInt(i / g.cols);
        return .{ g.x0 + col * (box_w + gap), pad + row * g.cellH() };
    }

    /// The cell under content point (x, y), label included.
    pub fn at(g: Grid, x: f64, y: f64) ?usize {
        if (x < g.x0 or y < pad) return null;
        const col: usize = @intFromFloat(@floor((x - g.x0) / (box_w + gap)));
        const row: usize = @intFromFloat(@floor((y - pad) / g.cellH()));
        if (col >= g.cols) return null;
        const o = g.cell(row * g.cols + col);
        if (x > o[0] + box_w or y > o[1] + g.box_h + label_h) return null;
        const i = row * g.cols + col;
        return if (i < g.n) i else null;
    }

    /// First and last cell that intersect content rows [y, y + h).
    pub fn visible(g: Grid, y: f64, h: f64) [2]usize {
        if (g.n == 0) return .{ 0, 0 };
        const ch = g.cellH();
        const r0: usize = @intFromFloat(@max(0, @floor((y - pad) / ch)));
        const r1: usize = @intFromFloat(@max(0, @floor((y + h - pad) / ch)));
        return .{ @min(g.n - 1, r0 * g.cols), @min(g.n - 1, (r1 + 1) * g.cols - 1) };
    }

    /// Scroll offset that keeps cell `i` in a viewport of height `h`.
    pub fn reveal(g: Grid, i: usize, scroll: f64, h: f64) f64 {
        const top = g.cell(i)[1] - pad;
        const bottom = g.cell(i)[1] + g.box_h + label_h + pad;
        var s = scroll;
        if (top < s) s = top;
        if (bottom > s + h) s = bottom - h;
        return std.math.clamp(s, 0, @max(0, g.height() - h));
    }
};

pub const Dir = enum { left, right, up, down };

/// The cell `count` steps from `i` in direction `d`; stops at the edges.
pub fn step(i: usize, n: usize, cols: usize, d: Dir, count: usize) usize {
    if (n == 0) return 0;
    return switch (d) {
        .left => i -| count,
        .right => @min(n - 1, i + count),
        .up => if (i >= cols * count) i - cols * count else i % cols,
        .down => blk: {
            const j = i + cols * count;
            if (j < n) break :blk j;
            // Last row: keep the column if it exists, else the last cell.
            const last_row = (n - 1) / cols;
            break :blk @min(n - 1, last_row * cols + i % cols);
        },
    };
}

const t = std.testing;

test "grid columns and cells" {
    const g = Grid.init(10, 2 * pad + 3 * box_w + 2 * gap, 200);
    try t.expectEqual(@as(usize, 3), g.cols);
    try t.expectEqual(@as(usize, 4), g.rows());
    try t.expectEqual(pad, g.cell(0)[0]);
    try t.expectEqual(pad + box_w + gap, g.cell(4)[0]);
    try t.expectEqual(pad + g.cellH(), g.cell(4)[1]);
    try t.expectEqual(@as(?usize, 4), g.at(pad + box_w + gap + 5, pad + g.cellH() + 5));
    try t.expectEqual(@as(?usize, null), g.at(pad + box_w + 5, pad + 5)); // in the gap
    try t.expectEqual(@as(?usize, null), g.at(pad + box_w + gap + 5, pad + 3 * g.cellH() + 5)); // past n
    try t.expectEqual(@as(usize, 1), Grid.init(3, 10, 200).cols);
}

test "grid visibility and reveal" {
    const g = Grid.init(30, 2 * pad + 3 * box_w + 2 * gap, 200);
    const v = g.visible(0, g.cellH() * 2 - 10);
    try t.expectEqual(@as(usize, 0), v[0]);
    try t.expectEqual(@as(usize, 5), v[1]);
    try t.expectEqual(@as(f64, 0), g.reveal(0, 0, 500));
    const s = g.reveal(29, 0, 500);
    try t.expect(s + 500 >= g.cell(29)[1] + g.box_h + label_h);
    try t.expectEqual(g.cell(3)[1] - pad, g.reveal(3, 9999, 500));
}

test "grid steps" {
    try t.expectEqual(@as(usize, 0), step(2, 10, 3, .left, 5));
    try t.expectEqual(@as(usize, 9), step(8, 10, 3, .right, 5));
    try t.expectEqual(@as(usize, 1), step(7, 10, 3, .up, 2));
    try t.expectEqual(@as(usize, 1), step(4, 10, 3, .up, 9));
    try t.expectEqual(@as(usize, 7), step(4, 10, 3, .down, 1));
    try t.expectEqual(@as(usize, 9), step(8, 10, 3, .down, 1)); // column missing below
    try t.expectEqual(@as(usize, 9), step(6, 10, 3, .down, 1));
}

test "box height and page rect" {
    const sizes = [_]L.Size{ .{ .w = 612, .h = 792 }, .{ .w = 792, .h = 612 } };
    const bh = boxHeight(&sizes, false);
    try t.expectEqual(@round(box_w * 792.0 / 612.0), bh);
    try t.expectEqual(@round(box_w * 0.5), boxHeight(&.{.{ .w = 100, .h = 300 }}, true));
    const r = pageRect(sizes[1], 10, 20, bh);
    try t.expectEqual(box_w, r.w);
    try t.expectEqual(20 + bh, r.y + r.h);
}
