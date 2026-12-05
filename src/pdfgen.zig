//! A minimal PDF of blank pages. Poppler loads it to hold the annotations of
//! a DjVu document, whose pages zpdf draws itself.

const std = @import("std");
const Size = @import("layout.zig").Size;

/// A PDF with one empty page per entry of `sizes` (in points).
pub fn blank(gpa: std.mem.Allocator, sizes: []const Size) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    // Objects: 1 catalog, 2 page tree, 3.. pages.
    const offsets = try gpa.alloc(usize, sizes.len + 2);
    defer gpa.free(offsets);
    try out.appendSlice(gpa, "%PDF-1.4\n");
    offsets[0] = out.items.len;
    try out.appendSlice(gpa, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    offsets[1] = out.items.len;
    try out.print(gpa, "2 0 obj\n<< /Type /Pages /Count {d} /Kids [", .{sizes.len});
    for (0..sizes.len) |k| try out.print(gpa, " {d} 0 R", .{k + 3});
    try out.appendSlice(gpa, " ] >>\nendobj\n");
    for (sizes, 0..) |s, k| {
        offsets[k + 2] = out.items.len;
        try out.print(gpa, "{d} 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {d:.3} {d:.3}] >>\nendobj\n", .{ k + 3, s.w, s.h });
    }
    const xref = out.items.len;
    try out.print(gpa, "xref\n0 {d}\n0000000000 65535 f \n", .{sizes.len + 3});
    for (offsets) |o| try out.print(gpa, "{d:0>10} 00000 n \n", .{o});
    try out.print(gpa, "trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ sizes.len + 3, xref });
    return out.toOwnedSlice(gpa);
}

const t = std.testing;

test "blank pdf cross-reference points at its objects" {
    const pdf = try blank(t.allocator, &.{ .{ .w = 612, .h = 792 }, .{ .w = 100.5, .h = 200.25 } });
    defer t.allocator.free(pdf);
    try t.expect(std.mem.indexOf(u8, pdf, "/Count 2 /Kids [ 3 0 R 4 0 R ]") != null);
    try t.expect(std.mem.indexOf(u8, pdf, "/MediaBox [0 0 100.500 200.250]") != null);
    const xref = std.mem.indexOf(u8, pdf, "xref\n").?;
    const start = std.mem.indexOf(u8, pdf, "startxref\n").? + "startxref\n".len;
    try t.expectEqual(xref, try std.fmt.parseInt(usize, std.mem.sliceTo(pdf[start..], '\n'), 10));
    // Entries are 20 bytes each, after "xref\n0 5\n" and the free entry.
    const entries = pdf[xref + "xref\n0 5\n".len + 20 ..];
    for (1..5) |n| {
        const e = entries[(n - 1) * 20 ..][0..20];
        const off = try std.fmt.parseInt(usize, e[0..10], 10);
        var want: [16]u8 = undefined;
        try t.expect(std.mem.startsWith(u8, pdf[off..], try std.fmt.bufPrint(&want, "{d} 0 obj", .{n})));
    }
}
