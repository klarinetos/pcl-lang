# The Quadruples in the Course Book's Notation

Explainer for the change that made `pclc -i` and `.imm` print the notation of the course book
instead of our own opcodes. Same deal as the other walkthroughs: a one-time reference, not kept
in sync. The notation itself is in `docs/SPEC.md` §9.

## Why

The handout says the intermediate code should have "the form proposed in the book and in the
lectures", and intermediate code is worth 2.0 of the 6 units. The first version of `tac.ml` used
opcodes we had chosen ourselves (`begin_block`, `addr`, `=*`, `*=`, `par x, CV|REF`, `$L3` jump
targets). Nobody had checked them against the course.

A teammate had already written the notation up and made `-i` print it, by translating our list
at print time. We did not take that route: `.imm` would then show a form that no part of the
compiler reads. Here the generator emits the book's form itself, and both backends (x86-64 and
AArch64) read it.

## What changed in the generator (`src/tac.ml`)

| Before | Now |
|---|---|
| `begin_block f` ... `end_block f`, nested units inside their parent | `unit, f` ... `endu, f`; each unit contiguous, a nested unit *before* the unit that declares it |
| `label, -, -, $L3` and `jump, -, -, $L3` | no label quadruples; jumps carry the number of the target quadruple |
| `addr, x, -, $t` then `par $t, REF` | `par, x, R, -` (the backend takes the address) |
| `=*, $t, -, $u` / `*=, $t, v, -` | `:=, [$t], -, $u` / `:=, v, -, [$t]` |
| `data, "s", -, $t` | the string is an operand, `"s"` |
| `par x, CV` ... `call f, n, $t` | `par, x, V, -` ... `par, $t, RET, -`, `call, -, -, f` |
| `uminus, x, -, t` | `-, 0, x, t` (the book has no unary minus) |
| `div`, `mod` | `/`, `%` (on integers) |
| `<>, b, 0, L` for a plain boolean | `ifb, b, -, n` |
| `jump` to the unit's exit label | `ret` |
| `jump l` for a `goto` | `jumpl, -, -, l` |
| temporaries `$t0` and `result` | `$1` and `$$` |
| `true`, `false`, `nil` written `1`, `0`, `0` | written as themselves |

**Operands.** `[x]` is the object whose address is in `x`, and `{x}` is the address of `x`.
`gen_lvalue` returns the operand that names an l-value: a name, `$$`, a string constant, or
`[t]` where an `array, base, index, t` quadruple computed `t`. The base of an index is itself
an l-value of array type, so `a[i][j]` and `p^[i]` need no special cases. `@x` is just `{x}`.
`deref` and `address_of` cancel each other, so `[{x}]` is written `x`.

**Jump targets and backpatching.** While a unit is generated, targets are still symbolic
(`$L1`, ...) and a placeholder quadruple marks where each label sits. `finish_unit` wraps the
unit in `unit`/`endu`, numbers its quadruples (continuing from the units before it), and
replaces each target by the number of the next real quadruple. A label at the very end points
at the `endu`. This is the backpatching the book describes. Units are finished innermost
first, which is what puts nested units before their parent.

**Evaluation order did not change.** An array element is still copied into a temporary before
it is used (`:=, [$5], -, $6`), as the earlier version did. The book would compare `[$5]`
directly, but copying keeps operands evaluated left to right when a call in the same
expression could change the element. Both are valid notation.

## What changed in the backends (`codegen.ml`, `codegen_arm64.ml`)

- **Operands.** `addr_of` now understands `[p]` (the address is the value of `p`), a string
  constant (a fresh object in `.data` each time it appears) and `$$`. `load` understands `{x}`
  and the constants `true`, `false` and `nil`. The shared helpers `Tac.operand_type`,
  `const_int` and `is_real_literal` replace three copies of the same type logic.
- **Jumps.** A jump to quadruple `n` lands on a label called `.Ln`. Before generating, the
  backend collects every number some jump goes to, and puts a label before exactly those
  quadruples. `ret` jumps to a per-unit label just before the epilogue, and user labels get
  `.L<unit>_u_<name>`.
- **Calls.** The argument count is no longer in the quadruple; it comes from the callee's
  parameter list. `par, t, RET, -` records where the next `call` leaves its result.
- **Arrays.** `array, base, index, t` takes the base's address with `addr_of`, so the old
  `TPointer (TArray ...)` special case is gone. Copying an array that is an element of another
  array (`m[1] := m[2]`) worked out as a side effect; it used to raise `Not_supported`.
- **Removed.** The `addr`, `=*`, `*=`, `data`, `uminus` and `label`-as-jump-target cases, and
  `Codegen.split`, whose nesting stack is not needed now that units are contiguous
  (`Tac.split` just scans from `unit` to `endu`).

## What was verified

- `make test`: 77 passed, 0 failed, 1 known difference (`FO_poly_ode`, real formatting), the
  same as before the change.
- All 42 programs under ARM64: compiled with `--arm64-linux`, run under `qemu-aarch64`: 42
  passed (`FO_poly_ode` counted as the known difference).
- Every test program assembled and linked with `--windows`, and assembly generated for
  `--mac` and `--mac-intel`. Windows and macOS programs were not run here.
- A new test, `test/extra/quad_shapes.pcl`, covering nested array copies, `new`/`dispose`,
  a by-reference array element, `goto`, a function result, unary minus on a real, and
  `and`/`or`/`not`. Its expected output was worked out by hand first.
- Read `pclc -i` on `hanoi.pcl` and the new test line by line: `move` comes before `hanoi`
  before `program`, and the operands match the source.
- A small script over the `-i` output of all 44 programs (including the new test) checked
  that numbering is consecutive from 1, every line has four fields, every jump target is a
  quadruple of the same unit (never its `unit` quadruple), and none of the old opcodes or
  `$t`/`$L` names are left.

## Still a placeholder

- The book defines no quadruples for `new`, `dispose` or unary minus; the choices are ours.
- Unary minus on a real is `0.0 - x`, so `-x` for `x = +0.0` gives `+0.0`, where a real
  negation would give `-0.0`.
- The main program's `unit` is named `program`, a name no user unit can have.
- Nothing has checked the notation against a grader's tool. The only reference is the book's
  slides.
