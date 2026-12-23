const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Zig 0.17 has no @cImport: translate the C headers in the build graph.
    const c = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    c.linkSystemLibrary("gtk4", .{});
    c.linkSystemLibrary("poppler-glib", .{});
    c.linkSystemLibrary("ddjvuapi", .{});

    const exe = b.addExecutable(.{
        .name = "zpdf",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "c", .module = c.createModule() }},
        }),
    });
    b.installArtifact(exe);
    // File managers find this in <prefix>/share/thumbnailers.
    b.installFile("data/zpdf.thumbnailer", "share/thumbnailers/zpdf.thumbnailer");
    // Application launchers find these in <prefix>/share.
    b.installFile("data/zpdf.desktop", "share/applications/zpdf.desktop");
    b.installFile("data/zpdf.svg", "share/icons/hicolor/scalable/apps/zpdf.svg");

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run the viewer").dependOn(&run_cmd.step);

    // Pure-logic tests; they do not need GTK.
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
