//! Freehand stroke geometry for drawing: smoothing, pressure-width paths,
//! arrows and hit testing. Pure, no GTK. Coordinates are page points.
const std = @import("std");

pub const P = [2]f64;

/// A raw pointer sample; `p` is pen pressure 0..1 when the device has it.
pub const Sample = struct { x: f64, y: f64, p: ?f64 = null };

fn dist(a: P, b: P) f64 {
    return std.math.hypot(a[0] - b[0], a[1] - b[1]);
}

/// Distance from `q` to the segment a–b.
pub fn distSeg(q: P, a: P, b: P) f64 {
    const dx = b[0] - a[0];
    const dy = b[1] - a[1];
    const len2 = dx * dx + dy * dy;
    if (len2 == 0) return dist(q, a);
    const t = std.math.clamp(((q[0] - a[0]) * dx + (q[1] - a[1]) * dy) / len2, 0, 1);
    return dist(q, .{ a[0] + t * dx, a[1] + t * dy });
}

fn rdp(pts: []const Sample, eps: f64, keep: []bool, lo: usize, hi: usize) void {
    if (hi <= lo + 1) return;
    var best: f64 = -1;
    var idx = lo;
    for (lo + 1..hi) |i| {
        const d = distSeg(.{ pts[i].x, pts[i].y }, .{ pts[lo].x, pts[lo].y }, .{ pts[hi].x, pts[hi].y });
        if (d > best) {
            best = d;
            idx = i;
        }
    }
    if (best <= eps) return;
    keep[idx] = true;
    rdp(pts, eps, keep, lo, idx);
    rdp(pts, eps, keep, idx, hi);
}

/// Cleans a raw stroke: drops samples closer than `eps` / 2, simplifies with
/// Ramer–Douglas–Peucker (tolerance `eps`), then rounds corners with two
/// Chaikin passes. Endpoints are kept; pressure is interpolated.
pub fn smooth(gpa: std.mem.Allocator, raw: []const Sample, eps: f64) ![]Sample {
    var pts: std.ArrayList(Sample) = .empty;
    defer pts.deinit(gpa);
    for (raw) |s| {
        if (pts.items.len > 0) {
            const last = pts.items[pts.items.len - 1];
            if (dist(.{ last.x, last.y }, .{ s.x, s.y }) < eps / 2) continue;
        }
        try pts.append(gpa, s);
    }
    if (raw.len > 0 and pts.items.len > 0) pts.items[pts.items.len - 1] = raw[raw.len - 1];
    if (pts.items.len < 3) return gpa.dupe(Sample, pts.items);

    const keep = try gpa.alloc(bool, pts.items.len);
    defer gpa.free(keep);
    @memset(keep, false);
    keep[0] = true;
    keep[keep.len - 1] = true;
    rdp(pts.items, eps, keep, 0, pts.items.len - 1);
    var cur: std.ArrayList(Sample) = .empty;
    defer cur.deinit(gpa);
    for (pts.items, keep) |s, k| if (k) try cur.append(gpa, s);

    var pass: usize = 0;
    while (pass < 2 and cur.items.len >= 3) : (pass += 1) {
        var next: std.ArrayList(Sample) = .empty;
        errdefer next.deinit(gpa);
        try next.append(gpa, cur.items[0]);
        for (cur.items[0 .. cur.items.len - 1], cur.items[1..]) |a, b| {
            try next.append(gpa, lerp(a, b, 0.25));
            try next.append(gpa, lerp(a, b, 0.75));
        }
        try next.append(gpa, cur.items[cur.items.len - 1]);
        cur.deinit(gpa);
        cur = next;
    }
    return cur.toOwnedSlice(gpa);
}

fn lerp(a: Sample, b: Sample, t: f64) Sample {
    return .{
        .x = a.x + (b.x - a.x) * t,
        .y = a.y + (b.y - a.y) * t,
        .p = if (a.p != null and b.p != null) a.p.? + (b.p.? - a.p.?) * t else a.p orelse b.p,
    };
}

/// Stroke width at pressure `p` for a pen of width `w`.
pub fn widthAt(w: f64, p: ?f64) f64 {
    const v = std.math.clamp(p orelse 1, 0, 1);
    return w * (0.3 + 0.7 * v);
}

/// The paths drawing `pts` with pen width `w`, and the line width to
/// stroke them with. PDF ink has one width per annotation, so a stroke
/// whose width varies with pressure becomes several parallel paths offset
/// along the normal, which converge where the stroke is thin.
pub const Paths = struct {
    paths: [][]P,
    line_width: f64,

    pub fn deinit(self: Paths, gpa: std.mem.Allocator) void {
        for (self.paths) |p| gpa.free(p);
        gpa.free(self.paths);
    }
};

pub fn strokePaths(gpa: std.mem.Allocator, pts: []const Sample, w: f64) !Paths {
    var lo: f64 = std.math.inf(f64);
    var hi: f64 = 0;
    for (pts) |s| {
        const ww = widthAt(w, s.p);
        lo = @min(lo, ww);
        hi = @max(hi, ww);
    }
    const has_pressure = pts.len > 1 and hi - lo > 0.15;
    if (!has_pressure) {
        const paths = try gpa.alloc([]P, 1);
        errdefer gpa.free(paths);
        paths[0] = try gpa.alloc(P, pts.len);
        for (pts, paths[0]) |s, *o| o.* = .{ s.x, s.y };
        return .{ .paths = paths, .line_width = if (pts.len > 0 and pts[0].p != null) hi else w };
    }
    const lw = @max(0.4, lo);
    const k: usize = @min(12, @as(usize, @intFromFloat(@ceil((hi - lw) / (lw * 0.6)))) + 1);
    const paths = try gpa.alloc([]P, k);
    var made: usize = 0;
    errdefer {
        for (paths[0..made]) |p| gpa.free(p);
        gpa.free(paths);
    }
    while (made < k) : (made += 1) {
        const out = try gpa.alloc(P, pts.len);
        const f = if (k == 1) 0 else @as(f64, @floatFromInt(made)) / @as(f64, @floatFromInt(k - 1)) * 2 - 1;
        for (pts, 0..) |s, i| {
            const a = pts[if (i == 0) 0 else i - 1];
            const b = pts[@min(i + 1, pts.len - 1)];
            var nx = -(b.y - a.y);
            var ny = b.x - a.x;
            const len = std.math.hypot(nx, ny);
            if (len > 0) {
                nx /= len;
                ny /= len;
            }
            const off = (widthAt(w, s.p) - lw) / 2 * f;
            out[i] = .{ s.x + nx * off, s.y + ny * off };
        }
        paths[made] = out;
    }
    return .{ .paths = paths, .line_width = lw };
}

/// An arrow from `a` to `b`: the shaft and a two-sided head.
pub fn arrowPaths(gpa: std.mem.Allocator, a: P, b: P, w: f64) !Paths {
    const len = @max(8, w * 4);
    const ang = std.math.atan2(b[1] - a[1], b[0] - a[0]);
    const spread = 0.5;
    const paths = try gpa.alloc([]P, 2);
    errdefer gpa.free(paths);
    paths[0] = try gpa.dupe(P, &.{ a, b });
    errdefer gpa.free(paths[0]);
    paths[1] = try gpa.dupe(P, &.{
        .{ b[0] - len * @cos(ang - spread), b[1] - len * @sin(ang - spread) },
        b,
        .{ b[0] - len * @cos(ang + spread), b[1] - len * @sin(ang + spread) },
    });
    return .{ .paths = paths, .line_width = w };
}

/// Whether a circle at `q` with radius `r` touches paths stroked at `w`.
pub fn hitPaths(paths: []const []const P, w: f64, q: P, r: f64) bool {
    for (paths) |path| {
        if (path.len == 1 and dist(q, path[0]) <= r + w / 2) return true;
        if (path.len < 2) continue;
        for (path[0 .. path.len - 1], path[1..]) |a, b| if (distSeg(q, a, b) <= r + w / 2) return true;
    }
    return false;
}

/// Hit test for a rectangle outline (x, y, w, h) stroked at `lw`; a filled
/// rectangle is also hit inside.
pub fn hitRect(x: f64, y: f64, w: f64, h: f64, lw: f64, filled: bool, q: P, r: f64) bool {
    const inside = q[0] >= x and q[0] <= x + w and q[1] >= y and q[1] <= y + h;
    if (inside and filled) return true;
    const corners = [_]P{ .{ x, y }, .{ x + w, y }, .{ x + w, y + h }, .{ x, y + h } };
    for (0..4) |i| if (distSeg(q, corners[i], corners[(i + 1) % 4]) <= r + lw / 2) return true;
    return false;
}

/// Hit test for the ellipse inscribed in (x, y, w, h).
pub fn hitEllipse(x: f64, y: f64, w: f64, h: f64, lw: f64, filled: bool, q: P, r: f64) bool {
    const rx = w / 2;
    const ry = h / 2;
    if (rx <= 0 or ry <= 0) return hitRect(x, y, w, h, lw, filled, q, r);
    const dx = (q[0] - x - rx) / rx;
    const dy = (q[1] - y - ry) / ry;
    const n = std.math.hypot(dx, dy);
    if (filled and n <= 1) return true;
    return @abs(n - 1) * @min(rx, ry) <= r + lw / 2;
}

/// Bounding box (x1, y1, x2, y2) of `paths` grown by half the line width.
pub fn bounds(paths: []const []const P, w: f64) [4]f64 {
    var b = [4]f64{ std.math.inf(f64), std.math.inf(f64), -std.math.inf(f64), -std.math.inf(f64) };
    for (paths) |path| for (path) |q| {
        b[0] = @min(b[0], q[0]);
        b[1] = @min(b[1], q[1]);
        b[2] = @max(b[2], q[0]);
        b[3] = @max(b[3], q[1]);
    };
    const m = w / 2 + 1;
    return .{ b[0] - m, b[1] - m, b[2] + m, b[3] + m };
}

const testing = std.testing;

test "smooth keeps endpoints and drops jitter" {
    var raw: [50]Sample = undefined;
    for (&raw, 0..) |*s, i| s.* = .{ .x = @floatFromInt(i), .y = if (i % 2 == 0) 0 else 0.05 };
    const out = try smooth(testing.allocator, &raw, 0.5);
    defer testing.allocator.free(out);
    try testing.expectEqual(@as(usize, 2), out.len);
    try testing.expectEqual(@as(f64, 0), out[0].x);
    try testing.expectEqual(@as(f64, 49), out[1].x);
}

test "smooth rounds a corner" {
    const raw = [_]Sample{ .{ .x = 0, .y = 0 }, .{ .x = 10, .y = 0 }, .{ .x = 10, .y = 10 } };
    const out = try smooth(testing.allocator, &raw, 0.5);
    defer testing.allocator.free(out);
    try testing.expect(out.len > 3);
    for (out) |s| try testing.expect(!(s.x == 10 and s.y == 0));
    try testing.expectEqual(@as(f64, 10), out[out.len - 1].y);
}

test "stroke without pressure is one path" {
    const pts = [_]Sample{ .{ .x = 0, .y = 0 }, .{ .x = 10, .y = 0 } };
    const p = try strokePaths(testing.allocator, &pts, 2);
    defer p.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), p.paths.len);
    try testing.expectEqual(@as(f64, 2), p.line_width);
}

test "pressure makes parallel paths that converge" {
    const pts = [_]Sample{ .{ .x = 0, .y = 0, .p = 0 }, .{ .x = 10, .y = 0, .p = 1 }, .{ .x = 20, .y = 0, .p = 0 } };
    const p = try strokePaths(testing.allocator, &pts, 4);
    defer p.deinit(testing.allocator);
    try testing.expect(p.paths.len > 1);
    const first = p.paths[0];
    const last = p.paths[p.paths.len - 1];
    // Thin ends: offsets are zero; the middle is spread by (4 - lw) / 2.
    try testing.expectApproxEqAbs(first[0][1], last[0][1], 1e-9);
    try testing.expectApproxEqAbs((4 - p.line_width), @abs(first[1][1] - last[1][1]), 1e-9);
}

test "hit tests" {
    const path = [_]P{ .{ 0, 0 }, .{ 10, 0 } };
    const paths = [_][]const P{&path};
    try testing.expect(hitPaths(&paths, 2, .{ 5, 1.5 }, 1));
    try testing.expect(!hitPaths(&paths, 2, .{ 5, 3 }, 1));
    try testing.expect(hitRect(0, 0, 10, 10, 1, false, .{ 0.3, 5 }, 0.5));
    try testing.expect(!hitRect(0, 0, 10, 10, 1, false, .{ 5, 5 }, 0.5));
    try testing.expect(hitRect(0, 0, 10, 10, 1, true, .{ 5, 5 }, 0.5));
    try testing.expect(hitEllipse(0, 0, 20, 10, 1, false, .{ 10, 0.2 }, 0.5));
    try testing.expect(!hitEllipse(0, 0, 20, 10, 1, false, .{ 10, 5 }, 0.5));
}
