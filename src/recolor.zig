//! Dark-mode page recoloring that keeps hue (pure, no GTK).
//! White maps to `dark`, black maps to `light`; chroma is preserved.

const std = @import("std");

/// `data` is a Cairo ARGB32 buffer (B, G, R, A bytes on little endian) with
/// opaque pixels.
pub fn apply(data: []u8, stride: usize, width: usize, height: usize, dark: [3]u8, light: [3]u8) void {
    const d = [3]f32{ @floatFromInt(dark[2]), @floatFromInt(dark[1]), @floatFromInt(dark[0]) };
    const l = [3]f32{ @floatFromInt(light[2]), @floatFromInt(light[1]), @floatFromInt(light[0]) };
    for (0..height) |y| {
        const row = data[y * stride ..][0 .. width * 4];
        var x: usize = 0;
        while (x < row.len) : (x += 4) {
            const px = row[x..][0..3];
            const b: f32 = @floatFromInt(px[0]);
            const g: f32 = @floatFromInt(px[1]);
            const r: f32 = @floatFromInt(px[2]);
            const lum = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0;
            const inv = 1.0 - lum;
            const src = [3]f32{ b, g, r };
            inline for (0..3) |k| {
                const base = d[k] + (l[k] - d[k]) * inv;
                const chroma = src[k] - lum * 255.0;
                px[k] = @intFromFloat(std.math.clamp(@round(base + chroma), 0, 255));
            }
        }
    }
}

test "white becomes dark, black becomes light" {
    var px = [_]u8{ 255, 255, 255, 255, 0, 0, 0, 255 };
    apply(&px, 8, 2, 1, .{ 10, 20, 30 }, .{ 200, 210, 220 });
    // Memory order is B, G, R, A.
    try std.testing.expectEqualSlices(u8, &.{ 30, 20, 10, 255, 220, 210, 200, 255 }, &px);
}

test "pure color keeps its hue" {
    var px = [_]u8{ 0, 0, 255, 255 }; // red
    apply(&px, 4, 1, 1, .{ 0, 0, 0 }, .{ 255, 255, 255 });
    try std.testing.expect(px[2] > px[1] and px[2] > px[0]);
}
