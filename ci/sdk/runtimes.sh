#!/usr/bin/env bash
# Generate the two compiler_rt variants, or verify their selection after relocation.
set -euo pipefail
action=${1:?usage: runtimes.sh install|verify SDK FRESH_WORK}
case "$action" in install|verify) ;; *) exit 2 ;; esac
sdk=$(realpath "${2:?missing SDK}")
work=$(realpath -m "${3:?missing work directory}")
root=$(cd "$(dirname "$0")/../.." && pwd)
variants="$sdk/lib/zig/prebuilt/compiler_rt"
mkdir "$work"
cd "$work"
unset ZIG_LIB_DIR
if [[ $action == install ]]; then
    mkdir -p "$variants"
    "$sdk/bin/zig" build-exe -OReleaseFast -fno-llvm "$root/tools/pack_c_runtime.zig" -femit-bin=pack
fi
shopt -s nullglob
for mode in plain stripped; do
    flags=()
    if [[ $mode == stripped ]]; then flags=(-target x86_64-linux-gnu --sysroot=/ -O0 -g0 -fno-sanitize=undefined); fi
    global="$work/$mode/global"
    mkdir "$mode"
    ZIG_LOCAL_CACHE_DIR="$work/$mode/local" ZIG_GLOBAL_CACHE_DIR="$global" \
        "$sdk/bin/zig" cc -v "${flags[@]}" "$root/ci/sdk/runtime-check.c" -o "$mode/check" 2> "$mode/build.log" || { cat "$mode/build.log" >&2; exit 1; }
    "./$mode/check"
    if [[ $action == verify ]]; then
        read -r key < "$variants/$mode.key"
        grep -Fx "zig: using installed compiler runtime $variants/$key/libcompiler_rt.a" "$mode/build.log"
        continue
    fi
    archives=("$global"/o/*/libcompiler_rt.a)
    test "${#archives[@]}" -eq 1
    matches=0
    for manifest in "$global"/h/????????????????????????????????; do
        key=${manifest##*/}
        if ./pack "$sdk/bin/zig" "$manifest" "${archives[0]}" > "$mode/$key.inputs" 2> "$mode/$key.log"; then
            mkdir "$variants/$key"
            install -m644 "$mode/$key.inputs" "$variants/$key/inputs"
            install -m644 "${archives[0]}" "$variants/$key/libcompiler_rt.a"
            printf '%s\n' "$key" > "$variants/$mode.key"
            matches=$((matches+1))
        fi
    done
    test "$matches" -eq 1 || { echo "Expected one $mode compiler_rt manifest, got $matches" >&2; exit 1; }
done
