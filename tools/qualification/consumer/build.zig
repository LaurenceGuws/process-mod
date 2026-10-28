//! Compile a separate application importing only a published Workstation Tools package.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const dep = b.dependency("workstation_tools", .{ .target = b.graph.host, .optimize = .Debug });
    const module = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    module.addImport("workstation_tools", dep.module("workstation_tools"));
    const executable = b.addExecutable(.{ .name = "external-workstation-tools", .root_module = module });
    b.step("check", "Compile an external consumer without sibling repositories").dependOn(&executable.step);
}
