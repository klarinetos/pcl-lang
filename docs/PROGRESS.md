# Compiler Progress

Track completion of each compiler phase and major milestones. Everything about the PCL
*language* (lexical rules, grammar, types, semantics, stdlib, CLI/build contract) is in
[SPEC.md](SPEC.md); our own toolchain/pipeline decisions are in
[IMPLEMENTATION.md](IMPLEMENTATION.md) — don't duplicate either here. This file is about
*status*: progress per phase, cross-cutting deliverables (CLI/build), known issues, and
TODOs.

## Recent changes (read this first if you are picking the project up)

Newest first. Each entry names the walkthrough in `guide/` with the details.

- **2026-12-21: quadruples in the course book's notation, and no parser conflicts.** `-i` and
  `.imm` now print the book's quadruples (SPEC.md §9, checked against the course's slides):
  `unit`/`endu`, numbered jump targets, `$n`, `$$`, `[x]`/`{x}`, `par x, V|R|RET`,
  `call, -, -, f`, `ret`, `ifb`, `jumpl`. The backends still read the internal quadruples,
  which `--raw-quads` prints. The internal IR gained `ifb` (all three backends) and lost a
  redundant jump in boolean values. `parser.mly` resolves its last shift/reduce conflict
  with a precedence declaration, so `ocamlyacc` reports 0 conflicts. Changed: `src/tac.ml`
  (`book_format`, `split` moved here from codegen.ml, `ifb`, `unit_info.name`),
  `src/codegen.ml`, `src/codegen_arm64.ml`, `src/llvmgen.ml` (`ifb`), `src/main.ml`
  (`--raw-quads`), `src/parser.mly`, SPEC.md §9, IMPLEMENTATION.md, README.md, this file.
  Walkthrough: `guide/QUADS_WALKTHROUGH.md`.

- **2026-12-21: Phase 5, first version, optimization through LLVM.** `pclc -O` now lowers the
  TAC to LLVM IR (new `src/llvmgen.ml`), runs `opt -O2` and `llc`, and links as before.
  Without `-O`, nothing changed. The decision and its grading consequence are in
  IMPLEMENTATION.md. Also new: `--emit-llvm` prints the IR (optimized with `-O`). `make test`
  now also runs every program at `-O`. Changed: `src/llvmgen.ml` (new), `src/main.ml`
  (`-O`, `--emit-llvm`, `llvm_pipeline`), `Makefile`, `test/run_tests.sh`, README.md,
  requirements.md, IMPLEMENTATION.md, this file. Walkthrough: `guide/LLVM_WALKTHROUGH.md`.
- **2026-12-21: correctness fixes from an audit.** Whole-array copies through pointers and
  array elements, rejection of assignments to arrays of unknown size, out-of-range constants,
  full-precision real constants, and `writeReal` printing `2.0` rather than `2`. Walkthrough:
  `guide/FIXES_WALKTHROUGH.md`.

## Phase 1: Lexical Analysis (0.5 units)

**Status:** Done (`src/lexer.mll`, `src/parser.mly` token declarations, `src/main.ml` as a
temporary token-printing driver). Built and tested via OCaml 4.14.1 in WSL Ubuntu — verified
all 6 `test/*.pcl` files tokenize cleanly to `EOF`, plus manual checks of non-nesting
comments, escape sequences (incl. `\0`), real-number exponents, case-sensitive
keywords-vs-identifiers, multi-char operators (`<>` `>=` `<=`), and error paths (invalid
character, unterminated string, unterminated comment — all report line number and exit 1).
Also fixed a real Makefile bug found in the process: no rule built `parser.cmi` from
`parser.mli` before it was needed, so nothing downstream of the parser could compile.

**Description:** 
Tokenize PCL source code into lexical units (keywords, identifiers, constants, operators, delimiters).

**Deliverables:**
- [x] Implement lexer using ocamllex (lexer.mll)
- [x] Recognize all token types:
  - [x] Keywords (and, array, begin, boolean, etc.)
  - [x] Identifiers
  - [x] Integer constants
  - [x] Real constants
  - [x] Character constants
  - [x] String literals
  - [x] Operators (=, >, <, :=, etc.)
  - [x] Delimiters ((, ), [, ], ;, :, etc.)
- [x] Handle comments `(* ... *)`
- [x] Handle whitespace correctly
- [x] Test with simple examples

**Test Files:**
- `hello.pcl` — simple string output

**Notes:**
- Case-sensitive identifiers
- String literals cannot span multiple lines
- Comments cannot be nested

---

## Phase 2: Syntactic Analysis (1.0 units)

**Status:** Done (`src/ast.ml`, real grammar in `src/parser.mly`, `src/main.ml` rewritten to
parse-and-print-the-AST). Built and tested via OCaml 4.14.1 in WSL Ubuntu — all 6
`test/*.pcl` files parse successfully; manually verified operator precedence/associativity
(`2 + 3 * 4`, explicit parens, array indexing binding tightest), dangling-else resolution
(nested `if`/`if`/`else` correctly attaches `else` to the inner `if`), forward declarations
with mutual recursion, both forms of `new`/`dispose`, `label`/`goto`, and syntax-error
reporting (line number + exit 1). One design decision made along the way: `lvalue` is a
grammar rule distinct from the general `expr` rule (matching SPEC.md §5's l-value/r-value
split) so invalid assignment targets are rejected at parse time, not deferred to semantic
analysis — except `@`'s operand, which had to be loosened to general `expr` to avoid an
unavoidable LALR(1) reduce/reduce conflict with the `expr : lvalue` passthrough; "the
operand of `@` must be an lvalue" is therefore one check Phase 3 has to make instead (see
the comment above the `lvalue` rule in `parser.mly`).

**Description:**
Parse token stream into an Abstract Syntax Tree (AST) according to PCL grammar.

**Deliverables:**
- [x] Define OCaml AST types:
  - [x] Expression types (IntConst, BinOp, FuncCall, etc.)
  - [x] Statement types (Assign, If, While, Block, etc.)
  - [x] Type definition types
  - [x] Program/body structures
- [x] Implement parser using ocamlyacc (parser.mly)
- [x] Handle operator precedence correctly (Table 2)
- [x] Handle operator associativity (left-associative by default)
- [x] Parse all statement types
- [x] Parse all expression types
- [x] Parse procedure/function declarations
- [x] Handle forward declarations for recursive functions
- [x] Generate AST from valid PCL programs
- [x] Produce useful error messages for syntax errors

**Test Files:**
- `hello.pcl`
- `primes.pcl` — functions, loops
- `hanoi.pcl` — recursion, string parameters

**Notes:**
- Operator precedence/associativity: [SPEC.md §2.3](SPEC.md#23-operator-precedence-and-associativity)
- If/then/else has shift/reduce ambiguity (prefer longest match) — resolved via
  `%nonassoc THEN` / `%nonassoc ELSE` precedence, not left as an unresolved conflict
- `( lvalue )` against `( expr )` was a second shift/reduce conflict, which ocamlyacc
  reported but resolved correctly (shift) by default. Since December 2026 it is resolved
  explicitly (`%prec LVALUE_AS_EXPR` on `expr: lvalue`, below `RPAREN`), and `ocamlyacc`
  reports 0 conflicts. The parser tables are unchanged.
- `and`/`or` bind *tighter* than relational operators in PCL (a real Pascal quirk, unlike
  C) — combining a comparison with `and`/`or` requires explicit parens around the
  comparison, e.g. `(a < b) and (c < d)`, which is exactly how the course's own test files
  (`primes.pcl`) already write it
- Extra verification beyond parsing alone: a tree-walking interpreter was built on a separate
  `interpreter` branch (not merged into `main` — it isn't part of the graded pipeline)
  specifically to run the Phase 1 lexer and Phase 2 parser's output end-to-end and check
  real program behavior, not just "it parsed." All 6 `test/*.pcl` files ran successfully and
  produced correct, independently-verified output (e.g. `hanoi.pcl`'s move sequence matched
  a known-correct solution, `primes.pcl`'s prime count was correct) — a stronger check than
  Phase 1/2 testing alone gave, since a wrong token or a misparsed precedence would likely
  have shown up as wrong program behavior there.

---

## Phase 3: Semantic Analysis (2.0 units)

**Status:** Done (`src/symtab.ml`, `src/semantic.ml`, plus line-number tracking retrofitted
into `src/ast.ml`/`src/parser.mly`/`src/lexer.mll` since the AST previously carried none).
Built and tested via OCaml 4.14.1 in WSL Ubuntu — all 6 `test/*.pcl` files type-check cleanly
(exit 0); scratch test files (written, verified, then deleted — not left in `test/`, which
SPEC.md §10 reserves for the course's mirrored examples) confirmed multi-error collection (7
distinct errors from one file, all correctly reported together), duplicate declarations,
unfulfilled `forward` declarations, label declared-but-undefined and defined-twice, undeclared
`goto` targets, mutual recursion via `forward`, both directions of `^array[n] of t` /
`^array of t` pointer widening (correct direction accepted, wrong direction rejected), and
`array [0] of t` / array-returning-function rejection. See `guide/SEMANTIC_WALKTHROUGH.md` for
the full walkthrough.

Two design decisions were asked of the user before implementing, per CLAUDE.md/SPEC.md §4's
explicit "ask first" note:
1. Symbol table: a mutable stack of hash tables (one per open scope), not a persistent/
   functional environment.
2. Symbol table entries carry only what Phase 3 itself needs (type, by-ref flag, forward/
   defined flag) — no storage/offset fields reserved for Phase 4/6 ahead of time.

A third question surfaced while reading the existing code (not originally about the symbol
table): the AST had no line numbers anywhere, so semantic errors would have had nowhere to
point. Asked whether to retrofit line tracking now; the answer was yes — `Ast.stmt` became a
`{ sline; sdesc }` record (statement-granularity, not per-expression), `header` gained an
`hline`, and `LVar`'s groups became `var_group` records with their own `vline`. Getting real
line numbers out of `ocamlyacc` needed one small fix in the already-"done" `lexer.mll`: it
tracked its own line counter in a plain `ref` but never called `Lexing.new_line`, which is what
`Parsing.symbol_start_pos()`'s line-number field actually depends on.

**Description:**
Validate semantic correctness: type checking, scope rules, symbol table management, declaration validation.

**Deliverables:**
- [x] Design + implement symbol table — data structure and tracked fields are **not
  specified by the course** ([SPEC.md §4](SPEC.md#4-program-structure)); ask the user
  before settling on an approach
  - [x] Support nested scopes (enter/exit scope)
  - [x] Lookup with scope traversal
- [x] Type checking:
  - [x] Validate variable declarations (complete types only)
  - [x] Check assignment compatibility
  - [x] Validate operator operand types
  - [x] Check function return types
  - [x] Handle type coercion (integer → real)
  - [x] Handle array type compatibility
  - [x] Handle pointer type compatibility
- [x] Function/procedure validation:
  - [x] Check parameter count and types
  - [x] Validate formal vs actual parameter compatibility
  - [x] Check pass-by-value vs pass-by-reference
  - [x] Validate forward declarations
  - [x] Check for undefined functions
- [x] Variable validation:
  - [x] Detect undefined variable usage
  - [x] Detect duplicate declarations in same scope
  - [x] Validate array bounds (known size)
  - [x] Check pointer dereference
- [x] Scope validation:
  - [x] Enforce Pascal scoping rules
  - [x] Allow shadowing in nested scopes
  - [x] Validate label declarations

**Test Files:**
- All previous files
- `reverse.pcl` — arrays, string manipulation
- `bsort.pcl` — array operations

**Notes:**
- Single-pass semantic analysis preferred
- Collect errors but continue analysis (report all errors at once)
- Assignment compatibility / coercion rules: [SPEC.md §7](SPEC.md#7-type-coercion--assignment-compatibility)
- "Validate array bounds (known size)" was implemented as a compile-time check that fixed
  array sizes are positive integer constants — not runtime index-bound checking (SPEC.md
  §5.1's "index must not exceed the array's real bound" is a dynamic property of a general
  index expression, which is a codegen-time concern, not a Phase 3 one).
- `result` used outside a function body, and a bare procedure name used where a value is
  expected, are both reported as ordinary type errors rather than special-cased.

---

## Phase 4: Intermediate Code Generation (2.0 units)

**Status:** Done (`src/tac.ml`; `src/main.ml` now generates and emits intermediate code as
part of the real CLI contract - `-i` writes quadruples to stdout, default mode writes
`<basename>.imm` next to the source). Built and tested via OCaml 4.14.1 in WSL Ubuntu on the
`codegen` branch - all 6 `test/*.pcl` files compile to `.imm` with zero errors, and every one
was hand-traced instruction-by-instruction against its source (not just "it produced output") -
see `guide/TAC_WALKTHROUGH.md` for the full trace of each file plus synthetic tests for
`new`/`dispose`/`@`/`^` and `label`/`goto` (none of the 6 canonical files use pointers at all).

The internal opcodes (`addr`, `array`, `=*`, `*=`, `par`, `begin_block`/`end_block`, etc.)
are this project's own, modeled on the classic Aho/Sethi/Ullman quadruple scheme. Since
December 2026, `-i` and `.imm` print the program in the course book's notation instead
(SPEC.md §9, which has the notation and the slides it was checked against).
`Tac.book_format` does the translation; `pclc --raw-quads` still prints the internal form.
See `guide/QUADS_WALKTHROUGH.md`.

One design question resolved while implementing, not asked of the user because it turned out
to have a clean answer rather than an open one: whether codegen would need its own type-
inference pass, since the AST carries no types. It doesn't, almost anywhere - arithmetic
opcodes stay the same text regardless of int/real (a backend re-resolves this from declared
types later), `array` addressing is symbolic (no byte-stride baked in yet), and a boolean
expression is handled identically whether it's a branch condition or a value, based only on
its own AST shape. The one genuine exception is `new`/`dispose`'s `sizeof`, which needs one
targeted Symtab lookup, not a general pass. Call-site resolution (a name's by-ref/return
signature) reuses the same Symtab-walking shape Semantic already has, just without the
validation logic, since the input is already known-valid by this point.

Deliberately deferred to Phase 6, not solved here: non-local variable access from a nested
procedure (no static/access-link mechanics at the TAC level yet; `reverse.pcl` needs it), a
by-reference parameter's physical
representation (referenced as a bare name within its own unit; the indirection only matters at
the call site), and whole-array-to-array assignment (legal per `Semantic.assignment_compatible`
but has no TAC lowering - raises `Not_supported` rather than silently emitting something
wrong). All three have since been handled: the first two in Phase 6, and whole-array
copies in December 2026 (`=*` of an array type copies into the temporary; assigning an
array of *unknown* size is now a semantic error, per SPEC.md §7). See
`guide/FIXES_WALKTHROUGH.md`.

**Description:**
Generate Three-Address Code (TAC) from the validated AST.

**Deliverables:**
- [x] Design intermediate representation (TAC format)
  - [x] Define instruction format (op, arg1, arg2, result)
  - [x] Define temporary variable naming
  - [x] Define label naming for jumps
- [x] Implement TAC generation:
  - [x] Expressions → TAC (handle operator precedence)
  - [x] Assignments → TAC
  - [x] Control flow (if/while/goto) → labels + conditional jumps
  - [x] Function calls → TAC (argument evaluation, call instruction)
  - [x] Function/procedure definitions → TAC blocks
  - [x] Array access → TAC (index calculation)
  - [x] Pointer operations (new, dispose, dereference) → TAC
- [x] Generate intermediate code file (.imm)
- [ ] Implement basic optimizations (optional, for +0.5 bonus) - deferred to Phase 5:
  - [ ] Constant folding
  - [ ] Dead code elimination
  - [ ] Common subexpression elimination

**Test Files:**
- All previous files
- `mean.pcl` — arithmetic, temporary variables

**Notes:**
- Required TAC output format: [SPEC.md §9](SPEC.md#9-cli--build--output-requirements) (`printf`-style quadruples)
- Temps are `$t0, $t1, ...` and generated labels `$L0, $L1, ...` (the `$` keeps them from
  colliding with user identifiers) - reset per structural unit here (not global), so a
  future Phase 6 stack-frame mapping has a clean per-routine sequence to work from
- Must handle nested expressions correctly - verified via `primes.pcl`'s `(number <> limit)
  and prime(number+1)`, confirmed to generate genuine short-circuit jumping code, not an
  eagerly-evaluated boolean op

---

## Phase 5: Code Optimization (0.5 units, plus a 0.5 bonus without LLVM)

**Status:** First version done (December 2026), through LLVM: `pclc -O` lowers the TAC to LLVM
IR (`src/llvmgen.ml`), `opt -O2` optimizes it and `llc` writes the assembly. Without `-O`, the
native backends run exactly as before. See IMPLEMENTATION.md for the decision and
`guide/LLVM_WALKTHROUGH.md` for how it works.

Per SPEC.md's grading table, optimization is 0.5 of the base 6.0 units. There is a further
+0.5 bonus for an optimizer of our own rather than LLVM's. The LLVM version should earn the
0.5 but not the bonus; replacing it with our own passes over the TAC would earn both.

Verified (LLVM 18.1.3, x86-64 Linux): all 44 runnable test programs (6 local, 3 in
`test/extra/`, 35 from the course) give the same output at `-O` as at -O0 (`make test`: 127
pass). On a sieve benchmark, `-O` ran in 0.94 s against 2.24 s at -O0. `--emit-llvm -O` shows
constant folding and inlining: `writeInteger(sq(2 + 3 * 4) + 1)` becomes
`writeInteger(197)`. For `--windows`, `--mac`, `--mac-intel` and `--arm64-linux`, `-O` was
checked only as far as producing assembly for every test program (no cross toolchains here).

**Description:**
Optimize intermediate code for better performance.

**Deliverables (choose at least one):**
- [x] Via LLVM `opt -O2` (first version): constant folding, dead code elimination, common
  subexpression elimination, inlining, mem2reg/SROA (variables into registers), loop
  optimizations, and LLVM's register allocation
- [ ] Our own passes over the TAC, for the bonus (none started). Candidates: constant folding,
  copy propagation, dead code elimination, unreachable code after jumps, jump-to-jump
  threading, peephole optimization

**Impact:** 0.5 base units (LLVM version) + 0.5 bonus units (own optimizer only)

---

## Phase 6: Final Code Generation (+0.5 bonus units)

**Status:** Done at -O0 and merged into `main`: `src/codegen.ml` (direct x86-64, no register
allocation), `src/codegen_arm64.ml`, `runtime/pclrt.c`. All 35 course-repository programs
match, since `writeReal` was changed to print whole numbers with `.0` (December 2026). See
`guide/CODEGEN_WALKTHROUGH.md` and `guide/FIXES_WALKTHROUGH.md`.

**Description:**
Generate x86-64 assembly code from intermediate code (or LLVM IR).

**Deliverables:**
- [x] Choose code generation strategy:
  - [x] Option A: Generate x86-64 assembly directly from TAC
  - [ ] Option B: Use LLVM backend (easier, but no bonus)
- [x] Implement (if not using LLVM):
  - [ ] Register allocation
  - [x] Stack frame management (prologue/epilogue)
  - [x] Function call conventions (x86-64 ABI)
  - [x] Memory addressing for arrays/pointers
  - [x] Label and jump instructions
  - [x] Built-in function calls (writeInteger, readInteger, etc.)
- [x] Generate assembly file (.asm)
- [x] Compile to executable using `gcc`/`as`/`ld`

**Impact:** +0.5 bonus units (if not using LLVM)

**Notes:**
- x86-64 calling convention: rdi, rsi, rdx, rcx, r8, r9 for args
- Return value in rax
- Must preserve caller-saved registers
- Required final-code output format: [SPEC.md §9](SPEC.md#9-cli--build--output-requirements) (tab-indented `label: instr arg1, arg2`)

---

## CLI & Build Contract

Full detail: [SPEC.md §9](SPEC.md#9-cli--build--output-requirements). Not tied to one phase
above — argument parsing can be scaffolded early, but `-i` only works once Phase 4 exists
and `-f`/default `.asm` output only work once Phase 6 exists.

**Deliverables:**
- [x] `pclc <file>` — default mode, writes `<basename>.imm` and `<basename>.asm` next to the source
- [x] `-o file` — custom executable output path (default `./a.out`)
- [x] `-O` — optimization flag: optimizes through LLVM (`opt -O2`, `llc`), see Phase 5
- [x] `--emit-llvm` (our own addition) — stdin to stdout, the program as LLVM IR (optimized with `-O`)
- [x] `-f` — read source from stdin, write final code to stdout
- [x] `-i` — read source from stdin, write intermediate code to stdout
- [x] `pclc` exit code: 0 on success, non-zero on any compile failure
- [x] Generated executable exit code: 0 on successful run (verify: `./a.out && ./a.out` on `hello.pcl` prints the greeting twice)
- [x] `make` — builds `pclc`
- [x] `make clean` — removes generated files (flex/bison output, `.o`), keeps `pclc`
- [x] `make distclean` — `make clean` + removes `pclc`

---

## Known Issues

- **The GitHub repository is public** (checked 2026-12-21: it can be cloned without
  credentials). SPEC.md §11 describes submission through a *private* repository with the
  instructor as a collaborator. A public, complete solution can be copied by other students,
  so check the course's rules before the deadline; making it private would also affect the
  public releases and the Homebrew tap.

From an audit in December 2026 (`guide/FIXES_WALKTHROUGH.md` covers what it fixed). Still
open:

- **No runtime checks.** An out-of-range index or a `nil` dereference segfaults, and integer
  division by zero dies with SIGFPE on x86-64 (the ARM backend traps on it explicitly).
  `new [n]` with `n <= 0` is not caught. SPEC.md §5.1, §5.2 and §6 forbid all of these but do
  not say how to report them.
- **Quadruple details the book does not settle.** The book has no quadruple for `new`,
  `dispose` or unary minus. `pclc` prints `new, size, -, t`, `newarr, size, n, t`,
  `dispose, p, -, -` / `disposearr, p, -, -` and `-, 0, x, t`. Two choices differ from the
  slides' `quicksort` example while still being valid notation:
  - An array element is first copied into a temporary (`:=, [$1], -, $2`) rather than used
    as `[$1]` directly, which keeps operands evaluated left to right.
  - `temp := a[i]` takes one more quadruple than the book's.

  Booleans and `nil` print as `1`/`0` and `0`.
- **Integer constants are limited to 2^62 - 1** (OCaml's `max_int`, which `Ast.EInt` holds),
  although integers are 64 bits at run time. Larger constants are a lexical error.
- **Error messages are coarse.** Syntax errors give only a line number, and semantic errors
  the line of the enclosing statement.
- The ARM backend's December 2026 change (`=*` of an array) was checked only as far as
  generating assembly; the release workflow's native ARM runs of `make test` cover it.
- **`-O` and undefined behaviour.** Programs SPEC.md forbids (an index out of bounds, a `nil`
  dereference, division by zero) are undefined behaviour to LLVM. At `-O` they may do
  something different from what they do at -O0: no longer crash, crash elsewhere, or print
  something else. Valid programs are unaffected. Runtime checks (above) would fix both.
- **`-O` on CI.** The release workflow's machines may not have `opt` and `llc` on the PATH
  (Homebrew's LLVM, for one, is not on the PATH by default). `make test` then skips the `-O`
  runs with a note, so `-O` is tested only where LLVM is found. An LLVM older than 15 (no
  opaque pointers) would make the `-O` runs fail.
- **`-O` output naming.** The `.file` line in the `-O` assembly names a temporary file
  (`pclcXXXX.ll`), not the source. Cosmetic.

## TODOs

- Installers: a Homebrew tap (the `.deb` packages and the Windows setup wizard are done).
- Optimize tail recursion
- Better error messages

---

## Testing Progress

`make test` compiles and runs the 6 examples below, 3 programs in `test/extra/`, and the course
repository's programs (35 valid, 35 that must be rejected; downloaded into the git-ignored
`test/ntua/`). It also checks that the 4 programs in `test/extra/erroneous/` are rejected. A
rejection must exit with status 1; a crash (OCaml's exit status 2) counts as a failure. When
LLVM's `opt` and `llc` are on the PATH, every runnable program also runs with `-O`.
Result: 127 pass (83 without `-O`, 44 with), 0 fail, 0 known differences.

The course's own scripts (SPEC.md §11), run as a grader would on 2026-12-21:
`test-correct.py` 35/35, `test-erroneous.py` 35/35, and `test-correct.py` through a wrapper
adding `-O` 35/35.

| Example | Status | Notes |
|---------|--------|-------|
| hello.pcl | Passing | Basic I/O |
| primes.pcl | Passing | Functions, loops, logic |
| hanoi.pcl | Passing | Recursion, strings |
| reverse.pcl | Passing | Arrays, strings |
| bsort.pcl | Passing | Array manipulation |
| mean.pcl | Passing | Reals, arithmetic |

---

## Releases (not part of the course requirements)

`.github/workflows/release.yml` builds and tests on x86-64 Linux, ARM64 Linux, Apple Silicon
Intel Macs and Windows on every push to `main`/`releases`, and publishes on a `v*` tag: archives, `.deb`
packages, a Windows zip and setup wizard (with a bundled MSYS2 assembler and linker, their
licenses and sources) and a build attestation. Homebrew: `klarinetos/homebrew-tap`. MIT licensed. See
`guide/RELEASES_WALKTHROUGH.md`.

---

## Overall Progress

**Current Phase:** Phases 1-4 and 6 (-O0) done; Phase 5 done through LLVM (first version).

**Blockers:** None currently.

**Next Steps:**
1. Phase 5, second version: our own optimizer over the TAC for the +0.5 bonus. It would run
   under `-O` before the native backend instead of handing the TAC to LLVM (see
   `guide/LLVM_WALKTHROUGH.md`, "Replacing LLVM later").
2. Runtime checks: array bounds, `nil` dereference, division by zero, `new [n]` with `n <= 0`.
3. Decide about the public repository before the deadline (Known Issues).
