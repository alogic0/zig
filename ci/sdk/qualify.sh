#!/usr/bin/env bash
# Run the pinned backend's release suite on the integration host using downloaded assets.
set -euo pipefail
assets=$(realpath "${1:?usage: qualify.sh ASSETS Z_LLVM_CHECKOUT ZIG_FIXTURE_CHECKOUT}")
repo=$(realpath "${2:?missing backend checkout}")
fixture=$(realpath "${3:?missing fixture checkout with build/stage4}")
recipe=$(realpath "$0")
if [[ ${4-} != --managed ]]; then
    batch="$repo/local-state/validations/sdk-archive-ci/batch-01"
    mkdir -p "$batch"
    run=$(mktemp -d "$batch/qualify-XXXXXXXX")
    echo 'The suite uses a private backend checkout, pinned fixture source, extracted candidate, caches and a temporary Docker image. Retain logs and archive identity. Release successful scratch after suite readback; diagnose failures.' > "$run/retention.md"
    printf 'Release qualification evidence: %s\n' "$run"
    exec "$repo/tools/run-validation" --output-root "$run" qualify --command bash "$recipe" "$assets" "$repo" "$fixture" --managed
fi

stage=${ZLLVM_RUN_ROOT:?}
work=${ZLLVM_TEMP_ROOT:?}
zigsrc=$(cd "$(dirname "$recipe")/../.." && pwd)
(cd "$assets" && sha256sum --strict -c SHA256SUMS)
driver_rev=$(git -C "$zigsrc" rev-parse --verify --end-of-options "${SDK_CANDIDATE_REV:-HEAD}^{commit}")
backend_rev=$(git -C "$zigsrc" show "$driver_rev:ci/sdk/backend.rev")
grep -Fx "zig $driver_rev" "$assets/PROVENANCE.txt"
grep -Fx "z_llvm $backend_rev" "$assets/PROVENANCE.txt"
archive="zig-zllvm-${driver_rev:0:12}-x86_64-linux.tar.zst"
mkdir "$work/sdk"
tar --zstd -xf "$assets/$archive" -C "$work/sdk"
cmp "$assets/BINARIES.sha256" "$work/sdk/BINARIES.sha256"
cmp "$assets/PROVENANCE.txt" "$work/sdk/PROVENANCE.txt"
(cd "$work/sdk" && sha256sum --strict -c BINARIES.sha256)
(cd "$assets" && sha256sum "$archive" SHA256SUMS) > "$stage/tested-assets.txt"

checkout() {
    git init -q "$3"
    git -C "$3" fetch -q --no-tags --depth=1 "$1" "$2"
    git -C "$3" checkout -q --detach "$2"
}
checkout "$repo" "$backend_rev" "$work/backend"
# shellcheck disable=SC1091
source "$work/backend/test/abi_diff/reference_identity.env"
checkout "$fixture" "$ABI_DIFF_SOURCE_REVISION" "$work/fixture"
emitter="$fixture/build/stage4"
printf '%s  %s\n' "$ABI_DIFF_REFERENCE_SHA256" "$emitter/bin/zig" | sha256sum -c -
mkdir -p "$work/backend/local-state" "$work/fixture/build/stage4"
# Several historical fixture paths are compiled into the gates. Map private
# checkouts onto those names in the container, leaving the host branches intact.
canonical=/home/oleg/prog/z_llvm
zig_fixture=/home/oleg/prog/ziglang
rel=$(realpath --relative-to="$repo" "$work")
evidence=$(realpath --relative-to="$repo" "$stage")
zig=$(command -v zig)
test "$("$zig" version)" = "$(cat "$work/backend/.zigversion")"
image=$(tar -cf - --files-from=/dev/null | docker import -)
trap 'docker image rm "$image" >/dev/null' EXIT
mounts=()
for path in /usr /bin /sbin /lib /lib64 /etc/passwd /etc/group /etc/alternatives /etc/ld.so.cache /etc/os-release "$HOME/bin" "$HOME/.zig"; do
    mounts+=(--volume "$path:$path:ro")
done
mkdir -p "$work/temp"
docker run --rm --network none --read-only --cap-drop ALL --security-opt=no-new-privileges \
    --user "$(id -u):$(id -g)" --tmpfs /tmp:rw,mode=1777 "${mounts[@]}" \
    -v "$work/backend:$canonical" -v "$repo/local-state:$canonical/local-state" \
    -v "$work/fixture:$zig_fixture:ro" -v "$emitter:$zig_fixture/build/stage4:ro" \
    -v "$(dirname "$recipe")/distribution.sh:/run-distribution.sh:ro" \
    -e HOME -e "PATH=$HOME/bin:/usr/local/bin:/usr/bin:/bin" -e "ZIG=$zig" \
    -e LC_ALL=C -e TZ=UTC -e TARGET=x86_64-unknown-linux-gnu \
    -e "TMPDIR=$canonical/$rel/temp" -e "ZIG_GLOBAL_CACHE_DIR=$canonical/$rel/global" \
    -e "ZIG_LOCAL_CACHE_DIR=$canonical/$rel/local" -e "ZIG_SOURCE_DIR=$zig_fixture" \
    -e "ZIG_EMITTER=$zig_fixture/build/stage4/bin/zig" -e "ZLLVM_EXE=$canonical/$rel/sdk/bin/z_llvm" \
    -e "ZLLVM_INTEGRATED_OUTPUT_ROOT=$canonical/$evidence/integrated" \
    -e "ZLLVM_PROJECT_ROOT=$canonical" -e "ZLLVM_STORAGE_ROOT=$canonical" \
    -e "ZLLVM_TEMP_ROOT=$canonical/$rel" -e "ZLLVM_RUN_ROOT=$canonical/$evidence" \
    -e ZLLVM_NATIVE_CANARY_COMPILER_TIMEOUT_MS=1200000 -e ZLLVM_INTEGRATED_TIMEOUT_MS=43200000 \
    -w "$canonical" "$image" bash /run-distribution.sh
(cd "$assets" && sha256sum -c "$stage/tested-assets.txt" && sha256sum -c SHA256SUMS)
cp "$stage/tested-assets.txt" "$stage/qualified-assets.txt"
