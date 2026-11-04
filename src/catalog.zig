//! JSON workstation-tool admission and results independent of MCP or application identity.
//! The typed owners in tools.zig retain execution; transports add their own session fields.
const std = @import("std");
const tools = @import("tools.zig");
const durable = @import("durable.zig");
const process = @import("process.zig");

const Allocator = std.mem.Allocator;
const Object = std.json.ObjectMap;
const Value = std.json.Value;

/// Stable workstation names; transports may add their own non-workstation tools.
pub const all = std.meta.tags(tools.Tool);
/// Input errors are distinct from legitimate child exits and Fleet rejection.
pub const Error = tools.Error || error{InvalidArguments};

/// Locate an exact workstation operation.
pub fn parse(name: []const u8) ?tools.Tool {
    return std.meta.stringToEnum(tools.Tool, name);
}

/// Base input schema; a transport may append only its own routing fields.
pub fn inputSchemaJson(tool: tools.Tool) []const u8 {
    return switch (tool) {
        .command =>
        \\{
        \\  "type":"object","properties":{
        \\    "argv":{"type":"array","minItems":1,"maxItems":256,
        \\      "items":{"type":"string","minLength":1,"maxLength":32768},
        \\      "description":"Exact argv, at most 32768 bytes combined."},
        \\    "cwd":{"type":"string","minLength":1,"maxLength":4096,"description":"Required working directory; use '.'."},
        \\    "stdin":{"type":["string","null"],"maxLength":131072},
        \\    "timeout_seconds":{"type":"integer","minimum":1,"maximum":300}
        \\  },"required":["argv","cwd"],"additionalProperties":false
        \\}
        ,
        .shell =>
        \\{
        \\  "type":"object","properties":{
        \\    "command":{"type":"string","minLength":1,"maxLength":30720,
        \\      "description":"Bash login-shell text; command-history recording is disabled."},
        \\    "cwd":{"type":"string","minLength":1,"maxLength":4096,"description":"Required working directory; use '.'."},
        \\    "stdin":{"type":["string","null"],"maxLength":131072},
        \\    "timeout_seconds":{"type":"integer","minimum":1,"maximum":300}
        \\  },"required":["command","cwd"],"additionalProperties":false
        \\}
        ,
        .image_read =>
        \\{
        \\  "type":"object","properties":{
        \\    "path":{"type":"string","minLength":1,"maxLength":4096,
        \\      "description":"One local .png, .jpg or .jpeg, up to 8 MiB."}
        \\  },"required":["path"],"additionalProperties":false
        \\}
        ,
        .job_start =>
        \\{
        \\  "type":"object","properties":{
        \\    "argv":{"type":"array","minItems":1,"maxItems":64,
        \\      "items":{"type":"string","minLength":1,"maxLength":32768},
        \\      "description":"Exact immutable argv; 32768 combined bytes maximum."},
        \\    "cwd":{"type":"string","minLength":1,"maxLength":4096,"description":"Required working directory."},
        \\    "stdin":{"type":["string","null"],"maxLength":131072},
        \\    "timeout_seconds":{"type":"integer","minimum":1,"maximum":86400,"default":21600},
        \\    "resources":{"type":"object","properties":{
        \\      "memory_max_bytes":{"type":"integer","minimum":0,"maximum":1152921504606846976},
        \\      "memory_pressure_bytes":{"type":"integer","minimum":0,"maximum":1152921504606846976},
        \\      "swap_max_bytes":{"type":"integer","minimum":0,"maximum":1152921504606846976},
        \\      "tasks_max":{"type":"integer","minimum":1,"maximum":4294967295},
        \\      "cpu_max_us_per_second":{"type":"integer","minimum":10000,"maximum":4294967295},
        \\      "cpu_weight":{"type":"integer","minimum":1,"maximum":10000},
        \\      "io_weight":{"type":"integer","minimum":1,"maximum":10000}
        \\    },"additionalProperties":false}
        \\  },"required":["argv","cwd"],"additionalProperties":false
        \\}
        ,
        .job_read =>
        \\{
        \\  "type":"object","properties":{
        \\    "job_id":{"type":"string","pattern":"^[0-9a-f]{32}$"},
        \\    "stdout_offset":{"type":"integer","minimum":0,"default":0},
        \\    "stderr_offset":{"type":"integer","minimum":0,"default":0},
        \\    "max_bytes":{"type":"integer","minimum":2,"maximum":32768,"default":24576},
        \\    "stop_revision":{"type":"integer","minimum":0,"maximum":18446744073709551615}
        \\  },"required":["job_id"],"additionalProperties":false
        \\}
        ,
        .job_cancel =>
        \\{
        \\  "type":"object","properties":{
        \\    "job_id":{"type":"string","pattern":"^[0-9a-f]{32}$"},
        \\    "revision":{"type":"integer","minimum":0,"maximum":18446744073709551615}
        \\  },"required":["job_id","revision"],"additionalProperties":false
        \\}
        ,
    };
}

/// Transport-neutral result schema. Fleet outcomes remain disjoint from process exit codes.
pub fn outputSchemaJson(tool: tools.Tool) []const u8 {
    return switch (tool) {
        .command, .shell =>
        \\{"type":"object","properties":{
        \\  "exit_code":{"type":["integer","null"],"minimum":0},
        \\  "termination":{"type":"string","enum":["exit","signal","stopped","unknown","timeout"]},
        \\  "signal":{"type":["string","null"]},
        \\  "stdout":{"type":"string","maxLength":786432},
        \\  "stderr":{"type":"string","maxLength":786432},
        \\  "timed_out":{"type":"boolean"},"truncated":{"type":"boolean"}
        \\},"required":["exit_code","termination","signal","stdout","stderr","timed_out","truncated"],"additionalProperties":false}
        ,
        .image_read =>
        \\{"type":"object","properties":{
        \\  "mime":{"type":"string","enum":["image/png","image/jpeg"]},
        \\  "base64":{"type":"string","maxLength":11184812},
        \\  "size":{"type":"integer","minimum":1,"maximum":8388608},
        \\  "sha256":{"type":"string","pattern":"^[0-9a-f]{64}$"}
        \\},"required":["mime","base64","size","sha256"],"additionalProperties":false}
        ,
        .job_start, .job_cancel =>
        \\{"type":"object","properties":{
        \\  "job_id":{"type":"string","pattern":"^[0-9a-f]{32}$"},
        \\  "status":{"type":"string"},"reason":{"type":"string"},"view":{"type":"object"},"revision":{"type":"integer"}
        \\},"required":["status"],"additionalProperties":false}
        ,
        .job_read =>
        \\{"type":"object","properties":{
        \\  "view":{"type":"object"},"stop_status":{"type":"string","enum":["stopped","pending","changed"]},
        \\  "stdout":{"type":"object","properties":{
        \\    "oldest":{"type":"integer"},"end":{"type":"integer"},"start":{"type":"integer"},
        \\    "next":{"type":"integer"},"gap":{"type":"boolean"},"text":{"type":"string"}
        \\  },"required":["oldest","end","start","next","gap","text"],"additionalProperties":false},
        \\  "stderr":{"type":"object","properties":{
        \\    "oldest":{"type":"integer"},"end":{"type":"integer"},"start":{"type":"integer"},
        \\    "next":{"type":"integer"},"gap":{"type":"boolean"},"text":{"type":"string"}
        \\  },"required":["oldest","end","start","next","gap","text"],"additionalProperties":false}
        \\},"required":["view","stdout","stderr"],"additionalProperties":false}
        ,
    };
}

/// Validate the complete operation input before any Activity record or execution.
pub fn validateArguments(tool: tools.Tool, args: Object) Error!void {
    switch (tool) {
        .command, .shell => {
            try only(args, if (tool == .command)
                &.{ "argv", "cwd", "stdin", "timeout_seconds" }
            else
                &.{ "command", "cwd", "stdin", "timeout_seconds" });
            if (tool == .command) try validateArgv(args, process.max_arguments) else {
                const line = try requiredString(args, "command");
                if (line.len > 30 * 1024) return error.InvalidArguments;
            }
            try path(args, "cwd");
            try stdin(args);
            // zig-audit: acknowledge discard
            // reason: Admission checks the numeric bound before an Activity entry; call reads the same value for execution.
            _ = try optionalUnsigned(u32, args, "timeout_seconds", 20, 1, 300);
        },
        .image_read => {
            try only(args, &.{"path"});
            try path(args, "path");
        },
        .job_start => {
            try only(args, &.{ "argv", "cwd", "stdin", "timeout_seconds", "resources" });
            try validateArgv(args, durable.max_arguments);
            try path(args, "cwd");
            try stdin(args);
            // zig-audit: acknowledge discard
            // reason: Admission validates each option before effects; typed request construction reads it again.
            _ = try optionalUnsigned(u32, args, "timeout_seconds", 21600, 1, 86400);
            // zig-audit: acknowledge discard
            // reason: Admission validates the full resource object; Fleet enforces typed values at submission.
            _ = try resources(args);
        },
        .job_read => {
            try only(args, &.{ "job_id", "stdout_offset", "stderr_offset", "max_bytes", "stop_revision" });
            // zig-audit: acknowledge discard
            // reason: The exact Fleet-issued identity is validated before model-facing Activity admission.
            _ = try requiredJobId(args);
            // zig-audit: acknowledge discard
            // reason: Numeric cursor admission happens before the later typed Fleet read.
            _ = try optionalUnsigned(u64, args, "stdout_offset", 0, 0, std.math.maxInt(u64));
            // zig-audit: acknowledge discard
            // reason: Numeric cursor admission happens before the later typed Fleet read.
            _ = try optionalUnsigned(u64, args, "stderr_offset", 0, 0, std.math.maxInt(u64));
            // zig-audit: acknowledge discard
            // reason: The reply budget is checked before the later typed Fleet read.
            _ = try optionalUnsigned(u32, args, "max_bytes", 24576, 2, 32768);
            if (args.contains("stop_revision")) {
                // zig-audit: acknowledge discard
                // reason: Validate the accepted stop revision before any read.
                _ = try namedRevision(args, "stop_revision");
            }
        },
        .job_cancel => {
            try only(args, &.{ "job_id", "revision" });
            // zig-audit: acknowledge discard
            // reason: The exact Fleet-issued identity is checked without requesting a cancellation.
            _ = try requiredJobId(args);
            // zig-audit: acknowledge discard
            // reason: Stop must carry prior intent authority, never borrow the latest revision at dispatch.
            _ = try requiredRevision(args);
        },
    }
}

/// Execute one prevalidated request and produce request-owned transport-neutral JSON.
/// No Fleet mutation is retried after an indeterminate acknowledgement.
pub fn call(context: tools.Context, tool: tools.Tool, args: Object) Error!Value {
    try validateArguments(tool, args);
    const a = context.allocator;
    switch (tool) {
        .command, .shell => {
            const cwd = try requiredString(args, "cwd");
            const input = try optionalInput(args);
            const timeout = try optionalUnsigned(u32, args, "timeout_seconds", 20, 1, 300);
            var result = if (tool == .command)
                try tools.command(context, .{
                    .argv = try argv(a, args),
                    .cwd = cwd,
                    .stdin = input,
                    .timeout_seconds = timeout,
                })
            else
                try tools.shell(context, .{
                    .text = try requiredString(args, "command"),
                    .cwd = cwd,
                    .stdin = input,
                    .timeout_seconds = timeout,
                });
            defer result.deinit(a);
            var output: Object = .empty;
            try put(a, &output, "exit_code", if (result.term) |term| switch (term) {
                .exited => |code| int(code),
                else => .null,
            } else .null);
            const termination: []const u8 = if (result.timed_out) "timeout" else if (result.term) |term| switch (term) {
                .exited => "exit",
                .signal => "signal",
                .stopped => "stopped",
                .unknown => "unknown",
            } else "unknown";
            try put(a, &output, "termination", .{ .string = termination });
            try put(a, &output, "signal", if (result.term) |term| switch (term) {
                .signal => |sig| .{ .string = @tagName(sig) },
                .stopped => |sig| .{ .string = @tagName(sig) },
                else => .null,
            } else .null);
            try put(a, &output, "stdout", .{ .string = try textOutput(a, result.stdout) });
            try put(a, &output, "stderr", .{ .string = try textOutput(a, result.stderr) });
            try put(a, &output, "timed_out", .{ .bool = result.timed_out });
            try put(a, &output, "truncated", .{ .bool = result.truncated });
            return .{ .object = output };
        },
        .image_read => {
            const result = try tools.imageRead(context, try requiredString(args, "path"));
            defer a.free(result.bytes);
            const encoded = a.alloc(u8, std.base64.standard.Encoder.calcSize(result.bytes.len)) catch
                return error.OutOfMemory;
            var output: Object = .empty;
            try put(a, &output, "mime", .{ .string = result.mime });
            try put(a, &output, "base64", .{ .string = std.base64.standard.Encoder.encode(encoded, result.bytes) });
            try put(a, &output, "size", int(result.bytes.len));
            try put(a, &output, "sha256", .{ .string = try hex(a, &result.sha256) });
            return .{ .object = output };
        },
        .job_start => {
            const started = try tools.jobStart(context, .{
                .argv = try argv(a, args),
                .cwd = try requiredString(args, "cwd"),
                .stdin = try optionalInput(args),
                .timeout_seconds = try optionalUnsigned(u32, args, "timeout_seconds", 21600, 1, 86400),
                .resources = try resources(args),
            });
            var output: Object = .empty;
            try put(a, &output, "status", .{ .string = @tagName(started) });
            switch (started) {
                .started, .failed, .stopped_unconfirmed => |view| {
                    try put(a, &output, "job_id", .{ .string = try a.dupe(u8, &view.job_id) });
                    try put(a, &output, "view", try viewValue(a, view));
                },
                .pending => |id| try put(a, &output, "job_id", .{ .string = try a.dupe(u8, &id) }),
                .rejected => |reason| try put(a, &output, "reason", .{ .string = @tagName(reason) }),
                .uncertain => {}, // Fleet may have accepted. No caller ID or mutation replay.
            }
            return .{ .object = output };
        },
        .job_read => {
            const id = try requiredJobId(args);
            const max_bytes = try optionalUnsigned(u32, args, "max_bytes", 24576, 2, 32768);
            // Lifecycle and the two stream windows are separate observations, not an atomic snapshot.
            const view = try tools.jobObserve(context, id);
            const stdout = try tools.jobRead(context, .{
                .job_id = id,
                .stream = .stdout,
                .cursor = try optionalUnsigned(u64, args, "stdout_offset", 0, 0, std.math.maxInt(u64)),
                .max_bytes = max_bytes / 2,
            });
            defer a.free(stdout.bytes);
            const stderr = try tools.jobRead(context, .{
                .job_id = id,
                .stream = .stderr,
                .cursor = try optionalUnsigned(u64, args, "stderr_offset", 0, 0, std.math.maxInt(u64)),
                .max_bytes = max_bytes - max_bytes / 2,
            });
            defer a.free(stderr.bytes);
            var output: Object = .empty;
            try put(a, &output, "view", try viewValue(a, view));
            if (args.contains("stop_revision")) {
                const request: durable.StopRequest = .{
                    .job_id = id,
                    .revision = try namedRevision(args, "stop_revision"),
                };
                const stop = try tools.jobObserveStop(context, request);
                try put(a, &output, "stop_status", .{ .string = @tagName(stop) });
            }
            try put(a, &output, "stdout", try windowValue(a, stdout));
            try put(a, &output, "stderr", try windowValue(a, stderr));
            return .{ .object = output };
        },
        .job_cancel => {
            const id = try requiredJobId(args);
            const cancelled = try tools.jobCancel(context, .{ .job_id = id, .revision = try requiredRevision(args) });
            var output: Object = .empty;
            try put(a, &output, "job_id", .{ .string = try a.dupe(u8, &id) });
            try put(a, &output, "status", .{ .string = @tagName(cancelled) });
            switch (cancelled) {
                .stopped, .pending => |request| try put(a, &output, "revision", try revisionValue(a, request.revision)),
                else => {},
            }
            return .{ .object = output };
        },
    }
}

fn only(args: Object, allowed: []const []const u8) Error!void {
    var it = args.iterator();
    while (it.next()) |field| {
        var found = false;
        for (allowed) |name| {
            if (std.mem.eql(u8, field.key_ptr.*, name)) {
                found = true;
                break;
            }
        }
        if (!found) return error.InvalidArguments;
    }
}

fn requiredString(args: Object, name: []const u8) Error![]const u8 {
    const value = args.get(name) orelse return error.InvalidArguments;
    if (value != .string or value.string.len == 0 or std.mem.indexOfScalar(u8, value.string, 0) != null)
        return error.InvalidArguments;
    return value.string;
}

fn optionalInput(args: Object) Error!?[]const u8 {
    const value = args.get("stdin") orelse return null;
    if (value == .null) return null;
    // JSON escaped NUL is data in stdin, not an argv, environment or shell terminator.
    if (value != .string) return error.InvalidArguments;
    return value.string;
}

fn path(args: Object, name: []const u8) Error!void {
    if ((try requiredString(args, name)).len > 4096) return error.InvalidArguments;
}

fn stdin(args: Object) Error!void {
    if (try optionalInput(args)) |data| {
        if (data.len > process.max_stdin_bytes) return error.InvalidArguments;
    }
}

fn validateArgv(args: Object, max_arguments: usize) Error!void {
    const value = args.get("argv") orelse return error.InvalidArguments;
    if (value != .array or value.array.items.len == 0 or value.array.items.len > max_arguments)
        return error.InvalidArguments;
    var total: usize = 0;
    for (value.array.items) |item| {
        if (item != .string or item.string.len == 0 or std.mem.indexOfScalar(u8, item.string, 0) != null)
            return error.InvalidArguments;
        total = std.math.add(usize, total, item.string.len) catch return error.InvalidArguments;
    }
    if (total > process.max_argv_bytes) return error.InvalidArguments;
}

fn argv(a: Allocator, args: Object) Error![]const []const u8 {
    const array = args.get("argv").?.array.items;
    const result = a.alloc([]const u8, array.len) catch return error.OutOfMemory;
    for (array, 0..) |item, at| result[at] = item.string;
    return result;
}

fn optionalUnsigned(comptime T: type, args: Object, name: []const u8, default: T, min: T, max: T) Error!T {
    const value = args.get(name) orelse return default;
    if (value != .integer or value.integer < 0) return error.InvalidArguments;
    const number = std.math.cast(T, value.integer) orelse return error.InvalidArguments;
    if (number < min or number > max) return error.InvalidArguments;
    return number;
}

fn resources(args: Object) Error!durable.Resources {
    const value = args.get("resources") orelse return .{};
    if (value != .object) return error.InvalidArguments;
    var out: durable.Resources = .{};
    var it = value.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const member = entry.value_ptr.*;
        if (member != .integer or member.integer < 0) return error.InvalidArguments;
        const n: u64 = @intCast(member.integer);
        if (std.mem.eql(u8, key, "memory_max_bytes")) {
            if (n > (1 << 60)) return error.InvalidArguments;
            out.memory_max_bytes = n;
        } else if (std.mem.eql(u8, key, "memory_pressure_bytes")) {
            if (n > (1 << 60)) return error.InvalidArguments;
            out.memory_pressure_bytes = n;
        } else if (std.mem.eql(u8, key, "swap_max_bytes")) {
            if (n > (1 << 60)) return error.InvalidArguments;
            out.swap_max_bytes = n;
        } else if (std.mem.eql(u8, key, "tasks_max")) {
            out.tasks_max = std.math.cast(u32, n) orelse return error.InvalidArguments;
            if (out.tasks_max.? == 0) return error.InvalidArguments;
        } else if (std.mem.eql(u8, key, "cpu_max_us_per_second")) {
            out.cpu_max_us_per_second = std.math.cast(u32, n) orelse return error.InvalidArguments;
            if (out.cpu_max_us_per_second.? < 10000) return error.InvalidArguments;
        } else if (std.mem.eql(u8, key, "cpu_weight")) {
            out.cpu_weight = std.math.cast(u16, n) orelse return error.InvalidArguments;
            if (out.cpu_weight.? == 0 or out.cpu_weight.? > 10000) return error.InvalidArguments;
        } else if (std.mem.eql(u8, key, "io_weight")) {
            out.io_weight = std.math.cast(u16, n) orelse return error.InvalidArguments;
            if (out.io_weight.? == 0 or out.io_weight.? > 10000) return error.InvalidArguments;
        } else return error.InvalidArguments;
    }
    if (out.memory_pressure_bytes) |pressure| if (out.memory_max_bytes) |limit| {
        if (pressure > limit) return error.InvalidArguments;
    };
    return out;
}

fn requiredJobId(args: Object) Error!durable.JobId {
    const value = try requiredString(args, "job_id");
    if (value.len != 32) return error.InvalidArguments;
    for (value) |digit| {
        if (!std.ascii.isDigit(digit) and (digit < 'a' or digit > 'f')) return error.InvalidArguments;
    }
    return value[0..32].*;
}

fn requiredRevision(args: Object) Error!u64 {
    return namedRevision(args, "revision");
}
fn namedRevision(args: Object, name: []const u8) Error!u64 {
    const value = args.get(name) orelse return error.InvalidArguments;
    return switch (value) {
        .integer => |n| if (n >= 0) @intCast(n) else error.InvalidArguments,
        .number_string => |n| std.fmt.parseInt(u64, n, 10) catch error.InvalidArguments,
        else => error.InvalidArguments,
    };
}

fn revisionValue(a: Allocator, revision: u64) Error!Value {
    return if (std.math.cast(i64, revision)) |n| int(n) else .{ .number_string = try std.fmt.allocPrint(a, "{d}", .{revision}) };
}

fn hex(a: Allocator, bytes: []const u8) Error![]const u8 {
    const output = a.alloc(u8, bytes.len * 2) catch return error.OutOfMemory;
    const alphabet = "0123456789abcdef";
    for (bytes, 0..) |byte, at| {
        output[at * 2] = alphabet[byte >> 4];
        output[at * 2 + 1] = alphabet[byte & 0xf];
    }
    return output;
}

fn put(a: Allocator, output: *Object, key: []const u8, value: Value) Error!void {
    output.put(a, key, value) catch return error.OutOfMemory;
}

// zig-audit: acknowledge anytype
// reason: JSON numeric encoding accepts multiple explicitly bounded integer field sizes without duplicating mappers.
fn int(number: anytype) Value {
    return .{ .integer = @intCast(number) };
}

// zig-audit: acknowledge anytype
// reason: Fleet metadata uses sized nullable integer fields; one mapper retains null without lossy defaults.
fn optionalInt(number: anytype) Value {
    return if (number) |value| int(value) else .null;
}

// zig-audit: acknowledge anytype
// reason: Fleet's distinct optional enum evidence is rendered by tag while retaining nulls.
fn optionalTag(number: anytype) Value {
    return if (number) |value| .{ .string = @tagName(value) } else .null;
}

fn viewValue(a: Allocator, view: durable.View) Error!Value {
    var output: Object = .empty;
    try put(a, &output, "job_id", .{ .string = try a.dupe(u8, &view.job_id) });
    try put(a, &output, "creating", .{ .bool = view.creating });
    try put(a, &output, "desired", optionalTag(view.desired));
    try put(a, &output, "revision", if (view.revision) |revision|
        if (std.math.cast(i64, revision)) |n| int(n) else .{ .number_string = try std.fmt.allocPrint(a, "{d}", .{revision}) }
    else
        .null);
    try put(a, &output, "run_id", if (view.run_id) |id| .{ .string = try a.dupe(u8, &id) } else .null);
    try put(a, &output, "run_started", .{ .bool = view.run_started });
    try put(a, &output, "binding_recorded", .{ .bool = view.binding_recorded });
    try put(a, &output, "authorization_recorded", .{ .bool = view.authorization_recorded });
    try put(a, &output, "result_run_id", if (view.result_run_id) |id| .{ .string = try a.dupe(u8, &id) } else .null);
    try put(a, &output, "outcome", optionalTag(view.outcome));
    try put(a, &output, "failure", optionalTag(view.failure));
    try put(a, &output, "exit_code", optionalInt(view.exit_code));
    try put(a, &output, "signal", optionalInt(view.signal));
    return .{ .object = output };
}

fn windowValue(a: Allocator, window: durable.Window) Error!Value {
    var output: Object = .empty;
    try put(a, &output, "oldest", int(window.oldest));
    try put(a, &output, "end", int(window.end));
    try put(a, &output, "start", int(window.start));
    try put(a, &output, "next", int(window.next));
    try put(a, &output, "gap", .{ .bool = window.gap });
    try put(a, &output, "text", .{ .string = try textOutput(a, window.bytes) });
    return .{ .object = output };
}

fn textOutput(a: Allocator, bytes: []const u8) Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return a.dupe(u8, bytes) catch error.OutOfMemory;
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(a);
    var at: usize = 0;
    while (at < bytes.len) {
        const length = std.unicode.utf8ByteSequenceLength(bytes[at]) catch 0;
        if (length > 0 and at + length <= bytes.len and std.unicode.utf8ValidateSlice(bytes[at..][0..length])) {
            output.appendSlice(a, bytes[at..][0..length]) catch return error.OutOfMemory;
            at += length;
        } else {
            output.appendSlice(a, "\xef\xbf\xbd") catch return error.OutOfMemory;
            at += 1;
        }
    }
    return output.toOwnedSlice(a) catch error.OutOfMemory;
}

test "Job identity and prior cancellation revision are exact and mandatory" {
    const a = std.testing.allocator;
    var input: Object = .empty;
    defer input.deinit(a);
    try put(a, &input, "job_id", .{ .string = "0123456789abcdef0123456789abcdef" });
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", &(try requiredJobId(input)));
    try std.testing.expectError(error.InvalidArguments, validateArguments(.job_cancel, input));
    try put(a, &input, "revision", int(7));
    try validateArguments(.job_cancel, input);
    try put(a, &input, "job_id", .{ .string = "0123456789abcdef0123456789abcdeF" });
    try std.testing.expectError(error.InvalidArguments, validateArguments(.job_cancel, input));
    try put(a, &input, "job_id", .{ .string = "ffffffffffffffffffffffffffffffff" });
    try put(a, &input, "revision", int(-1));
    try std.testing.expectError(error.InvalidArguments, validateArguments(.job_cancel, input));
    try put(a, &input, "revision", int(7));
    try put(a, &input, "ref", .null);
    try std.testing.expectError(error.InvalidArguments, validateArguments(.job_cancel, input));
}

test "stop observation is optional, exact, and accepts a full unsigned revision" {
    const a = std.testing.allocator;
    var input: Object = .empty;
    defer input.deinit(a);
    try put(a, &input, "job_id", .{ .string = "0123456789abcdef0123456789abcdef" });
    try validateArguments(.job_read, input);
    try put(a, &input, "stop_revision", int(-1));
    try std.testing.expectError(error.InvalidArguments, validateArguments(.job_read, input));
    try put(a, &input, "stop_revision", .{ .number_string = "18446744073709551615" });
    try validateArguments(.job_read, input);
    try std.testing.expectEqual(std.math.maxInt(u64), try namedRevision(input, "stop_revision"));
}

test "resource and argument admission rejects unknown and out-of-range values" {
    const a = std.testing.allocator;
    var input: Object = .empty;
    defer input.deinit(a);
    var opts: Object = .empty;
    defer opts.deinit(a);
    try put(a, &opts, "cpu_weight", int(10001));
    try put(a, &input, "resources", .{ .object = opts });
    try std.testing.expectError(error.InvalidArguments, resources(input));
    try put(a, &opts, "cpu_weight", int(1000));
    try put(a, &input, "resources", .{ .object = opts });
    const valid = try resources(input);
    try std.testing.expectEqual(@as(?u16, 1000), valid.cpu_weight);
    try put(a, &opts, "foreign_knob", int(1));
    try put(a, &input, "resources", .{ .object = opts });
    try std.testing.expectError(error.InvalidArguments, resources(input));
}

test "each advertised input and output schema is valid JSON and covers a closed operation" {
    for (all) |tool| {
        const input = try std.json.parseFromSlice(Value, std.testing.allocator, inputSchemaJson(tool), .{});
        defer input.deinit();
        const output = try std.json.parseFromSlice(Value, std.testing.allocator, outputSchemaJson(tool), .{});
        defer output.deinit();
        try std.testing.expectEqualStrings("object", input.value.object.get("type").?.string);
        try std.testing.expectEqualStrings("object", output.value.object.get("type").?.string);
        try std.testing.expect(parse(@tagName(tool)).? == tool);
        try std.testing.expectEqual(@as(bool, false), input.value.object.get("additionalProperties").?.bool);
    }
}

test "JSON callers use the same exact command execution without Fleet" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var map = std.process.Environ.Map.init(std.testing.allocator);
    defer map.deinit();
    try map.put("HOME", "/tmp");
    try map.put("PATH", "/usr/bin:/bin");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const init: std.process.Init = .{
        .minimal = undefined,
        .arena = &arena,
        .gpa = std.testing.allocator,
        .io = std.testing.io,
        .environ_map = &map,
        .preopens = undefined,
    };
    var arguments: std.json.Array = .init(a);
    try arguments.append(.{ .string = "sh" });
    try arguments.append(.{ .string = "-c" });
    try arguments.append(.{ .string = "read word; printf '%s' \"$word\"; printf warning >&2" });
    var request: Object = .empty;
    try put(a, &request, "argv", .{ .array = arguments });
    try put(a, &request, "cwd", .{ .string = "." });
    try put(a, &request, "stdin", .{ .string = "input\n" });
    const context: tools.Context = .{ .init = init, .allocator = a, .root = "/tmp" };
    const result = try call(context, .command, request);
    try std.testing.expectEqualStrings("input", result.object.get("stdout").?.string);
    try std.testing.expectEqualStrings("warning", result.object.get("stderr").?.string);
    try std.testing.expectEqual(@as(i64, 0), result.object.get("exit_code").?.integer);
    try std.testing.expectEqualStrings("exit", result.object.get("termination").?.string);
    try std.testing.expect(result.object.get("signal").? == .null);
    try std.testing.expectError(error.FleetNotConfigured, call(context, .job_cancel, blk: {
        var item: Object = .empty;
        try put(a, &item, "job_id", .{ .string = "ffffffffffffffffffffffffffffffff" });
        try put(a, &item, "revision", int(1));
        break :blk item;
    }));
}

test "Job evidence retains unknowns and exact intent authority without a store or invented terminal state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const view: durable.View = .{
        .job_id = @splat('b'),
        .creating = false,
        .desired = .running,
        .revision = 7,
        .run_id = @splat('c'),
        .run_started = true,
        .binding_recorded = true,
        .authorization_recorded = true,
        .result_run_id = null,
        .outcome = null,
        .exit_code = null,
        .signal = null,
    };
    const serialized = (try viewValue(a, view)).object;
    try std.testing.expectEqualStrings("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", serialized.get("job_id").?.string);
    try std.testing.expectEqualStrings("running", serialized.get("desired").?.string);
    try std.testing.expectEqual(@as(i64, 7), serialized.get("revision").?.integer);
    try std.testing.expect(serialized.get("outcome").? == .null);
    try std.testing.expect(serialized.get("result_run_id").? == .null);
    try std.testing.expect(serialized.get("run_started").?.bool);
    try std.testing.expect(!serialized.contains("ref"));
    var failed = view;
    failed.run_started = false;
    failed.result_run_id = failed.run_id;
    failed.outcome = .start_failed;
    failed.failure = .resource_unsupported;
    const failed_view = (try viewValue(a, failed)).object;
    try std.testing.expectEqualStrings("start_failed", failed_view.get("outcome").?.string);
    try std.testing.expectEqualStrings("resource_unsupported", failed_view.get("failure").?.string);
    try std.testing.expect(failed_view.get("exit_code").? == .null);
    const window = (try windowValue(a, .{
        .job_id = view.job_id,
        .oldest = 50,
        .end = 100,
        .start = 50,
        .next = 53,
        .gap = true,
        .bytes = "abc",
    })).object;
    try std.testing.expect(window.get("gap").?.bool);
    try std.testing.expectEqual(@as(i64, 50), window.get("start").?.integer);
    try std.testing.expect(!window.contains("eof"));
}

test "full u64 intent revisions round trip without rounding or borrowing newer authority" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const request = try std.json.parseFromSliceLeaky(Value, a,
        \\{"job_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","revision":18446744073709551615}
    , .{});
    try validateArguments(.job_cancel, request.object);
    try std.testing.expectEqual(std.math.maxInt(u64), try requiredRevision(request.object));
    var view: durable.View = .{
        .job_id = @splat('a'),
        .creating = false,
        .desired = .running,
        .revision = std.math.maxInt(u64),
        .run_id = null,
        .run_started = false,
        .binding_recorded = false,
        .authorization_recorded = false,
        .result_run_id = null,
        .outcome = null,
        .exit_code = null,
        .signal = null,
    };
    const encoded = try std.json.Stringify.valueAlloc(a, try viewValue(a, view), .{});
    const decoded = try std.json.parseFromSliceLeaky(Value, a, encoded, .{});
    try std.testing.expectEqual(view.revision.?, try requiredRevision(decoded.object));
    view.revision = null;
    try std.testing.expect((try viewValue(a, view)).object.get("revision").? == .null);
}

test "Job JSON count bound matches typed Fleet admission, not short command count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var arguments: std.json.Array = .init(a);
    for (0..64) |_| try arguments.append(.{ .string = "x" });
    var input: Object = .empty;
    try put(a, &input, "argv", .{ .array = arguments });
    try put(a, &input, "cwd", .{ .string = "." });
    try validateArguments(.job_start, input);
    try arguments.append(.{ .string = "x" });
    try put(a, &input, "argv", .{ .array = arguments });
    try std.testing.expectError(error.InvalidArguments, validateArguments(.job_start, input));
    try validateArguments(.command, input);
    const schema = try std.json.parseFromSliceLeaky(Value, a, inputSchemaJson(.job_start), .{});
    const argv_schema = schema.object.get("properties").?.object.get("argv").?;
    try std.testing.expectEqual(@as(i64, durable.max_arguments), argv_schema.object.get("maxItems").?.integer);
}
