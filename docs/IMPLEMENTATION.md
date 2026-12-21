# Compiler Implementation

Our own decisions about how to build the `pclc` compiler — not dictated by the course, ours
to change. For what PCL itself requires, see [SPEC.md](SPEC.md). For status/progress, see
[PROGRESS.md](PROGRESS.md).

## Toolchain

- Implementation language: OCaml
- Lexer: ocamllex
- Parser: ocamlyacc
- Optimization (`-O` only): LLVM's `opt` and `llc` command-line tools, version 15 or later
  (tested with 18.1), run from the PATH. No OCaml LLVM bindings: `pclc` writes LLVM IR as
  text.

## Pipeline

- Semantic analysis: single-pass, collecting and reporting all errors rather than stopping
  at the first
- IR: three-address code (TAC), our own opcode set (`src/tac.ml`). It is what `-i` prints
  and what `.imm` holds, with or without `-O`.
- Without `-O` (the default): direct x86-64 / AArch64 assembly generation from the TAC
  (`src/codegen.ml`, `src/codegen_arm64.ml`), no LLVM. This is what makes the "final code"
  bonus units in [SPEC.md's grading table](SPEC.md#grading) available.
- With `-O` (Phase 5, decided December 2026: "LLVM for starters"): the TAC is lowered to
  LLVM IR (`src/llvmgen.ml`), optimized by `opt -O2`, and turned into assembly by `llc`.
  Linking is the same as without `-O` (gcc plus `libpclrt.a`).

## Why the LLVM path is built this way

- **LLVM only under `-O`.** The native backends stay the default and are unchanged, so
  the LLVM path can later be replaced by our own TAC optimizer without losing anything.
  Per SPEC.md, optimizing with LLVM earns the base 0.5 units for optimization, but not
  the +0.5 bonus for an optimizer of our own. That bonus is the reason to replace it later.
- **Lowered from the TAC, not from the AST.** One IR feeds every backend, and the TAC's
  side table (`Tac.unit_info`: nesting, parameters, locals, temporary types) already says
  everything the lowering needs.
- **Deliberately naive lowering.** It uses the same memory model as the -O0 backends:
  every variable and temporary has a slot, and each quadruple loads and stores. LLVM's
  mem2reg/SROA passes make registers out of it. The IR stays checkable line by line
  against the quadruples.
- **Nested procedures** use a frame struct per unit, whose field 0 is the static link (the
  enclosing unit's frame). Main's variables are globals. See
  `guide/LLVM_WALKTHROUGH.md`.
- **The target triple** is passed to `opt` and `llc` (`-mtriple`), not written into the IR.
  The IR is target-independent, and `opt` gets the right data layout from the triple.
