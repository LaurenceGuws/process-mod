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
| `job_observe`, `job_read`, `job_cancel` | Fleet's Job client returns common Resident evidence and independently addressed rolling streams. |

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

This is an **unreleased matched-source wire-v3 candidate**, not the published
0.6.0/wire-v2 package. The deliberate cutover stops old owners and recreates fresh
state; no reference translator or old executor is retained. The manifest uses
sibling `../fleet` and `../walker` source candidates. Nothing here asserts an
installed service or released consumer has been migrated.

Workstation Tools resolves only the executable path and cwd, preserves the
original argv, and supplies a complete sorted environment and stdin to Fleet.
One Resident owns creation, execution, containment, deadlines, output and recovery.
The explicit socket has no discovery, CLI, alternate backend or root fallback.

Fleet allocates one 32-character lowercase hexadecimal **Job ID**. `job_start`
creates exactly once, then waits read-only for that exact accepted Job:

- `started`: `job_id` and `view` contain historical launch evidence, not current health;
- `failed`: `job_id` and `view` report an exact start failure and its reason;
- `pending`: `job_id` is known accepted, but launch confirmation is unfinished;
- `stopped_unconfirmed`: `job_id` and `view` show stopped without launch confirmation;
- `rejected`: `reason` is a definite pre-effect refusal;
- `uncertain`: the creation reply was lost; **no Job ID is fabricated**. Do not blindly resubmit.

`job_read` requires `job_id`; it returns one common `view` and separate rolling
stdout/stderr windows. View and windows are not an atomic snapshot. `desired`
and `revision` in the view are the same exact intent read, not a Job-state
revision. Unknown run/result fields stay null; launch and recorded bindings do
not assert current kernel health. Streams expose original-byte `oldest`, `end`,
`start`, `next`, `gap` and rendered `text`; `gap` means the requested bytes were
overwritten. No prefix log, EOF, sealed terminal record or metadata API is invented.

`job_cancel` sends the previously observed `job_id` and intent `revision` once,
then waits up to 15 seconds for whole-tree stop confirmation. `stopped` confirms
current tree absence; `pending` returns the accepted revision for observation;
`changed` means superseded, `gone` means the ID disappeared, and `uncertain`
means the reply was unusable. Never replay uncertain mutations blindly. Pass
`stop_revision` to `job_read` to obtain a separate `stop_status` observation;
it is not an event history or an atomic snapshot with the output windows. Full
u64 revisions remain exact. Operator removal remains Fleet's common CLI authority.

Job preparation and Fleet admission share these per-Job bounds:

- argv: 1–64 elements, no NUL. Typed preparation requires nonempty argv0 to resolve
  the executable; empty later arguments are preserved. The JSON catalog retains
  its stricter nonempty-element rule. WST also limits combined argv to 32 KiB;
  Fleet has no separate aggregate argv-byte limit. Short `command` retains its
  distinct 256-argument limit.
- complete normalized environment: 0–64 unique entries; ASCII identifier keys
  `[A-Za-z_][A-Za-z0-9_]*` of 1–128 bytes; values of 0–4096 bytes without NUL.
  Empty and multiline values are preserved. These checks apply **after** the
  existing child-environment recipe and optional markers. Invalid or excess
  entries reject the whole request locally; nothing is dropped or truncated.
- WST also bounds combined environment key/value bytes to 128 KiB and the whole
  encoded request to 128 KiB. JSON expansion can exceed that bound even when
  every individual limit fits. Fleet must additionally fit the accepted **and
  sealed** 128 KiB catalog union with other retained definitions. A locally valid
  request is not a promise of admission or capacity.

Fleet's shared admission defaults to 64 running / 128 retained or reserved Jobs.
The resident may evict eligible stopped Jobs after five minutes to admit new ones.
Timeout is 1–86400 seconds (default six hours); stdin is at most 128 KiB, also
subject to the complete 128 KiB encoded request bound. Each stream retains the
common recent 1 MiB; there is no `output_limit_bytes` override. JSON reads split a
2–32768-byte total budget (default 24576) between the two streams. Optional typed
whole-Job resources must be enforced by Fleet or rejected, never silently ignored.
Old `{store,id}` references and removed options fail admission before effects.

## Build and qualification

The exact compiler is in `.zigversion`. From this *source workspace*, sibling
Walker and Fleet client checkouts are selected in `build.zig.zon`:

    zig build check
    zig build test

`zig build check` runs the source audit, including `zig-audit` in the owning Git
checkout. The Git-specific audit is skipped when verifying an unpacked Zig
package; its compile, source checks and tests still run there.

## Package/release boundary

`tools/package-bundle.sh` pins the Walker 0.3.1 archive and the new Fleet
client 0.3.0 wire-v3 archive by both SHA-256 and Zig hash. It assembles the
Workstation Tools 0.7.0 candidate with enclosed dependencies, rather than sibling
paths. The older 0.6.0 archive remains untouched. Qualification of the complete
release graph and consumers is required before publishing or installing it.

`tools/qualification/consumer` now checks the JobId API shape, but a standalone
archive proof still requires those newly selected immutable dependency inputs.
The source gates and matched HTTP proof are not a self-contained release proof.

## Application callers

The ordinary command and shell operations retain their 256 KiB per-stream limit.
Application callers that own a bounded binary protocol can use `process.runBounded`
with independent positive stdout and stderr retention budgets, capped at 8 MiB
plus 8 KiB per stream. Oversized output remains explicitly truncated, and the
existing input, argv, deadline, and child cleanup contracts are unchanged.
