# Three-Address-Code Interpreter Walkthrough

Explainer for `tci`, on the `interpreter-phase4` branch. A one-time reference, not kept in
sync automatically. Like the other interpreter branches, it is a verification tool and not part
of the graded pipeline.

## What it is for

`pclc` stops at intermediate code: there is no backend yet, so nothing could *run* what Phase 4
produces. `tci` runs the quadruples from `Tac.generate` directly:

```
wsl make
wsl ./tci test/hanoi.pcl
```

It parses and semantic-checks exactly as `pclc` does, generates the quadruples in memory (it
does not re-parse a `.imm` text file, so the printer is not covered), and executes them.

## Files

- `src/tci.ml` - the interpreter.
- `src/tci_main.ml` - parse, check, generate, run.
- `Makefile` - builds `tci` alongside `pclc`.

## How it works

**Values.** Integers, reals, chars, arrays of cells, and pointers to cells. Booleans are `0`/`1`
and `nil` is `0`, because that is what the quadruples contain. An "address" is a reference to a
cell, not a byte offset, since `array` and `addr` carry no element size.

**Information beside the quadruples.** The instruction stream says nothing about a unit's
parameters, locals, return type or enclosing unit. `tci` collects these from the AST
(`collect_units`). A real backend needs the same table.

**Units.** `begin_block`/`end_block` pairs are matched by nesting. A nested unit's quadruples
sit inside its parent's block, so reaching `begin_block` by falling through skips the whole
nested block; it only runs through `call`. Labels are looked up per unit.

**Calls.** `par` pushes onto an argument stack and `call` pops its own argument count. In
`f(a, g(b))` the code is `par a; par b; call g; par t; call f`, so `g` must not take `a`.

**Scoping.** Each activation links to its lexically enclosing activation. A name not found
locally is looked up there. Temporaries (`$t0`, ...) are never looked up in a parent.

## What building this actually found

Phase 4 had been checked by reading the `.imm` files. Running them found four bugs in
`tac.ml`, all fixed on `codegen`:

1. The top-level block was named after the program, which collided with
   `procedure reverse` inside `program reverse`.
2. Temporaries `t0` and labels `L0` are legal PCL identifiers. A user variable `t0` was
   silently overwritten, and a user label `L1` was defined twice (an infinite loop).
3. In `x + f()`, `x` was read after `f` ran, against SPEC.md §5.3's left-to-right order.
4. The claim that no course program uses a non-local variable was wrong:
   `reverse.pcl` writes the top-level `r` from inside a procedure.

## How it was verified

- All 6 course programs produce byte-identical output from `tci` and from the Phase 3 AST
  interpreter (`pcli`), with larger inputs than the earlier hand checks (5 rings, primes up to
  500, 1000 samples for `mean`).
- A throwaway program covered what those six do not: forward mutual recursion, nested calls as
  arguments, recursion reading an enclosing unit's local, short-circuit `and`/`or`, `nil`,
  `new`/`dispose` of a scalar and a dynamic array, `@` of an array element, `goto`, a user
  function shadowing `abs`, and a nil dereference. Every line matched the expected output.
- Two smaller programs reproduce bugs 2 and 3.

## The course repository's test programs

Run against `pcl/` in github.com/kostis/ntua_compilers (cloned outside this repo; none of it is
committed here):

- All 35 erroneous programs are rejected by `pclc`.
- 32 of 35 valid programs give output identical to the expected files. This found one `tci`
  bug (`readString` after `readInteger` read nothing).
- `FO_poly_ode` differs only in how reals are printed (`0 1 2` against `0.0 1.0 2.0`). SPEC.md
  does not fix a format. `tci` uses C's `%g`, which the other expected files with reals match;
  the Phase 6 runtime library will have to choose too.
- `knights_tour` differs only by a CRLF line ending in the expected file.
- `fibonacci` asks for n = 42, still unfinished after 24 minutes in `tci`; n = 30 gives the
  correct 832040.

Clone with `-c core.autocrlf=false`; many `.input`/`.result` files there are symlinks, which
Windows checks out as text files holding the target path.

## Limitations

Of the interpreter:

- `new` carries only a byte count, so `tci` cannot tell the object's shape. `new` on a pointer
  to a fixed array, or `new [n]` of arrays, fails when indexed.

Of the intermediate code itself, which Phase 6 will have to deal with:

- Temporaries have no declared type, and integer-to-real conversion has no instruction. A
  backend cannot choose integer or floating-point instructions without adding this.
- Units are named by their bare name, so two nested units with the same name in different
  scopes collide.
- Nothing in the quadruples says how to reach an enclosing unit's variable.
- Whole-array assignment is not generated.
