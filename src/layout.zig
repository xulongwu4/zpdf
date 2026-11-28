//! Continuous vertical page layout. Pure math, no GTK.

const std = @import("std");

pub const Size = struct { w: f64, h: f64 };
pub const Rect = struct { x: f64, y: f64, w: f64, h: f64 };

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

const t = std.testing;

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
