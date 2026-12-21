#!/bin/bash
# "make test": compile every test program with pclc, run it, and compare its
# output with the matching .result file (input comes from .input, if any).
# Each program runs twice: as is, and with -O (through LLVM) when LLVM's opt
# and llc are installed.
#
# The course's own test programs are downloaded once into test/ntua/, which
# git ignores: they are not ours to commit. Delete that folder to re-download.
cd "$(dirname "$0")/.." || exit 1
ROOT=$PWD
COURSE=test/ntua
URL=https://github.com/kostis/ntua_compilers

download_failed=0
# The marker is written only after a complete download. (Renaming a finished
# download into place can fail on a Windows drive under WSL.)
if [ ! -f "$COURSE/.complete" ]; then
  echo "Downloading the course tests from $URL ..."
  rm -rf "$COURSE"
  if git clone -q --depth 1 -c core.autocrlf=false "$URL" "$COURSE"; then
    touch "$COURSE/.complete"
  else
    download_failed=1
  fi
fi

# macOS has no "timeout" command.
if ! command -v timeout > /dev/null; then
  timeout() { perl -e 'alarm shift; exec @ARGV' "$@"; }
  export -f timeout
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
# On Windows, pclc.exe cannot open the shell's /tmp/... paths.
if command -v cygpath > /dev/null; then
  WORK=$(cygpath -m "$WORK")
fi
export ROOT WORK

# Where symlinks are unsupported, git checks them out as files holding the path.
resolve() {
  local f=$1
  while [ -f "$f" ] && [ "$(wc -l < "$f")" -eq 0 ] && head -c 3 "$f" | grep -q '^\.\./'; do
    f="$(dirname "$f")/$(cat "$f")"
  done
  echo "$f"
}

# Programs whose expected output differs only in how reals are printed,
# which the language spec does not fix. (None since writeReal adds ".0" to
# whole numbers.)
KNOWN=""
export KNOWN

# run_one <program> [-O]: with -O, the program goes through LLVM (Phase 5).
run_one() {
  local src=$1 flags=$2 base=${1%.pcl} name dir tag
  tag=${flags:+$flags }
  name=$(basename "$base")
  dir=$(mktemp -d "$WORK/XXXXXX")
  cp "$(resolve "$src")" "$dir/$name.pcl"
  if ! timeout 60 "$ROOT/pclc" $flags -o "$dir/a.exe" "$dir/$name.pcl" > "$dir/log" 2>&1; then
    echo "FAIL $tag$src (does not compile: $(head -1 "$dir/log" | sed 's|.*/||'))"
    return
  fi
  local input result
  input=$(resolve "$base.input")
  [ -f "$input" ] || input=/dev/null
  result=$(resolve "$base.result")
  timeout 120 "$dir/a.exe" < "$input" > "$dir/out" 2> "$dir/log"
  local status=$?
  if [ $status -eq 0 ] && cmp -s <(tr -d '\r' < "$dir/out") <(tr -d '\r' < "$result"); then
    echo "PASS $tag$src"
  elif [ $status -eq 0 ] && [[ " $KNOWN " == *" $name "* ]]; then
    echo "KNOWN $tag$src (number formatting only)"
  else
    echo "FAIL $tag$src (exit status $status, or wrong output)"
  fi
}

# A program in an "erroneous" folder must be rejected with an error message,
# which is exit status 1. Any other non-zero status means pclc crashed (an
# uncaught OCaml exception exits with 2), which is not a rejection.
reject_one() {
  "$ROOT/pclc" -i < "$1" > /dev/null 2>&1
  case $? in
    0) echo "FAIL $1 (was accepted)" ;;
    1) echo "PASS $1" ;;
    *) echo "FAIL $1 (pclc crashed instead of reporting an error)" ;;
  esac
}
export -f resolve run_one reject_one

# Every program also runs with -O, which needs LLVM's opt and llc. Where
# they are missing, those runs are skipped rather than failed.
llvm=0
command -v opt > /dev/null && command -v llc > /dev/null && llvm=1

jobs=$(nproc 2>/dev/null || echo 4)
{
  ls test/*.pcl test/extra/*.pcl "$COURSE"/pcl/programs/*.pcl 2>/dev/null |
    xargs -P "$jobs" -I{} bash -c 'run_one {}'
  if [ $llvm -eq 1 ]; then
    ls test/*.pcl test/extra/*.pcl "$COURSE"/pcl/programs/*.pcl 2>/dev/null |
      xargs -P "$jobs" -I{} bash -c 'run_one {} -O'
  fi
  ls test/extra/erroneous/*.pcl "$COURSE"/pcl/programs-erroneous/*.pcl 2>/dev/null |
    xargs -P "$jobs" -I{} bash -c 'reject_one {}'
} > "$WORK/results"

grep -v '^PASS' "$WORK/results" | sort
passed=$(grep -c '^PASS' "$WORK/results")
failed=$(grep -c '^FAIL' "$WORK/results")
known=$(grep -c '^KNOWN' "$WORK/results")
echo "$passed passed, $failed failed, $known known differences"
if [ $llvm -eq 0 ]; then
  echo "LLVM (opt and llc) was not found, so the -O runs were skipped."
fi
if [ $download_failed -eq 1 ]; then
  echo "The course tests were NOT run: the download failed."
  exit 1
fi
[ "$failed" -eq 0 ] && [ "$passed" -gt 0 ]
