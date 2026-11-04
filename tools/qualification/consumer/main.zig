//! Exercise the exported module shape without starting a process or Fleet job.
const std = @import("std");
const workstation = @import("workstation_tools");

/// Confirm public API types are importable from a stand-alone package.
pub fn main() void {
    std.debug.assert(@sizeOf(workstation.Tool) > 0);
    std.debug.assert(@sizeOf(workstation.Context) > 0);
    std.debug.assert(@sizeOf(workstation.durable.JobId) == 32);
    std.debug.assert(@sizeOf(workstation.process.Result) > 0);
}
