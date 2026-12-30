//! Build and run a separate application importing only a published process package.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const dep = b.dependency("process_mod", .{ .target = b.graph.host, .optimize = .Debug });
    const module = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .link_libc = true,
    });
    module.addImport("process", dep.module("process"));
    const executable = b.addExecutable(.{ .name = "external-process", .root_module = module });
    b.step("check", "Run an external consumer without sibling repositories").dependOn(&b.addRunArtifact(executable).step);
}
