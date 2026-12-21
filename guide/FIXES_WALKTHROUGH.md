# Fixes Walkthrough (December 2026)

Explainer for a batch of correctness fixes made after an audit of the finished -O0 compiler.
Each one was a program the compiler handled wrongly. A one-time reference, not kept in sync.

## How the problems were found

`make test` was already green apart from one known difference, so the audit wrote small
programs aimed at what the course tests do not reach. Those were whole arrays reached
through a pointer, arrays of unknown size, extreme constants and high-precision reals. It
also re-read the reason each erroneous course program was rejected. Every one failed with a
real error message, but the test only checked for a non-zero exit status, so a crash would
have passed too.

| Program | Before | Now |
|---|---|---|
| `x := p^` (p : `^array [3] of integer`) | "copying an array element that is an array" | copies |
| `m[0] := m[1]` (m : `array [2] of array [3] of integer`) | same message | copies |
| `p^ := q^` (both `^array of integer`) | accepted, then an OCaml `Invalid_argument` crash | semantic error |
| `s := t` (both `var array of char` parameters) | accepted, then `Not_supported` | semantic error |
| `x := 4611686018427387904` | OCaml `Failure "int_of_string"` crash | lexical error |
| `r := 1.0e400` | OCaml `Not_found` crash | lexical error |
| `r := 3.14159265358979323` | silently became `3.14159265359` | exact |
| `"abc" := "xyz"` | `Not_supported` | compiles |
| `writeReal(2.0)` | printed `2` | prints `2.0` |

## 1. Assigning arrays of unknown size (`src/semantic.ml`)

SPEC.md §7 says every *complete* type is assignment-compatible with itself.
`assignment_compatible` checked only `actual = formal`, so two `array of t` values were
compatible. Nobody knows how many bytes such an assignment should copy, so the backend
failed in two different ways depending on the path.

The fix is in one place: `if actual = formal then is_complete formal`. The function also
checks by-reference arguments, by wrapping both sides in `TPointer` first. A pointer is
always complete, so passing an `array of char` on to a `var array of char` parameter is
still accepted, as it must be. `SAssign` now reports the incomplete left-hand side with a
message of its own, rather than the generic "not assignment-compatible".

## 2. Constants out of range (`src/lexer.mll`)

`int_of_string` raises on a number too large for an OCaml `int`, and nothing caught it, so
`pclc` died with an OCaml backtrace message and exit status 2. The lexer now uses
`int_of_string_opt` and reports "integer constant ... is out of range" with its line.

The limit is OCaml's `max_int`, 2^62 - 1, because `Ast.EInt` holds an OCaml `int`. PCL
integers are 64 bits at run time, so constants between 2^62 and 2^63 - 1 are now refused
even though the machine could hold them. Lifting that would mean carrying `Int64` through
the AST and the IR. That's not worth it for constants this size, so the README states the
limit.

`float_of_string` does not raise on `1.0e400`: it returns infinity. The IR rendered that as
the text `inf`, which the backends' `type_of` took for a variable name and then failed to
look up (`Not_found`). The lexer now rejects any real constant that is not finite.

## 3. Real constants at full precision (`src/tac.ml`)

Quadruple operands are strings, so a real constant travels from the IR to the backends as
text and is parsed back with `float_of_string`. `render_real` used `string_of_float`, which
keeps only 12 significant digits. Any constant with more digits was rounded before the
backend ever saw it.

`render_real` now tries `%.15g`, `%.16g` and `%.17g` and keeps the first that reads back as
exactly the same double. 17 digits always round-trip, and the shorter forms keep ordinary
constants readable in the `.imm` file (`0.1`, not `0.10000000000000001`). One subtlety: the
backends tell a real literal from an integer literal by whether it contains `.` or `e`.
`%g` drops the point from whole numbers, so `render_real` adds `.0` when neither appears.

## 4. Whole arrays read through an address (`src/codegen.ml`, `src/codegen_arm64.ml`)

The IR reads the value at an address with `=*, addr, -, $t`. For `x := p^` or `m[0] :=
m[1]`, that value is a whole array, and both backends refused it. Writing a whole array
through an address (`*=`) already worked, as did `:=` between two named arrays.

The fix keeps the IR as it was and gives `=*` its general meaning. When the temporary's
type is an array, the backend copies that many bytes from the address into the temporary's
own frame slot. Temporaries already get a slot the size of their type, so nothing changes
in frame layout. The `:=` or `*=` that follows then copies the temporary to its
destination, as it does for any array. On x86-64 the copy is `rep movsb`; on AArch64 it is
`memcpy`, the same as the existing array copies.

The cost is copying twice and a stack temporary the size of the array. A later
optimization pass could copy straight from source to destination.

A string literal as an assignment target (`"abc" := "xyz"`) is legal per SPEC.md §5.1:
each literal is its own writable array object. It now goes down the same path as `p^` and
`a[i]` targets, through its address.

## 5. `writeReal` and whole numbers (`runtime/pclrt.c`)

SPEC.md does not fix a format for `writeReal`. The course's tests are written by different
people and disagree: `neural_simple` expects `%g` output such as `2.72035`, while
`FO_poly_ode` expects `0.0 1.0 2.0`. `pcl_writeReal` now prints `%g` and adds `.0` when the
result has neither a point nor an exponent and the value is finite. That satisfies both
tests, plus `mean` and the local tests, so `FO_poly_ode` is no longer a known difference.
`test/extra/edge_cases.result` was regenerated; the only changes are the added `.0`s.

## 6. Tests (`test/extra/`, `test/run_tests.sh`)

- `test/extra/array_copies.pcl` covers every array copy above. It checks that the copies
  are copies, not aliases (`m[1][0] := 1` must leave `m[0]` alone). It also covers a row of
  an array of unknown length copied into a local, the high-precision constant, the
  `writeReal` cases and the largest integer constant. The expected output was checked by
  hand.
- `test/extra/erroneous/` holds four programs that must be rejected, one for each case
  above that used to crash or slip through.
- `reject_one` now requires exit status 1, which `pclc` uses for every reported error. An
  uncaught OCaml exception exits with 2, so a crash now counts as a failure rather than a
  rejection.

Result: 83 passed, 0 failed, 0 known differences. Before these fixes it was 77 passed and
1 known difference.

## What was not verified here

The ARM backend change was checked by generating assembly for every test program with
`--arm64-linux` and `--mac`. It was not assembled or run, because the machine had no
AArch64 cross-compiler. The release workflow runs `make test` natively on ARM64 Linux and
Apple Silicon, which covers it on the next push. The Windows and Intel Mac targets share
the x86-64 code and were also checked only as far as generating assembly.
