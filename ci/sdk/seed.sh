#!/usr/bin/env bash
# Extract the published G2.1 build compiler into a new directory.
set -euo pipefail
seed=${1:?usage: seed.sh DESTINATION}
mkdir "$seed"
archive=zig-z_llvm-0.17.0-g2.1-x86_64-linux-gnu.tar.zst
curl -fsSL --retry 3 "https://github.com/alogic0/z-llvm/releases/download/sdk-0.17.0-g2.1/$archive" -o "$seed/$archive"
(cd "$seed" && sha256sum -c - <<SUM
b47594d8a121979620b484d1982331125e414543f20175d5e5e2981aa81409d6  $archive
SUM
tar --zstd -xf "$archive"
rm -- "$archive"
sha256sum -c - <<'SUM'
f8b24bfd4613325a9b25abd6d912c6174ae3d341a3d1722bdf835cd7f66f39f4  bin/zig
SUM
)
test "$("$seed/bin/zig" version)" = 0.17.0
