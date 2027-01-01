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

Use `launch` when an existing supervisor owns the successful direct PID.
The caller supplies exact argv, environment, cwd and the lookup PATH (which
can differ from the child environment). Native Linux setup installs read-only
and write-only /dev/null for stdin/stdout, inherits stderr, and optionally
duplicates one borrowed descriptor to fd 3. Every other private descriptor
is closed before exec. The child has its own process group, an empty signal
mask and default TERM/INT/HUP/QUIT dispositions. The caller serializes reaping;
a reported setup/exec refusal has already been reaped. A successful receipt
does not prove the child survived an external signal racing exec.

```sh
zig build check
zig build test
```

`check` compiles the tests and audits source with Bash and ripgrep. Git
checkouts also require Git and zig-audit. Run `test` to execute the tests.

For a standalone source package from the clean selected commit, provide
an existing output directory and a fresh evidence path:

```sh
bash tools/package-bundle.sh ABS_OUTPUT_DIR
bash tools/test-bundle.sh ABS_ARCHIVE ABS_NEW_EVIDENCE_DIR
```

The package has no external Zig dependencies. Source package identity: `process_mod` (repository `process-mod`).
