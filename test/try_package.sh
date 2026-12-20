#!/bin/bash
# try_package.sh <unpacked package>: compile and run the programs in test/
# with the pclc from a release package, as a user would.
set -euo pipefail
package=$1
tests=$PWD/test
cd "$package"
for p in "$tests"/*.pcl "$tests"/extra/*.pcl; do
  base=${p%.pcl}
  input=$base.input
  [ -f "$input" ] || input=/dev/null
  cp "$p" t.pcl
  ./pclc -o t.exe t.pcl
  ./t.exe < "$input" | tr -d '\r' | cmp - <(tr -d '\r' < "$base.result")
  echo "ok ${p#"$tests"/}"
done
