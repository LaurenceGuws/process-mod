#!/usr/bin/env bash
# Assemble a standalone Zig package from pinned, independently released inputs.
set -euo pipefail

if [[ $# -lt 3 || $# -gt 4 ]]; then
    echo 'usage: tools/package-bundle.sh ABS_OUTPUT_DIR ABS_WALKER_ARCHIVE ABS_FLEET_CLIENT_ARCHIVE [--qualification]' >&2
    exit 2
fi
for argument in "$1" "$2" "$3"; do
    [[ "$argument" == /* ]] || { echo 'all paths must be absolute' >&2; exit 2; }
done
if [[ $# -eq 4 && "$4" != '--qualification' ]]; then
    echo 'unknown packaging option' >&2
    exit 2
fi

repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
out=$1
walker_archive=$2
fleet_archive=$3
[[ -d "$out" && -f "$walker_archive" && -f "$fleet_archive" ]] || {
    echo 'output directory and both dependency archives must exist' >&2
    exit 2
}

# These are source-owned pins, not names guessed from the current sibling checkout.
walker_sha=c0925ebfa8ff84c209dd78898396865bbaaf93fab0fecc1078bcc62deac2ba37
walker_hash=walker-0.3.0-XRiEnOXtAQBqvYqz6gCduKhtxZi3B9GhW1j8rKJRkLyF
fleet_sha=747074510fa02cb6015014dfae7b83dae7e39c4365b5c2d40ab4502e5e21dc80
fleet_hash=fleet_client-0.1.0-MTYeV2HgAABnA6HsA8UocbeP-vegmlqnarsHou7s4GT8
[[ "$(sha256sum "$walker_archive" | cut -d' ' -f1)" == "$walker_sha" ]] || {
    echo 'Walker archive does not match source pin' >&2; exit 2;
}
[[ "$(sha256sum "$fleet_archive" | cut -d' ' -f1)" == "$fleet_sha" ]] || {
    echo 'Fleet client archive does not match source pin' >&2; exit 2;
}
[[ "$(zig fetch "$walker_archive")" == "$walker_hash" ]] || {
    echo 'Walker Zig package hash mismatch' >&2; exit 2;
}
[[ "$(zig fetch "$fleet_archive")" == "$fleet_hash" ]] || {
    echo 'Fleet client Zig package hash mismatch' >&2; exit 2;
}

version=$(sed -n 's/.*\.version = "\([^"]*\)".*/\1/p' "$repo/build.zig.zon")
[[ "$version" =~ ^[0-9A-Za-z.+-]+$ ]] || { echo 'invalid package version' >&2; exit 2; }
source_state=clean
if [[ -n "$(git -C "$repo" status --porcelain -- build.zig build.zig.zon src tools README.md AGENTS.md LICENSE)" ]]; then
    source_state=dirty-qualification
    [[ "${4:-}" == '--qualification' ]] || {
        echo 'source is unclean; use --qualification for private evidence' >&2; exit 2;
    }
fi
archive="$out/workstation_tools-$version.tar.gz"
[[ ! -e "$archive" && ! -L "$archive" ]] || {
    echo 'refusing to replace an existing package' >&2; exit 2;
}

stage=$(mktemp -d "$out/.workstation_tools-$version.XXXXXXXX")
temp=$(mktemp "$out/.workstation_tools-$version.XXXXXXXX.tar.gz")
cleanup() { rm -rf -- "$stage"; rm -f -- "$temp"; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

cp -a "$repo/build.zig" "$repo/build.zig.zon" "$repo/.zigversion" \
    "$repo/.zig-audit.json" "$repo/AGENTS.md" "$repo/LICENSE" "$repo/README.md" "$repo/src" "$repo/tools" "$stage/"
mkdir -p "$stage/deps/walker" "$stage/deps/fleet_client"
tar -xzf "$walker_archive" -C "$stage/deps/walker"
tar -xzf "$fleet_archive" -C "$stage/deps/fleet_client"
if [[ -n "$(find "$stage" -type l -print -quit)" ]]; then
    echo 'package contains a symbolic link; refusing an external path dependency' >&2
    exit 2
fi

# Only the assembled package uses enclosed paths. The canonical source tree
# continues to use sibling checkouts while developing each independent module.
sed -i \
    -e 's@\.path = "../walker"@.path = "deps/walker"@' \
    -e 's@\.path = "../fleet/client"@.path = "deps/fleet_client"@' \
    -e 's@"src", "tools",@"src", "tools", "deps",@' \
    "$stage/build.zig.zon"
if rg -q '\.path = "\.\./' "$stage/build.zig.zon" || ! rg -q '"deps"' "$stage/build.zig.zon"; then
    echo 'packaged manifest still has workspace paths or lacks bundled dependencies' >&2
    exit 2
fi
find "$stage" -type d -exec chmod 0755 {} +
find "$stage" -type f -exec chmod 0644 {} +
tar -C "$stage" --sort=name --mtime='@0' --owner=0 --group=0 \
    --numeric-owner --format=ustar -cf - . | gzip -n -9 > "$temp"
tar -tzf "$temp" >/dev/null
package_hash=$(zig fetch "$temp")
ln -- "$temp" "$archive" || { echo 'package already published; refusing replacement' >&2; exit 2; }

printf 'package=workstation_tools-%s\n' "$version"
printf 'source_commit=%s\n' "$(git -C "$repo" rev-parse HEAD)"
printf 'source_state=%s\n' "$source_state"
printf 'walker_sha256=%s\n' "$walker_sha"
printf 'fleet_client_sha256=%s\n' "$fleet_sha"
printf 'archive=%s\n' "$archive"
sha256sum "$archive"
printf 'zig_hash=%s\n' "$package_hash"
