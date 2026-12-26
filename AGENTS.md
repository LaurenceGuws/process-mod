# Bounded process source contract

This module owns local bounded subprocess I/O and exact child lifetime only.
Callers own their invocation, application policy, authorization and result use.
Keep the interface narrow. Do not add a workload manager, transport, tool
catalogue, environment policy or application-specific identifiers.

Preserve existing input/output caps, separate stream budgets, timeout through
reaping, and group cleanup. Use the pinned Zig version and standard library.
Run `zig fmt --check build.zig src`, `zig build check test` and the standalone
source package consumer check before publishing.
