//! Prepares one workstation job for Fleet's common Resident authority.
//! Fleet owns identity, admission, containment, output, cancellation and retention.
const std = @import("std");
const fleet = @import("fleet_client");
const environment = @import("environment.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Common Fleet Job argument-count bound; short workstation commands retain their own bounds.
pub const max_arguments = 64;
/// Common Fleet explicit-environment bound, applied to the complete normalized environment.
pub const max_environment_entries = 64;
/// Common Fleet environment key byte bound, also restricted to ASCII identifiers.
pub const max_environment_key_bytes = 128;
/// Common Fleet environment value byte bound; NUL is forbidden, multiline/empty are preserved.
pub const max_environment_value_bytes = 4096;

/// Fleet-issued common Job identity; never allocated by this caller.
pub const JobId = fleet.JobId;
/// Whole-Job resource controls admitted by Fleet.
pub const Resources = fleet.Resources;
/// Recorded common Job evidence, not a kernel-health assertion.
pub const View = fleet.View;
/// Exact-ID single-stream original-byte request.
pub const ReadRequest = fleet.protocol.ReadRequest;
/// Rolling bytes and explicit overwritten-byte gap, allocated in request memory.
pub const Window = fleet.Window;
/// Previously observed intent revision, not a newly borrowed request.
pub const StopRequest = fleet.protocol.StopRequest;
/// Launch confirmation retains known acceptance; lost creation reply has no invented ID.
pub const Started = fleet.Started;
/// Stop completion, pending exact accepted authority, changed, gone or uncertain.
pub const Cancel = fleet.StopResult;
/// Independent current whole-tree stop observation.
pub const StopObservation = fleet.protocol.StopObservation;

/// Caller-selected Job authority and child-environment recipe.
pub const Context = struct {
    init: std.process.Init,
    allocator: Allocator,
    endpoint: []const u8,
    root: []const u8,
    operator_marker: ?environment.Marker = null,
    agent_marker: ?environment.Marker = null,
};

/// Workstation invocation, never a saved process receipt or backend selector.
pub const Request = struct {
    argv: []const []const u8,
    cwd: []const u8,
    stdin: ?[]const u8 = null,
    timeout_seconds: u32 = 6 * 60 * 60,
    resources: Resources = .{},
};

/// Closed preparation and transport failures; mutation uncertainty stays in Started/Cancel.
pub const Error = environment.Error || error{
    OutOfMemory,
    InvalidRequest,
    InvalidProgram,
    FleetUnavailable,
    FleetIncompatible,
    FleetFailure,
    FleetNotFound,
    FleetHold,
};

/// Create once with complete initialization, then confirm only the Fleet-issued ID.
/// A pending/uncertain outcome must never trigger blind resubmission.
pub fn start(context: Context, request: Request) Error!Started {
    var env = try environment.current(context.init, context.allocator, context.operator_marker);
    defer env.deinit();
    if (context.agent_marker) |marker| env.put(marker.name, marker.value) catch return error.OutOfMemory;
    const spec = try prepare(context.allocator, context.init.io, context.root, &env, request);
    const client: fleet.Client = .{ .endpoint = context.endpoint };
    return client.start(context.allocator, context.init.io, spec, 15000) catch |failure| return clientFailure(failure);
}

/// Read evidence for exactly the accepted Job, without name/store fallback.
pub fn observe(context: Context, id: JobId) Error!View {
    const client: fleet.Client = .{ .endpoint = context.endpoint };
    return client.observe(context.allocator, id) catch |failure| return clientFailure(failure);
}

/// Return one original-byte rolling window with no retained consumer log.
pub fn read(context: Context, request: ReadRequest) Error!Window {
    const client: fleet.Client = .{ .endpoint = context.endpoint };
    return client.read(context.allocator, request) catch |failure| return clientFailure(failure);
}

/// Send one stop and wait up to 15 seconds for exact whole-tree confirmation.
pub fn cancel(context: Context, request: StopRequest) Error!Cancel {
    const client: fleet.Client = .{ .endpoint = context.endpoint };
    return client.stop(context.allocator, context.init.io, request, 15000) catch |failure| return clientFailure(failure);
}

/// Observe a previously accepted stop revision without issuing another stop.
pub fn observeStop(context: Context, request: StopRequest) Error!StopObservation {
    const client: fleet.Client = .{ .endpoint = context.endpoint };
    return client.stopped(context.allocator, request) catch |failure| return clientFailure(failure);
}

/// Immutable Fleet input is assembled without changing argv[0] or inheriting hidden resident state.
fn prepare(
    a: Allocator,
    io: Io,
    root: []const u8,
    env: *const std.process.Environ.Map,
    request: Request,
) Error!fleet.Spec {
    if (!std.fs.path.isAbsolute(root) or request.argv.len == 0 or request.cwd.len == 0)
        return error.InvalidRequest;
    const cwd = std.fs.path.resolve(a, &.{ root, request.cwd }) catch return error.OutOfMemory;
    if (cwd.len > 4096) return error.InvalidRequest;
    var dir = Io.Dir.cwd().openDir(io, cwd, .{}) catch return error.InvalidRequest;
    dir.close(io);
    const program = try resolveProgram(a, io, env, cwd, request.argv[0]);
    const spec: fleet.Spec = .{
        .program = program,
        .argv = request.argv,
        .cwd = cwd,
        .env = try encodeEnvironment(a, env),
        .stdin = request.stdin orelse "",
        .timeout_seconds = request.timeout_seconds,
        .resources = request.resources,
    };
    if (request.timeout_seconds == 0 or request.timeout_seconds > 86400 or
        spec.stdin.len > 128 * 1024 or spec.argv.len > max_arguments) return error.InvalidRequest;
    var argv_bytes: usize = 0;
    for (spec.argv) |arg| {
        if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidRequest;
        argv_bytes = std.math.add(usize, argv_bytes, arg.len) catch return error.InvalidRequest;
        if (argv_bytes > 32768) return error.InvalidRequest;
    }
    const r = spec.resources;
    if (r.memory_max_bytes) |v| if (v > 1 << 60) return error.InvalidRequest;
    if (r.memory_pressure_bytes) |v| {
        if (v > 1 << 60) return error.InvalidRequest;
        if (r.memory_max_bytes) |max| if (v > max) return error.InvalidRequest;
    }
    if (r.swap_max_bytes) |v| if (v > 1 << 60) return error.InvalidRequest;
    if (r.tasks_max) |v| if (v == 0) return error.InvalidRequest;
    if (r.cpu_max_us_per_second) |v| if (v < 10000) return error.InvalidRequest;
    if (r.cpu_weight) |v| if (v == 0 or v > 10000) return error.InvalidRequest;
    if (r.io_weight) |v| if (v == 0 or v > 10000) return error.InvalidRequest;
    var encoded: fleet.protocol.Encoder = .{ .a = a };
    defer encoded.deinit();
    encoded.json(spec) catch |failure| return if (failure == error.OutOfMemory) error.OutOfMemory else error.InvalidRequest;
    return spec;
}

fn resolveProgram(
    a: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    argv0: []const u8,
) Error![]const u8 {
    if (argv0.len == 0 or std.mem.indexOfScalar(u8, argv0, 0) != null) return error.InvalidProgram;
    if (std.mem.indexOfScalar(u8, argv0, '/') == null)
        return environment.resolveExecutable(io, a, env, cwd, argv0) catch |failure| switch (failure) {
            error.CommandNotFound => error.InvalidProgram,
            else => failure,
        };
    const path = std.fs.path.resolve(a, &.{ cwd, argv0 }) catch return error.OutOfMemory;
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return error.InvalidProgram;
    if (stat.kind != .file) return error.InvalidProgram;
    Io.Dir.accessAbsolute(io, path, .{ .execute = true }) catch return error.InvalidProgram;
    return path;
}

/// Fleet receives a sorted, unique complete environment, including multiline values.
/// It is private execution input, not job metadata or a readable receipt.
fn encodeEnvironment(a: Allocator, env: *const std.process.Environ.Map) Error![]const fleet.protocol.Env {
    if (env.count() > max_environment_entries) return error.InvalidRequest;
    var keys: std.ArrayList([]const u8) = .empty;
    defer keys.deinit(a);
    var it = env.iterator();
    while (it.next()) |entry| {
        keys.append(a, entry.key_ptr.*) catch return error.OutOfMemory;
    }
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);
    const encoded = a.alloc(fleet.protocol.Env, keys.items.len) catch return error.OutOfMemory;
    errdefer a.free(encoded);
    var total: usize = 0;
    for (keys.items, encoded) |key, *entry| {
        const value = env.get(key) orelse return error.InvalidRequest;
        if (key.len == 0 or key.len > max_environment_key_bytes or value.len > max_environment_value_bytes or
            std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidRequest;
        for (key, 0..) |byte, index| {
            if (!std.ascii.isAlphabetic(byte) and byte != '_' and
                (index == 0 or !std.ascii.isDigit(byte))) return error.InvalidRequest;
        }
        total = std.math.add(usize, total, key.len + value.len) catch return error.InvalidRequest;
        if (total > 128 * 1024) return error.InvalidRequest;
        entry.* = .{ .key = key, .value = value };
    }
    return encoded;
}

// zig-audit: acknowledge anyerror
// reason: Fleet's public client exposes inferred transport errors; this seam reduces them to a closed workstation set.
fn clientFailure(failure: anyerror) Error {
    return switch (failure) {
        error.OutOfMemory => error.OutOfMemory,
        error.Incompatible => error.FleetIncompatible,
        error.Unavailable, error.CallTimeout => error.FleetUnavailable,
        error.NotFound => error.FleetNotFound,
        error.Hold => error.FleetHold,
        else => error.FleetFailure,
    };
}

test "environment serialization is canonical and preserves multiline values" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("ZED", "line 1\nline 2");
    try env.put("ABC", "first");
    const encoded = try encodeEnvironment(a, &env);
    defer a.free(encoded);
    try std.testing.expectEqualStrings("ABC", encoded[0].key);
    try std.testing.expectEqualStrings("first", encoded[0].value);
    try std.testing.expectEqualStrings("ZED", encoded[1].key);
    try std.testing.expectEqualStrings("line 1\nline 2", encoded[1].value);
}

test "Fleet request keeps original argv and resolves only the program" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("MESSAGE", "first\nsecond");
    const spec = try prepare(a, std.testing.io, "/tmp", &env, .{
        .argv = &.{ "sh", "-c", "printf '%s' \"$MESSAGE\"" },
        .cwd = ".",
        .stdin = "in\x00put",
    });
    try std.testing.expect(std.fs.path.isAbsolute(spec.program));
    try std.testing.expect(std.mem.endsWith(u8, spec.program, "/sh"));
    try std.testing.expectEqualStrings("sh", spec.argv[0]);
    try std.testing.expectEqualStrings("/tmp", spec.cwd);
    try std.testing.expectEqualStrings("in\x00put", spec.stdin);
    try std.testing.expectEqualStrings("MESSAGE", spec.env[0].key);
    try std.testing.expectEqualStrings("first\nsecond", spec.env[0].value);
    try std.testing.expectEqualStrings("PATH", spec.env[1].key);
}

test "invalid durable requests fail before any Fleet socket contact" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try std.testing.expectError(error.InvalidRequest, prepare(a, std.testing.io, "/tmp", &env, .{
        .argv = &.{"sh"},
        .cwd = ".",
        .timeout_seconds = 86401,
    }));
    try std.testing.expectError(error.InvalidProgram, prepare(a, std.testing.io, "/tmp", &env, .{
        .argv = &.{"nonexistent-workstation-command"},
        .cwd = ".",
    }));
}

test "typed Fleet preparation preserves empty arguments after nonempty argv0" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    const arguments: []const []const u8 = &.{ "printf", "<%s>", "", "middle", "" };
    const spec = try prepare(a, std.testing.io, "/tmp", &env, .{ .argv = arguments, .cwd = "." });
    try std.testing.expectEqual(@as(usize, 5), spec.argv.len);
    for (arguments, spec.argv) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    try std.testing.expect(std.mem.endsWith(u8, spec.program, "/printf"));
    try std.testing.expectError(error.InvalidProgram, prepare(a, std.testing.io, "/tmp", &env, .{
        .argv = &.{ "", "argument" },
        .cwd = ".",
    }));
    try std.testing.expectError(error.InvalidRequest, prepare(a, std.testing.io, "/tmp", &env, .{
        .argv = &.{ "printf", "before\x00after" },
        .cwd = ".",
    }));
}

test "typed Job count and environment boundaries match common Fleet without filtering" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var arguments: [65][]const u8 = @splat("");
    arguments[0] = "/usr/bin/printf";
    const spec = try prepare(a, std.testing.io, "/tmp", &env, .{ .argv = arguments[0..64], .cwd = "." });
    try std.testing.expectEqual(@as(usize, 64), spec.argv.len);
    try std.testing.expectError(error.InvalidRequest, prepare(a, std.testing.io, "/tmp", &env, .{
        .argv = &arguments,
        .cwd = ".",
    }));
    for (0..64) |i| try env.put(try std.fmt.allocPrint(a, "KEY{d}", .{i}), "");
    try std.testing.expectEqual(@as(usize, 64), (try encodeEnvironment(a, &env)).len);
    try env.put("EXCESS", "preserve me");
    try std.testing.expectError(error.InvalidRequest, encodeEnvironment(a, &env));
    try std.testing.expectEqual(@as(usize, 65), env.count());
    try std.testing.expectEqualStrings("preserve me", env.get("EXCESS").?);
    env.clearRetainingCapacity();
    const key: [129]u8 = @splat('K');
    const value: [4097]u8 = @splat('v');
    try env.put(key[0..128], value[0..4096]);
    const exact = try encodeEnvironment(a, &env);
    try std.testing.expectEqualStrings(key[0..128], exact[0].key);
    try std.testing.expectEqualStrings(value[0..4096], exact[0].value);
    env.clearRetainingCapacity();
    try env.put(&key, "value");
    try std.testing.expectError(error.InvalidRequest, encodeEnvironment(a, &env));
    env.clearRetainingCapacity();
    try env.put("KEY", &value);
    try std.testing.expectError(error.InvalidRequest, encodeEnvironment(a, &env));
    for ([_][]const u8{ "1KEY", "KEY-DASH", "KEY.DOT", "KEY SPACE", "\xc3\xa9" }) |invalid| {
        env.clearRetainingCapacity();
        try env.put(invalid, "untouched");
        try std.testing.expectError(error.InvalidRequest, encodeEnvironment(a, &env));
        try std.testing.expectEqualStrings("untouched", env.get(invalid).?);
    }
    env.clearRetainingCapacity();
    try env.put("KEY", "before\x00after");
    try std.testing.expectError(error.InvalidRequest, encodeEnvironment(a, &env));
}
