//! Builds and tests the reusable workstation-tools Zig module.

const std = @import("std");

/// Exposes the workstation_tools module and runs its source-local tests.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const self_hosted = target.result.cpu.arch == .x86_64;
    const walker = b.dependency("walker", .{ .target = target, .optimize = optimize }).module("walker");
    const fleet_client = b.dependency("fleet_client", .{ .target = target, .optimize = optimize }).module("fleet_client");
    const module = b.addModule("workstation_tools", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("walker", walker);
    module.addImport("fleet_client", fleet_client);
    const tests_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    tests_module.addImport("walker", walker);
    tests_module.addImport("fleet_client", fleet_client);
    const tests = b.addTest(.{
        .root_module = tests_module,
        .use_llvm = !self_hosted,
        .use_lld = !self_hosted,
    });
    b.step("check-compile", "Compile workstation tool tests without the host source audit").dependOn(&tests.step);
    const audit_run = b.addSystemCommand(&.{ "bash", "tools/audit_source.sh" });
    audit_run.setCwd(b.path("."));
    const shared_audit = b.addSystemCommand(&.{ "zig-audit", "check", "--config", ".zig-audit.json" });
    shared_audit.setCwd(b.path("."));
    const check = b.step("check", "Compile and audit workstation tools and tests");
    check.dependOn(&tests.step);
    check.dependOn(&audit_run.step);
    check.dependOn(&shared_audit.step);
    const test_step = b.step("test", "Run workstation tool tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
