#!/usr/bin/env bash
# Build the static assembler; keep its exact source and licenses with the release.
set -euo pipefail
work=$(realpath -m "${1:?usage: assembler.sh FRESH_WORK}")
mkdir "$work"
cd "$work"
package=binutils-source_2.42-4ubuntu2.11_all.deb
url=https://snapshot.ubuntu.com/ubuntu/20261128T000000Z/pool/universe/b/binutils
curl -fsSL --retry 3 "$url/$package" -o "$package"
printf '%s  %s\n' 053866b9a14ab6793aa2dc2fe78ec2121f4072a3a08f63e7f5a888c8b608183c "$package" | sha256sum -c -
dpkg-deb -x "$package" package
mkdir src build licenses
tar -xf package/usr/src/binutils/binutils-*.tar.* --strip-components=1 -C src
cp src/COPYING src/COPYING3 src/COPYING.LIB src/COPYING3.LIB package/usr/share/doc/binutils-source/copyright licenses/
cd build
CC=gcc CFLAGS='-O2 -g0' LDFLAGS=-static MAKEINFO=true ../src/configure \
    --target=x86_64-linux-gnu --disable-x86-used-note --disable-shared --enable-static \
    --disable-nls --disable-werror --disable-gdb --disable-gprof --disable-gprofng \
    --disable-gold --disable-ld --disable-sim --disable-libctf --disable-debuginfod --without-zstd
make -j2 all-gas MAKEINFO=true
mv gas/as-new gas/as-before-static-relink
make -C gas as-new LDFLAGS=-all-static
install -m755 gas/as-new "$work/as"
strip "$work/as"
readelf -lWd "$work/as" > "$work/as.elf"
if grep -Eq 'INTERP|\(NEEDED\)' "$work/as.elf"; then echo 'GNU as has dynamic dependencies' >&2; exit 1; fi
