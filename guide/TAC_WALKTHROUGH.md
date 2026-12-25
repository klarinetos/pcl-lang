# Intermediate Code (TAC) Walkthrough

> **Out of date.** This describes the first version of the quadruples (`begin_block`, `addr`,
> `=*`, `*=`, `CV`/`REF`, symbolic labels). Since December 2026 they are the course book's
> notation; see `guide/BOOK_QUADS_WALKTHROUGH.md`. The ideas below (jumping code, the side
> table, temporaries) still apply.

Explainer for Phase 4 (`src/tac.ml`), built on the `codegen` branch. Same deal as the other
walkthroughs — a one-time reference for understanding the code, not part of Claude's working
context, and not kept in sync automatically if the code changes later.

## What SPEC.md actually pins down, and what it doesn't

SPEC.md §9 fixes the *outer* format only: quadruples "formatted equivalently to
`printf("%d: %s, %s, %s, %s\n", ...)`" — a running index, then four string fields. It
explicitly defers the *opcode set itself* to "what's proposed in the book and in the lectures,"
material this repo doesn't have. So every mnemonic below (`addr`, `array`, `=*`, `*=`, `par`,
`begin_block`, …) is this project's own choice, picked to match the classic Aho/Sethi/Ullman
"quadruple" scheme — almost certainly what the SPEC caveat is pointing at, but **not confirmed
against the actual course slides**. If those turn out to use different names for the same
operations, only the opcode strings need to change; the generation logic (what gets emitted, in
what order, from what AST shape) doesn't depend on what the opcodes are called.

## The opcode table

| Opcode | Fields | Meaning |
|---|---|---|
| `:=` | a1=value, res=target | target := value |
| `+` `-` `*` `/` `div` `mod` | a1, a2, res=temp | arithmetic (same mnemonic regardless of int/real — see below) |
| `uminus` | a1, res=temp | temp := -a1 |
| `addr` | a1=name, res=temp | temp := address of name |
| `array` | a1=base, a2=index, res=temp | temp := address of base[index] |
| `=*` | a1=address, res=target | target := *address (load) |
| `*=` | a1=address, a2=value | *address := value (store) |
| `data` | a1="text", res=temp | temp := base address of a fresh string-literal constant |
| `=` `<>` `<` `<=` `>` `>=` | a1, a2, res=label | conditional jump: if (a1 op a2) goto label |
| `jump` | res=label | unconditional goto |
| `label` | res=label | label definition (no-op marker) |
| `par` | a1=value-or-address, a2="CV"/"REF" | pass one actual argument, immediately before `call` |
| `call` | a1=routine, a2=argcount, res=temp-or-"-" | invoke; res holds a function's return value |
| `begin_block` / `end_block` | res=unit name | brackets one structural unit's quadruples (the top-level program's own block is named the reserved word `"program"`, never the program's own declared name - see below) |
| `new` | a1=size-bytes, res=temp | allocate; temp := its address |
| `newarr` | a1=elem-size, a2=count, res=temp | allocate count*elem-size bytes; temp := its address |
| `dispose` / `disposearr` | a1=pointer value | free the object/array the pointer points to |

Absent fields print as `-`. Booleans render as `"0"`/`"1"` (not `"true"`/`"false"`), matching
SPEC.md §3's declared runtime representation directly, rather than a symbolic form a backend
would have to translate anyway. `nil` renders as `"0"` for the same reason (§3: a pointer is an
8-byte address; the null one is all-zero).

**A real bug this surfaced, not just a hand-trace blind spot:** the top-level program's
`begin_block`/`end_block` originally used `prog.pname` as its name - but SPEC.md §4's grammar
makes the program name just another identifier, free to collide with any nested unit declared
inside it. `test/reverse.pcl` does exactly this (`program reverse;` containing its own
`procedure reverse`), which made the two units' quadruple blocks indistinguishable by name -
not caught by hand-tracing the `.imm` text (nothing about it *looks* wrong - two valid-looking
`begin_block` markers), only by actually trying to execute the generated code with a second,
independent program (see `guide/TCI_WALKTHROUGH.md`) that has to resolve a block by name to run
it. Fixed by using the reserved keyword `"program"` as the top-level block's name instead -
guaranteed collision-free, since no declared identifier can ever equal a keyword (SPEC.md §1).

## Types: a side table, not part of the quadruples

The quadruple text carries no types, and the AST is not annotated by semantic analysis. A
backend needs them (integer and real use different instructions, `char` is 1 byte), so
`tac.ml` records them while generating:

- `generate_full` returns the quadruples plus one `unit_info` per unit: parent, nesting level,
  parameters, locals, the unit declaring each visible variable, and the type of every temporary.
- Each temporary gets its type when it is created (`new_temp st ty`), derived from its operands
  with `type_of`.
- Arithmetic opcodes stay the same for integer and real; the backend picks the instruction from
  the types and converts integer operands of a real operation itself.

`generate` returns only the quadruples, for `-i` and the `.imm` file.

The generator re-walks `Symtab` as `Semantic` does, which also lets a call site resolve to the
right unit. Two units with the same name are told apart in the output (`helper`, `helper$1`).

## Jumping code for booleans (why and/or/not/relops are special)

SPEC.md §5.3 requires `and`/`or` to short-circuit — the second operand must not even be
*evaluated* once the first alone decides the result. A value-producing boolean op (`and` as an
ordinary arithmetic-style instruction, both operands always evaluated first) cannot give that
for free; the classic fix, and the one used here, is **jumping code**: `gen_bool e ~tl ~fl`
emits instructions that jump to `tl` or `fl` without ever materializing a boolean *value* at
all.

```
EBinop (And, a, b) ->
  lmid = new_label ()
  gen_bool a ~tl:lmid ~fl        (* b's code only exists after this label *)
  label lmid
  gen_bool b ~tl ~fl
```

`b`'s instructions are textually *after* the jump that would skip them — they are only ever
reached by actually falling through from `a`'s own jumping code, which is what short-circuiting
*is* at the instruction level. `or` is the mirror image, and `not` just swaps `tl`/`fl` in the
recursive call rather than emitting anything of its own.

Only four AST shapes get this treatment: `and`, `or`, `not`, and a bare relational comparison
(`=`,`<>`,`<`,`<=`,`>`,`>=`) — these are the ones with no natural *stored* value, only a
yes/no outcome. Everything else boolean (a variable, a function call, an indexed/dereferenced
element) already holds a real `0`/`1` byte in memory, so it's loaded the ordinary way and
compared against `0` in `gen_bool`'s fallback case — no special form needed.

When a boolean expression is needed as a *value* rather than a branch (assigned, passed as an
argument, returned), `materialize_bool` runs the same `gen_bool` jumping code into two fresh
labels, then stores `1`/`0` at each and joins — this is also where and/or/not are still
correctly short-circuited even when the result is going to be stored, not just branched on.

## Addressing: `addr`/`array`/`=*`/`*=` as one uniform scheme

Three constructs all reduce to "compute an address, then load or store through it":
`@l` (address-of), `l[i]` (indexing), and `e^` (pointer dereference). Two helper functions
handle all three uniformly:

- **`gen_lvalue_base`**: an operand usable as the *base* of an `array` instruction — the
  variable's own name if it already denotes a whole array (`x[i]`, base = `"x"`, no instruction
  needed), or a computed address if it denotes one through a further indirection (`x[i][j]`'s
  outer index needs `x[i]`'s *address* as the next base, not its "address of an address").
- **`gen_lvalue_addr`**: the address of *any* l-value — used directly by `@`, by a by-reference
  actual argument, and internally by `gen_lvalue_base`'s nested-indexing case.

A pointer dereference (`e^`) needs no extra `addr` step at all: a pointer *variable's own
value* already **is** an address, so `gen_lvalue_addr (EDeref inner) = gen_expr inner` — just
load the pointer normally; there's nothing further to compute. This is also why a by-reference
array-element argument (`swap(x[i], x[i+1])` in `bsort.pcl`, verified below) correctly passes
the *element's computed address* (via `array`) rather than its value, with no special-casing
needed beyond "by-ref arguments always go through `gen_lvalue_addr`."

A string literal (`EString`) is handled the same way, through a `data` pseudo-op that hands
back a temp behaving exactly like any other array-of-char base — nothing downstream needs to
know a given base came from a literal rather than a declared variable.

## What the quadruples leave to the backend

- **Non-local variable access.** A nested procedure reading an *enclosing* unit's local is
  emitted as a bare name, exactly like any other variable — no static/access-link mechanics at
  the TAC level. A backend must handle this: `reverse.pcl`'s `procedure reverse` writes the
  top-level `r`.
- **By-reference parameter representation.** Referenced as a bare name within its own unit (see
  above); the fact that it's "really" an indirection only changes codegen at the call site.
- **Whole-array assignment** is a plain `:=` (a string literal on the right is a `data` temp);
  the backend copies the bytes. Copying an array that is itself an element of an array is still
  unsupported.
- **Array-bounds / nil-dereference checking.** SPEC.md doesn't ask for runtime checks in the
  IR itself, and none are emitted — `array`/`=*`/`*=` trust their operands the way the
  interpreter's own `type_of_lvalue`/`type_of_expr` already do.

## Temporaries and labels

Generated temporaries are `$t0, $t1, ...` and labels `$L0, $L1, ...`, restarting in each unit.
The `$` keeps them from colliding with user identifiers. In `x + f()`, `x` is copied to a
temporary before the call, so operands are evaluated left to right.

## How I actually verified this works

This records the first Phase 4 verification; for later checks that run the generated code, see
`guide/TCI_WALKTHROUGH.md` and `guide/CODEGEN_WALKTHROUGH.md`.

Built with the same OCaml 4.14.1 WSL Ubuntu setup as every previous phase; `make` produces
`pclc` cleanly with no warnings.

**All 6 `test/*.pcl` files compile to `.imm` with no errors**, and every one was hand-traced
against its source, not just "produced *some* output":
- `hello.pcl` — the full `data` → `addr` → `par REF` → `call writeString` sequence for one
  string literal.
- `mean.pcl` — the `while`/`if`-without-`else` control-flow shapes, and the exact arithmetic
  chain for `seed := (seed*137+221+i) mod n`, confirmed instruction-by-instruction.
- `primes.pcl` — recursive self-calls (`prime(-n)` inside `prime`'s own body) resolve
  correctly via the Symtab re-walk; and, most importantly, `(number <> limit) and
  prime(number+1)`'s jumping code was traced label-by-label and confirmed to be genuine
  short-circuit structure (the right operand's `call`/comparison instructions are only
  reachable by falling through from the left operand's own conditional jump, not evaluated
  unconditionally).
- `hanoi.pcl` — nested-procedure block structure (`move`'s `begin_block`/`end_block` emitted
  inside `hanoi`'s own, before `hanoi`'s statements) and by-reference `array of char`
  parameters referenced as plain names.
- `bsort.pcl` — confirmed `swap(x[i], x[i+1])` passes the *computed element addresses*
  (`array` then `par ... REF`), not the values, matching call-by-reference semantics for an
  indexed actual argument; confirmed `x[i] := seed` lowers to `array` + `*=` (address then
  store), and a read like `x[i] > x[i+1]` lowers to `array` + `=*` (address then load).
- `reverse.pcl` — `result` used as a pseudo-variable throughout `strlen`, and `s[l-i-1]`'s
  left-to-right arithmetic chain confirmed to compute `l-i` before subtracting `1`, matching
  the source's own left-to-right grouping.

**Synthetic tests for what the 6 examples don't exercise** (written to a scratch directory,
generated, hand-traced, then deleted — same convention as every previous phase):
- `new p` / `new [10] q` / `p^ := 42` / `q^[i] := i` / `@x` / `px^ := px^ + 1` / `dispose p` /
  `dispose [] q` — every pointer operation SPEC.md §6 describes, confirmed correct via the
  `addr`/`array`/`=*`/`*=` addressing scheme, including that `dispose` correctly nils the
  pointer afterward (`*= <addr-of-p>, 0`), per SPEC.md §6's "after execution, l is nil."
- `label`/`goto` implementing a counted loop — confirmed user label names (`loop`, `done`) are
  used verbatim as jump targets, interleaved correctly with generated labels. (Generated temps
  and labels were originally `t0`/`L0`, which are legal PCL identifiers: a user variable `t0`
  was silently overwritten and a user label `L1` was defined twice. They are now `$t0`/`$L0`,
  which no identifier can spell. The hand-traces here that mention `t0`/`L0` predate that.)
- A semantically invalid program (bad assignment + undefined identifier) through the real
  `pclc` CLI — confirmed both errors are still reported (`Semantic.check_program` runs before
  `Tac.generate` ever does) and no `.imm` file is produced.
- The `-i` flag against `hello.pcl` via stdin — confirmed byte-for-byte identical output to
  the default-mode `.imm` file for the same source.

## Known gaps

- The exact opcode mnemonics are this project's own invention, not confirmed against the
  course's actual lecture material (see the top of this document).
- No optimization (Phase 5) has run — the TAC is intentionally naive/unoptimized (e.g.
  `EUnop (UPlus, a)` is the only "optimization," a true no-op with no instruction at all;
  everything else, including trivially foldable constant arithmetic, emits a real instruction).
