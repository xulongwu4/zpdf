//! Dark-mode recoloring (pure, no GTK), the same math as folio's night
//! mode: flip each color's lightness while keeping its chroma, clip to the
//! displayable range, then map white..black to paper..ink. Pages are
//! recolored on the GPU with the two color matrices from `matrices`;
//! `pixel` and `apply` do the same on the CPU.

const std = @import("std");

/// BT.601 luma weights in 1/256ths.
const luma = [3]i32{ 77, 150, 29 };

/// One color recolored: `paper` replaces white and `ink` replaces black.
pub fn pixel(rgb: [3]u8, paper: [3]u8, ink: [3]u8) [3]u8 {
    const r: i32 = rgb[0];
    const g: i32 = rgb[1];
    const b: i32 = rgb[2];
    const l = (luma[0] * r + luma[1] * g + luma[2] * b) >> 8;
    // Shift every channel by 255 - 2l: lightness flips, chroma stays.
    const d = 255 - 2 * l;
    const ch = [3]i32{ r + d, g + d, b + d };
    var out: [3]u8 = undefined;
    inline for (0..3) |k| {
        const v = std.math.clamp(ch[k], 0, 255);
        const p: i32 = paper[k];
        const q: i32 = ink[k];
        // v = 0 (was white) -> paper, v = 255 (was black) -> ink.
        out[k] = @intCast(p + @divTrunc((q - p) * v, 255));
    }
    return out;
}

/// Recolors an opaque Cairo ARGB32 buffer (B, G, R, A bytes on little
/// endian) in place.
pub fn apply(data: []u8, stride: usize, width: usize, height: usize, paper: [3]u8, ink: [3]u8) void {
    for (0..height) |y| {
        const row = data[y * stride ..][0 .. width * 4];
        var x: usize = 0;
        while (x < row.len) : (x += 4) {
            const px = row[x..][0..3];
            const out = pixel(.{ px[2], px[1], px[0] }, paper, ink);
            px.* = .{ out[2], out[1], out[0] };
        }
    }
}

/// A GSK color matrix: on unpremultiplied RGBA in 0..1, output channel j
/// is the sum of input channel i times m[i * 4 + j], plus offset[j].
pub const ColorMatrix = struct { m: [16]f32, offset: [4]f32 };

/// `pixel` as two color matrices, applied in order; GSK clamps each
/// result to 0..1, which does the clipping between the two steps.
pub fn matrices(paper: [3]u8, ink: [3]u8) [2]ColorMatrix {
    var flip: ColorMatrix = .{ .m = @splat(0), .offset = .{ 1, 1, 1, 0 } };
    for (0..3) |i| for (0..3) |j| {
        const w: f32 = @as(f32, @floatFromInt(luma[i])) / 256;
        flip.m[i * 4 + j] = @as(f32, if (i == j) 1 else 0) - 2 * w;
    };
    flip.m[15] = 1;
    var map: ColorMatrix = .{ .m = @splat(0), .offset = @splat(0) };
    for (0..3) |k| {
        const p: f32 = @as(f32, @floatFromInt(paper[k])) / 255;
        const q: f32 = @as(f32, @floatFromInt(ink[k])) / 255;
        map.m[k * 5] = q - p;
        map.offset[k] = p;
    }
    map.m[15] = 1;
    return .{ flip, map };
}

const t = std.testing;
const test_paper = [3]u8{ 0x24, 0x24, 0x29 };
const test_ink = [3]u8{ 0xdc, 0xdc, 0xe2 };

test "white becomes test_paper, black becomes test_ink" {
    try t.expectEqual(test_paper, pixel(.{ 255, 255, 255 }, test_paper, test_ink));
    try t.expectEqual(test_ink, pixel(.{ 0, 0, 0 }, test_paper, test_ink));
}

test "a pure color keeps its hue" {
    const red = pixel(.{ 255, 0, 0 }, .{ 0, 0, 0 }, .{ 255, 255, 255 });
    try t.expect(red[0] > red[1] and red[0] > red[2]);
}

test "apply works on BGRA memory" {
    var px = [_]u8{ 255, 255, 255, 255, 0, 0, 0, 255 };
    apply(&px, 8, 2, 1, test_paper, test_ink);
    try t.expectEqualSlices(u8, &.{ 0x29, 0x24, 0x24, 255, 0xe2, 0xdc, 0xdc, 255 }, &px);
}

fn runMatrix(m: ColorMatrix, in: [3]f32) [3]f32 {
    var out: [3]f32 = undefined;
    for (0..3) |j| {
        var v = m.offset[j];
        for (0..3) |i| v += in[i] * m.m[i * 4 + j];
        out[j] = std.math.clamp(v, 0, 1);
    }
    return out;
}

test "the GPU matrices match the CPU recolor" {
    const ms = matrices(test_paper, test_ink);
    const samples = [_][3]u8{ .{ 255, 255, 255 }, .{ 0, 0, 0 }, .{ 255, 0, 0 }, .{ 0, 128, 255 }, .{ 255, 224, 102 }, .{ 40, 200, 90 }, .{ 128, 128, 128 } };
    for (samples) |rgb| {
        var in: [3]f32 = undefined;
        for (0..3) |k| in[k] = @as(f32, @floatFromInt(rgb[k])) / 255;
        const got = runMatrix(ms[1], runMatrix(ms[0], in));
        const want = pixel(rgb, test_paper, test_ink);
        for (0..3) |k| try t.expectApproxEqAbs(@as(f32, @floatFromInt(want[k])), got[k] * 255, 2.5);
    }
}
