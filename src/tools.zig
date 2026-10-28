//! Transport-neutral workstation operations. Short work is local; durable work is Fleet-owned.
const std = @import("std");
const process = @import("process.zig");
const environment = @import("environment.zig");
const image = @import("image.zig");
const durable = @import("durable.zig");

const Allocator = std.mem.Allocator;

/// Six concrete operations without transport or Session identity.
pub const Tool = enum { command, shell, image_read, job_start, job_read, job_cancel };

/// Explicit host choices. Fleet absence affects only durable operations.
pub const Context = struct {
    init: std.process.Init,
    allocator: Allocator,
    root: []const u8,
    fleet_endpoint: ?[]const u8 = null,
    operator_marker: ?environment.Marker = null,
    agent_marker: ?environment.Marker = null,
    shell_prelude: []const u8 = "declare -xr HISTFILE=/dev/null;set +o history;",
};

/// Borrowed exact command request. Output and runtime bounds are independent of Fleet.
pub const Command = struct {
    argv: []const []const u8,
    cwd: []const u8,
    stdin: ?[]const u8 = null,
    timeout_seconds: u32 = 20,
};

/// Explicit Bash text invocation with history isolation.
pub const Shell = struct {
    text: []const u8,
    cwd: []const u8,
    stdin: ?[]const u8 = null,
    timeout_seconds: u32 = 20,
};

/// Closed local admission and child-operation failures.
pub const Error = process.Error || environment.Error || image.Error || durable.Error || error{
    InvalidRequest,
    FleetNotConfigured,
};

/// Execute an exact argv with finite stdin, two bounded outputs and one absolute deadline.
pub fn command(context: Context, request: Command) Error!process.Result {
    try validateCommand(request);
    const cwd = try resolvePath(context.allocator, context.root, request.cwd);
    defer context.allocator.free(cwd);
    var env = try childEnvironment(context, false);
    defer env.deinit();
    const argv = try resolvedArgv(context.allocator, context.init.io, &env, cwd, request.argv);
    defer {
        if (argv[0].ptr != request.argv[0].ptr) context.allocator.free(argv[0]);
        context.allocator.free(argv);
    }
    return process.run(
        context.allocator,
        context.init.io,
        argv,
        cwd,
        request.stdin,
        .fromSeconds(request.timeout_seconds),
        &env,
    );
}

/// Execute one bounded Bash command without preserving interactive history.
pub fn shell(context: Context, request: Shell) Error!process.Result {
    if (request.text.len == 0 or request.text.len > 30 * 1024 or
        std.mem.indexOfScalar(u8, request.text, 0) != null or
        context.shell_prelude.len > 128) return error.InvalidRequest;
    try validateProcess(request.cwd, request.stdin, request.timeout_seconds);
    const cwd = try resolvePath(context.allocator, context.root, request.cwd);
    defer context.allocator.free(cwd);
    var env = try childEnvironment(context, true);
    defer env.deinit();
    const guarded = std.mem.concat(context.allocator, u8, &.{ context.shell_prelude, request.text }) catch
        return error.OutOfMemory;
    defer context.allocator.free(guarded);
    return process.run(
        context.allocator,
        context.init.io,
        &.{ "/bin/bash", "-lc", guarded },
        cwd,
        request.stdin,
        .fromSeconds(request.timeout_seconds),
        &env,
    );
}

/// Read bounded image bytes and metadata without requiring Fleet or Walker residency.
pub fn imageRead(context: Context, path: []const u8) Error!image.Image {
    const resolved = try resolvePath(context.allocator, context.root, path);
    defer context.allocator.free(resolved);
    return image.read(context.allocator, context.init.io, resolved);
}

/// Start one durable Fleet job; return the complete identity even on uncertain submission.
pub fn jobStart(context: Context, request: durable.Request) Error!durable.Started {
    return durable.start(try durableContext(context), request);
}

/// Observe Fleet's original lifecycle evidence without inferring a terminal state.
pub fn jobObserve(context: Context, ref: durable.Ref) Error!durable.Observation {
    return durable.observe(try durableContext(context), ref);
}

/// Read independently cursor-addressed raw stdout and stderr windows.
pub fn jobRead(context: Context, request: durable.ReadRequest, buffer: []u8) Error!durable.Streams {
    return durable.read(try durableContext(context), request, buffer);
}

/// Request cancellation without treating an accepted stop as a completed exit.
pub fn jobCancel(context: Context, ref: durable.Ref) Error!durable.Cancel {
    return durable.cancel(try durableContext(context), ref);
}

/// Retire an exact completed record, subject to Fleet's revision and HOLD fencing.
pub fn jobRetire(context: Context, token: durable.RetireToken) Error!durable.Retire {
    return durable.retire(try durableContext(context), token);
}

fn durableContext(context: Context) Error!durable.Context {
    const endpoint = context.fleet_endpoint orelse return error.FleetNotConfigured;
    return .{
        .init = context.init,
        .allocator = context.allocator,
        .root = context.root,
        .endpoint = endpoint,
        .operator_marker = context.operator_marker,
        .agent_marker = context.agent_marker,
    };
}

fn childEnvironment(context: Context, operator_login: bool) Error!std.process.Environ.Map {
    var env = try environment.current(context.init, context.allocator, context.operator_marker);
    errdefer env.deinit();
    if (context.agent_marker) |marker| try env.put(marker.name, marker.value);
    if (operator_login) if (context.operator_marker) |marker| try env.put(marker.name, marker.value);
    return env;
}

fn resolvePath(a: Allocator, root: []const u8, path: []const u8) Error![]const u8 {
    if (!std.fs.path.isAbsolute(root) or path.len == 0 or path.len > 4096 or
        std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidRequest;
    const resolved = std.fs.path.resolve(a, &.{ root, path }) catch return error.OutOfMemory;
    if (resolved.len > 4096) return error.InvalidRequest;
    return resolved;
}

fn resolvedArgv(
    a: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    argv: []const []const u8,
) Error![][]const u8 {
    const result = a.alloc([]const u8, argv.len) catch return error.OutOfMemory;
    errdefer a.free(result);
    @memcpy(result, argv);
    if (std.mem.indexOfScalar(u8, argv[0], '/') == null)
        result[0] = try environment.resolveExecutable(io, a, env, cwd, argv[0]);
    return result;
}

fn validateCommand(request: Command) Error!void {
    if (request.argv.len == 0 or request.argv.len > process.max_arguments) return error.InvalidRequest;
    var bytes: usize = 0;
    for (request.argv) |arg| {
        if (arg.len == 0 or std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidRequest;
        bytes = std.math.add(usize, bytes, arg.len) catch return error.InvalidRequest;
        if (bytes > process.max_argv_bytes) return error.InvalidRequest;
    }
    try validateProcess(request.cwd, request.stdin, request.timeout_seconds);
}

fn validateProcess(cwd: []const u8, stdin: ?[]const u8, timeout_seconds: u32) Error!void {
    if (cwd.len == 0 or cwd.len > 4096 or timeout_seconds == 0 or timeout_seconds > 300)
        return error.InvalidRequest;
    if (stdin) |bytes| if (bytes.len > process.max_stdin_bytes) return error.InvalidRequest;
}

test "short commands preserve finite admission independent of Fleet" {
    try validateCommand(.{ .argv = &.{"true"}, .cwd = "/" });
    try std.testing.expectError(error.InvalidRequest, validateCommand(.{ .argv = &.{}, .cwd = "/" }));
    try std.testing.expectError(error.InvalidRequest, validateCommand(.{
        .argv = &.{"true"},
        .cwd = "/",
        .timeout_seconds = 301,
    }));
}

test "short command and Bash shell use Walker without a Fleet endpoint" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/tmp");
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("WORKSTATION_CANARY", "direct-value");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const init: std.process.Init = .{
        .minimal = undefined,
        .arena = &arena,
        .gpa = std.testing.allocator,
        .io = std.testing.io,
        .environ_map = &env,
        .preopens = undefined,
    };
    const context: Context = .{ .init = init, .allocator = std.testing.allocator, .root = "/tmp" };
    var direct = try command(context, .{
        .argv = &.{ "sh", "-c", "read line; printf '%s:%s' \"$WORKSTATION_CANARY\" \"$line\"; printf err >&2" },
        .cwd = ".",
        .stdin = "payload\n",
    });
    defer direct.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("direct-value:payload", direct.stdout);
    try std.testing.expectEqualStrings("err", direct.stderr);
    try std.testing.expectEqual(@as(u8, 0), direct.term.?.exited);

    var login = try shell(context, .{ .text = "printf %s \"$WORKSTATION_CANARY\"", .cwd = "." });
    defer login.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("direct-value", login.stdout);
    try std.testing.expectEqual(@as(u8, 0), login.term.?.exited);
    try std.testing.expectError(error.FleetNotConfigured, jobObserve(context, .{
        .store = @splat(1),
        .id = @splat(2),
    }));
}
