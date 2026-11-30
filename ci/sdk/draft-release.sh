#!/usr/bin/env bash
# Explicit promotion. Upload the qualified assets to a draft on an existing SDK tag.
set -euo pipefail
tag=${1:?usage: draft-release.sh SDK_TAG ASSETS QUALIFICATION_EVIDENCE}
assets=$(realpath "${2:?missing assets directory}")
evidence=$(realpath "${3:?missing completed qualification evidence}")
[[ $tag == sdk-* ]]
git check-ref-format "refs/tags/$tag"
jqz -e 'assert(.status=="finished" and .actual_returncode==0 and .returncode==0,.)' "$evidence/qualify.json"
cd "$assets"
sha256sum --strict -c "$evidence/qualified-assets.txt"
sha256sum --strict -c SHA256SUMS
read -r key driver_rev < PROVENANCE.txt
test "$key" = zig
test "$(gh api "repos/alogic0/zig/commits/$tag" --jq .sha)" = "$driver_rev"
archive="zig-zllvm-${driver_rev:0:12}-x86_64-linux.tar.zst"
gh release create "$tag" --repo alogic0/zig --verify-tag --draft --title "$tag" \
    --notes "x86-64 Linux SDK, built from $driver_rev and qualified with the 17 distribution gates." \
    "$archive" SHA256SUMS PROVENANCE.txt BINARIES.sha256 zig-source.tar.zst z_llvm-source.tar.zst binutils-source_2.42-4ubuntu2.11_all.deb
