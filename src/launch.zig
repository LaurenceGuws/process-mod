//! Local exec launch with direct PID transfer to an existing supervision owner.
const std = @import("std");
const linux = std.os.linux;

/// Invocation borrowed by the synchronous launch.
pub const Options = struct {
    /// Exact argv including caller-owned argv[0].
    argv: []const []const u8,
    /// Exact child environment.
    environment: *const std.process.Environ.Map,
    /// Optional working directory, applied before executable lookup.
    cwd: ?[]const u8 = null,
    /// Caller-selected PATH, used only if argv[0] has no slash.
    path: []const u8,
    /// Borrowed descriptor to install at child fd 3.
    fd3: ?linux.fd_t = null,
};

/// Exact launch stage that refused the child.
pub const Stage = enum(u32) {
    descriptor,
    signals,
    process_group,
    cwd,
    exec,
    fork,
};

/// Kernel errno reported by the refusing stage.
pub const Failure = struct {
    stage: Stage,
    errno: linux.E,
};

/// Outcome of a local launch.
pub const Result = union(enum) {
    /// Direct, unreaped PID. Only the caller may wait for this child.
    pid: linux.pid_t,
    /// Setup/exec refusal; any failed child has already been reaped.
    refused: Failure,
};

const Report = extern struct { stage: u32, errno: u32 };

/// Launch without a shell. Stdin/stdout use read-only/write-only /dev/null;
/// stderr is inherited. The child has its own process group, empty signal
/// mask, default TERM/INT/HUP/QUIT and no extra inherited descriptors except
/// optional fd 3. Caller supplies either parent or child PATH deliberately.
/// Caller must serialize its reaper through this synchronous launch.
/// EOF on the CLOEXEC status pipe means no setup failure was reported; an
/// external signal could still have killed the child before exec.
pub fn launch(allocator: std.mem.Allocator, options: Options) !Result {
    if (options.argv.len == 0 or options.argv[0].len == 0) return error.InvalidInvocation;
    for (options.argv) |arg| {
        if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidInvocation;
    }
    if (options.cwd) |cwd| {
        if (std.mem.indexOfScalar(u8, cwd, 0) != null) return error.InvalidInvocation;
    }
    if (std.mem.indexOfScalar(u8, options.path, 0) != null) return error.InvalidInvocation;
    if (options.fd3) |fd| {
        if (fd < 3) return error.InvalidInvocation;
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try arena.allocSentinel(?[*:0]const u8, options.argv.len, null);
    for (options.argv, 0..) |arg, index| args[index] = (try arena.dupeSentinel(u8, arg, 0)).ptr;
    const keys = options.environment.keys();
    const values = options.environment.values();
    const env = try arena.allocSentinel(?[*:0]const u8, keys.len, null);
    for (keys, values, 0..) |key, value, index| {
        if (std.mem.indexOfScalar(u8, key, 0) != null or std.mem.indexOfScalar(u8, value, 0) != null)
            return error.InvalidInvocation;
        env[index] = (try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ key, value }, 0)).ptr;
    }
    const cwd = if (options.cwd) |dir| try arena.dupeSentinel(u8, dir, 0) else null;
    var candidates: std.ArrayList([:0]const u8) = .empty;
    const search = std.mem.indexOfScalar(u8, options.argv[0], '/') == null;
    if (!search) {
        try candidates.append(arena, try arena.dupeSentinel(u8, options.argv[0], 0));
    } else {
        var entries = std.mem.splitScalar(u8, options.path, ':');
        while (entries.next()) |entry| {
            const candidate = if (entry.len == 0)
                try arena.dupeSentinel(u8, options.argv[0], 0)
            else
                try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ entry, options.argv[0] }, 0);
            try candidates.append(arena, candidate);
        }
    }

    // Stage the borrowed source before allocating any other FDs, even when
    // it already equals 3. dup2(3,3) would fail to clear FD_CLOEXEC.
    const source: ?linux.fd_t = if (options.fd3) |fd| blk: {
        const raw = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 5);
        if (linux.errno(raw) != .SUCCESS) return refused(.descriptor, raw);
        break :blk @intCast(raw);
    } else null;
    defer if (source) |fd| close(fd);

    // Keep private pipe endpoints above the reserved child FD numbers.
    // The parent may itself have closed standard descriptors.
    var pipe: [2]linux.fd_t = undefined;
    const pipe_raw = linux.pipe2(&pipe, .{ .CLOEXEC = true });
    if (linux.errno(pipe_raw) != .SUCCESS) return refused(.descriptor, pipe_raw);
    defer close(pipe[0]);
    defer close(pipe[1]);
    for (&pipe) |*end| {
        if (end.* >= 5) continue;
        const raw = linux.fcntl(end.*, linux.F.DUPFD_CLOEXEC, 5);
        if (linux.errno(raw) != .SUCCESS) return refused(.descriptor, raw);
        close(end.*);
        end.* = @intCast(raw);
    }

    // No inherited user handler may run in the forked child. Keep this
    // thread's previous mask and restore it even on a launch refusal.
    const blocked = linux.sigfillset();
    var previous: linux.sigset_t = undefined;
    const mask_raw = linux.sigprocmask(linux.SIG.SETMASK, &blocked, &previous);
    if (linux.errno(mask_raw) != .SUCCESS) return refused(.signals, mask_raw);
    defer {
        const restored = linux.sigprocmask(linux.SIG.SETMASK, &previous, null);
        std.debug.assert(linux.errno(restored) == .SUCCESS);
    }

    const fork_raw = linux.fork();
    if (linux.errno(fork_raw) != .SUCCESS) return refused(.fork, fork_raw);
    if (fork_raw == 0) child(pipe[1], source, cwd, candidates.items, search, args, env);
    const pid: linux.pid_t = @intCast(fork_raw);
    close(pipe[1]);
    pipe[1] = -1;

    var report: Report = undefined;
    const bytes = std.mem.asBytes(&report);
    var used: usize = 0;
    while (used < bytes.len) {
        const n = linux.read(pipe[0], bytes[used..].ptr, bytes.len - used);
        switch (linux.errno(n)) {
            .INTR => continue,
            .SUCCESS => {
                if (n == 0) break;
                used += n;
            },
            else => {
                killAndReap(pid);
                return error.LaunchStatusFailed;
            },
        }
    }
    if (used == 0) return .{ .pid = pid };
    if (used != bytes.len) {
        killAndReap(pid);
        return error.LaunchStatusFailed;
    }
    try reap(pid);
    return .{ .refused = .{ .stage = @fromBackingInt(@intCast(report.stage)), .errno = @fromBackingInt(@intCast(report.errno)) } };
}

fn refused(stage: Stage, raw: usize) Result {
    return .{ .refused = .{ .stage = stage, .errno = linux.errno(raw) } };
}

fn close(fd: linux.fd_t) void {
    if (fd < 0) return;
    // zig-audit: acknowledge discard
    // reason: A Linux close may release the descriptor even on failure; never retry.
    _ = linux.close(fd);
}

fn reap(pid: linux.pid_t) !void {
    var status: i32 = undefined;
    while (true) {
        switch (linux.errno(linux.wait4(pid, &status, 0, null))) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.LaunchReapFailed,
        }
    }
}

fn killAndReap(pid: linux.pid_t) void {
    // zig-audit: acknowledge discard
    // reason: Exact unreaped PID; interruption may have already ended the child.
    _ = linux.kill(pid, .KILL);
    reap(pid) catch |err| {
        std.log.err("failed to reap interrupted local launch: {s}", .{@errorName(err)});
    };
}

fn checked(raw: usize, status: linux.fd_t, stage: Stage) void {
    if (linux.errno(raw) != .SUCCESS) fail(status, stage, linux.errno(raw));
}

fn fail(fd: linux.fd_t, stage: Stage, errno: linux.E) noreturn {
    const report: Report = .{ .stage = @backingInt(stage), .errno = @backingInt(errno) };
    const bytes = std.mem.asBytes(&report);
    var used: usize = 0;
    while (used < bytes.len) {
        const n = linux.write(fd, bytes[used..].ptr, bytes.len - used);
        switch (linux.errno(n)) {
            .INTR => continue,
            .SUCCESS => {
                if (n == 0) break;
                used += n;
            },
            else => break,
        }
    }
    linux.exit(127);
}

fn resetSignals(status: linux.fd_t) void {
    const defaults: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.DFL },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    for (1..linux.NSIG) |number| {
        const signal: linux.SIG = @fromBackingInt(@intCast(number));
        if (signal == .KILL or signal == .STOP) continue;
        var previous: linux.Sigaction = undefined;
        checked(linux.sigaction(signal, null, &previous), status, .signals);
        const explicit_default = switch (signal) {
            .TERM, .INT, .HUP, .QUIT => true,
            else => false,
        };
        // Exec itself resets caught handlers but not ignored signals. Do it
        // before unblocking so no inherited handler can execute pre-exec.
        const handler = previous.handler.handler;
        if (handler != linux.SIG.DFL and (explicit_default or handler != linux.SIG.IGN))
            checked(linux.sigaction(signal, &defaults, null), status, .signals);
    }
}

fn nullFd(target: linux.fd_t, access: std.posix.ACCMODE, status: linux.fd_t) void {
    const result = linux.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = access }, 0);
    checked(result, status, .descriptor);
    const fd: linux.fd_t = @intCast(result);
    if (fd != target) {
        checked(linux.dup3(fd, target, 0), status, .descriptor);
        close(fd);
    }
}

fn child(
    writer: linux.fd_t,
    source: ?linux.fd_t,
    cwd: ?[:0]const u8,
    candidates: []const [:0]const u8,
    search: bool,
    args: [:null]?[*:0]const u8,
    env: [:null]?[*:0]const u8,
) noreturn {
    // No allocations, libc or std.Io from here through exec.
    const status: linux.fd_t = if (source == null) 3 else 4;
    checked(linux.dup3(writer, status, @as(u32, @bitCast(linux.O{ .CLOEXEC = true }))), writer, .descriptor);
    if (source) |fd| checked(linux.dup3(fd, 3, 0), status, .descriptor);
    checked(linux.close_range(status + 1, -1, .{ .UNSHARE = false, .CLOEXEC = false }), status, .descriptor);
    checked(linux.setpgid(0, 0), status, .process_group);
    resetSignals(status);
    if (cwd) |dir| checked(linux.chdir(dir.ptr), status, .cwd);
    nullFd(0, .RDONLY, status);
    nullFd(1, .WRONLY, status);
    const empty = linux.sigemptyset();
    checked(linux.sigprocmask(linux.SIG.SETMASK, &empty, null), status, .signals);
    var denied = false;
    for (candidates) |candidate| {
        const raw = linux.execve(candidate.ptr, args.ptr, env.ptr);
        if (!search) fail(status, .exec, linux.errno(raw));
        switch (linux.errno(raw)) {
            .NOENT, .NOTDIR => {},
            .ACCES => denied = true,
            else => fail(status, .exec, linux.errno(raw)),
        }
    }
    fail(status, .exec, if (denied) .ACCES else .NOENT);
}

fn expectPid(result: Result) !linux.pid_t {
    return switch (result) {
        .pid => |pid| pid,
        .refused => |failure| {
            std.debug.print("launch refused at {s}: {s}\n", .{ @tagName(failure.stage), @tagName(failure.errno) });
            return error.TestLaunchRefused;
        },
    };
}

fn expectRefused(result: Result, stage: Stage, errno: linux.E) !void {
    switch (result) {
        .pid => |pid| {
            killAndReap(pid);
            return error.TestUnexpectedLaunch;
        },
        .refused => |failure| {
            try std.testing.expectEqual(stage, failure.stage);
            try std.testing.expectEqual(errno, failure.errno);
        },
    }
}

fn procRead(pid: linux.pid_t, name: []const u8, buffer: []u8) ![]const u8 {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const path = try std.fmt.allocPrint(a, "/proc/{d}/{s}", .{ pid, name });
    defer a.free(path);
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var reader = file.readerStreaming(io, &.{});
    const count = try reader.interface.readSliceShort(buffer);
    if (count == buffer.len) return error.TestProcReadTooLarge;
    return buffer[0..count];
}

fn expectLink(pid: linux.pid_t, name: []const u8, expected: []const u8) !void {
    const a = std.testing.allocator;
    const path = try std.fmt.allocPrintSentinel(a, "/proc/{d}/{s}", .{ pid, name }, 0);
    defer a.free(path);
    var buffer: [4096]u8 = undefined;
    const count = linux.readlinkat(linux.AT.FDCWD, path.ptr, &buffer, buffer.len);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(count));
    try std.testing.expectEqualStrings(expected, buffer[0..count]);
}

test "local launch preserves child PATH cwd argv environment and direct process group" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const relative = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &temporary.sub_path });
    defer a.free(relative);
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, relative, a);
    defer a.free(cwd);
    try temporary.dir.symLink(io, "/usr/bin/sleep", "probe-sleep", .{});
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "not-the-selected-path");
    try env.put("PROBE", "literal value");
    const pid = try expectPid(try launch(a, .{
        .argv = &.{ "probe-sleep", "30" },
        .environment = &env,
        .cwd = cwd,
        .path = "nonexistent:",
    }));
    defer killAndReap(pid);
    try std.testing.expectEqual(@as(usize, @intCast(pid)), linux.getpgid(pid));
    try expectLink(pid, "cwd", cwd);
    try expectLink(pid, "fd/0", "/dev/null");
    try expectLink(pid, "fd/1", "/dev/null");

    var buf: [4096]u8 = undefined;
    const cmdline = for (0..100) |_| {
        const bytes = try procRead(pid, "cmdline", &buf);
        if (bytes.len != 0) break bytes;
        try io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TestLaunchObservationTimeout;
    try std.testing.expectEqualStrings("probe-sleep\x0030\x00", cmdline);
    const environ = try procRead(pid, "environ", &buf);
    try std.testing.expect(std.mem.indexOf(u8, environ, "PATH=not-the-selected-path\x00") != null);
    try std.testing.expect(std.mem.indexOf(u8, environ, "PROBE=literal value\x00") != null);
    const stdin_info = try procRead(pid, "fdinfo/0", &buf);
    try std.testing.expect(std.mem.indexOf(u8, stdin_info, "flags:\t0100000\n") != null);
    const stdout_info = try procRead(pid, "fdinfo/1", &buf);
    try std.testing.expect(std.mem.indexOf(u8, stdout_info, "flags:\t0100001\n") != null);
}

/// Count open descriptors for the package lifetime tests.
pub fn fdCount() !usize {
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(io)) |_| count += 1;
    return count;
}

test "local launch remembers PATH EACCES and preserves direct ENOTDIR" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const relative = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &temporary.sub_path });
    defer a.free(relative);
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, relative, a);
    defer a.free(cwd);
    const blocked = try temporary.dir.createFile(io, "denied", .{});
    blocked.close(io);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try expectRefused(try launch(a, .{
        .argv = &.{"denied"},
        .environment = &env,
        .cwd = cwd,
        .path = ".:missing",
    }), .exec, .ACCES);
    try expectRefused(try launch(a, .{
        .argv = &.{"./denied/file"},
        .environment = &env,
        .cwd = cwd,
        .path = "",
    }), .exec, .NOTDIR);
}

test "local launch reports pre-exec failures, reaps exactly and distinguishes exit 127" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const before = try fdCount();
    for (0..12) |_| {
        try expectRefused(try launch(a, .{
            .argv = &.{"/this-executable-does-not-exist"},
            .environment = &env,
            .path = "",
        }), .exec, .NOENT);
        try expectRefused(try launch(a, .{
            .argv = &.{"/usr/bin/true"},
            .environment = &env,
            .cwd = "/this-working-directory-does-not-exist",
            .path = "",
        }), .cwd, .NOENT);
    }
    try std.testing.expectEqual(before, try fdCount());
    var status: i32 = undefined;
    try std.testing.expectEqual(linux.E.CHILD, linux.errno(linux.wait4(-1, &status, linux.W.NOHANG, null)));
    const pid = try expectPid(try launch(a, .{
        .argv = &.{ "/bin/sh", "-c", "exit 127" },
        .environment = &env,
        .path = "",
    }));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.wait4(pid, &status, 0, null)));
    try std.testing.expectEqual(@as(u8, 127), linux.W.EXITSTATUS(@bitCast(status)));
}

test "local launch resets selected dispositions and caller signal mask is restored" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var previous_mask: linux.sigset_t = undefined;
    var marked = linux.sigemptyset();
    linux.sigaddset(&marked, .TERM);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigprocmask(linux.SIG.BLOCK, &marked, &previous_mask)));
    defer std.debug.assert(linux.errno(linux.sigprocmask(linux.SIG.SETMASK, &previous_mask, null)) == .SUCCESS);
    const ignore: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.IGN },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    var previous: linux.Sigaction = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.TERM, &ignore, &previous)));
    defer std.debug.assert(linux.errno(linux.sigaction(.TERM, &previous, null)) == .SUCCESS);
    const pid = try expectPid(try launch(a, .{
        .argv = &.{ "/usr/bin/sleep", "30" },
        .environment = &env,
        .path = "",
    }));
    errdefer killAndReap(pid);
    var observed: linux.sigset_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigprocmask(linux.SIG.SETMASK, null, &observed)));
    try std.testing.expect(linux.sigismember(&observed, .TERM));
    var disposition: linux.Sigaction = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.TERM, null, &disposition)));
    try std.testing.expectEqual(linux.SIG.IGN, disposition.handler.handler);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(pid, .TERM)));
    var status: i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.wait4(pid, &status, 0, null)));
    try std.testing.expect(linux.W.IFSIGNALED(@bitCast(status)));
    try std.testing.expectEqual(linux.SIG.TERM, linux.W.TERMSIG(@bitCast(status)));
}
