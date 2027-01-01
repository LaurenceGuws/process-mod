#!/usr/bin/env bash
# Assemble a standalone source package from one clean commit.
set -euo pipefail
if [[ $# != 1 || "$1" != /* || ! -d "$1" ]]; then
    echo 'usage: tools/package-bundle.sh ABS_OUTPUT_DIR' >&2
    exit 2
fi
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
out=$1
changes=$(git -C "$repo" status --porcelain)
[[ -z $changes ]] || { echo 'source is unclean' >&2; exit 2; }
version=$(sed -n 's/.*\.version = "\([^"]*\)".*/\1/p' "$repo/build.zig.zon")
[[ "$version" =~ ^[0-9A-Za-z.+-]+$ ]] || exit 2
archive="$out/process_mod-$version.tar.gz"
[[ ! -e "$archive" && ! -L "$archive" ]] || { echo 'archive exists' >&2; exit 2; }
stage=$(mktemp -d "$out/.process-source.XXXXXXXX")
temp=$(mktemp "$out/.process-source.XXXXXXXX.tar.gz")
cleanup() { rm -rf -- "$stage"; rm -f -- "$temp"; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
git -C "$repo" archive --format=tar HEAD -- build.zig build.zig.zon .zigversion .zig-audit.json AGENTS.md LICENSE README.md src tools | tar -xf - -C "$stage"
link=$(find "$stage" -type l -print -quit)
[[ -z $link ]] || exit 2
find "$stage" -type d -exec chmod 0755 {} +
find "$stage" -type f -exec chmod 0644 {} +
tar -C "$stage" --sort=name --mtime='@0' --owner=0 --group=0 --numeric-owner --format=ustar -cf - . | gzip -n -9 > "$temp"
tar -tzf "$temp" >/dev/null
package_hash=$(zig fetch "$temp")
ln -- "$temp" "$archive"
printf 'package=process_mod-%s\nsource_commit=%s\narchive=%s\n' "$version" "$(git -C "$repo" rev-parse HEAD)" "$archive"
sha256sum "$archive"
printf 'zig_hash=%s\n' "$package_hash"
