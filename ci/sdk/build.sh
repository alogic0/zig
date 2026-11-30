#!/usr/bin/env bash
# Build from the repository containing this recipe. Work must be a fresh directory.
set -euo pipefail
work=$(realpath -m "${1:?usage: build.sh WORK PREFIX GNU_AS}")
sdk=$(realpath -m "${2:?missing installation prefix}")
assembler=$(realpath "${3:?missing GNU assembler}")
bootstrap=$(realpath "${BOOTSTRAP_ZIG:?set BOOTSTRAP_ZIG to the G2.1 bin/zig}")
cd "$(dirname "$0")/../.."
read -r backend_rev < ci/sdk/backend.rev
test "$("$bootstrap" version)" = 0.17.0
mkdir -p "$work"
git init -q "$work/z-llvm"
git -C "$work/z-llvm" fetch -q --depth=1 https://github.com/alogic0/z-llvm.git "$backend_rev"
git -C "$work/z-llvm" checkout -q --detach "$backend_rev"
test "$(git -C "$work/z-llvm" rev-parse HEAD)" = "$backend_rev"
test -z "$(git -C "$work/z-llvm" status --porcelain)"
unset ZIG_LIB_DIR
"$bootstrap" build-exe "$work/z-llvm/src/main.zig" \
  -OReleaseFast -mcpu=baseline -fstrip -fno-llvm "-femit-bin=$work/z_llvm"
ZIG_LIB_DIR="$PWD/lib" "$bootstrap" build -p "$sdk" -j2 \
  -Dtarget=x86_64-linux-gnu -Dcpu=baseline -Doptimize=ReleaseFast -Dstrip=true \
  -Ddev=full -Dversion-string=0.17.0 -Denable-llvm=false -Duse-llvm=false \
  -Dflat=false -Dno-lib=false -Dno-langref=true -Dzllvm-c-frontend=true \
  "-Dzllvm-c-provider=$work/z_llvm" "-Dzllvm-c-assembler=$assembler"
for tool in zig aro-llvm z_llvm as; do test -x "$sdk/bin/$tool"; done
cmp "$work/z_llvm" "$sdk/bin/z_llvm"
cmp "$assembler" "$sdk/bin/as"
