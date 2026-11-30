#!/usr/bin/env bash
# Assemble the four-tool SDK and its corresponding sources. WORK follows build.sh.
set -euo pipefail
sdk=$(realpath "${1:?usage: package.sh SDK BUILD_WORK ASSEMBLER_WORK NEW_OUTPUT}")
build=$(realpath "${2:?missing build directory}")
assembler=$(realpath "${3:?missing assembler directory}")
assets=$(realpath -m "${4:?missing output directory}")
root=$(cd "$(dirname "$0")/../.." && pwd)
driver_rev=$(git -C "$root" rev-parse HEAD)
backend_rev=$(git -C "$build/z-llvm" rev-parse HEAD)
test "$backend_rev" = "$(cat "$root/ci/sdk/backend.rev")"
cmp "$build/z_llvm" "$sdk/bin/z_llvm"
cmp "$assembler/as" "$sdk/bin/as"
mkdir "$assets"
mkdir -p "$sdk/share/licenses/"{zig,z_llvm,gnu-as}
cp "$root/LICENSE" "$sdk/share/licenses/zig/"
cp "$build/z-llvm/LICENSE" "$sdk/share/licenses/z_llvm/"
cp "$assembler"/licenses/* "$root/ci/sdk/assembler.sh" "$sdk/share/licenses/gnu-as/"
printf 'zig %s\nz_llvm %s\nseed sdk-0.17.0-g2.1\ngnu-as binutils-source_2.42-4ubuntu2.11\n' \
    "$driver_rev" "$backend_rev" > "$sdk/PROVENANCE.txt"
(cd "$sdk" && sha256sum bin/{zig,aro-llvm,z_llvm,as} lib/zig/prebuilt/compiler_rt/{*.key,*/inputs,*/libcompiler_rt.a} > BINARIES.sha256)
cp "$sdk/PROVENANCE.txt" "$sdk/BINARIES.sha256" "$assets/"
archive="zig-zllvm-${driver_rev:0:12}-x86_64-linux.tar.zst"
tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -C "$sdk" -cf - . | zstd -q -6 -T1 -o "$assets/$archive"
git -C "$root" archive --prefix=zig-source/ "$driver_rev" | zstd -q -6 -T1 -o "$assets/zig-source.tar.zst"
git -C "$build/z-llvm" archive --prefix=z_llvm-source/ "$backend_rev" | zstd -q -6 -T1 -o "$assets/z_llvm-source.tar.zst"
cp "$assembler/binutils-source_2.42-4ubuntu2.11_all.deb" "$assets/"
(cd "$assets" && sha256sum -- *.tar.zst *.deb PROVENANCE.txt BINARIES.sha256 > SHA256SUMS && sha256sum -c SHA256SUMS)
