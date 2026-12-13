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
pub const Anchor = struct { page: usize, offset_pt: f64 };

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

/// Full-width destination excerpt in pixels. A figure caption belongs near the
/// bottom, but its start should still be visible even in a short pane.
pub fn previewCrop(page: Size, top: ?f64, caption_bottom: ?f64, max_w: f64, max_h: f64) struct { scale: f64, y: f64, max_y: f64, w: f64, h: f64 } {
    const scale = @min(ppu_100, max_w / page.w, 4096 / page.h);
    const limit: f64 = if (caption_bottom != null) 480 else 320;
    const h = @min(limit, max_h, page.h * scale);
    var y = (top orelse 0) * scale - 24;
    if (caption_bottom) |bottom| y = @min(y, bottom * scale + 12 - h);
    const max_y = page.h * scale - h;
    return .{
        .scale = scale,
        .y = std.math.clamp(y, 0, max_y),
        .max_y = max_y,
        .w = page.w * scale,
        .h = h,
    };
}

pub fn previewRect(link: Rect, card: Size, w: f64, h: f64) Rect {
    const below = link.y + link.h + 8;
    const y = if (below + card.h <= h - 8) below else link.y - card.h - 8;
    return .{
        .x = std.math.clamp(link.x, 8, @max(8, w - card.w - 8)),
        .y = std.math.clamp(y, 8, @max(8, h - card.h - 8)),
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

test "link preview fits the page width and clamps the excerpt to the destination page" {
    const size: Size = .{ .w = 600, .h = 800 };
    const first = previewCrop(size, null, null, 300, 200);
    try std.testing.expectEqual(0.5, first.scale);
    try std.testing.expectEqual(0, first.y);
    try std.testing.expectEqual(200, first.h);
    const middle = previewCrop(size, 400, null, 300, 200);
    try std.testing.expect(middle.y < 200 and middle.y + middle.h > 200);
    try std.testing.expectEqual(200, previewCrop(size, 825, null, 300, 200).y);
    try std.testing.expectEqual(200, previewCrop(size, null, null, 150, 500).h);
    try t.expectEqual(200, middle.max_y);
    try t.expectEqual(0, previewCrop(size, null, null, 150, 500).max_y);
}

test "figure preview leaves room above the caption without losing its start" {
    const page: Size = .{ .w = 600, .h = 1000 };
    const figure = previewCrop(page, 600, 630, 600, 700);
    try t.expectEqual(480, figure.h);
    try t.expectEqual(630 + 12, figure.y + figure.h);
    try t.expectEqual(0, previewCrop(page, 50, 70, 600, 700).y);
    try t.expectEqual(320, previewCrop(page, 600, null, 600, 700).h);
    const small = previewCrop(page, 600, 680, 300, 36);
    try t.expect(small.y <= 300 and small.y + small.h >= 300);
}

test "link preview opens below the link or flips above and stays in the pane" {
    const link: Rect = .{ .x = 380, .y = 50, .w = 20, .h = 15 };
    const card: Size = .{ .w = 250, .h = 100 };
    const below = previewRect(link, card, 400, 300);
    try std.testing.expect(below.y > 65 and below.x + below.w <= 400);
    const above = previewRect(.{ .x = -5, .y = 280, .w = 20, .h = 12 }, card, 400, 300);
    try std.testing.expect(above.y + above.h < 280 and above.x >= 0);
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
