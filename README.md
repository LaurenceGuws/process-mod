# Workstation Tools

One small Zig module for bounded workstation operations. Application and transport
hosts own identities, activity, presentation and authorization. They do not own
another process supervisor.

## Operations and ownership

| Operation | Owner of execution and evidence |
| --- | --- |
| `command` | Workstation Tools admits argv, cwd, stdin and deadline; Walker's `Child` spawns and reaps the process group. |
| `shell` | Same short-child path, with an explicit history-isolated Bash login command. |
| `image_read` | Workstation Tools reads one bounded PNG/JPEG and validates its bytes. |
| `job_start` | Workstation Tools constructs immutable input; Fleet alone admits, executes and records the durable job. |
| `job_observe`, `job_read`, `job_cancel`, `job_retire` | Fleet's native client returns original lifecycle evidence and independently cursor-addressed raw streams. |

There is **no** Walker CLI client, alternate durable backend, local job registry,
saved PID authority, or second retained log. `src/support.zig`, `src/walker.zig`
and the obsolete job and policy wrappers have been removed.

`src/root.zig` exports `process`, `durable`, `image`, `tools` and `catalog`.
`catalog` owns the six transport-neutral JSON input/output schemas, early
argument admission, and conversions to the typed operations. A transport adds
only its session routing, tool descriptions, activity and native presentation.
The typed `tools.Context` borrows an explicit host root and optional Fleet socket endpoint;
Fleet absence affects only durable requests. `command` and `shell` remain useful
without a Fleet resident or elevated authority.

## Short execution

Workstation Tools builds one child environment from the embedding application's
environment and a bounded history-disabled login-shell snapshot. Hosts can pass
optional named environment markers and a bounded shell prelude. Exact argv remains
distinct from Bash text.

- stdin: at most 128 KiB, fed concurrently with output drainage;
- argv: at most 256 arguments and 32 KiB combined bytes;
- stdout and stderr: each retains at most the first 256 KiB;
- deadline: one absolute 1–300 second bound, including input, output and wait;
- containment: one process group killed on deadline or error and a single reaper.

Short children do **not** expose CPU, memory or I/O cgroup limits. Enforcing them
under an undelegated systemd service would cross a privilege boundary, so the
feature is intentionally absent rather than advertised as best-effort.

## Durable jobs

The native Fleet client (`fleet_client` 0.1.0) is a separate API from Walker's
local child primitive. The endpoint is explicit: no PATH lookup, CLI, socket
auto-discovery, or root fallback. It uses `hello`, `submit`, `observe`, `read`,
`cancel` and `retire`. Workstation Tools resolves argv[0] and cwd, constructs a
complete canonical environment, and retains the original argument vector.

The caller keeps the **complete `Ref { store, id }`**. An ID without its store
is not an authority. A lost mutation reply is an *indeterminate effect*, not a
rejection; callers observe the same Ref and must not generate another ID and
blindly retry. A recorded submit is durable intent, not proof of admission or
execution. Retirement requires exact Ref, spec hash and revision, with Fleet's
HOLD/recovery checks still authoritative.

For model tools, `job_start` returns `{ ref: {store,id}, status, view? }`;
`job_read` presents a Fleet observation alongside independently addressed text
windows, and `job_cancel` returns an explicit outcome. Both identity fields are
32-character lowercase hex. The typed API additionally exposes `jobObserve`
and `jobRetire`; retirement is deliberately not an agent-callable tool.

Fleet limits: stdin 128 KiB, job timeout 1–86400 seconds (default six hours),
per-stream retention 4 KiB–512 MiB (default 1 MiB), combined read windows
2–32768 bytes (default 24576). Requested whole-job resources are optional and
must be enforced by Fleet or rejected before child execution. The native client
returns original bytes and independent stream cursors; model-visible text
rendering is a consumer responsibility.

## Build and qualification

The exact compiler is in `.zigversion`. From this *source workspace*, sibling
Walker and Fleet client checkouts are selected in `build.zig.zon`:

    zig build check
    zig build test

`zig build check` runs the source audit, including `zig-audit` in the owning Git
checkout. The Git-specific audit is skipped when verifying an unpacked Zig
package; its compile, source checks and tests still run there.

## Self-contained package

The source manifest's `../walker` and `../fleet/client` dependencies are valid
only for coordinated development. `tools/package-bundle.sh` assembles a separate
package containing the **exact pinned Walker 0.3.0 and Fleet client 0.1.0**
sources from their independently qualified archives. Its generated manifest
refers to `deps/walker` and `deps/fleet_client` *inside the package*, never to a
consumer's sibling checkout. The package does not install either dependency or
change their independent source ownership.

To assemble and qualify privately, with absolute paths to the two accepted
dependency archives:

    bash tools/package-bundle.sh ABS_OUTPUT_DIR ABS_WALKER_ARCHIVE ABS_FLEET_CLIENT_ARCHIVE --qualification
    bash tools/test-bundle.sh ABS_OUTPUT_DIR/workstation_tools-0.5.0.tar.gz ABS_FRESH_EVIDENCE_DIR

The packager verifies both SHA-256 and Zig package hashes, normalizes archive
content, and publishes without replacing an existing filename. Its input hashes
are deliberately pinned in the script: changing a dependency requires an
explicit Workstation Tools release decision. A clean source checkout may omit
`--qualification`; a dirty source checkout cannot claim a clean release.

Another repository can then use Zig's package fetch with the archive path:

    zig fetch --save=workstation_tools /absolute/path/workstation_tools-0.5.0.tar.gz

The consumer uses `b.dependency("workstation_tools", ...).module("workstation_tools")`
and does not need the Walker or Fleet repositories beside it. A private local
archive is not a public URL or hosted release. Cross-repository qualification,
review and an attended installed Remoter cutover remain separate gates.
