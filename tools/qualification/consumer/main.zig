//! Compile the public process contract without spawning any child.
const std = @import("std");
const process = @import("process");

/// Verify the result and independent budget types are importable.
pub fn main() void {
    std.debug.assert(@sizeOf(process.Result) > 0);
    std.debug.assert(@sizeOf(process.OutputBudget) > 0);
}
