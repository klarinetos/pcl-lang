# Final Code Generation Walkthrough (-O0)

> **Note.** The quadruple opcodes mentioned here (`addr`, `=*`, `*=`, `begin_block`, ...) are the
> first version. The backends now read the course book's notation; see
> `guide/BOOK_QUADS_WALKTHROUGH.md` for what changed in them.

Explainer for Phase 6: `codegen-o0` (Linux), then the Windows and ARM branches built on it. A one-time reference, not kept in sync.

## Files

- `src/codegen.ml` - quadruples to x86-64 (Intel syntax, GNU assembler).
- `src/codegen_arm64.ml` - the same for AArch64 (ARM branch only).
- `requirements.md` - what to install for each target.
- `runtime/pclrt.c` - the standard library, built into `libpclrt.a`.
- `src/tac.ml` - now also returns a side table (`generate_full`).
- `src/main.ml` - the command line: `.imm`, `.asm`, executable, `-i`, `-f`, `-o`.

## No register allocation

Every variable and temporary lives in memory. Each quadruple loads its operands, computes and
stores. Registers are only scratch space.

## What the quadruples did not say

`Tac.generate_full` returns one `unit_info` per unit: its parent and nesting level, parameters,
locals, the unit that declares each visible variable, and the type of every temporary. The
quadruple text is unchanged, except that two units with the same name are now told apart
(`helper`, `helper$1`). The backend converts integer to real when it loads an integer operand
for a real operation, so no conversion instruction is needed.

## Stack frames and calls

Arguments are pushed left to right, then the static link, then `call`:

```
[rbp+24+8*(n-1-i)]  argument i of n
[rbp+16]            static link (the enclosing unit's rbp)
[rbp+8]             return address
[rbp]               caller's rbp
[rbp-...]           locals, result, temporaries
```

A variable of an enclosing unit is reached by following static links up to its level. Main's
variables are static (`g_name` in `.bss`), so large global arrays do not use the stack. A `var`
parameter's slot holds an address. A nested call such as `f(a, g(b))` leaves `a` pushed while
`g` runs, so `call` takes only its own count of arguments.

Calls into the runtime follow the System V convention: arguments go to registers, and the
stack is aligned to 16 bytes around the call.

## How it was verified

- The 6 programs in `test/`: output identical to the AST/TAC interpreter.
- The course repository's programs (github.com/kostis/ntua_compilers, not committed here):
  34 of 35 match, including `fibonacci` and `knights_tour`. `FO_poly_ode` differs only in how
  reals are printed. All 35 erroneous programs are rejected.
- A throwaway program for what those miss: two-level non-local access with recursion, same
  -named nested units, a subprogram running before a later shadowing declaration, `var` real,
  char and boolean parameters, integer-to-real arguments, array assignment, `new`/`dispose` in
  all forms, a user function shadowing `abs`, `div`/`mod` of negatives, `round`/`trunc`.

## Limitations

- No optimization; `-O` is accepted and ignored.
- No runtime checks: a bad index or nil dereference crashes or misbehaves.
- Copying an array that is an element of another array (`m[1] := m[2]`), or arrays of unknown
  size, stops with an error.
- Reals print with C's `%g`; SPEC.md does not fix a format.

## Windows target (`codegen-o0-windows`)

`pclc --windows program.pcl` writes a Windows `.exe` (default `a.exe`). `pclc` itself still
runs in WSL. Build with `make windows`, which needs `gcc-mingw-w64-x86-64`.

The differences are in the runtime calls (Win64 passes arguments in `rcx`/`rdx` and needs 32
bytes of shadow space), frames of 4096 bytes or more are probed one page at a time, `main`
preserves `rsi`/`rdi`, and the runtime uses 64-bit types explicitly because `long` is 32 bits
on Windows.

Verified with the same programs as Linux, run as native Windows processes: 34 of 35 course
programs (the same formatting difference), the edge cases, and large stack frames.

## ARM target (`codegen-o0-arm64`)

`src/codegen_arm64.ml` is the same -O0 scheme for AArch64. The ARM Linux output is tested
under QEMU: the 6 local programs match x86, 34 of 35 course programs match (the same
formatting difference), and the edge cases and large stack frames pass. The release workflow
also runs `make test` natively on ARM64 Linux and on an Apple Silicon Mac, and it passes on
both (see `guide/RELEASES_WALKTHROUGH.md`).

- Apple Silicon: on the Mac, `make` then `./pclc program.pcl`.
- ARM Linux: `make arm64` then `./pclc --arm64-linux program.pcl` (needs
  `gcc-aarch64-linux-gnu`; `qemu-user` can run the result on x86). This exists so the backend
  can be tested without a Mac; it does not check the Mach-O syntax.

Each pushed argument takes 16 bytes because `sp` must stay aligned, and integer division
checks for zero because ARM does not trap on it.

## Intel Mac target

`--mac-intel` (the default when `pclc` is built on an Intel Mac) emits the same x86-64
instructions as Linux with Mach-O names and directives. The release workflow builds it on an
Intel Mac and runs `make test` there, which passes.
