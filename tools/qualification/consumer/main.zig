//! Independent package consumer; re-exec proves same-number CLOEXEC fd 3.
const std = @import("std");
const process = @import("process");
const linux = std.os.linux;

const Receipt = extern struct { pid: linux.pid_t, ppid: linux.pid_t };

fn require(condition: bool) !void {
    if (!condition) return error.WitnessMismatch;
}

fn close(fd: linux.fd_t) void {
    // zig-audit: acknowledge discard
    // reason: Private witness FDs are closed once.
    _ = linux.close(fd);
}

fn witness() !void {
    try require(linux.errno(linux.fcntl(0, linux.F.GETFL, 0)) == .SUCCESS);
    try require(linux.fcntl(0, linux.F.GETFL, 0) & 3 == 0);
    try require(linux.fcntl(1, linux.F.GETFL, 0) & 3 == 1);
    try require(linux.fcntl(3, linux.F.GETFD, 0) == 0);
    for (4..128) |fd| try require(linux.errno(linux.fcntl(@intCast(fd), linux.F.GETFD, 0)) == .BADF);
    const receipt: Receipt = .{ .pid = linux.getpid(), .ppid = linux.getppid() };
    const bytes = std.mem.asBytes(&receipt);
    try require(linux.write(3, bytes.ptr, bytes.len) == bytes.len);
}

/// Verify the public contract in a separate process and actual exec.
pub fn main(init: std.process.Init.Minimal) !void {
    const a = std.heap.page_allocator;
    const argv = try init.args.toSlice(a);
    defer a.free(argv);
    if (argv.len == 2 and std.mem.eql(u8, argv[1], "--child")) return witness();

    try require(@sizeOf(process.Result) > 0 and @sizeOf(process.OutputBudget) > 0);
    var pair: [2]linux.fd_t = undefined;
    try require(linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &pair)) == .SUCCESS);
    // Own the test process's fd 3, never the build runner's. Keep the peer
    // above the reserved descriptors even when fd 3 originally held it.
    const peer_raw = linux.fcntl(pair[1], linux.F.DUPFD_CLOEXEC, 5);
    try require(linux.errno(peer_raw) == .SUCCESS);
    const peer: linux.fd_t = @intCast(peer_raw);
    defer close(peer);
    close(pair[1]);
    if (pair[0] != 3) {
        const flag = @as(u32, @bitCast(linux.O{ .CLOEXEC = true }));
        try require(linux.errno(linux.dup3(pair[0], 3, flag)) == .SUCCESS);
        close(pair[0]);
    }
    defer close(3);
    try require(linux.fcntl(3, linux.F.GETFD, 0) == linux.FD_CLOEXEC);
    const extra_raw = linux.fcntl(3, linux.F.DUPFD, 100);
    try require(linux.errno(extra_raw) == .SUCCESS);
    const extra: linux.fd_t = @intCast(extra_raw);
    defer close(extra);

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("WITNESS", "literal");
    // Close stdio 0/1 in this independent parent to force status-pipe
    // staging away from low numbers; restore only after the launch returns.
    const input = linux.fcntl(0, linux.F.DUPFD_CLOEXEC, 5);
    const output = linux.fcntl(1, linux.F.DUPFD_CLOEXEC, 5);
    try require(linux.errno(input) == .SUCCESS and linux.errno(output) == .SUCCESS);
    defer {
        std.debug.assert(linux.errno(linux.dup3(@intCast(input), 0, 0)) == .SUCCESS);
        std.debug.assert(linux.errno(linux.dup3(@intCast(output), 1, 0)) == .SUCCESS);
        close(@intCast(input));
        close(@intCast(output));
    }
    close(0);
    close(1);

    const result = try process.launch(a, .{
        .argv = &.{ "/proc/self/exe", "--child" },
        .environment = &env,
        .path = "",
        .fd3 = 3,
    });
    const pid = switch (result) {
        .pid => |pid| pid,
        .refused => |failure| {
            std.debug.print("external launch refusal: {any}\n", .{failure});
            return error.ExternalLaunchFailed;
        },
    };
    var pending = true;
    defer if (pending) {
        // zig-audit: acknowledge discard
        // reason: The witness owns this exact unreaped child.
        _ = linux.kill(pid, .KILL);
        var status: i32 = undefined;
        while (linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
    };
    try require(linux.fcntl(3, linux.F.GETFD, 0) == linux.FD_CLOEXEC);
    try require(linux.fcntl(extra, linux.F.GETFD, 0) == 0);
    var event: [1]linux.pollfd = .{.{ .fd = peer, .events = linux.POLL.IN, .revents = 0 }};
    try require(linux.poll(&event, 1, 5000) == 1);
    var receipt: Receipt = undefined;
    const bytes = std.mem.asBytes(&receipt);
    try require(linux.read(peer, bytes.ptr, bytes.len) == bytes.len);
    try require(receipt.pid == pid and receipt.ppid == linux.getpid());
    var status: i32 = undefined;
    try require(linux.errno(linux.wait4(pid, &status, 0, null)) == .SUCCESS);
    pending = false;
    try require(linux.W.IFEXITED(@bitCast(status)) and linux.W.EXITSTATUS(@bitCast(status)) == 0);
    std.debug.print("FD3_SAME_NUMBER_CLOEXEC_PASS\n", .{});
}
