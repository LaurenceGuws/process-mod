//! Owns bounded local short-process execution and process-group cleanup.
//!
//! Commands borrow their invocation and return owned bounded streams.
//! No persistent workloads, transport, model or application policy lives here.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;

/// Exact direct-child identity and lifecycle.
pub const Child = @import("Child.zig");
/// Local exec launch with successful PID transferred to the caller.
pub const launch = @import("launch.zig").launch;
/// Options and typed failures for the local launch primitive.
pub const LaunchOptions = @import("launch.zig").Options;
/// Direct PID or reported launch refusal.
pub const LaunchResult = @import("launch.zig").Result;

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Maximum input bytes admitted to one child invocation.
pub const max_stdin_bytes: usize = 128 * 1024;
/// Maximum stdout or stderr bytes retained from one short child invocation.
pub const max_stream_bytes: usize = 256 * 1024;
/// Maximum retained bytes per stream for explicitly bounded application callers.
pub const max_application_stream_bytes: usize = 8 * 1024 * 1024 + 8 * 1024;
/// Maximum argv entries admitted to one exact short child invocation.
pub const max_arguments: usize = 256;
/// Maximum combined argv bytes admitted to one local child invocation.
pub const max_argv_bytes: usize = 32 * 1024;

/// Closed failures from bounded child execution and process-group cleanup.
pub const Error = error{
    OutOfMemory,
    UnsupportedPlatform,
    InvalidInvocation,
    SpawnFailed,
    StdinWriteFailed,
    StreamFailed,
    WaitFailed,
    SignalFailed,
};

/// One bounded completed short-process observation. The caller owns both streams.
pub const Result = struct {
    stdout: []u8,
    stderr: []u8,
    term: ?std.process.Child.Term,
    timed_out: bool,
    truncated: bool,

    /// Releases both retained streams and invalidates the result.
    pub fn deinit(self: *Result, allocator: Allocator) void {
        allocator.free(self.stderr);
        allocator.free(self.stdout);
        self.* = undefined;
    }
};

/// Independent finite retained-output bounds.
pub const OutputBudget = struct {
    stdout: usize = max_stream_bytes,
    stderr: usize = max_stream_bytes,
};

/// Runs an application-owned exact child with explicit, independently bounded retained streams.
/// The caller owns the returned output bytes.
pub fn runBounded(
    allocator: Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: []const u8,
    stdin: ?[]const u8,
    timeout: Io.Duration,
    environ_map: ?*const std.process.Environ.Map,
    output: OutputBudget,
) Error!Result {
    if (comptime builtin.os.tag != .linux) return error.UnsupportedPlatform;
    if (argv.len == 0 or argv.len > max_arguments or cwd.len == 0) return error.InvalidInvocation;
    if (output.stdout == 0 or output.stderr == 0 or output.stdout > max_application_stream_bytes or
        output.stderr > max_application_stream_bytes) return error.InvalidInvocation;
    var argv_bytes: usize = 0;
    for (argv) |argument| {
        if (argument.len == 0) return error.InvalidInvocation;
        argv_bytes = std.math.add(usize, argv_bytes, argument.len) catch return error.InvalidInvocation;
        if (argv_bytes > max_argv_bytes) return error.InvalidInvocation;
    }
    if (stdin) |bytes| if (bytes.len > max_stdin_bytes) return error.InvalidInvocation;

    var child = Child.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdin = if (stdin == null) .ignore else .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
        .environ_map = environ_map,
    }) catch return error.SpawnFailed;
    var input_done: Io.Event = .unset;
    var input_task: ?Io.Future(Io.File.Writer.Error!void) = null;
    defer {
        // Kill pipe readers before joining a possibly blocked writer on failure.
        terminateGroup(&child, io);
        // zig-audit: acknowledge empty_catch
        // reason: A canceled or broken pipe must not replace the primary failure or timeout.
        if (input_task) |*task| task.cancel(io) catch {};
    }
    const spawned = &child.process.?;
    std.debug.assert(spawned.stdout != null);
    std.debug.assert(spawned.stderr != null);

    // Write concurrently so a child can fill stdout before consuming stdin.
    const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = timeout, .clock = .awake });
    if (stdin) |bytes| {
        input_task = io.concurrent(writeInput, .{ io, spawned.stdin.?, bytes, &input_done }) catch
            return error.StdinWriteFailed;
        // Until admission succeeds, child.wait still owns this descriptor.
        spawned.stdin = null;
    }

    var storage: Io.File.MultiReader.Buffer(2) = undefined;
    var reader: Io.File.MultiReader = undefined;
    reader.init(allocator, io, storage.toStreams(), &.{ spawned.stdout.?, spawned.stderr.? });
    defer reader.deinit();
    const stdout = reader.reader(0);
    const stderr = reader.reader(1);
    var stdout_retained = Io.Writer.Allocating.initCapacity(
        allocator,
        @min(max_stream_bytes, output.stdout),
    ) catch return error.OutOfMemory;
    defer stdout_retained.deinit();
    var stderr_retained = Io.Writer.Allocating.initCapacity(
        allocator,
        @min(max_stream_bytes, output.stderr),
    ) catch return error.OutOfMemory;
    defer stderr_retained.deinit();
    var timed_out = false;
    var truncated = false;
    var drain_deadline: ?Io.Clock.Timestamp = null;

    while (true) {
        reader.fill(64, .{ .deadline = drain_deadline orelse deadline }) catch |failure| switch (failure) {
            error.EndOfStream => {
                try retainBounded(&stdout_retained, stdout, output.stdout, &truncated);
                try retainBounded(&stderr_retained, stderr, output.stderr, &truncated);
                break;
            },
            error.Timeout => {
                if (timed_out) break;
                timed_out = true;
                drain_deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(1), .clock = .awake });
                signalGroup(@intCast(child.pid), .KILL) catch |signal_failure| switch (signal_failure) {
                    error.ProcessNotFound => {},
                    else => return error.SignalFailed,
                };
                continue;
            },
            else => return error.StreamFailed,
        };
        try retainBounded(&stdout_retained, stdout, output.stdout, &truncated);
        try retainBounded(&stderr_retained, stderr, output.stderr, &truncated);
        if (!timed_out and deadline.untilNow(io).raw.nanoseconds >= 0) {
            timed_out = true;
            drain_deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(1), .clock = .awake });
            signalGroup(@intCast(child.pid), .KILL) catch |signal_failure| switch (signal_failure) {
                error.ProcessNotFound => {},
                else => return error.SignalFailed,
            };
        }
    }
    reader.checkAnyError() catch return error.StreamFailed;
    // Descendants can inherit stdin alone. Keep the leader unreaped so its
    // process group remains safe to signal until all three pipes finish.
    if (input_task != null and !timed_out) {
        while (deadline.untilNow(io).raw.nanoseconds < 0) {
            input_done.waitTimeout(io, .{ .deadline = deadline }) catch |failure| switch (failure) {
                error.Timeout => continue, // Includes spurious wakeups.
                error.Canceled => return error.StdinWriteFailed,
            };
            break;
        }
    }
    if (!timed_out) timed_out = !try exitedBy(&child, io, deadline);
    if (timed_out) {
        terminateGroup(&child, io);
    } else {
        if (input_task) |*task| task.await(io) catch return error.StdinWriteFailed;
    }
    const stdout_copy = stdout_retained.toOwnedSlice() catch return error.OutOfMemory;
    errdefer allocator.free(stdout_copy);
    const stderr_copy = stderr_retained.toOwnedSlice() catch return error.OutOfMemory;
    errdefer allocator.free(stderr_copy);
    return .{
        .stdout = stdout_copy,
        .stderr = stderr_copy,
        .term = if (timed_out) null else reap(&child, io) catch return error.WaitFailed,
        .timed_out = timed_out,
        .truncated = truncated,
    };
}

fn exitedBy(child: *const Child, io: Io, deadline: Io.Clock.Timestamp) Error!bool {
    // The pidfd becomes readable on exit without consuming the wait status.
    // One caller then reaps exactly once; no competing timeout waiter exists.
    while (true) {
        const elapsed = deadline.untilNow(io).raw.nanoseconds;
        if (elapsed >= 0) return false;
        const remaining_ms = @divTrunc(-elapsed + 999_999, 1_000_000);
        const step_ms: i32 = @intCast(@min(remaining_ms, 250));
        var fds = [_]std.os.linux.pollfd{.{
            .fd = child.handle orelse return error.WaitFailed,
            .events = std.os.linux.POLL.IN,
        }};
        switch (linux.errno(linux.poll(&fds, fds.len, step_ms))) {
            .SUCCESS, .INTR => {},
            else => return error.WaitFailed,
        }
        if ((fds[0].revents & std.os.linux.POLL.NVAL) != 0) return error.WaitFailed;
        if ((fds[0].revents & std.os.linux.POLL.IN) != 0) return true;
    }
}

fn reap(child: *Child, io: Io) !std.process.Child.Term {
    // std.process.Child.wait clears the child ID even on cancellation.
    const previous = io.swapCancelProtection(.blocked);
    // zig-audit: acknowledge discard
    // reason: Restore caller protection; the displaced value is our own temporary block.
    defer _ = io.swapCancelProtection(previous);
    return child.wait(io);
}

fn writeInput(io: Io, file: Io.File, bytes: []const u8, done: *Io.Event) Io.File.Writer.Error!void {
    defer done.set(io);
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

fn retainBounded(
    output: *Io.Writer.Allocating,
    input: *Io.Reader,
    limit: usize,
    truncated: *bool,
) Error!void {
    const bytes = input.buffered();
    const remaining = limit - output.writer.buffered().len;
    const retained = @min(bytes.len, remaining);
    output.writer.writeAll(bytes[0..retained]) catch return error.OutOfMemory;
    if (retained != bytes.len) truncated.* = true;
    input.tossBuffered();
}

fn signalGroup(pid: std.posix.pid_t, signal: std.posix.SIG) std.posix.KillError!void {
    if (comptime builtin.os.tag != .linux) return error.Unexpected;
    return std.posix.kill(-pid, signal);
}

fn terminateGroup(child: *Child, io: Io) void {
    if (child.handle == null) return;
    const pid: std.posix.pid_t = @intCast(child.pid);
    // An absent group has already exited. Other signal failures could leave descendants alive;
    // always reap the leader but expose failed group cleanup for operator intervention.
    signalGroup(pid, .KILL) catch |failure| switch (failure) {
        error.ProcessNotFound => {},
        else => std.log.err("process group {d} kill failed: {s}", .{ pid, @errorName(failure) }),
    };
    // zig-audit: acknowledge discard
    // reason: Timeout cleanup must reap the child, but its exit status cannot turn a timed-out command into success.
    _ = reap(child, io) catch |failure|
        std.log.err("process {d} reap failed: {s}", .{ pid, @errorName(failure) });
}

test "bounded process keeps stdout and stderr separate" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var result = try runBounded(
        std.testing.allocator,
        std.testing.io,
        &.{ "sh", "-c", "printf out; printf err >&2" },
        "/tmp",
        null,
        .fromSeconds(2),
        null,
        .{},
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("out", result.stdout);
    try std.testing.expectEqualStrings("err", result.stderr);
    try std.testing.expectEqual(@as(u8, 0), result.term.?.exited);
    try std.testing.expect(!result.timed_out);
    try std.testing.expect(!result.truncated);
}

test "full admitted stdin progresses while stdout drains" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    const input = try a.alloc(u8, max_stdin_bytes);
    defer a.free(input);
    @memset(input, 'x');
    var result = try runBounded(
        a,
        std.testing.io,
        &.{"/usr/bin/cat"},
        "/",
        input,
        .fromSeconds(3),
        null,
        .{},
    );
    defer result.deinit(a);
    try std.testing.expect(!result.timed_out and !result.truncated);
    try std.testing.expectEqualStrings(input, result.stdout);
    try std.testing.expectEqual(@as(usize, 0), result.stderr.len);
    try std.testing.expect(result.term != null and result.term.?.success());
}

test "excess process output is retained to the exact bound" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var result = try runBounded(
        std.testing.allocator,
        std.testing.io,
        &.{ "sh", "-c", "yes o | head -c 262145; yes e | head -c 262146 >&2" },
        "/tmp",
        null,
        .fromSeconds(2),
        null,
        .{},
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(max_stream_bytes, result.stdout.len);
    try std.testing.expectEqual(max_stream_bytes, result.stderr.len);
    try std.testing.expectEqualStrings("o\n", result.stdout[0..2]);
    try std.testing.expectEqualStrings("e\n", result.stderr[0..2]);
    try std.testing.expectEqual(@as(u8, 0), result.term.?.exited);
    try std.testing.expect(!result.timed_out);
    try std.testing.expect(result.truncated);
}

test "failed stdin writer admission closes its pipe and reaps the child" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const fdCount = @import("launch.zig").fdCount;
    var threaded = Io.Threaded.init(std.testing.allocator, .{ .concurrent_limit = .nothing });
    defer threaded.deinit();
    const before = try fdCount();
    for (0..4) |_| {
        try std.testing.expectError(error.StdinWriteFailed, runBounded(
            std.testing.allocator,
            threaded.io(),
            &.{"/usr/bin/true"},
            "/",
            "input",
            .fromSeconds(2),
            null,
            .{},
        ));
    }
    try std.testing.expectEqual(before, try fdCount());
    var status: i32 = undefined;
    try std.testing.expectEqual(linux.E.CHILD, linux.errno(linux.wait4(-1, &status, linux.W.NOHANG, null)));
}

test "timeout terminates descendants in the child process group" {
    try expectGroupTimeout("sleep 3 & echo $! > child.pid; wait", null);
}

test "deadline includes inherited stdin after leader exit and output EOF" {
    const input = try std.testing.allocator.alloc(u8, max_stdin_bytes);
    defer std.testing.allocator.free(input);
    @memset(input, 'x');
    // The shell exits, leaving only a bounded sleeper holding the read end.
    try expectGroupTimeout("exec 3<&0; sleep 3 <&3 3<&- >/dev/null 2>&1 & echo $! > child.pid", input);
}

fn expectGroupTimeout(script: []const u8, input: ?[]const u8) !void {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const start = Io.Clock.awake.now(std.testing.io);
    var result = try runBounded(
        std.testing.allocator,
        std.testing.io,
        &.{ "sh", "-c", script },
        root,
        input,
        .fromMilliseconds(300),
        null,
        .{},
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.timed_out and result.term == null);
    try std.testing.expect(start.durationTo(Io.Clock.awake.now(std.testing.io)).toMilliseconds() < 2500);

    const pid_bytes = try temporary.dir.readFileAlloc(
        std.testing.io,
        "child.pid",
        std.testing.allocator,
        .limited(32),
    );
    defer std.testing.allocator.free(pid_bytes);
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, pid_bytes, "\r\n "), 10);
    var path_buffer: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "/proc/{d}", .{pid});
    for (0..200) |_| {
        var directory = Io.Dir.openDirAbsolute(std.testing.io, path, .{}) catch |failure| switch (failure) {
            error.FileNotFound => return,
            else => return failure,
        };
        directory.close(std.testing.io);
        try Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    return error.TestUnexpectedResult;
}

test "timeout includes stdin rejected before the child exits" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var input: [max_stdin_bytes]u8 = @splat('x');
    var result = try runBounded(
        std.testing.allocator,
        std.testing.io,
        &.{ "sh", "-c", "exec 0<&-; sleep 2" },
        "/tmp",
        &input,
        .fromMilliseconds(100),
        null,
        .{},
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.timed_out);
    try std.testing.expect(result.term == null);
}

test "stdin above the admitted bound is rejected before spawn" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var input: [max_stdin_bytes + 1]u8 = @splat('x');
    try std.testing.expectError(
        error.InvalidInvocation,
        runBounded(
            std.testing.allocator,
            std.testing.io,
            &.{"true"},
            "/tmp",
            &input,
            .fromSeconds(1),
            null,
            .{},
        ),
    );
}

test "deadline survives a child closing both output streams" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var result = try runBounded(
        std.testing.allocator,
        std.testing.io,
        &.{ "/bin/sh", "-c", "exec 1>&- 2>&-; sleep 20" },
        "/",
        null,
        .fromMilliseconds(100),
        null,
        .{},
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.timed_out);
}

test "unsupported platforms reject process execution explicitly" {
    if (builtin.os.tag == .linux) return error.SkipZigTest;
    try std.testing.expectError(
        error.UnsupportedPlatform,
        runBounded(std.testing.allocator, std.testing.io, &.{"not-launched"}, ".", null, .fromSeconds(1), null, .{}),
    );
}

test "application output budget retains an entire large frame and bounds stderr independently" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var result = try runBounded(
        a,
        std.testing.io,
        &.{ "/bin/sh", "-c", "head -c 1048576 /dev/zero; printf warning >&2" },
        "/",
        null,
        .fromSeconds(3),
        null,
        .{ .stdout = 1024 * 1024, .stderr = 4 },
    );
    defer result.deinit(a);
    try std.testing.expectEqual(@as(usize, 1024 * 1024), result.stdout.len);
    try std.testing.expectEqualStrings("warn", result.stderr);
    try std.testing.expectEqual(@as(u8, 0), result.term.?.exited);
    try std.testing.expect(result.truncated);
    try std.testing.expect(!result.timed_out);
}

test "application frame at the exact bound is not truncated" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var result = try runBounded(
        a,
        std.testing.io,
        &.{ "/bin/sh", "-c", "head -c 8396800 /dev/zero" },
        "/",
        null,
        .fromSeconds(5),
        null,
        .{ .stdout = max_application_stream_bytes, .stderr = 1024 },
    );
    defer result.deinit(a);
    try std.testing.expectEqual(max_application_stream_bytes, result.stdout.len);
    try std.testing.expectEqual(@as(u8, 0), result.term.?.exited);
    try std.testing.expect(!result.truncated);
    try std.testing.expect(!result.timed_out);
}

test "invalid application output budgets fail before launching a child" {
    const a = std.testing.allocator;
    for ([_]OutputBudget{
        .{ .stdout = 0 },
        .{ .stderr = 0 },
        .{ .stdout = max_application_stream_bytes + 1 },
        .{ .stderr = max_application_stream_bytes + 1 },
    }) |budget| {
        if (builtin.os.tag != .linux) return error.SkipZigTest;
        try std.testing.expectError(
            error.InvalidInvocation,
            runBounded(a, std.testing.io, &.{"not-launched"}, "/", null, .fromSeconds(1), null, budget),
        );
    }
}

test {
    std.testing.refAllDecls(Child);
}

test {
    std.testing.refAllDecls(@import("launch.zig"));
}
