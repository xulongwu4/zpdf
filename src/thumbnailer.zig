//! `zpdf --thumbnail SIZE INPUT OUTPUT`: writes a PNG of the first page for
//! desktop file managers (freedesktop thumbnailer spec). Needs no display.

const std = @import("std");
const c = @import("c");
const Document = @import("document.zig").Document;

/// Renders page 1 of `input` so that its longer side is `size` pixels.
pub fn run(gpa: std.mem.Allocator, args: []const [:0]const u8) u8 {
    if (args.len != 3) {
        std.debug.print("usage: zpdf --thumbnail SIZE INPUT OUTPUT\n", .{});
        return 2;
    }
    const size = std.fmt.parseInt(u32, args[0], 10) catch 0;
    if (size == 0) {
        std.debug.print("zpdf: bad thumbnail size: {s}\n", .{args[0]});
        return 2;
    }
    var err: [256]u8 = undefined;
    var doc = Document.open(gpa, args[1].ptr, null, &err) catch {
        std.debug.print("zpdf: cannot open {s}: {s}\n", .{ args[1], std.mem.sliceTo(&err, 0) });
        return 1;
    };
    defer doc.deinit();
    if (doc.pages.len == 0) return 1;
    const s = doc.sizes[0];
    const scale = @as(f64, @floatFromInt(size)) / @max(1, @max(s.w, s.h));
    const surf = doc.render(0, scale, true) orelse return 1;
    defer c.cairo_surface_destroy(surf);
    if (c.cairo_surface_write_to_png(surf, args[2].ptr) != c.CAIRO_STATUS_SUCCESS) {
        std.debug.print("zpdf: cannot write {s}\n", .{args[2]});
        return 1;
    }
    return 0;
}
