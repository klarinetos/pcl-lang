#!/bin/bash
# make_deb.sh <version> <output.deb>: package the built pclc for Debian and
# Ubuntu. "apt install ./file.deb" then fetches gcc automatically.
set -euo pipefail
version=$1
output=$2
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
chmod 755 "$root"

# pclc looks for its runtime library next to itself, so both go in one
# directory, with a link on the PATH.
install -d "$root/usr/lib/pclc" "$root/usr/bin" "$root/usr/share/doc/pclc" "$root/DEBIAN"
install -m 755 pclc "$root/usr/lib/pclc/"
install -m 644 libpclrt*.a "$root/usr/lib/pclc/"
ln -s ../lib/pclc/pclc "$root/usr/bin/pclc"
install -m 644 LICENSE "$root/usr/share/doc/pclc/copyright"

cat > "$root/DEBIAN/control" <<EOF
Package: pclc
Version: $version
Architecture: $(dpkg --print-architecture)
Maintainer: klarinetos <klarinetos@users.noreply.github.com>
Depends: libc6 (>= 2.35), libc6-dev, gcc
Suggests: gcc-mingw-w64-x86-64
Section: devel
Priority: optional
Homepage: https://github.com/klarinetos/pcl-lang
Description: compiler for the PCL programming language
 Compiles PCL, a Pascal-like teaching language, to native executables.
EOF
dpkg-deb --root-owner-group --build "$root" "$output"
