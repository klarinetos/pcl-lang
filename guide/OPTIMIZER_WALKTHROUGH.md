# Walkthrough: the optimizer (`-O1`, `-O2`)

Written for: someone who has read the TAC walkthrough and wants to know what `-O` does and why it is safe.

## What it is

`src/opt.ml` rewrites the quadruples that `Tac` produces, before a backend reads them. Because
it runs inside the front end, `pclc -O2 -i` and the `.imm` file show the optimized code, and the
x86-64, ARM64, Windows and macOS backends all get the same improved input without being changed.

| Flag | What runs |
|---|---|
| `-O0` (default) | nothing |
| `-O1`, and plain `-O` (as in gcc) | constant folding, constant and copy propagation, unused-temporary removal, jump clean-up |
| `-O2` | all of `-O1`, plus common subexpressions and algebraic identities |

Run the tests through an optimizer level with `PCLC_OPT=-O2 make test`.

## How it works

1. **Unpack.** A unit's jump targets are quadruple numbers, which are awkward to edit. `optimize`
   turns each unit back into a list in which every target is a marker quadruple (`$label`, `$L<n>`),
   the same representation the generator used before `finish_unit` numbered them.
2. **Repeat until nothing changes** (at most 12 rounds), per unit: `forward`, then `dead_temps`,
   then `cleanup`.
3. **Number again**, unit after unit, exactly as `finish_unit` does.

### `forward` (one pass over a basic block)

It keeps a table of what is known: a variable or temporary equal to a constant, or equal to another
name. It replaces operands by what is known, folds integer arithmetic and comparisons whose operands
are constants (a comparison that is always true becomes `jump`, one that is always false vanishes),
and, at `-O2`, remembers `op, x, y -> t` so a repeated computation becomes a copy of `t`.

What makes it safe:

- Everything is forgotten at a marker, a user label, a jump and a return, so nothing flows across a
  join point.
- A call forgets every variable. So does a store through a pointer (`:=, x, -, [p]`).
- An assignment to a variable forgets every other variable too, because a by-reference parameter can
  be another name for any variable. Only the newest assignment is remembered.
- Temporaries are only forgotten when written, since nothing can alias them.
- Arrays are never tracked, `par x, R` and `array`'s base are never replaced, and a constant is only
  propagated where its type equals the type of what it replaces.
- Folding is for integers only, skips division by zero, and skips negative results (a negative
  literal is not an operand the backends accept).
- A load such as `[$1]` is never reused, because memory may have changed.

### `dead_temps`

Deletes an assignment, arithmetic or `array` quadruple whose temporary is never read. A quadruple that
may fault (a division whose divisor is not a nonzero constant, in integers) stays.

### `cleanup`

Removes code after `jump`, `jumpl` and `ret` up to the next marker or label; makes a jump to a jump go
straight to the end; deletes a jump to the next quadruple; turns `if x < y goto L1; goto L2; L1:` into
`if x >= y goto L2` (not for reals, where `not (x < y)` and `x >= y` differ for NaN); and drops markers
nothing jumps to.

## How it was checked

- `make test` at `-O0`, `-O1` and `-O2`: 78 passed, 0 failed, 1 known difference (`FO_poly_ode`) each time.
- `test/extra/opt_cases.pcl` (expected output worked out by hand) was written to break a careless
  optimizer: a copy that must not survive a write, a by-reference alias (`alias(a, a)`), a store through
  a pointer, a call that changes a global, array elements read after a write, integer division and
  `mod` of a negative number, `r / 2` on a real, a condition that is constant, `x*1+0`, `x*0`, `goto`.
  It matches at all three levels.
- ARM64 under qemu at `-O2`: 44 passed. Assembly for `--windows`, `--mac` and `--mac-intel` is produced
  for every test program at `-O2`; none of those programs was run.
- The 44 test programs have 9485 quadruples at `-O0`, 9196 at `-O1` and 9155 at `-O2`.

## What it does not do

- **Programs do not get much faster.** The backends keep every value in memory, so removing
  quadruples saves little. Register allocation in the backends is the next step and has not been
  started.
- No loop optimizations, no inlining, no dead-store elimination for variables (a variable may be read
  by a nested unit), no folding of reals.
- Common subexpressions are found within one basic block only.
