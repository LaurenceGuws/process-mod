//! Workstation execution without transport, application identity or a second supervisor.
//! Walker supplies local process primitives; Fleet owns independently durable jobs.
const std = @import("std");

/// Bounded synchronous child execution with exact process ownership.
pub const process = @import("process.zig");
/// Complete Fleet-store-fenced jobs without a Walker CLI or local job registry.
pub const durable = @import("durable.zig");
/// Bounded image input, independent of both process and durable state.
pub const image = @import("image.zig");
/// Caller-facing workstation operations and explicit host choices.
pub const tools = @import("tools.zig");
/// Transport-neutral JSON contracts and typed-tool translation for model-facing callers.
pub const catalog = @import("catalog.zig");

/// Closed workstation operation catalogue.
pub const Tool = tools.Tool;
/// Explicit host/environment/Fleet binding, with no hidden backend selection.
pub const Context = tools.Context;
/// Exact synchronous argv invocation.
pub const Command = tools.Command;
/// Explicit Bash text invocation.
pub const Shell = tools.Shell;
/// Workstation operation failures without transport-specific response formatting.
pub const Error = tools.Error;

test "workstation exports real independent operations" {
    std.testing.refAllDecls(process);
    std.testing.refAllDecls(durable);
    std.testing.refAllDecls(image);
    std.testing.refAllDecls(tools);
    std.testing.refAllDecls(catalog);
}
