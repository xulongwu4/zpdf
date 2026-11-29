const std = @import("std");
const c = @import("c");
const Viewer = @import("viewer.zig").Viewer;
const thumbnailer = @import("thumbnailer.zig");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1 and std.mem.eql(u8, args[1], "--thumbnail")) return thumbnailer.run(init.gpa, args[2..]);
    c.gtk_init();

    const v = try Viewer.create(init.gpa);
    defer v.destroy();
    // The first document fills the initial tab; each other one gets a tab.
    for (args[1..], 0..) |a, i| _ = if (i == 0) v.openPath(a.ptr) else v.newTab(a.ptr);
    v.selectTab(0);
    v.present();
    while (v.running) _ = c.g_main_context_iteration(null, 1);
    return 0;
}
