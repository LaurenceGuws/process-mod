# Bounded process module

A small Linux Zig module for synchronous, bounded subprocess I/O. It borrows
an application-owned argv, cwd, input, environment and deadline, and returns
owned stdout/stderr buffers and the observed completion outcome. The caller
owns policy and must release the result. No persistent workloads or tool
schemas live here.

The module uses Zig standard-library spawning and I/O, with a private pidfd
and a whole-process-group timeout cleanup path. One absolute deadline covers
both the streams and the final wait. A timed-out operation does not report a
successful exit; output truncation is explicit. The caller specifies an
independently bounded stdout and stderr budget.

Public module name: `process`. Public operation: `runBounded`.

```sh
zig build check
zig build test
```

For a standalone source package from the clean selected commit:

```sh
bash tools/package-bundle.sh ABS_NEW_OUTPUT_DIR
bash tools/test-bundle.sh ABS_ARCHIVE ABS_NEW_EVIDENCE_DIR
```

The package has no external Zig dependencies. The existing repository and
package identity are retained until the coordinated naming migration.
