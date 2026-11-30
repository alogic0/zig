#!/usr/bin/env bash
set -euo pipefail
sdk=$(realpath "${1:?usage: smoke.sh SDK FRESH_WORK [--archive]}")
work=$(realpath -m "${2:?missing work directory}")
case ${3-} in ''|--archive) ;; *) exit 2 ;; esac
mkdir "$work"
cd "$work"
unset ZIG_LIB_DIR
export ZIG_LOCAL_CACHE_DIR="$work/local" ZIG_GLOBAL_CACHE_DIR="$work/global"
printf 'hello\n' > expected
printf '%s\n' '#include <stdio.h>' 'int main(void) { return puts("hello") < 0; }' > hello.c
"$sdk/bin/zig" cc hello.c -o hello-c
./hello-c > c.stdout
cmp expected c.stdout

printf '%s\n' 'const std = @import("std");' 'pub fn main() void { std.debug.print("hello\n", .{}); }' > hello.zig
"$sdk/bin/zig" build-exe hello.zig -O ReleaseFast -target x86_64-linux-gnu -mcpu=baseline \
  -fllvm -fno-libllvm -fno-lld --zllvm-object-provider "$sdk/bin/z_llvm" -femit-bin=hello-zig
./hello-zig > zig.stdout 2> zig.stderr
test ! -s zig.stdout
cmp expected zig.stderr

if [[ ${3-} == --archive ]]; then
    "$sdk/bin/zig" cc -target x86_64-linux-musl -static hello.c -o hello-musl
    readelf -lWd hello-musl > musl.elf
    if grep -Eq 'INTERP|\(NEEDED\)' musl.elf; then echo 'musl hello requires a dynamic loader' >&2; exit 1; fi
    ./hello-musl > musl.stdout
    cmp expected musl.stdout
fi
