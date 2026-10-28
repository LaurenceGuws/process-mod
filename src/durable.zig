//! Prepares one workstation job for Fleet's native durable authority.
//! Fleet owns identity, admission, containment, output, cancellation and retention.
const std = @import("std");
const fleet = @import("fleet_client");
const environment = @import("environment.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Store-fenced identity; consumers must retain both components unchanged.
pub const Ref = fleet.Ref;
/// Exact optional cgroup controls accepted by the native Fleet contract.
pub const Resources = fleet.Resources;
/// Fleet-owned lifecycle evidence, never a guessed workstation terminal state.
pub const Observation = fleet.Observation;
/// Original-byte output cursor request owned by the reader.
pub const ReadRequest = fleet.ReadRequest;
/// Borrowed bounded stdout/stderr windows returned by Fleet.
pub const Streams = fleet.Streams;
/// Exact identity, input digest and revision required for safe retirement.
pub const RetireToken = fleet.RetireToken;
/// Typed stop acknowledgement, including uncertainty after a lost response.
pub const Cancel = fleet.Cancel;
/// Typed retirement acknowledgement, never permission to replay a submission.
pub const Retire = fleet.Retire;

/// Caller-selected native authority and child-environment recipe.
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
    output_limit_bytes: u64 = 1024 * 1024,
    resources: Resources = .{},
};

/// Retain the selected identity even if Fleet reports an uncertain effect.
pub const Started = struct { ref: Ref, submission: fleet.Submit };

/// Closed preparation and transport failures; mutation uncertainty stays in Submit.
pub const Error = environment.Error || error{
    OutOfMemory,
    InvalidRequest,
    InvalidProgram,
    FleetUnavailable,
    FleetIncompatible,
    FleetFailure,
    FleetExpired,
    FleetNotFound,
    FleetRetired,
    FleetHold,
    CursorOutOfRange,
};

/// Submit once with an original argv[0], a complete environment and a preselected Ref.
/// No unknown effect is retried or translated into a new identity.
pub fn start(context: Context, request: Request) Error!Started {
    var env = try environment.current(context.init, context.allocator, context.operator_marker);
    defer env.deinit();
    if (context.agent_marker) |marker| env.put(marker.name, marker.value) catch return error.OutOfMemory;
    const spec = try prepare(context.allocator, context.init.io, context.root, &env, request);
    const client: fleet.Client = .{ .endpoint = context.endpoint };
    const hello = client.hello(context.allocator) catch |failure| return clientFailure(failure);
    const ref: Ref = .{
        .store = hello.store,
        .id = fleet.protocol.id(hello.window) catch return error.FleetFailure,
    };
    return .{
        .ref = ref,
        .submission = client.submit(context.allocator, ref, spec) catch |failure| return clientFailure(failure),
    };
}

/// Query current evidence for precisely the supplied store and job identity.
pub fn observe(context: Context, ref: Ref) Error!Observation {
    const client: fleet.Client = .{ .endpoint = context.endpoint };
    return client.observe(context.allocator, ref) catch |failure| return clientFailure(failure);
}

/// Return original-byte windows; offsets belong to each caller, not Fleet observation registration.
pub fn read(context: Context, request: ReadRequest, buffer: []u8) Error!Streams {
    const client: fleet.Client = .{ .endpoint = context.endpoint };
    return client.read(context.allocator, request, buffer) catch |failure| return clientFailure(failure);
}

/// Request an exact stop without equating acknowledgement to completed termination.
pub fn cancel(context: Context, ref: Ref) Error!Cancel {
    const client: fleet.Client = .{ .endpoint = context.endpoint };
    return client.cancel(context.allocator, ref) catch |failure| return clientFailure(failure);
}

/// Retire only an exact recorded identity, definition digest and revision.
pub fn retire(context: Context, token: RetireToken) Error!Retire {
    const client: fleet.Client = .{ .endpoint = context.endpoint };
    return client.retire(context.allocator, token) catch |failure| return clientFailure(failure);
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
        .output_limit_bytes = request.output_limit_bytes,
        .resources = request.resources,
    };
    fleet.protocol.validateSpec(spec) catch return error.InvalidRequest;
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

/// Fleet's environment is a sorted, unique, NUL-delimited complete map.
/// It is private execution input, not job metadata or a readable receipt.
fn encodeEnvironment(a: Allocator, env: *const std.process.Environ.Map) Error![]const u8 {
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
    var encoded: std.ArrayList(u8) = .empty;
    errdefer encoded.deinit(a);
    for (keys.items) |key| {
        const value = env.get(key) orelse return error.InvalidRequest;
        const next = std.math.add(usize, encoded.items.len, key.len + value.len + 2) catch
            return error.InvalidRequest;
        if (next > 320 * 1024) return error.InvalidRequest;
        encoded.appendSlice(a, key) catch return error.OutOfMemory;
        encoded.append(a, '=') catch return error.OutOfMemory;
        encoded.appendSlice(a, value) catch return error.OutOfMemory;
        encoded.append(a, 0) catch return error.OutOfMemory;
    }
    return encoded.toOwnedSlice(a) catch return error.OutOfMemory;
}

// zig-audit: acknowledge anyerror
// reason: Fleet's public client exposes inferred transport errors; this seam reduces them to a closed workstation set.
fn clientFailure(failure: anyerror) Error {
    return switch (failure) {
        error.OutOfMemory => error.OutOfMemory,
        error.Incompatible => error.FleetIncompatible,
        error.Unavailable, error.CallTimeout => error.FleetUnavailable,
        error.Expired => error.FleetExpired,
        error.NotFound => error.FleetNotFound,
        error.Retired => error.FleetRetired,
        error.Hold => error.FleetHold,
        error.CursorOutOfRange => error.CursorOutOfRange,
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
    try std.testing.expectEqualStrings("ABC=first\x00ZED=line 1\nline 2\x00", encoded);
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
    try std.testing.expectEqualStrings("MESSAGE=first\nsecond\x00PATH=/usr/bin:/bin\x00", spec.env);
    try fleet.protocol.validateSpec(spec);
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
