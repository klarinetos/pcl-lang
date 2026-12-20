#!/bin/bash
# Copies into <dir>/mingw what pclc.exe needs from the MinGW-w64 installation
# whose gcc is on the PATH: the gcc driver, assembler, linker and libraries,
# but not the C/C++ compilers or headers (pclc only assembles and links).
set -e
dest=$1/mingw
gcc=$(command -v x86_64-w64-mingw32-gcc)
bin=$(dirname "$gcc")
root=$(dirname "$bin")
triple=$("$gcc" -dumpmachine)
version=$("$gcc" -dumpversion)

mkdir -p "$dest/bin" "$dest/$triple/bin" "$dest/$triple/lib" \
  "$dest/lib/gcc/$triple/$version" "$dest/libexec/gcc/$triple/$version"
cp "$bin/gcc.exe" "$bin/as.exe" "$bin/ld.exe" "$dest/bin"
cp "$bin"/*.dll "$dest/bin" 2>/dev/null || true
for f in "$root/$triple/bin/as.exe" "$root/$triple/bin/ld.exe"; do
  [ -f "$f" ] && cp "$f" "$dest/$triple/bin"
done

# The linker wrapper and its plugin; cc1, lto1 and friends are left out.
for f in "$root/libexec/gcc/$triple/$version"/collect2.exe \
         "$root/libexec/gcc/$triple/$version"/*.dll; do
  [ -f "$f" ] && cp "$f" "$dest/libexec/gcc/$triple/$version"
done

# Startup objects and libraries (files only, so no headers or C++ trees).
for f in "$root/lib/gcc/$triple/$version"/*.{o,a}; do
  case $(basename "$f") in libstdc++*|libgfortran*|libgomp*) ;; *) cp "$f" "$dest/lib/gcc/$triple/$version" ;; esac
done
for f in "$root/$triple/lib"/*.{o,a}; do
  case $(basename "$f") in libstdc++*|libsupc++*) ;; *) [ -f "$f" ] && cp "$f" "$dest/$triple/lib" ;; esac
done

# The licenses of what we redistribute.
if [ -d "$root/licenses" ]; then cp -r "$root/licenses" "$dest"; fi
cat > "$dest/README.txt" <<EOF
These files are part of MinGW-w64 GCC $version and GNU binutils, unmodified,
included so that pclc.exe can assemble and link. They are free software under
their own licenses (mostly the GNU GPL), not part of pclc.
Sources: https://gcc.gnu.org  https://www.gnu.org/software/binutils
https://www.mingw-w64.org
EOF
du -sh "$dest"
