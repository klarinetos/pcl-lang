#!/bin/bash
# Run in an MSYS2 UCRT64 shell. Completes the Windows package in <dir> so that
# pclc.exe needs no MinGW installed:
#   <dir>/mingw          assembler, linker and libraries, with their licenses
#   <dir>/libpclrt-win.a the runtime, built with that same toolchain
#   <sources>/           the source archive of every MSYS2 package copied from,
#                        which the GPL requires us to offer with the binaries
set -Eeuo pipefail
trap 'echo "bundle_mingw.sh failed at line $LINENO: $BASH_COMMAND"' ERR
dir=$1
sources=$2
root=/ucrt64
dest=$dir/mingw
triple=$($root/bin/gcc -dumpmachine)
version=$($root/bin/gcc -dumpversion)
used=$(mktemp)

# copy <file under $root> <directory under $dest>
copy() {
  mkdir -p "$dest/$2"
  cp "$1" "$dest/$2/"
  echo "$1" >> "$used"
}

# Where gcc keeps its linker wrapper differs between builds, so ask it.
shopt -s nullglob
collect2=$(cygpath -u "$("$root/bin/gcc" -print-prog-name=collect2)")
[[ $collect2 == */* ]] || collect2=$collect2.exe
[ -f "$collect2" ] || collect2=$collect2.exe
libexec=$(cd "$(dirname "$collect2")" && pwd)
libexec=${libexec#"$root/"}
echo "collect2 is in $libexec"
programs=("$root/bin/gcc.exe" "$root/bin/as.exe" "$root/bin/ld.exe"
  "$collect2" "$root/$libexec"/*.dll)
copy "$root/bin/gcc.exe" bin
for tool in as ld; do
  copy "$root/bin/$tool.exe" bin
  copy "$root/bin/$tool.exe" "$triple/bin"
done
copy "$collect2" "$libexec"
for f in "$root/$libexec"/*.dll; do copy "$f" "$libexec"; done

# The DLLs those programs load, next to each of them.
for f in $(for p in "${programs[@]}"; do ldd "$p"; done | awk '{print $3}' | grep "^$root/bin/" | sort -u); do
  copy "$f" bin
  copy "$f" "$triple/bin"
  copy "$f" "$libexec"
done

# Startup files and libraries: GCC's own, the C runtime's and winpthreads'.
for f in "$root/lib/gcc/$triple/$version"/*.[ao]; do
  case $(basename "$f") in
    libstdc++* | libsupc++* | libgfortran* | libgomp*) ;;
    *) copy "$f" "lib/gcc/$triple/$version" ;;
  esac
done
crt=$(pacman -Qqo "$root/lib/crt2.o")
pthreads=$(pacman -Qqo "$root/lib/libpthread.a")
for f in $(pacman -Qlq "$crt" "$pthreads" | grep -E "^$root/lib/[^/]+\.[ao]$"); do
  copy "$f" "$triple/lib"
done

# gcc links this into every program; it comes from a package of its own.
copy "$root/lib/default-manifest.o" "$triple/lib"

# Our runtime, compiled against the headers that match those libraries.
"$root/bin/gcc" -O2 -c -o pclrt-win.o runtime/pclrt.c
rm -f "$dir"/libpclrt*.a
"$root/bin/ar" rcs "$dir/libpclrt-win.a" pclrt-win.o

# Licenses and sources of every package something was copied from.
mkdir -p "$sources" "$dest/licenses"
packages=$( (xargs pacman -Qqo < "$used"; pacman -Qqo "$root/lib/gcc/$triple/$version/libgcc.a") | sort -u)
{
  echo "The files here are unmodified parts of these MSYS2 packages. They are free"
  echo "software under their own licenses (see licenses/), not part of pclc."
  echo "The source archives named below are in windows-toolchain-sources.tar,"
  echo "attached to the same GitHub release as this download."
  echo
} > "$dest/SOURCES.txt"
# GCC's license texts ship with its runtime library package.
for package in $packages $(pacman -Qq | grep -E -- '-(gcc-libs|libgcc)$'); do
  files=$(pacman -Qlq "$package" | grep -E "^$root/share/licenses/.*[^/]$" || true)
  [ -n "$files" ] || echo "note: $package installs no license file"
  for f in $files; do
    target=$dest/licenses/${f#"$root/share/licenses/"}
    mkdir -p "$(dirname "$target")"
    cp "$f" "$target"
  done
done
for package in $packages; do
  full=$(pacman -Q "$package" | awk '{print $2}')
  base=$(awk '/^%BASE%$/ {getline; print; exit}' "/var/lib/pacman/local/$package-$full/desc")
  archive=$base-${full/:/\~}.src.tar.zst
  echo "$package $full: $archive" >> "$dest/SOURCES.txt"
  [ -f "$sources/$archive" ] ||
    curl -fsSL --retry 3 -o "$sources/$archive" "https://repo.msys2.org/mingw/sources/$archive"
done

# Refuse to produce a package without the texts we are obliged to include.
for required in 'COPYING3*' 'COPYING.RUNTIME*'; do
  [ -n "$(find "$dest/licenses" -iname "$required")" ] || { echo "missing license: $required"; exit 1; }
done
cat "$dest/SOURCES.txt"
find "$dest/licenses" -type f
du -sh "$dest" "$sources"
rm -f pclrt-win.o "$used"
