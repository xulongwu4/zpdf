const std = @import("std");
const c = @import("c");
const Viewer = @import("viewer.zig").Viewer;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    c.gtk_init();

    const v = try Viewer.create(init.gpa);
    defer v.destroy();
    if (args.len > 1) _ = v.openPath(args[1].ptr);
    v.present();
    while (v.running) _ = c.g_main_context_iteration(null, 1);
}
