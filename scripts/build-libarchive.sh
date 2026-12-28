#!/bin/bash
# Builds libarchive with zlib, bzip2, xz (liblzma) and zstd as one static arm64 XCFramework,
# or checks the committed one (docs/adr/0010-archives-bundled-libarchive.md).
#   scripts/build-libarchive.sh [work-dir] [output-dir]   defaults: build Vendor
#   scripts/build-libarchive.sh --verify [output-dir]     default: Vendor; no network, no build
# Env: JOBS (3), DOWNLOADS (source cache, default <work-dir>/libarchive-build/downloads).
set -euo pipefail
# Fixed tools and locale; keeps the environment from leaking in a Homebrew library.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C TZ=UTC
here="$(cd "$(dirname "$0")" && pwd -P)"
root="$(dirname "$here")"
die() { echo "build-libarchive: $*" >&2; exit 1; }
min="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$here/Info.plist")"

# What the artefact was built from, so that a changed input without a new build is found, and every file of the
# artefact with its SHA-256, relative to the directory. Finder writes .DS_Store files.
hashes() {
  echo "macOS $min"
  (cd "$here" && shasum -a 256 build-libarchive.sh keep-names.patch) || return
  (cd "$1" && find CArchive.xcframework CArchive-LICENCES.txt ! -type d ! -name .DS_Store -print0 \
    | sort -z | xargs -0 shasum -a 256)
}

if [ "${1:-}" = --verify ]; then
  out="${2:-$root/Vendor}"
  [ -f "$out/CArchive.sha256" ] || die "no recorded hashes: $out/CArchive.sha256"
  # Its own step, so that a missing artefact is an error and not an empty list.
  found="$(hashes "$out")" || die "no complete artefact in $out"
  diff "$out/CArchive.sha256" <(echo "$found") \
    || die "$out does not match CArchive.sha256 (<: recorded, >: found): a file is changed, missing or extra, or an input changed without a new build"
  [ -z "$(find "$out/CArchive.xcframework" -type l)" ] || die "symbolic link in $out/CArchive.xcframework"
  echo "verified $out"
  exit 0
fi
case "${1:-}" in -*) die "unknown option $1" ;; esac

# name url sha256 licence (of what is built, from the archive's own licence file)
# xz: only liblzma is built; the GPL and LGPL tools and scripts in the archive are disabled.
# zstd: BSD-3-Clause, chosen from "BSD or GPLv2"; the MIT file divsufsort.c is part of the library.
# libarchive: COPYING. Some files are BSD-3-Clause (UC Regents) or public domain, BLAKE2 is used under
#   CC0 (from CC0, OpenSSL, Apache-2.0), and the Unicode composition table is under Unicode-3.0.
sources="
zlib-1.4 https://github.com/madler/zlib/releases/download/v1.4/zlib-1.4.tar.gz 02dd159783677a749c04adbdd02b55b8a2bcc7e054f51b76b549199a916ad584 Zlib
bzip2-1.0.8 https://sourceware.org/pub/bzip2/bzip2-1.0.8.tar.gz ab5a03176ee106d3f0fa90e381da478ddae405918153cca248e682cd0c4a2269 bzip2-1.0.6
xz-5.8.5 https://github.com/tukaani-project/xz/releases/download/v5.8.5/xz-5.8.5.tar.gz 7393bd41ebac79c9817547f27b599a55db5574978f5902453f5a9e6665fec789 0BSD
zstd-1.6.0 https://github.com/facebook/zstd/releases/download/v1.6.0/zstd-1.6.0.tar.gz 2ba599ae2a257976278e7e71e998433a387bfd18aa7b78678229fd5d84f5e9b8 BSD-3-Clause
libarchive-3.8.12 https://github.com/libarchive/libarchive/releases/download/v3.8.12/libarchive-3.8.12.tar.gz 6f7a14d9988277aa115ef9b6c83a4aaae8e0ff0aa5861ed1e743dbd81f4d7454 BSD-2-Clause
"

jobs="${JOBS:-3}"
# A folder of its own, because parts of it are deleted below.
work="${1:-$root/build}/libarchive-build"; out="${2:-$root/Vendor}"
mkdir -p "$work"
work="$(cd "$work" && pwd -P)"
dl="${DOWNLOADS:-$work/downloads}"
mkdir -p "$dl"
dl="$(cd "$dl" && pwd -P)"
src="$work/src"; prefix="$work/prefix"; pkg="$work/pkg"
rm -rf "$src" "$prefix" "$pkg"

# All archives are verified before the first one is unpacked.
while read -r name url sha licence; do
  [ -n "$name" ] || continue
  file="$dl/$name.tar.gz"
  [ -f "$file" ] || { curl -fsSL --proto '=https' --proto-redir '=https' -o "$file.part" "$url"; mv "$file.part" "$file"; }
  echo "$sha  $file" | shasum -a 256 -c - >/dev/null || die "checksum mismatch: $file"
  echo "verified $name ($licence)"
done <<< "$sources"
mkdir -p "$src" "$prefix/lib" "$prefix/include" "$pkg/Headers"
# Unpacked without the version in the directory name: the table above is the only place with versions.
while read -r name _; do
  [ -n "$name" ] || continue
  mkdir -p "$src/${name%-*}"
  tar -xzf "$dl/$name.tar.gz" -C "$src/${name%-*}" --strip-components 1
done <<< "$sources"

sdk="$(xcrun --sdk macosx --show-sdk-path)"
export CC="$(xcrun -f clang)" AR="$(xcrun -f ar)" RANLIB="$(xcrun -f ranlib)"
export SDKROOT="$sdk" MACOSX_DEPLOYMENT_TARGET="$min" ZERO_AR_DATE=1 PKG_CONFIG=/usr/bin/false
unset CPATH LIBRARY_PATH PKG_CONFIG_PATH CPPFLAGS LDFLAGS
cflags="-arch arm64 -mmacosx-version-min=$min -O2 -fPIC -fstack-protector-strong -D_FORTIFY_SOURCE=2 -ffile-prefix-map=$work=."
log() { echo "building $1 (log: $work/$1.log)"; exec 3>"$work/$1.log"; }

log zlib
(cd "$src/zlib" && CFLAGS="$cflags" ./configure --static --prefix="$prefix" && make -j"$jobs" libz.a \
  && cp libz.a "$prefix/lib/" && cp zlib.h zconf.h "$prefix/include/") >&3 2>&1
log bzip2
(cd "$src/bzip2" && make -j"$jobs" libbz2.a CC="$CC" AR="$AR" RANLIB="$RANLIB" CFLAGS="$cflags -D_FILE_OFFSET_BITS=64" \
  && cp libbz2.a "$prefix/lib/" && cp bzlib.h "$prefix/include/") >&3 2>&1
log xz
(cd "$src/xz" && CFLAGS="$cflags" ./configure --host=aarch64-apple-darwin --prefix="$prefix" --disable-shared --enable-static \
  --disable-xz --disable-xzdec --disable-lzmadec --disable-lzmainfo --disable-lzma-links --disable-scripts --disable-doc --disable-nls \
  && make -j"$jobs" && make install) >&3 2>&1
log zstd
(cd "$src/zstd/lib" && make -j"$jobs" libzstd.a CC="$CC" AR="$AR" CFLAGS="$cflags" ZSTD_LEGACY_SUPPORT=0 \
  && cp libzstd.a "$prefix/lib/" && cp zstd.h zstd_errors.h zdict.h "$prefix/include/") >&3 2>&1
# Keeps entry names as stored: without it libarchive decomposes Unicode names on Apple platforms.
patch -s -p1 -d "$src/libarchive" < "$here/keep-names.patch"
log libarchive
(cd "$src/libarchive" && CFLAGS="$cflags" CPPFLAGS="-I$prefix/include" LDFLAGS="-L$prefix/lib" \
  ./configure --host=aarch64-apple-darwin --prefix="$prefix" --disable-shared --enable-static \
  --disable-bsdtar --disable-bsdcat --disable-bsdcpio --disable-bsdunzip --disable-acl --disable-xattr \
  --with-zlib --with-bz2lib --with-lzma --with-zstd --with-iconv \
  --without-lz4 --without-lzo2 --without-libb2 --without-cng --without-mbedtls --without-nettle --without-openssl \
  --without-xml2 --without-expat \
  && make -j"$jobs" libarchive.la && cp .libs/libarchive.a "$prefix/lib/" \
  && cp libarchive/archive.h libarchive/archive_entry.h "$prefix/include/") >&3 2>&1

# Without these objects a call that would pull in a filter that runs programs (docs/security.md section 4.6) fails to link.
ar d "$prefix/lib/libarchive.a" archive_read_support_filter_program.o archive_write_add_filter_program.o filter_fork_posix.o
symbols="$(nm "$prefix/lib/libarchive.a" 2>/dev/null)" || die "cannot read the symbols of libarchive.a"
if grep -E ' U _(posix_spawnp?|v?fork|exec[lv].*|system|popen)$' <<< "$symbols"; then
  die "libarchive can run programs"
fi

for want in HAVE_LIBZ HAVE_LIBBZ2 HAVE_LIBLZMA HAVE_LIBZSTD HAVE_ICONV ARCHIVE_CRYPTO_SHA256_LIBSYSTEM; do
  grep -q "^#define $want 1" "$src/libarchive/config.h" || die "libarchive built without $want"
done

xcrun libtool -static -no_warning_for_no_symbols -o "$pkg/libCArchive.a" \
  "$prefix"/lib/{libarchive,libz,libbz2,liblzma,libzstd}.a
cp "$prefix/include/archive.h" "$prefix/include/archive_entry.h" "$pkg/Headers/"
printf '%s\n' 'module CArchive {' '  header "archive.h"' '  header "archive_entry.h"' '  link "iconv"' \
  '  export *' '}' > "$pkg/Headers/module.modulemap"
xcodebuild -create-xcframework -library "$pkg/libCArchive.a" -headers "$pkg/Headers" \
  -output "$pkg/CArchive.xcframework" >"$work/xcframework.log" 2>&1

# The licence texts that apply to what was built, taken from the unpacked sources.
rule="================================================================================"
heading() { # library [remark]: name, version and licence from the source table
  awk -v lib="$1-" -v remark="${2:-}" -v rule="$rule" \
    'index($1, lib) == 1 { printf "\n%s\n%s (%s)%s\n%s\n\n", rule, $1, $4, remark, rule }' <<< "$sources"
}
notice() { # file text: the comment blocks of the file that contain the text
  printf '\n---- %s ----\n\n' "${1#"$src"/}"
  awk -v want="$2" '
    /^\/\*/ { block = ""; inside = 1 }
    inside { block = block $0 "\n" }
    inside && /\*\// { inside = 0; if (index(block, want)) { printf "%s", block; found = 1 } }
    END { exit !found }' "$1" || die "no notice '$2' in $1"
}
la="$src/libarchive/libarchive"
{
  echo "Licences of the code in CArchive.xcframework, built from source releases by scripts/build-libarchive.sh."
  heading libarchive ", patched with scripts/keep-names.patch"
  cat "$src/libarchive/COPYING"
  printf '\n---- Copyright lines of the compiled files ----\n\n'
  ar t "$prefix/lib/libarchive.a" | sed -n 's/\.o$/.c/p' \
    | (cd "$la" && xargs grep -hi 'copyright (c)') | sed 's/^[[:space:]*]*//; s/[[:space:]]*$//' | sort -u
  for file in archive_entry.c archive_read_support_filter_compress.c archive_write_add_filter_compress.c archive_umask.c; do
    notice "$la/$file" Regents
  done
  notice "$la/xxhash.c" "Yann Collet"
  notice "$la/archive_string_composition.h" "UNICODE LICENSE"
  heading zlib
  cat "$src/zlib/LICENSE"
  heading bzip2
  cat "$src/bzip2/LICENSE"
  heading xz ", liblzma only"
  printf 'Copyright (C) The XZ Utils authors and contributors\n\n'
  cat "$src/xz/COPYING.0BSD"
  heading zstd ", library only"
  cat "$src/zstd/LICENSE"
  notice "$src/zstd/lib/dictBuilder/divsufsort.c" "Yuta Mori"
} > "$pkg/CArchive-LICENCES.txt"

# The repository is public: no local path may be in the artefact.
for path in "$work" "$root" "$HOME" /Users/; do
  if grep -rlaF -- "$path" "$pkg/CArchive.xcframework" "$pkg/CArchive-LICENCES.txt"; then
    die "the files above contain the local path $path"
  fi
done

# Only now is the earlier artefact replaced.
hashes "$pkg" > "$pkg/CArchive.sha256"
mkdir -p "$out"
rm -rf "$out/CArchive.xcframework"
cp -R "$pkg/CArchive.xcframework" "$out/"
cp "$pkg/CArchive-LICENCES.txt" "$pkg/CArchive.sha256" "$out/"
cat "$out/CArchive.sha256"
