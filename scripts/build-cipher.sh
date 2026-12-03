#!/bin/bash
set -euo pipefail
# Build SQLCipher with Apple's system crypto provider for Still's deployment target.
arch="$1"
version=4.20.0
sha=38705f51b61ac0636a5fd064f9a77fafabc7227b2aa2513f1b14c8bb1102affc
dir="$PWD/build/cipher-$version-$arch"
mkdir -p "$dir"
cd "$dir"
if [[ -f libStillCipher.a && -f sqlite3.h && -f LICENSE.md ]]; then exit 0; fi
if [[ ! -f source.tar.gz ]]; then
    curl --fail --silent --show-error --location --retry 2 "https://codeload.github.com/sqlcipher/sqlcipher/tar.gz/refs/tags/v$version" -o source.download
    mv source.download source.tar.gz
fi
printf '%s  source.tar.gz\n' "$sha" | shasum -a 256 -c -
tar -xzf source.tar.gz
cd "sqlcipher-$version"
./configure --with-tempstore=yes --enable-fts5 --disable-shared
make sqlite3.c
/usr/bin/clang -arch "$arch" -mmacosx-version-min=14.0 -O2 -fvisibility=hidden \
    -DSQLITE_HAS_CODEC -DSQLCIPHER_CRYPTO_CC -DSQLITE_TEMP_STORE=2 -DSQLITE_ENABLE_FTS5 \
    -DSQLITE_EXTRA_INIT=sqlcipher_extra_init -DSQLITE_EXTRA_SHUTDOWN=sqlcipher_extra_shutdown \
    -c sqlite3.c -o "$dir/cipher.o"
cp sqlite3.h LICENSE.md "$dir/"
/usr/bin/ar rcs "$dir/libStillCipher.a.tmp" "$dir/cipher.o"
mv "$dir/libStillCipher.a.tmp" "$dir/libStillCipher.a"
