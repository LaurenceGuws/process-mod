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
        \\    "argv":{"type":"array","minItems":1,"maxItems":256,
        \\      "items":{"type":"string","minLength":1,"maxLength":32768},
        \\      "description":"Exact immutable argv; 32768 combined bytes maximum."},
        \\    "cwd":{"type":"string","minLength":1,"maxLength":4096,"description":"Required working directory."},
        \\    "stdin":{"type":["string","null"],"maxLength":131072},
        \\    "timeout_seconds":{"type":"integer","minimum":1,"maximum":86400,"default":21600},
        \\    "output_limit_bytes":{"type":"integer","minimum":4096,"maximum":536870912,"default":1048576},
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
        \\    "ref":{"type":"object","properties":{
        \\      "store":{"type":"string","pattern":"^[0-9a-f]{32}$"},
        \\      "id":{"type":"string","pattern":"^[0-9a-f]{32}$"}
        \\    },"required":["store","id"],"additionalProperties":false},
        \\    "stdout_offset":{"type":"integer","minimum":0,"default":0},
        \\    "stderr_offset":{"type":"integer","minimum":0,"default":0},
        \\    "max_bytes":{"type":"integer","minimum":2,"maximum":32768,"default":24576}
        \\  },"required":["ref"],"additionalProperties":false
        \\}
        ,
        .job_cancel =>
        \\{
        \\  "type":"object","properties":{
        \\    "ref":{"type":"object","properties":{
        \\      "store":{"type":"string","pattern":"^[0-9a-f]{32}$"},
        \\      "id":{"type":"string","pattern":"^[0-9a-f]{32}$"}
        \\    },"required":["store","id"],"additionalProperties":false}
        \\  },"required":["ref"],"additionalProperties":false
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
        \\  "ref":{"type":"object","properties":{
        \\    "store":{"type":"string","pattern":"^[0-9a-f]{32}$"},
        \\    "id":{"type":"string","pattern":"^[0-9a-f]{32}$"}
        \\  },"required":["store","id"],"additionalProperties":false},
        \\  "status":{"type":"string"},
        \\  "reason":{"type":"string"},"view":{"type":"object"}
        \\},"required":["ref","status"],"additionalProperties":false}
        ,
        .job_read =>
        \\{"type":"object","properties":{
        \\  "view":{"type":"object"},
        \\  "metadata":{"type":"object"},
        \\  "stdout":{"type":"object","properties":{
        \\    "offset":{"type":"integer"},"next":{"type":"integer"},"retained_end":{"type":"integer"},
        \\    "text":{"type":"string"},"eof":{"type":"boolean"},"truncated":{"type":["boolean","null"]}
        \\  },"required":["offset","next","retained_end","text","eof","truncated"]},
        \\  "stderr":{"type":"object","properties":{
        \\    "offset":{"type":"integer"},"next":{"type":"integer"},"retained_end":{"type":"integer"},
        \\    "text":{"type":"string"},"eof":{"type":"boolean"},"truncated":{"type":["boolean","null"]}
        \\  },"required":["offset","next","retained_end","text","eof","truncated"]}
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
            if (tool == .command) try validateArgv(args) else {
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
            try only(args, &.{ "argv", "cwd", "stdin", "timeout_seconds", "output_limit_bytes", "resources" });
            try validateArgv(args);
            try path(args, "cwd");
            try stdin(args);
            // zig-audit: acknowledge discard
            // reason: Admission validates each option before effects; typed request construction reads it again.
            _ = try optionalUnsigned(u32, args, "timeout_seconds", 21600, 1, 86400);
            // zig-audit: acknowledge discard
            // reason: Admission checks the retention bound but does not own its execution.
            _ = try optionalUnsigned(u64, args, "output_limit_bytes", 1048576, 4096, 536870912);
            // zig-audit: acknowledge discard
            // reason: Admission validates the full resource object; Fleet enforces typed values at submission.
            _ = try resources(args);
        },
        .job_read => {
            try only(args, &.{ "ref", "stdout_offset", "stderr_offset", "max_bytes" });
            // zig-audit: acknowledge discard
            // reason: The full store-fenced reference is validated before model-facing Activity admission.
            _ = try requiredRef(args);
            // zig-audit: acknowledge discard
            // reason: Numeric cursor admission happens before the later typed Fleet read.
            _ = try optionalUnsigned(u64, args, "stdout_offset", 0, 0, std.math.maxInt(u64));
            // zig-audit: acknowledge discard
            // reason: Numeric cursor admission happens before the later typed Fleet read.
            _ = try optionalUnsigned(u64, args, "stderr_offset", 0, 0, std.math.maxInt(u64));
            // zig-audit: acknowledge discard
            // reason: The reply budget is checked before the later typed Fleet read.
            _ = try optionalUnsigned(u32, args, "max_bytes", 24576, 2, 32768);
        },
        .job_cancel => {
            try only(args, &.{"ref"});
            // zig-audit: acknowledge discard
            // reason: The store-fenced identity is checked without requesting a cancellation.
            _ = try requiredRef(args);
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
                .output_limit_bytes = try optionalUnsigned(u64, args, "output_limit_bytes", 1048576, 4096, 536870912),
                .resources = try resources(args),
            });
            var output: Object = .empty;
            try put(a, &output, "ref", try refValue(a, started.ref));
            switch (started.submission) {
                .recorded => |view| {
                    try put(a, &output, "status", .{ .string = "recorded" });
                    try put(a, &output, "view", try viewValue(a, view));
                },
                .rejected => |reason| {
                    try put(a, &output, "status", .{ .string = "rejected" });
                    try put(a, &output, "reason", .{ .string = @tagName(reason) });
                },
                .indeterminate => {
                    try put(a, &output, "status", .{ .string = "indeterminate" });
                },
            }
            return .{ .object = output };
        },
        .job_read => {
            const ref = try requiredRef(args);
            const max_bytes = try optionalUnsigned(u32, args, "max_bytes", 24576, 2, 32768);
            const buffer = a.alloc(u8, max_bytes) catch return error.OutOfMemory;
            defer a.free(buffer);
            // Lifecycle and stream windows are separate facts; one is not a substitute for the other.
            const observation = try tools.jobObserve(context, ref);
            const windows = try tools.jobRead(context, .{
                .ref = ref,
                .stdout = try optionalUnsigned(u64, args, "stdout_offset", 0, 0, std.math.maxInt(u64)),
                .stderr = try optionalUnsigned(u64, args, "stderr_offset", 0, 0, std.math.maxInt(u64)),
                .max_bytes = max_bytes,
            }, buffer);
            var output: Object = .empty;
            try put(a, &output, "view", try viewValue(a, observation.view));
            try put(a, &output, "stdout", try windowValue(a, windows.stdout));
            try put(a, &output, "stderr", try windowValue(a, windows.stderr));
            if (observation.metadata) |meta| try put(a, &output, "metadata", try metadataValue(a, meta));
            return .{ .object = output };
        },
        .job_cancel => {
            const ref = try requiredRef(args);
            const cancelled = try tools.jobCancel(context, ref);
            var output: Object = .empty;
            try put(a, &output, "ref", try refValue(a, ref));
            switch (cancelled) {
                .stop_requested => |view| {
                    try put(a, &output, "status", .{ .string = "stop_requested" });
                    try put(a, &output, "view", try viewValue(a, view));
                },
                .already_finished => |view| {
                    try put(a, &output, "status", .{ .string = "already_finished" });
                    try put(a, &output, "view", try viewValue(a, view));
                },
                .rejected => |reason| {
                    try put(a, &output, "status", .{ .string = "rejected" });
                    try put(a, &output, "reason", .{ .string = @tagName(reason) });
                },
                .indeterminate => try put(a, &output, "status", .{ .string = "indeterminate" }),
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

fn validateArgv(args: Object) Error!void {
    const value = args.get("argv") orelse return error.InvalidArguments;
    if (value != .array or value.array.items.len == 0 or value.array.items.len > process.max_arguments)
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

fn requiredRef(args: Object) Error!durable.Ref {
    const value = args.get("ref") orelse return error.InvalidArguments;
    if (value != .object) return error.InvalidArguments;
    try only(value.object, &.{ "store", "id" });
    return .{
        .store = try decode16(try requiredString(value.object, "store")),
        .id = try decode16(try requiredString(value.object, "id")),
    };
}

fn decode16(value: []const u8) Error![16]u8 {
    if (value.len != 32) return error.InvalidArguments;
    var result: [16]u8 = undefined;
    for (&result, 0..) |*byte, at| {
        const pair = value[at * 2 ..][0..2];
        for (pair) |digit| {
            if (!std.ascii.isDigit(digit) and (digit < 'a' or digit > 'f'))
                return error.InvalidArguments;
        }
        byte.* = std.fmt.parseInt(u8, pair, 16) catch return error.InvalidArguments;
    }
    return result;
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

fn refValue(a: Allocator, ref: durable.Ref) Error!Value {
    var output: Object = .empty;
    try put(a, &output, "store", .{ .string = try hex(a, &ref.store) });
    try put(a, &output, "id", .{ .string = try hex(a, &ref.id) });
    return .{ .object = output };
}

fn resourcesValue(a: Allocator, value: durable.Resources) Error!Value {
    var output: Object = .empty;
    inline for (@typeInfo(durable.Resources).@"struct".field_names) |name| {
        if (@field(value, name)) |number| try put(a, &output, name, int(number));
    }
    return .{ .object = output };
}

fn viewValue(a: Allocator, view: @import("fleet_client").View) Error!Value {
    var output: Object = .empty;
    try put(a, &output, "ref", try refValue(a, view.ref));
    try put(a, &output, "spec_hash", .{ .string = try hex(a, &view.spec_hash) });
    try put(a, &output, "revision", int(view.revision));
    try put(a, &output, "created_at", int(view.created_at));
    try put(a, &output, "ended_at", optionalInt(view.ended_at));
    try put(a, &output, "admission", .{ .string = @tagName(view.admission) });
    try put(a, &output, "tree", .{ .string = @tagName(view.tree) });
    try put(a, &output, "hold", .{ .bool = view.hold });
    try put(a, &output, "hold_reason", optionalTag(view.hold_reason));
    try put(a, &output, "observed_at_ms", int(view.observed_at_ms));
    try put(a, &output, "rejection", optionalTag(view.rejection));
    try put(a, &output, "outcome", .{ .string = @tagName(view.outcome) });
    try put(a, &output, "exit_code", optionalInt(view.exit_code));
    try put(a, &output, "signal", optionalInt(view.signal));
    try put(a, &output, "cause", .{ .string = @tagName(view.cause) });
    try put(a, &output, "sealed", .{ .bool = view.sealed });
    try put(a, &output, "retired", .{ .bool = view.retired });
    try put(a, &output, "timeout_seconds", int(view.timeout_seconds));
    try put(a, &output, "output_limit_bytes", int(view.output_limit_bytes));
    try put(a, &output, "effective", try resourcesValue(a, view.effective));
    try put(a, &output, "memory_granularity_bytes", optionalInt(view.memory_granularity_bytes));
    try put(a, &output, "cpu_period_us", optionalInt(view.cpu_period_us));
    var produced: std.json.Array = .init(a);
    var retained: std.json.Array = .init(a);
    var truncated: std.json.Array = .init(a);
    for (0..2) |index| {
        produced.append(optionalInt(view.produced[index])) catch return error.OutOfMemory;
        retained.append(int(view.retained[index])) catch return error.OutOfMemory;
        truncated.append(if (view.truncated[index]) |flag| .{ .bool = flag } else .null) catch
            return error.OutOfMemory;
    }
    try put(a, &output, "produced", .{ .array = produced });
    try put(a, &output, "retained", .{ .array = retained });
    try put(a, &output, "truncated", .{ .array = truncated });
    return .{ .object = output };
}

fn metadataValue(a: Allocator, meta: @import("fleet_client").protocol.Metadata) Error!Value {
    var output: Object = .empty;
    try put(a, &output, "program", .{ .string = try textOutput(a, meta.program) });
    try put(a, &output, "cwd", .{ .string = try textOutput(a, meta.cwd) });
    var arguments: std.json.Array = .init(a);
    for (meta.argv) |arg| arguments.append(.{ .string = try textOutput(a, arg) }) catch return error.OutOfMemory;
    try put(a, &output, "argv", .{ .array = arguments });
    try put(a, &output, "resources", try resourcesValue(a, meta.resources));
    return .{ .object = output };
}

fn windowValue(a: Allocator, window: @import("fleet_client").protocol.Window) Error!Value {
    var output: Object = .empty;
    try put(a, &output, "offset", int(window.offset));
    try put(a, &output, "next", int(window.next));
    try put(a, &output, "retained_end", int(window.retained_end));
    try put(a, &output, "eof", .{ .bool = window.eof });
    try put(a, &output, "truncated", if (window.truncated) |flag| .{ .bool = flag } else .null);
    try put(a, &output, "text", .{ .string = try textOutput(a, window.data) });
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

test "store and ID must both be precise lowercase hex" {
    const a = std.testing.allocator;
    var input: Object = .empty;
    defer input.deinit(a);
    var ref: Object = .empty;
    defer ref.deinit(a);
    try put(a, &ref, "store", .{ .string = "0123456789abcdef0123456789abcdef" });
    try put(a, &ref, "id", .{ .string = "ffffffffffffffffffffffffffffffff" });
    try put(a, &input, "ref", .{ .object = ref });
    const parsed = try requiredRef(input);
    try std.testing.expectEqual(@as(u8, 0x01), parsed.store[0]);
    try std.testing.expectEqual(@as(u8, 0xff), parsed.id[15]);
    try put(a, &ref, "store", .{ .string = "0123456789abcdef0123456789abcdeF" });
    try put(a, &input, "ref", .{ .object = ref });
    try std.testing.expectError(error.InvalidArguments, validateArguments(.job_cancel, input));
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
        var ref: Object = .empty;
        try put(a, &ref, "store", .{ .string = "0123456789abcdef0123456789abcdef" });
        try put(a, &ref, "id", .{ .string = "ffffffffffffffffffffffffffffffff" });
        try put(a, &item, "ref", .{ .object = ref });
        break :blk item;
    }));
}

test "native lifecycle observation retains separate store fence and evidence dimensions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const view: @import("fleet_client").View = .{
        .ref = .{ .store = @splat(0xaa), .id = @splat(0xbb) },
        .spec_hash = @splat(0x12),
        .created_at = 1234,
        .admission = .proven,
        .tree = .populated,
        .outcome = .pending,
        .hold = true,
        .hold_reason = .authorization_mismatch,
        .timeout_seconds = 60,
        .output_limit_bytes = 4096,
        .produced = .{ null, 33 },
        .retained = .{ 10, 20 },
        .truncated = .{ null, true },
    };
    const serialized = (try viewValue(a, view)).object;
    const ref = serialized.get("ref").?.object;
    try std.testing.expectEqualStrings("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", ref.get("store").?.string);
    try std.testing.expectEqualStrings("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", ref.get("id").?.string);
    try std.testing.expectEqualStrings("proven", serialized.get("admission").?.string);
    try std.testing.expectEqualStrings("populated", serialized.get("tree").?.string);
    try std.testing.expectEqualStrings("pending", serialized.get("outcome").?.string);
    try std.testing.expect(serialized.get("hold").?.bool);
    try std.testing.expect(serialized.get("produced").?.array.items[0] == .null);
    try std.testing.expect(serialized.get("truncated").?.array.items[0] == .null);
    try std.testing.expect(serialized.get("truncated").?.array.items[1].bool);
}
