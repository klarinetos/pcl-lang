# Phase 5 Walkthrough: Optimization Through LLVM (`-O`)

Explainer for the first version of Phase 5, built in December 2026. It is a one-time
reference written for a teammate (or their agent) picking up the code, and is not kept in
sync with later changes. The decision itself is recorded in `docs/IMPLEMENTATION.md`; the
status is in `docs/PROGRESS.md`.

## What changed, in one paragraph

`pclc -O` used to be accepted and ignored. Now it lowers the quadruples (the TAC that
`src/tac.ml` already produces) to LLVM IR, runs LLVM's optimizer (`opt -O2`) on it, turns the
result into assembly with `llc`, and links that exactly as before (gcc plus `libpclrt.a`).
Without `-O`, nothing changed: the native backends (`src/codegen.ml`, `src/codegen_arm64.ml`)
are still the default. The `.imm` file and `-i` still show the unoptimized quadruples.

```
                    ┌─ no -O ─> codegen.ml / codegen_arm64.ml ──────────────┐
source -> parse -> semantic -> TAC                                           ├─> .asm -> gcc + libpclrt.a -> a.out
                    └─ -O ────> llvmgen.ml -> opt -O2 -> llc ───────────────┘
```

## Files

- **`src/llvmgen.ml`** (new): TAC to LLVM IR text. `Llvmgen.generate quads units` returns
  the whole module as a string. It reuses `Tac.split` (cuts the flat quadruple list into one
  list per unit) and two helpers from `codegen.ml`, `param_index` and `is_literal`.
- **`src/main.ml`**: `-O` sets `o.optimize`. `final_code` takes the LLVM path when it is set.
  `llvm_pipeline ~asm` writes the IR to a temporary `.ll` file and runs
  `opt -O2 -mtriple=<triple> -S`. With `~asm:true` it then runs
  `llc -O2 -mtriple=<triple> -relocation-model=pic` (plus `--x86-asm-syntax=intel` on x86)
  and returns the assembly text. `llvm_triple` maps each `--target` to an LLVM triple. New flag
  `--emit-llvm`: stdin to stdout, the IR, optimized when `-O` is also given.
- **`Makefile`**: builds `llvmgen.cmx` between `codegen_arm64.cmx` and `main.cmx`.
- **`test/run_tests.sh`**: runs every runnable program a second time with `-O` when `opt`
  and `llc` are on the PATH, labelling those results `-O`. Otherwise it skips them with a
  note. It no longer lists `FO_poly_ode` as a known difference, since that passes now.
- **README.md, requirements.md, docs/**: how to install LLVM and what `-O` does.

## Why LLVM, why like this

The team chose "LLVM for starters": get Phase 5 working now, and maybe replace it with an
optimizer of our own later (SPEC.md gives a +0.5 bonus for that). Three choices follow from
it:

1. **LLVM only under `-O`.** The native backends earn the "final code" bonus and keep
   working untouched. Replacing the LLVM path later means changing one branch in
   `final_code`.
2. **From the TAC, not the AST.** The TAC is the project's IR, and its side table
   (`Tac.unit_info`) already gives each unit's nesting level, parameters, locals and the
   type of every temporary. The lowering never has to redo type checking.
3. **Text IR and the command-line tools, not OCaml bindings.** No opam packages, no version
   lock between OCaml and LLVM. Anyone can read or check the output with `--emit-llvm`
   (and `llvm-as file.ll` to validate it).

## The storage model

The lowering is as naive as the -O0 backends on purpose: every variable and temporary has a
memory slot, and every quadruple loads its operands and stores its result. LLVM's
`mem2reg`/SROA passes turn slots into registers when nothing else can see them, and that is
most of the speed-up.

| PCL thing | LLVM storage |
|---|---|
| main's variables | `@"g.<name>" = internal global <type> zeroinitializer` |
| another unit's parameters and locals | fields of its frame struct `%"frame.<id>"` (alloca) |
| temporaries `$tN` | `%"t.$tN" = alloca <type>` |
| `result` | `%result = alloca <type>` |
| a string literal | `@"s.N" = private global [n x i8] c"...\00"` (writable: a literal is an l-value) |

Each non-main unit's frame struct is `{ ptr, <params...>, <locals...> }`:

- **Field 0 is the static link**, a pointer to the frame of the lexically enclosing unit.
  For a unit declared directly in main it is `null`, because main's variables are globals
  and main has no frame.
- **A by-value parameter's field holds the value**; a **by-reference parameter's field
  holds the address** it refers to.
- **To reach a variable of an enclosing unit**, load field 0 once per level of difference,
  then use a `getelementptr` to the field (`frame_at` and `addr_of` in `llvmgen.ml`). This is
  the same static-link scheme as `codegen.ml`, with a struct field instead of `[rbp+16]`.
- **The frame is zeroed on entry** with `llvm.memset`, so a local read before it is
  assigned reads 0 at every optimization level. Temporaries and `result` are kept out of the
  struct: no other unit ever refers to them, so LLVM can always promote them.

PCL types map to LLVM types as follows, which are the sizes `Tac.sizeof` already assumes:

| PCL | LLVM |
|---|---|
| `integer` | `i64` |
| `real` | `double` |
| `boolean`, `char` | `i8` |
| `^t` | `ptr` |
| `array [n] of t` | `[n x t]` |

Because the sizes match, the byte counts Tac computes (for `new`, and for array copies)
are right for LLVM too.

## Units and calls

- Each unit becomes `define internal <ret> @"u.<id>"(ptr %sl, <params...>)`; main becomes
  `define i32 @main()` and returns 0. Unit ids are already unique (Tac renames a second
  `helper` to `helper$1`). LLVM names are always quoted, so `$` and `.` need no mangling.
- On entry, a unit zeroes its frame, stores `%sl` into field 0 and copies each parameter
  into its field.
- **`par` quadruples** queue their argument. A by-value argument's value is loaded *at
  the `par`*, not at the `call`, because a nested call between the two could change it (`f(a,
  g(b))`). A literal is kept as text until the call, where the formal's type is known (a
  `1` can be an `i64`, an `i8` boolean or a `double`). A by-reference argument queues the
  address.
- **`call` takes its own number of arguments off the queue**, converts integer to real
  where the formal is `real`, and passes the static link: the frame of the callee's
  enclosing unit, computed with `frame_at`.
- **Runtime functions** (`pcl_writeInteger`, ...) are called with their C signatures from
  `runtime/pclrt.c`. `char` and `boolean` parameters and results are `i8 zeroext`, which is
  how C passes `unsigned char`.

## Control flow

LLVM wants basic blocks: straight-line code that ends in exactly one branch or return. The
quadruples have labels and jumps instead, so:

- **`label` starts a block.** Its name is `"g.$Lk"` for a generated label and `"u.<name>"`
  for a user label; the prefixes keep them clear of `entry` and the made-up names below.
  If the previous block has no branch at its end, a `br` to the new block is added first
  (fall-through).
- **`jump` becomes `br label`.** Any quadruple after it, before the next label, goes into a
  fresh `"dead.N"` block. It can't be reached, but LLVM still needs it in a block, and `opt`
  deletes it.
- **A relational quadruple** (`<, a, b, L`) is a conditional jump. It becomes `icmp`
  (`fcmp` if either side is real), then `br i1 %c, label L, label "next.N"`, and code
  continues in `"next.N"`. The comparison type is the non-literal operand's type, so `nil`
  (the literal `0`) compared to a pointer becomes `null`, and `0` compared to a boolean
  becomes `i8 0`.
- **The quadruples end every unit** with its exit label (`return` jumps there). The
  epilogue after the last quadruple loads `%result` and returns it, or returns `void` or
  `i32 0`.

## Quadruple by quadruple

| Quadruple | LLVM IR |
|---|---|
| `:=, a, -, r` | load `a` as `r`'s type (with `sitofp` for integer to real), store into `r`. Arrays: `llvm.memcpy` of `sizeof` bytes |
| `+ - *` with a real result, `/` | `fadd` `fsub` `fmul` `fdiv` on `double` |
| `+ - * div mod` (integer) | `add` `sub` `mul` `sdiv` `srem` on `i64` (`srem` matches x86's `idiv` remainder) |
| `uminus` | `fneg` or `sub i64 0, x` |
| `= <> < <= > >=` | `icmp eq/ne/slt/sle/sgt/sge` or `fcmp oeq/une/olt/ole/ogt/oge`, then a conditional `br` |
| `jump`, `label` | `br`, a new block |
| `ifb, x, -, z` | `icmp ne i8 x, 0`, then a conditional `br` |
| `addr, x, -, t` | store `x`'s address into `t` |
| `array, a, i, t` | `getelementptr <elem>, ptr <base>, i64 i`. The base is `a`'s address, or the pointer `a` holds if it has type `^array` |
| `=*, p, -, t` | `load` through `p` (arrays: `memcpy` into `t`'s slot) |
| `*=, p, v, -` | `store` through `p` (arrays: `memcpy` from `v`) |
| `data, "s", -, t` | nothing in the code: `t` *is* the global `@"s.N"` |
| `par`, `call` | see "Units and calls" |
| `new`, `newarr` | `call ptr @pcl_new(i64 bytes)` (`newarr` multiplies first) |
| `dispose`, `disposearr` | `call void @pcl_dispose(ptr)` |

## A worked example

```pascal
program ex;
var total : integer;
procedure add (n : integer);
  procedure bump (var x : integer);
  begin x := x + n end;
begin bump(total) end;
begin total := 1; add(41); writeInteger(total) end.
```

Its quadruples (`pclc -i`) include `+, x, n, $t0` and `:=, $t0, -, x` for `bump`. With
`pclc --emit-llvm`, `bump` becomes, in part:

```llvm
%"frame.bump" = type { ptr, ptr }        ; static link, then var x (an address)
define internal void @"u.bump"(ptr %sl, ptr %p0) {
  ...
  %r1 = getelementptr %"frame.bump", ptr %frame, i32 0, i32 1
  %r2 = load ptr, ptr %r1                ; x is var: its field holds the address
  %r3 = load i64, ptr %r2                ; the value of x
  %r4 = load ptr, ptr %frame             ; static link -> add's frame
  %r5 = getelementptr %"frame.add", ptr %r4, i32 0, i32 1
  %r6 = load i64, ptr %r5                ; n, a parameter of add
  %r7 = add i64 %r3, %r6
  ...
```

and `add` calls it with its own frame as the static link: `call void @"u.bump"(ptr %frame,
ptr %r1)`. With `pclc -O --emit-llvm` the whole program is inlined and folded down to:

```llvm
define noundef i32 @main() local_unnamed_addr {
entry:
  tail call void @pcl_writeInteger(i64 42)
  ret i32 0
}
```

## How it was verified

- **`make test`: 127 passed, 0 failed.** That is the 83 earlier tests, plus every runnable
  program (6 in `test/`, 3 in `test/extra/`, 35 from the course) compiled with `-O` and
  compared with its expected output. That includes `knights_tour`, `mergesort`, `quicksort`,
  `mandelbrot`, `neural_simple`, `chip8` and the pointer-heavy `test/extra` programs.
- A separate program exercising three-level static links, forward mutual recursion, `var`
  real parameters, int-to-real conversion, labels, `new`/`dispose []`, `div`/`mod` of
  negatives and `round`/`trunc` printed the same at `-O` as at -O0.
- **Speed:** a sieve benchmark (nested procedure, 2,000,001-element boolean array, 20 rounds)
  ran in 0.94 s at `-O` against 2.24 s at -O0.
- **Error paths:**
  - `pclc -O` with no `opt` on the PATH exits 1 with "opt failed (-O needs LLVM's opt and llc
    on the PATH)".
  - `./a.out && ./a.out` prints twice (exit code 0).
  - `.imm` and `.asm` are still written next to the source.
- **Other targets:** `-O -f` with `--windows`, `--mac`, `--mac-intel` and `--arm64-linux`
  produced assembly for every test program (176 runs). Nothing was assembled or run for those
  targets, because this machine has no cross toolchains.

Tested with LLVM 18.1.3. The IR uses opaque pointers (`ptr`), so LLVM 15 is the minimum.

## Known limitations

- **Invalid programs.** To LLVM, an out-of-bounds index, a `nil` dereference or a division
  by zero is undefined behaviour. At `-O` such programs may behave differently from -O0;
  valid programs do not. Runtime checks (still open) would settle it.
- **`-i` and `.imm`** show the TAC before optimization. The optimized form exists only as
  LLVM IR (`--emit-llvm -O`).
- **Runtime calls.** The math functions are called as `pcl_sqrt` etc., so LLVM doesn't
  recognise them as `sqrt` and can't fold `sqrt(16.0)` at compile time.
- **Test coverage of `-O`** depends on LLVM being on the PATH; see PROGRESS.md's Known
  Issues for CI.

## Debugging the LLVM path

```bash
./pclc --emit-llvm < prog.pcl > prog.ll        # the IR before optimization
llvm-as prog.ll -o /dev/null                   # is it valid IR? (names the bad line)
./pclc -O --emit-llvm < prog.pcl               # after opt -O2
./pclc -O -f < prog.pcl                        # the assembly llc makes
```

If `-O` output differs from -O0, compare `--emit-llvm` (unoptimized) against
`pclc --raw-quads` (the internal quadruples the lowering reads; `-i` shows the book's
notation instead) quadruple by quadruple. The lowering is one quadruple at a time, so a wrong one is usually
visible locally.

## Replacing LLVM later (the +0.5 bonus)

An optimizer of our own would be a function from quadruples to quadruples, `Tac.quad list ->
Tac.quad list`, keeping `unit_info` consistent (`temps` for any temporaries it adds or
removes). It would run in `final_code` when `optimize` is set, in place of the
`llvm_pipeline` call, and its output would feed the native backends. Natural first passes:

- constant folding
- copy propagation
- removing unreachable quadruples after a `jump`
- jump-to-jump threading
- dead temporary elimination

`codegen.ml`'s `split` already gives one quadruple list per unit to work on. The `-O` runs
in `make test` would check it with no changes to the tests. Whether `.imm` should then show
the optimized quadruples is a question for the course's requirements.
