# Bounded process module

A small Linux Zig module for synchronous, bounded subprocess I/O. It borrows
an application-owned argv, cwd, input, environment and deadline, and returns
owned stdout/stderr buffers and the observed completion outcome. The caller
owns policy and must release the result. No persistent workloads or tool
schemas live here.

The module uses Zig standard-library spawning and I/O, with an exact child pidfd
and a whole-process-group timeout cleanup path. One absolute deadline covers
both the streams and the final wait. A timed-out operation does not report a
successful exit; output truncation is explicit. The caller specifies an
independently bounded stdout and stderr budget.

Public module name: `process`. Use `runBounded` for bounded synchronous I/O
or `Child` for exact direct-child ownership. `Child.AtomicInvocation` prepares
an explicit execve invocation before the caller validates its own cgroup
descriptor. Atomic admission borrows that descriptor; the module owns no
cgroup creation, resource policy, descendant management or scheduling.

```sh
zig build check
zig build test
```

For a standalone source package from the clean selected commit:

```sh
bash tools/package-bundle.sh ABS_NEW_OUTPUT_DIR
bash tools/test-bundle.sh ABS_ARCHIVE ABS_NEW_EVIDENCE_DIR
```

The package has no external Zig dependencies. Source package identity: `process_mod` (repository `process-mod`).
