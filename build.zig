//! Build a single bounded process module and its local tests.
const std = @import("std");

/// Export the process module without transport or workload dependencies.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const self_hosted = target.result.cpu.arch == .x86_64;
    // zig-audit: acknowledge discard
    // reason: The module is consumed by downstream packages.
    _ = b.addModule("process", .{
        .root_source_file = b.path("src/process.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/process.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .use_llvm = !self_hosted,
        .use_lld = !self_hosted,
    });
    b.step("check-compile", "Compile process tests").dependOn(&tests.step);
    const audit = b.addSystemCommand(&.{ "bash", "tools/audit_source.sh" });
    audit.setCwd(b.path("."));
    const check = b.step("check", "Compile and audit process source");
    check.dependOn(&tests.step);
    check.dependOn(&audit.step);
    b.step("test", "Run bounded process tests").dependOn(&b.addRunArtifact(tests).step);
}
