//! Continuous vertical page layout. Pure math, no GTK.

const std = @import("std");

pub const Size = struct { w: f64, h: f64 };
pub const Rect = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,

    pub fn contains(r: Rect, x: f64, y: f64) bool {
        return x >= r.x and x <= r.x + r.w and y >= r.y and y <= r.y + r.h;
    }
};

/// A position inside the document that survives zoom changes.
pub const Anchor = struct {
    page: usize,
    offset_pt: f64,
    /// Where the view was centred on the page, when that matters.
    x_pt: ?f64 = null,

    /// The top of the last page when the document has become too short.
    pub fn within(self: Anchor, pages: usize) Anchor {
        return if (self.page < pages) self else .{ .page = pages -| 1, .offset_pt = 0 };
    }
};

/// Which pages are side by side: none, 1-2 and 3-4, or 2-3 and 4-5 with the
/// first page alone, like the cover of a book.
pub const Spread = enum { single, double, cover };

/// Gap between two pages that are side by side, in pixels.
pub const spine: f64 = 4;

/// Gap between pages and padding around the document, in pixels.
pub const gap: f64 = 16;
pub const pad: f64 = 28;

/// Pixels per PDF point at 100% zoom (96 dpi screen / 72 pt per inch).
pub const ppu_100: f64 = 96.0 / 72.0;

pub const Layout = struct {
    /// Page sizes in points, before turning.
    sizes: []const Size,
    /// Top of each page. Pages side by side have the same top.
    offsets: []f64,
    /// Quarter turns clockwise. Points on a page do not depend on it.
    rot: u2 = 0,
    spread: Spread = .single,
    ppu: f64 = 1,
    content_w: f64 = 0,
    total_h: f64 = 0,
    viewport_w: f64 = 0,

    pub fn init(gpa: std.mem.Allocator, sizes: []const Size) !Layout {
        return .{ .sizes = sizes, .offsets = try gpa.alloc(f64, sizes.len) };
    }

    pub fn deinit(self: *Layout, gpa: std.mem.Allocator) void {
        gpa.free(self.offsets);
    }

    pub fn update(self: *Layout, ppu: f64, viewport_w: f64) void {
        self.ppu = ppu;
        self.viewport_w = viewport_w;
        var y: f64 = pad;
        var i: usize = 0;
        while (i < self.sizes.len) {
            const next = self.rowLast(i) + 1;
            var h: f64 = 0;
            for (i..next) |k| {
                self.offsets[k] = y;
                h = @max(h, self.viewSize(k).h * ppu);
            }
            y += h + gap;
            i = next;
        }
        self.total_h = if (self.sizes.len > 0) y - gap + pad else 0;
        self.content_w = self.maxSize().w * ppu + self.spineW() + 2 * pad;
    }

    fn paired(self: Layout) bool {
        return self.spread != .single and self.sizes.len > 1;
    }

    pub fn spineW(self: Layout) f64 {
        return if (self.paired()) spine else 0;
    }

    /// First and last page of the row with page `i`.
    pub fn rowFirst(self: Layout, i: usize) usize {
        return if (self.paired() and i > 0 and self.isRight(i)) i - 1 else i;
    }

    pub fn rowLast(self: Layout, i: usize) usize {
        return if (self.paired() and !self.isRight(i)) @min(i + 1, self.sizes.len - 1) else i;
    }

    /// Whether page `i` is on the right of its row, when rows have two pages.
    fn isRight(self: Layout, i: usize) bool {
        return (i % 2 == 1) == (self.spread == .double);
    }

    /// Whether width and height are swapped.
    pub fn turned(self: Layout) bool {
        return self.rot % 2 == 1;
    }

    /// The size of page `i` as shown, in points.
    pub fn viewSize(self: Layout, i: usize) Size {
        const s = self.sizes[i];
        return if (self.turned()) .{ .w = s.h, .h = s.w } else s;
    }

    pub fn docWidth(self: Layout) f64 {
        return @max(self.content_w, self.viewport_w);
    }

    pub fn pageRect(self: Layout, i: usize) Rect {
        const s = self.viewSize(i);
        const w = s.w * self.ppu;
        const mid = self.docWidth() / 2;
        const x = if (!self.paired()) mid - w / 2 else if (self.isRight(i)) mid + spine / 2 else mid - spine / 2 - w;
        return .{ .x = @round(x), .y = self.offsets[i], .w = w, .h = s.h * self.ppu };
    }

    /// The part `r` of page `i`, given in points, in pixels from the top left
    /// corner of the page as shown.
    pub fn rectOn(self: Layout, i: usize, r: Rect) Rect {
        const s = self.sizes[i];
        const q: Rect = switch (self.rot) {
            0 => r,
            1 => .{ .x = s.h - r.y - r.h, .y = r.x, .w = r.h, .h = r.w },
            2 => .{ .x = s.w - r.x - r.w, .y = s.h - r.y - r.h, .w = r.w, .h = r.h },
            3 => .{ .x = r.y, .y = s.w - r.x - r.w, .w = r.h, .h = r.w },
        };
        const k = self.ppu;
        return .{ .x = q.x * k, .y = q.y * k, .w = q.w * k, .h = q.h * k };
    }

    /// Like `rectOn`, but in pixels of the document.
    pub fn toView(self: Layout, i: usize, r: Rect) Rect {
        const o = self.pageRect(i);
        var q = self.rectOn(i, r);
        q.x += o.x;
        q.y += o.y;
        return q;
    }

    /// The point of page `i`, in points, at (x, y) in the document. It can be
    /// outside the page.
    pub fn toPage(self: Layout, i: usize, x: f64, y: f64) [2]f64 {
        const o = self.pageRect(i);
        const s = self.sizes[i];
        const vx = (x - o.x) / self.ppu;
        const vy = (y - o.y) / self.ppu;
        return switch (self.rot) {
            0 => .{ vx, vy },
            1 => .{ vy, s.h - vx },
            2 => .{ s.w - vx, s.h - vy },
            3 => .{ s.w - vy, vx },
        };
    }

    /// The first page of the last row whose top is at or above `y`.
    pub fn pageAt(self: Layout, y: f64) usize {
        if (self.offsets.len == 0) return 0;
        var lo: usize = 0;
        var hi: usize = self.offsets.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (self.offsets[mid] <= y) lo = mid else hi = mid;
        }
        return self.rowFirst(lo);
    }

    /// Like `pageAt`, but the page of the row on whose side `x` is.
    pub fn pageAtPoint(self: Layout, x: f64, y: f64) usize {
        const i = self.pageAt(y);
        return if (x < self.docWidth() / 2) i else self.rowLast(i);
    }

    pub fn anchor(self: Layout, y: f64) Anchor {
        const i = self.pageAt(y);
        return .{ .page = i, .offset_pt = (y - self.offsets[i]) / self.ppu };
    }

    /// Where reading goes on from `y`: like `anchor`, but the gap below a row
    /// belongs to the next one. On turned pages it is the start of the page.
    pub fn readingFrom(self: Layout, y: f64) Anchor {
        const a = self.anchor(y);
        const last = self.rowLast(a.page);
        const h = @max(self.viewSize(a.page).h, self.viewSize(last).h);
        if (a.offset_pt >= h and last + 1 < self.sizes.len) return .{ .page = last + 1, .offset_pt = 0 };
        return if (self.rot == 0) a else .{ .page = a.page, .offset_pt = 0 };
    }

    pub fn resolve(self: Layout, a: Anchor) f64 {
        return self.offsets[a.page] + a.offset_pt * self.ppu;
    }

    /// `a` for keeping: the position on a turned page becomes the same part of
    /// the height of the page before turning.
    pub fn upright(self: Layout, a: Anchor) Anchor {
        var b = a;
        if (self.turned()) b.offset_pt *= self.sizes[a.page].h / self.sizes[a.page].w;
        return b;
    }

    /// The reverse of `upright`.
    pub fn fromUpright(self: Layout, a: Anchor) Anchor {
        var b = a;
        if (self.turned()) b.offset_pt *= self.sizes[a.page].w / self.sizes[a.page].h;
        return b;
    }

    /// Size in points of the largest row, without the gap between its pages.
    pub fn maxSize(self: Layout) Size {
        var m: Size = .{ .w = 1, .h = 1 };
        for (0..self.sizes.len) |i| {
            const s = self.viewSize(i);
            m.w = @max(m.w, s.w);
            m.h = @max(m.h, s.h);
        }
        if (self.paired()) m.w *= 2;
        return m;
    }
};

/// Where the top left corner of a page goes when the page is shown in `r`
/// after `rot` quarter turns.
pub fn turnOrigin(r: Rect, rot: u2) [2]f64 {
    return .{
        if (rot == 1 or rot == 2) r.x + r.w else r.x,
        if (rot == 2 or rot == 3) r.y + r.h else r.y,
    };
}

/// A movement on screen as a movement on a page after `rot` quarter turns.
pub fn turnBack(rot: u2, dx: f64, dy: f64) [2]f64 {
    return switch (rot) {
        0 => .{ dx, dy },
        1 => .{ dy, -dx },
        2 => .{ -dx, -dy },
        3 => .{ -dy, dx },
    };
}

pub fn fitWidth(max_w_pt: f64, viewport_w: f64) f64 {
    return @max(0.05, (viewport_w - 2 * pad) / max_w_pt);
}

pub fn fitPage(size: Size, viewport_w: f64, viewport_h: f64) f64 {
    return @max(0.05, @min(fitWidth(size.w, viewport_w), (viewport_h - 2 * pad) / size.h));
}

pub const PreviewCrop = struct {
    w: f64 = 0,
    h: f64 = 0,
    x: f64 = 0,
    y: f64 = 0,
    max_x: f64 = 0,
    max_y: f64 = 0,

    pub fn scrollBy(self: *PreviewCrop, dx: f64, dy: f64) void {
        self.x = std.math.clamp(self.x + dx, 0, self.max_x);
        self.y = std.math.clamp(self.y + dy, 0, self.max_y);
    }
};

pub const PreviewCaption = struct {
    rect: Rect,
    body_above: bool,
};

/// Use the source pane's scale even when only a slice of the page fits.
pub fn previewCrop(page: Size, scale: f64, left: ?f64, top: ?f64, caption: ?PreviewCaption, space: Size) PreviewCrop {
    const limit: f64 = if (caption != null) 480 else 320;
    const w = @min(space.w, page.w * scale);
    const h = @min(space.h, page.h * scale, limit * @max(1, scale / ppu_100));
    var crop: PreviewCrop = .{
        .w = w,
        .h = h,
        .max_x = page.w * scale - w,
        .max_y = page.h * scale - h,
    };
    var y = (top orelse 0) * scale - 24;
    var x = (left orelse 0) * scale - 12;
    if (caption) |cap| {
        const c = cap.rect;
        // A PDF anchor may follow the label. Center the caption if it fits.
        x = c.x * scale - @max(12, (w - c.w * scale) / 2);
        // Leave the rest of the crop on the side containing the figure or rows.
        if (cap.body_above) {
            y = @min(y, (c.y + c.h) * scale + 12 - h);
        } else {
            y = c.y * scale - std.math.clamp(h - c.h * scale, 0, 24);
        }
    }
    crop.scrollBy(x, y);
    return crop;
}

pub const preview_margin: f64 = 16;

pub fn previewRect(link: Rect, card: Size, w: f64, h: f64) Rect {
    const below = link.y + link.h + 8;
    const y = if (below + card.h <= h - preview_margin) below else link.y - card.h - 8;
    return .{
        .x = std.math.clamp(link.x, preview_margin, @max(preview_margin, w - card.w - preview_margin)),
        .y = std.math.clamp(y, preview_margin, @max(preview_margin, h - card.h - preview_margin)),
        .w = card.w,
        .h = card.h,
    };
}

/// Keep the link active across the gap on the side facing the preview.
pub fn previewContains(link: Rect, card: ?Rect, x: f64, y: f64) bool {
    if (link.contains(x, y)) return true;
    const r = card orelse return false;
    if (r.contains(x, y)) return true;
    if (x < @min(link.x, r.x) or x > @max(link.x + link.w, r.x + r.w)) return false;
    return (y > link.y + link.h and y < r.y) or (y < link.y and y > r.y + r.h);
}

const t = std.testing;

test "an anchor past the last page moves to the last page" {
    const a: Anchor = .{ .page = 11, .offset_pt = 300 };
    try t.expectEqual(Anchor{ .page = 2, .offset_pt = 0 }, a.within(3));
    try t.expectEqual(a, a.within(12));
}

test "link preview inherits pane zoom and clamps both axes" {
    const page: Size = .{ .w = 600, .h = 800 };
    const space: Size = .{ .w = 920, .h = 600 };
    const fit = previewCrop(page, 1.5, null, null, null, space);
    try t.expectEqual(900, fit.w);
    try t.expectEqual(0, fit.max_x);
    try t.expectEqual(0, fit.y);
    const small = previewCrop(page, 0.25, null, 500, null, space);
    try t.expectEqual(150, small.w);
    try t.expectEqual(200, small.h);
    try t.expectEqual(0, small.max_y);

    var zoomed = previewCrop(page, 2, 100, 400, null, space);
    try t.expectEqual(920, zoomed.w);
    try t.expectEqual(188, zoomed.x);
    try t.expectEqual(776, zoomed.y);
    try t.expectEqual(480, zoomed.h);
    zoomed.scrollBy(1000, 1000);
    try t.expectEqual(280, zoomed.x);
    try t.expectEqual(1120, zoomed.y);
    zoomed.scrollBy(-2000, -2000);
    try t.expectEqual(0, zoomed.x);
    try t.expectEqual(0, zoomed.y);
    const edge = previewCrop(page, 8, 600, 825, null, space);
    try t.expectEqual(3880, edge.x);
    try t.expectEqual(5800, edge.y);
}

test "a table below its caption uses the taller crop without scrolling above it" {
    const page: Size = .{ .w = 600, .h = 1000 };
    const caption: PreviewCaption = .{ .rect = .{ .x = 100, .y = 300, .w = 200, .h = 12 }, .body_above = false };
    const crop = previewCrop(page, 1, null, 295, caption, .{ .w = 600, .h = 600 });
    try t.expectEqual(480, crop.h);
    try t.expectEqual(276, crop.y);
    const small = previewCrop(page, 1, null, 295, caption, .{ .w = 600, .h = 18 });
    try t.expect(small.y <= 300 and small.y + small.h >= 312);
}

test "figure preview leaves room above the caption without losing its start" {
    const page: Size = .{ .w = 600, .h = 1000 };
    const space: Size = .{ .w = 600, .h = 700 };
    const caption: PreviewCaption = .{ .rect = .{ .x = 300, .y = 600, .w = 150, .h = 30 }, .body_above = true };
    const figure = previewCrop(page, 1, null, 600, caption, space);
    try t.expectEqual(480, figure.h);
    try t.expectEqual(630 + 12, figure.y + figure.h);
    const first: PreviewCaption = .{ .rect = .{ .x = 0, .y = 50, .w = 200, .h = 20 }, .body_above = true };
    try t.expectEqual(0, previewCrop(page, 1, null, 50, first, space).y);
    try t.expectEqual(320, previewCrop(page, 1, null, 600, null, space).h);
    const small = previewCrop(page, 0.5, null, 600, caption, .{ .w = 300, .h = 36 });
    try t.expect(small.y <= 300 and small.y + small.h >= 300);
    const enlarged = previewCrop(page, 2, 350, 600, caption, space);
    try t.expectEqual(700, enlarged.h);
    try t.expectEqual(450, enlarged.x); // Center on the caption, not the link's left coordinate.
    const narrow = previewCrop(page, 2, 350, 600, caption, .{ .w = 200, .h = 700 });
    try t.expectEqual(588, narrow.x); // Keep the label visible when the caption is wider.
    try t.expectEqual(1272, enlarged.y + enlarged.h);
}

test "link preview opens below the link or flips above and stays in the pane" {
    const link: Rect = .{ .x = 380, .y = 50, .w = 20, .h = 15 };
    const card: Size = .{ .w = 250, .h = 100 };
    const below = previewRect(link, card, 400, 300);
    try t.expectEqual(73, below.y); // Keep 8 px between the link and the preview.
    try t.expectEqual(384, below.x + below.w);
    const above = previewRect(.{ .x = -5, .y = 280, .w = 20, .h = 12 }, card, 400, 300);
    try t.expectEqual(16, above.x);
    try t.expectEqual(272, above.y + above.h);
    const tight = previewRect(.{ .x = 20, .y = 150, .w = 20, .h = 15 }, card, 400, 285);
    try t.expectEqual(42, tight.y); // Flip rather than crowd the pane's bottom edge.
}

test "hover can cross the gap between a link and its preview in either direction" {
    const link: Rect = .{ .x = 100, .y = 100, .w = 40, .h = 20 };
    const card: Size = .{ .w = 250, .h = 80 };
    const below = previewRect(link, card, 400, 300);
    try t.expect(previewContains(link, below, 110, 105));
    try t.expect(previewContains(link, below, 110, 124));
    try t.expect(previewContains(link, below, 145, 124)); // Diagonal movement into the wider card.
    try t.expect(previewContains(link, below, 230, 150));
    try t.expect(!previewContains(link, below, 250, 105));
    try t.expect(!previewContains(link, below, 90, 124));
    const above = previewRect(link, card, 400, 180);
    try t.expect(previewContains(link, above, 110, 96));
    try t.expect(!previewContains(link, above, 110, 124));
}

test "offsets stack pages with gap and padding" {
    const sizes = [_]Size{ .{ .w = 100, .h = 200 }, .{ .w = 50, .h = 100 } };
    var l = try Layout.init(t.allocator, &sizes);
    defer l.deinit(t.allocator);
    l.update(2, 1000);
    try t.expectEqual(pad, l.offsets[0]);
    try t.expectEqual(pad + 400 + gap, l.offsets[1]);
    try t.expectEqual(pad + 400 + gap + 200 + pad, l.total_h);
    try t.expectEqual(@as(f64, 1000), l.docWidth());
    try t.expectEqual(@as(f64, 450), l.pageRect(1).x);
}

test "pageAt and anchor survive zoom" {
    const sizes = [_]Size{ .{ .w = 100, .h = 100 }, .{ .w = 100, .h = 100 }, .{ .w = 100, .h = 100 } };
    var l = try Layout.init(t.allocator, &sizes);
    defer l.deinit(t.allocator);
    l.update(1, 300);
    try t.expectEqual(@as(usize, 0), l.pageAt(0));
    try t.expectEqual(@as(usize, 1), l.pageAt(l.offsets[1] + 5));
    try t.expectEqual(@as(usize, 2), l.pageAt(1e9));
    const a = l.anchor(l.offsets[1] + 50);
    l.update(3, 300);
    try t.expectApproxEqAbs(l.offsets[1] + 150, l.resolve(a), 1e-9);
}

test "turned pages swap their sides, and points go there and back" {
    const sizes = [_]Size{ .{ .w = 100, .h = 200 }, .{ .w = 60, .h = 80 } };
    var l = try Layout.init(t.allocator, &sizes);
    defer l.deinit(t.allocator);
    const r: Rect = .{ .x = 10, .y = 20, .w = 30, .h = 5 };
    for ([_]u2{ 0, 1, 2, 3 }) |rot| {
        l.rot = rot;
        l.update(2, 1000);
        const page = l.pageRect(0);
        try t.expectEqual(@as(f64, if (rot % 2 == 1) 400 else 200), page.w);
        const v = l.toView(0, r);
        try t.expectEqual(@as(f64, if (rot % 2 == 1) 10 else 60), v.w);
        try t.expect(page.contains(v.x, v.y) and page.contains(v.x + v.w, v.y + v.h));
        // The middle, because the corners change places.
        const p = l.toPage(0, v.x + v.w / 2, v.y + v.h / 2);
        try t.expectApproxEqAbs(25, p[0], 1e-9);
        try t.expectApproxEqAbs(22.5, p[1], 1e-9);
        // The top left corner of the page, and a step to the right on screen.
        const o = turnOrigin(page, rot);
        const c = l.toPage(0, o[0], o[1]);
        try t.expectApproxEqAbs(0, c[0], 1e-9);
        try t.expectApproxEqAbs(0, c[1], 1e-9);
        const q = l.toPage(0, o[0] + 2, o[1]);
        const d = turnBack(rot, 1, 0);
        try t.expectApproxEqAbs(d[0], q[0], 1e-9);
        try t.expectApproxEqAbs(d[1], q[1], 1e-9);
        const a: Anchor = .{ .page = 0, .offset_pt = 30 };
        try t.expectApproxEqAbs(30, l.fromUpright(l.upright(a)).offset_pt, 1e-9);
    }
    // One quarter turn clockwise: the left side of the page is on top.
    l.rot = 1;
    l.update(1, 1000);
    try t.expectEqual(Rect{ .x = 175, .y = 10, .w = 5, .h = 30 }, l.rectOn(0, r));
    try t.expectEqual(@as(f64, 60), l.upright(.{ .page = 0, .offset_pt = 30 }).offset_pt);
}

test "two pages side by side, with and without a cover" {
    const sizes = [_]Size{ .{ .w = 100, .h = 200 }, .{ .w = 50, .h = 100 }, .{ .w = 100, .h = 200 } };
    var l = try Layout.init(t.allocator, &sizes);
    defer l.deinit(t.allocator);
    l.spread = .double;
    l.update(1, 1000);
    try t.expectEqual(@as(f64, 200), l.maxSize().w);
    try t.expectEqual(l.offsets[0], l.offsets[1]);
    try t.expectEqual(pad + 200 + gap, l.offsets[2]);
    try t.expectEqual(pad + 200 + gap + 200 + pad, l.total_h);
    try t.expectEqual(@as(f64, 398), l.pageRect(0).x);
    try t.expectEqual(@as(f64, 502), l.pageRect(1).x);
    try t.expectEqual(@as(f64, 398), l.pageRect(2).x);
    try t.expectEqual(@as(usize, 0), l.pageAt(pad + 10));
    try t.expectEqual(@as(usize, 1), l.pageAtPoint(510, pad + 10));
    try t.expectEqual(@as(usize, 2), l.pageAtPoint(510, l.offsets[2] + 10)); // alone in its row
    try t.expectEqual(@as(usize, 0), l.rowFirst(1));
    try t.expectEqual(@as(usize, 1), l.rowLast(0));
    try t.expectEqual(@as(usize, 2), l.rowLast(2));
    // The gap above a row belongs to it when reading.
    try t.expectEqual(Anchor{ .page = 2, .offset_pt = 0 }, l.readingFrom(l.offsets[2] - gap));
    try t.expectEqual(Anchor{ .page = 0, .offset_pt = 150 }, l.readingFrom(pad + 150));

    l.spread = .cover;
    l.update(1, 1000);
    try t.expectEqual(@as(f64, 502), l.pageRect(0).x);
    try t.expectEqual(@as(f64, 448), l.pageRect(1).x);
    try t.expectEqual(@as(usize, 0), l.rowLast(0));
    try t.expectEqual(@as(usize, 1), l.rowFirst(2));
    try t.expectEqual(l.offsets[1], l.offsets[2]);

    // A document with one page has it in the middle.
    var one = try Layout.init(t.allocator, sizes[0..1]);
    defer one.deinit(t.allocator);
    one.spread = .double;
    one.update(1, 1000);
    try t.expectEqual(@as(f64, 450), one.pageRect(0).x);
}

test "fit scales" {
    try t.expectApproxEqAbs((600 - 2 * pad) / 200.0, fitWidth(200, 600), 1e-9);
    const s: Size = .{ .w = 100, .h = 1000 };
    try t.expectApproxEqAbs((800 - 2 * pad) / 1000.0, fitPage(s, 600, 800), 1e-9);
}
