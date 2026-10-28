#!/usr/bin/env bash
# Prove an external app imports a package without Fleet/Walker source siblings.
set -euo pipefail

if [[ $# -ne 2 || "$1" != /* || "$2" != /* ]]; then
    echo 'usage: tools/test-bundle.sh ABS_WORKSTATION_ARCHIVE ABS_NEW_EVIDENCE_DIR' >&2
    exit 2
fi
archive=$1
evidence=$2
[[ -f "$archive" && ! -e "$evidence" ]] || {
    echo 'archive must exist and evidence directory must be fresh' >&2; exit 2;
}
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
mkdir "$evidence"
cp "$repo/tools/qualification/consumer/"* "$evidence/"
(
    cd "$evidence"
    zig fetch --save=workstation_tools "$archive"
    zig build check --summary all
)
printf 'archive_sha256=' && sha256sum "$archive"
printf 'zig_hash=%s\n' "$(zig fetch "$archive")"
printf 'external_consumer=PASS\n'
