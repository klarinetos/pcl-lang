# Quadruples in the Course Book's Notation (and the Last Parser Conflict)

Explainer for two changes made in December 2026, aimed at a teammate (or their agent) picking
up the code. It is a one-time reference, not kept in sync. The notation itself is in
`docs/SPEC.md` §9, and the design decision in `docs/IMPLEMENTATION.md`.

## Why

The PDF says the quadruples "should have the form proposed in the book and in the
lectures", and intermediate code is worth 2.0 of the 6 units. Until now `-i` and `.imm`
printed the project's own opcodes (`begin_block`, `par x, CV|REF`, `label` quadruples, jumps
to `$L3`), which no one had checked against the course. Separately, every build printed
`1 shift/reduce conflict`, which graders tend to notice.

## Where the notation comes from

The course page (courses.softlab.ntua.gr/compilers/2026a/) names the book: Papaspyrou and
Skordalakis, *Μεταγλωττιστές*. The 2026 intermediate-code lecture uses only generic
`x := y op z`. Two older slide sets by Papaspyrou and Sagonas define the book's notation:

- the full 2011 lecture deck (`2012a/slides.pdf`), chapter "Γλώσσα τετράδων", with a worked
  PCL `quicksort`
- the quadruples lab (`2016a/Labs/quads.pdf`)

SPEC.md §9 now has the operator table and lists the two choices the slides leave open
(below).

## Two forms of the same quadruples

Nothing the backends read was renamed. `src/tac.ml` still generates the **internal**
quadruples. `codegen.ml`, `codegen_arm64.ml` and `llvmgen.ml` consume them unchanged, and
`pclc --raw-quads` prints them. What changed is the printer behind `-i` and `.imm`:
`Tac.book_format` translates the internal list into the **book's** notation. That form is
only ever read by people.

Rewriting the internal IR into the book's form would have meant numeric jump targets and
address operands inside three backends, for no difference in the program, so the change was
confined to the printer. There is one exception, which was worth making internal: **`ifb`**.
Where a condition is a plain boolean value (`if b then`, `while not done do`), `Tac.gen_bool`
used to emit `<>, b, 0, L`. It now emits the book's `ifb, b, -, L`, and all three backends
implement it (x86-64 `test`/`jne`, AArch64 `cmp`/`b.ne`, LLVM `icmp ne i8`).

A smaller internal cleanup: turning a condition into a 0/1 value (`materialize_bool`) used
to end with a jump to the very next quadruple. It now falls through.

## How `book_format` translates

It goes one unit at a time (`Tac.split`, moved here from `codegen.ml`), inner units first,
in three passes.

**1. Translate each internal quadruple into zero or more book quadruples:**

| Internal | Book |
|---|---|
| `begin_block` / `end_block` (around the unit) | `unit, p, -, -` / `endu, p, -, -`; main is named after the program (`unit_info.name`) |
| `label, -, -, $Lk` | removed; a marker remembers where it was |
| `label, -, -, l` (user label) | `label, -, -, l` |
| `jump, -, -, $Lk` | `jump, -, -, N` |
| `jump, -, -, <exit label>` | `ret, -, -, -` (that jump is a `return`) |
| `jump, -, -, l` (goto) | `jumpl, -, -, l` |
| `<, a, b, $Lk` etc. | `<, a, b, N` |
| `ifb, x, -, $Lk` | `ifb, x, -, N` |
| `addr, x, -, $t` | removed; `$t` prints as `{x}` |
| `data, "s", -, $t` | removed; `$t` prints as `"s"` |
| `=*, p, -, t` | `:=, [p], -, t` |
| `*=, p, v, -` | `:=, v, -, [p]` |
| `par, x, CV, -` | `par, x, V, -` |
| `par, $t, REF, -` | `par, [$t], R, -`, or `par, x, R, -` when `$t` is `{x}` (since `[{x}]` is `x`) |
| `call, f, n, $t` | `par, $t, RET, -` (functions only), then `call, -, -, f` |
| `div`, `mod` | `/`, `%` (as in the slides' `quicksort`) |
| `uminus, x, -, t` | `-, 0, x, t` |
| `result` | `$$` |
| `new`, `newarr`, `dispose`, `disposearr` | unchanged (the book has none) |

**2. Number the quadruples.** Numbering is consecutive from 1 across the whole program. A
marker takes the number of the next quadruple, which is the `endu` if the label was last.

**3. Print.** Jump targets become numbers, and each temporary gets `$1, $2, ...` the first
time it is printed. Numbering is global, so a temporary never shares a number with one in
another unit.

## Compared with the slides' own example

Below is the `quicksort` from the slides, as `pclc -i` prints it, beside the slides' listing.
The first eight quadruples are identical, apart from where `8:` points:

```
pclc                                 slides
1: unit, quicksort, -, -             1: unit, quicksort, -, -
2: <=, n, m, 4                       2: <=, n, m, 4
3: jump, -, -, 5                     3: jump, -, -, 5
4: ret, -, -, -                      4: ret, -, -, -
5: :=, m, -, i                       5: :=, m, -, i
6: :=, n, -, j                       6: :=, n, -, j
7: <=, i, j, 9                       7: <=, i, j, 9
8: jump, -, -, 47                    8: jump, -, -, 41
9: array, a, i, $1                   9: array, a, i, $1
10: :=, [$1], -, $2                  10: +, m, n, $2
11: +, m, n, $3                      11: /, $2, 2, $3
12: /, $3, 2, $4                     12: array, a, $3, $4
13: array, a, $4, $5                 13: <, [$1], [$4], 15
14: :=, [$5], -, $6
15: <, $2, $6, 17
...
46: jump, -, -, 7                    40: jump, -, -, 7
47: par, a, R, -                     41: par, a, R, -
48: par, m, V, -                     42: par, m, V, -
49: par, j, V, -                     43: par, j, V, -
50: call, -, -, quicksort            44: call, -, -, quicksort
```

The remaining difference is visible at 10 and 14. `pclc` copies an array element into a
temporary before comparing (`:=, [$1], -, $2`), where the book compares `[$1]` directly. Both
are valid notation. Ours keeps operands evaluated left to right when a call could change the
element in between, so the internal generator was left alone. SPEC.md and PROGRESS.md
record this.

## The parser conflict

`ocamlyacc` reported one shift/reduce conflict (state 94 of `src/parser.output`). After
`( x` with `)` next, the parser could:

- shift, so `( x )` stays an **l-value** and `(x) := 1` works, or
- reduce `x` to an `expr` first, so it becomes a parenthesized r-value.

Shift is right, and was already what ocamlyacc picked by default, so behaviour was never
wrong. The fix makes the choice explicit. `expr: lvalue` gets a precedence
(`%prec LVALUE_AS_EXPR`) lower than the token `RPAREN`, and those two declarations, added
last in the precedence list, take part in no other conflict.

To check, I diffed `parser.output` before and after. The state tables are identical; only
the conflict notice is gone and the precedence-only terminal was added. `ocamlyacc` now
reports nothing.

## How it was verified

- **`make test`:** 127 passed, 0 failed (`ifb` runs in the native and `-O` (LLVM)
  pipelines).
- **The course's own scripts:** `test-correct.py` 35/35, `test-erroneous.py` 35/35, and
  35/35 through a wrapper adding `-O`.
- **A checker over the `-i` output** of every test program (38 distinct programs) found:
  - numbering consecutive from 1, and every jump target a quadruple of the same unit (never
    its `unit` quadruple)
  - every line has four fields
  - no `$t`, `$L`, `addr`, `data`, `begin_block`, `CV`/`REF` left over (two hits were
    `chip8.pcl`'s variable named `addr`)
  - only the book's operators, plus `new`/`newarr`/`dispose`/`disposearr`
- **By hand:** a program with a nested function, `result`, `goto`, `@`, `new`/`dispose`,
  unary minus, `and`/`not` and a string argument. Every quadruple was checked against the
  source.
- **ARM:** `--arm64-linux -f` produced assembly for every test program (so ARM accepts
  `ifb`). It was not run, since there is no ARM toolchain here.

## Debugging

```bash
./pclc -i < prog.pcl            # the book's notation (what .imm holds)
./pclc --raw-quads < prog.pcl   # what the backends read, with $L labels and addr/data
```

A backend bug is found with `--raw-quads`, and a question about the printed form with `-i`.
