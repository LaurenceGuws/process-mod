//! Exact direct-child ownership, including optional atomic cgroup admission.
const std = @import("std");
const linux = std.os.linux;

/// One child and its pinned identity. A cgroup leaf, not Child, owns descendants.
const Child = @This();

pid: i32,
handle: ?linux.fd_t,
process: ?std.process.Child = null,

/// Starts a direct child without containment. Suspended spawn is not admission.
pub fn spawn(io: std.Io, options: std.process.SpawnOptions) !Child {
    if (options.start_suspended) return error.SuspendedSpawnUnsupported;
    var process = try std.process.spawn(io, options);
    errdefer process.kill(io);
    const pid: i32 = @intCast(process.id orelse return error.MissingChild);
    const handle = try openPidfd(pid);
    return .{ .pid = pid, .handle = handle, .process = process };
}

/// Borrowed child stdio descriptors. The caller retains its copies.
pub const Streams = struct {
    stdin: ?linux.fd_t = null,
    stdout: ?linux.fd_t = null,
    stderr: ?linux.fd_t = null,
};

/// Prepared exact execve invocation. All validation and allocation precede
/// the caller's cgroup identity check and subsequent atomic admission.
pub const AtomicInvocation = struct {
    arena: std.heap.ArenaAllocator,
    executable: [:0]const u8,
    args: [:null]?[*:0]const u8,
    environment: [:null]?[*:0]const u8,
    directory: ?[:0]const u8,
    streams: Streams,

    /// Validate and allocate an exact invocation before any cgroup access.
    pub fn init(
        allocator: std.mem.Allocator,
        program: []const u8,
        argv: []const []const u8,
        cwd: ?[]const u8,
        env: []const []const u8,
        streams: Streams,
    ) !AtomicInvocation {
        if (argv.len == 0) return error.MissingExecutable;
        // Only independent source descriptors are accepted. Reusing fd 1/2 as
        // sources would make dup3's close-on-exec behavior/order ambiguous.
        if (streams.stdin) |fd| if (fd < 3) return error.InvalidStreamDescriptor;
        if (streams.stdout) |fd| if (fd < 3) return error.InvalidStreamDescriptor;
        if (streams.stderr) |fd| if (fd < 3) return error.InvalidStreamDescriptor;
        if (!std.fs.path.isAbsolute(program)) return error.AbsoluteExecutableRequired;
        if (std.mem.indexOfScalar(u8, program, 0) != null) return error.InvalidArgument;
        if (cwd) |path| {
            if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null)
                return error.InvalidWorkingDirectory;
        }
        for (argv) |arg| {
            if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidArgument;
        }
        for (env) |value| {
            if (std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidEnvironment;
        }

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        const executable = try arena.dupeSentinel(u8, program, 0);
        const args = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
        for (argv, 0..) |arg, i| args[i] = (try arena.dupeSentinel(u8, arg, 0)).ptr;
        const environment = try arena.allocSentinel(?[*:0]const u8, env.len, null);
        for (env, 0..) |value, i| environment[i] = (try arena.dupeSentinel(u8, value, 0)).ptr;
        const directory: ?[:0]const u8 = if (cwd) |path| try arena.dupeSentinel(u8, path, 0) else null;

        return .{
            .arena = arena_state,
            .executable = executable,
            .args = args,
            .environment = environment,
            .directory = directory,
            .streams = streams,
        };
    }

    /// Release invocation storage after spawn or refusal.
    pub fn deinit(self: *AtomicInvocation) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Admit into the caller's already validated cgroup descriptor. Child
    /// exit 125/126/127 reports stdio/cwd/exec failure after admission.
    pub fn spawn(self: *const AtomicInvocation, cgroup_fd: linux.fd_t) !Child {
        var pidfd: linux.fd_t = -1;
        var options: CloneArgs = .{
            .flags = linux.CLONE.INTO_CGROUP | linux.CLONE.PIDFD,
            .pidfd = @intFromPtr(&pidfd),
            .exit_signal = @backingInt(linux.SIG.CHLD),
            .cgroup = @intCast(cgroup_fd),
        };
        const raw = linux.syscall2(.clone3, @intFromPtr(&options), @sizeOf(CloneArgs));
        switch (std.os.linux.errno(raw)) {
            .SUCCESS => {},
            .NOSYS => return error.Clone3Unavailable,
            .PERM, .ACCES => return error.CgroupAdmissionDenied,
            .INVAL => return error.CgroupAtomicSpawnUnsupported,
            else => return error.CgroupAtomicSpawnFailed,
        }
        if (raw == 0) {
            // No allocations or locks after clone3 in the child.
            if (self.streams.stdin) |fd| {
                if (std.os.linux.errno(linux.dup3(fd, 0, 0)) != .SUCCESS) linux.exit(125);
            }
            if (self.streams.stdout) |fd| {
                if (std.os.linux.errno(linux.dup3(fd, 1, 0)) != .SUCCESS) linux.exit(125);
            }
            if (self.streams.stderr) |fd| {
                if (std.os.linux.errno(linux.dup3(fd, 2, 0)) != .SUCCESS) linux.exit(125);
            }
            if (self.directory) |path| {
                if (std.os.linux.errno(linux.chdir(path.ptr)) != .SUCCESS) linux.exit(126);
            }
            // zig-audit: acknowledge discard
            // reason: Failed exec is communicated by an immediate exit(127).
            _ = linux.execve(self.executable.ptr, self.args.ptr, self.environment.ptr);
            linux.exit(127);
        }
        if (pidfd < 0) {
            // Unreaped child cannot have a recycled PID; do not leave it loose.
            const pid: i32 = @intCast(raw);
            // zig-audit: acknowledge discard
            // reason: The child may already have exited; reap regardless.
            _ = linux.kill(pid, .KILL);
            var status: i32 = undefined;
            while (std.os.linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
            return error.MissingPidfd;
        }
        return .{ .pid = @intCast(raw), .handle = pidfd };
    }
};

/// Signals only this exact direct child, not descendants.
pub fn signal(self: *const Child, sig: linux.SIG) !void {
    try signalPidfd(self.handle orelse return error.ChildAlreadyReaped, sig);
}

/// Reaps the child and closes its descriptor; descendants remain caller-owned.
pub fn wait(self: *Child, io: std.Io) !std.process.Child.Term {
    if (self.handle == null) return error.ChildAlreadyReaped;
    const term = if (self.process) |*process| try process.wait(io) else try waitPid(self.pid);
    closePidfd(self.handle.?);
    self.handle = null;
    return term;
}

/// Reaps a direct atomically admitted child if it has exited, without
/// waiting for its descendants. The cgroup leaf remains their owner.
pub fn tryWait(self: *Child) !?std.process.Child.Term {
    if (self.handle == null) return error.ChildAlreadyReaped;
    if (self.process != null) return error.NonblockingWaitUnsupported;
    var status: i32 = 0;
    while (true) {
        const result = linux.wait4(self.pid, &status, linux.W.NOHANG, null);
        switch (std.os.linux.errno(result)) {
            .SUCCESS => {
                if (result == 0) return null;
                closePidfd(self.handle.?);
                self.handle = null;
                return decodeStatus(status);
            },
            .INTR => continue,
            else => return error.ChildWaitFailed,
        }
    }
}

/// Kills and reaps this child. Use Leaf.kill for its whole process tree.
pub fn kill(self: *Child, io: std.Io) !std.process.Child.Term {
    try self.signal(.KILL);
    return self.wait(io);
}

const CloneArgs = extern struct {
    flags: u64 = 0,
    pidfd: u64 = 0,
    child_tid: u64 = 0,
    parent_tid: u64 = 0,
    exit_signal: u64 = 0,
    stack: u64 = 0,
    stack_size: u64 = 0,
    tls: u64 = 0,
    set_tid: u64 = 0,
    set_tid_size: u64 = 0,
    cgroup: u64 = 0,
};

fn waitPid(pid: i32) !std.process.Child.Term {
    var status: i32 = 0;
    while (true) {
        switch (std.os.linux.errno(linux.wait4(pid, &status, 0, null))) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.ChildWaitFailed,
        }
    }
    return decodeStatus(status);
}

fn decodeStatus(status: i32) std.process.Child.Term {
    const code: u32 = @bitCast(status);
    if (linux.W.IFEXITED(code)) return .{ .exited = linux.W.EXITSTATUS(code) };
    if (linux.W.IFSIGNALED(code)) return .{ .signal = @fromBackingInt(@intCast(@backingInt(linux.W.TERMSIG(code)))) };
    return .{ .unknown = code };
}

/// Open an exact process identity; callers owning an independent identity
/// descriptor can signal it without constructing a Child.
pub fn openPidfd(pid: i32) !linux.fd_t {
    const raw = linux.pidfd_open(pid, 0);
    if (linux.errno(raw) != .SUCCESS) return error.PidfdUnavailable;
    return @intCast(raw);
}

/// Signal an opened exact identity descriptor.
pub fn signalPidfd(fd: linux.fd_t, sig: linux.SIG) !void {
    switch (linux.errno(linux.pidfd_send_signal(fd, sig, null, 0))) {
        .SUCCESS, .SRCH => {},
        .PERM => return error.ProcessSignalDenied,
        else => return error.ProcessSignalFailed,
    }
}

fn closePidfd(fd: linux.fd_t) void {
    // zig-audit: acknowledge discard
    // reason: Linux close may release the descriptor even on error; never retry.
    _ = linux.close(fd);
}

test "suspended spawn is not a containment barrier" {
    try std.testing.expectError(error.SuspendedSpawnUnsupported, Child.spawn(undefined, .{
        .argv = &.{"not-executed"},
        .start_suspended = true,
    }));
}

test "prepared invocation preserves original argv and environment" {
    var invocation = try AtomicInvocation.init(
        std.testing.allocator,
        "/bin/true",
        &.{ "original", "" },
        "/",
        &.{"A=B"},
        .{},
    );
    defer invocation.deinit();
    try std.testing.expectEqualStrings("/bin/true", invocation.executable);
    try std.testing.expectEqualStrings("original", std.mem.span(invocation.args[0].?));
    try std.testing.expectEqualStrings("", std.mem.span(invocation.args[1].?));
    try std.testing.expectEqualStrings("A=B", std.mem.span(invocation.environment[0].?));
    try std.testing.expectEqualStrings("/", invocation.directory.?);
}

test "ordinary child is reaped exactly once" {
    var child = try Child.spawn(std.testing.io, .{
        .argv = &.{"/bin/true"},
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    try std.testing.expect(child.pid > 0);
    try std.testing.expect(child.handle != null);
    try std.testing.expectError(error.NonblockingWaitUnsupported, child.tryWait());
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(std.testing.io));
    try std.testing.expect(child.handle == null);
    try std.testing.expectError(error.ChildAlreadyReaped, child.wait(std.testing.io));
}
