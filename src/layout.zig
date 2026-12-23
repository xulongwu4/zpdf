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

/// Gap between pages and padding around the document, in pixels.
pub const gap: f64 = 16;
pub const pad: f64 = 28;

/// Pixels per PDF point at 100% zoom (96 dpi screen / 72 pt per inch).
pub const ppu_100: f64 = 96.0 / 72.0;

pub const Layout = struct {
    sizes: []const Size,
    offsets: []f64,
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
        var max_w: f64 = 0;
        for (self.sizes, 0..) |s, i| {
            self.offsets[i] = y;
            y += s.h * ppu + gap;
            max_w = @max(max_w, s.w * ppu);
        }
        self.total_h = if (self.sizes.len > 0) y - gap + pad else 0;
        self.content_w = max_w + 2 * pad;
    }

    pub fn docWidth(self: Layout) f64 {
        return @max(self.content_w, self.viewport_w);
    }

    pub fn pageRect(self: Layout, i: usize) Rect {
        const s = self.sizes[i];
        const w = s.w * self.ppu;
        return .{ .x = @round((self.docWidth() - w) / 2), .y = self.offsets[i], .w = w, .h = s.h * self.ppu };
    }

    /// Index of the last page whose top is at or above `y`.
    pub fn pageAt(self: Layout, y: f64) usize {
        if (self.offsets.len == 0) return 0;
        var lo: usize = 0;
        var hi: usize = self.offsets.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (self.offsets[mid] <= y) lo = mid else hi = mid;
        }
        return lo;
    }

    pub fn anchor(self: Layout, y: f64) Anchor {
        const i = self.pageAt(y);
        return .{ .page = i, .offset_pt = (y - self.offsets[i]) / self.ppu };
    }

    pub fn resolve(self: Layout, a: Anchor) f64 {
        return self.offsets[a.page] + a.offset_pt * self.ppu;
    }

    pub fn maxSize(self: Layout) Size {
        var m: Size = .{ .w = 1, .h = 1 };
        for (self.sizes) |s| {
            m.w = @max(m.w, s.w);
            m.h = @max(m.h, s.h);
        }
        return m;
    }
};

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

test "fit scales" {
    try t.expectApproxEqAbs((600 - 2 * pad) / 200.0, fitWidth(200, 600), 1e-9);
    const s: Size = .{ .w = 100, .h = 1000 };
    try t.expectApproxEqAbs((800 - 2 * pad) / 1000.0, fitPage(s, 600, 800), 1e-9);
}
