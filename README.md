# pcl-lang

A compiler for the PCL programming language, written in OCaml. It generates assembly directly
(no LLVM).

## About PCL

PCL is a statically-typed, procedural language with Pascal-like syntax. It features:
- Basic types: `integer`, `real`, `boolean`, `char`
- Arrays (fixed and dynamic size)
- Pointers and dynamic memory management
- Nested functions and procedures with recursion
- Standard I/O and math library functions

This compiler implements the PCL language specification for NTUA's Compilers course.

## Installation

You need OCaml 4.14 or newer (with `ocamllex` and `ocamlyacc`, which come with it), `make` and
`gcc`. No opam packages are needed. Extra packages for other targets are listed in
[requirements.md](requirements.md).

### Linux (Ubuntu)

```bash
sudo apt update
sudo apt install ocaml make gcc
```

### Windows

Everything is built and run inside **WSL2** (Windows Subsystem for Linux). The repo can be
anywhere on your machine.

1. Open PowerShell *as Administrator* and run `wsl --install -d Ubuntu` (skip this if
   `wsl --list` already shows Ubuntu). Reboot if asked, then open the **Ubuntu** app once to
   choose a Linux username and password.
2. In the Ubuntu app, run the two `apt` commands from the Linux section above.
3. In PowerShell, in the repo folder, prefix commands with `wsl`:

   ```powershell
   wsl make
   wsl ./pclc test/hello.pcl
   wsl ./a.out
   ```

`pclc` is a Linux program, so always run it through `wsl`. To produce programs that run on
Windows itself, see [Targets](#targets).

### macOS (Apple Silicon, untested)

```bash
xcode-select --install
brew install ocaml
```

Pass `--mac` to `pclc`.

## Building

```bash
make            # builds pclc and the runtime library libpclrt.a
make clean      # removes intermediate files, keeps pclc and libpclrt.a
make distclean  # also removes pclc and the runtime libraries
```

`pclc` looks for the runtime library in its own directory, so keep them together.

## Testing

```bash
make test
```

Compiles and runs the programs in `test/` and the course's test programs, comparing each
output with its `.result` file, and checks that the course's erroneous programs are rejected.
The first run downloads the course tests from
[kostis/ntua_compilers](https://github.com/kostis/ntua_compilers) into `test/ntua/`
(needs `git` and a network connection). They are not part of this repository.

## Usage

```bash
./pclc program.pcl
./a.out
```

Compiling `program.pcl` produces:
- `program.imm` - intermediate code (quadruples), next to the source
- `program.asm` - x86-64 assembly (or the chosen target's), next to the source
- `a.out` - the executable, in the current directory

Options:

```bash
./pclc -o name program.pcl    # name the executable
./pclc -O program.pcl         # accepted, but no optimizations are implemented yet
./pclc -i < program.pcl       # print intermediate code to stdout
./pclc -f < program.pcl       # print assembly to stdout
```

The exit code is 0 on success and non-zero if compilation fails.

## Targets

| Target | Build | Compile a program |
|---|---|---|
| Linux x86-64 (default) | `make` | `./pclc program.pcl` |
| Windows x86-64 (`.exe`) | `make windows` | `./pclc --windows program.pcl` |
| Linux ARM64 (tested under QEMU) | `make arm64` | `./pclc --arm64-linux program.pcl` |
| macOS Apple Silicon (**untested**) | `make` on the Mac | `./pclc --mac program.pcl` |

## Example

```pcl
program hello;
begin
  writeString("Hello, world!\n")
end.
```

More examples are in `test/`.

## Limitations

- No optimizations.
- No runtime checks: an out-of-range array index or a `nil` dereference is not detected.
- Copying an array that is an element of another array (`m[1] := m[2]`) is not supported.
- `writeReal` prints in C's `%g` format.

## Project structure

```
pcl-lang/
├── src/
│   ├── lexer.mll          # Lexical analyzer (ocamllex)
│   ├── parser.mly         # Syntax analyzer (ocamlyacc)
│   ├── ast.ml             # Syntax tree
│   ├── symtab.ml          # Symbol table
│   ├── semantic.ml        # Semantic analysis
│   ├── tac.ml             # Intermediate code generation
│   ├── codegen.ml         # x86-64 code generation (Linux and Windows)
│   ├── codegen_arm64.ml   # ARM64 code generation
│   └── main.ml            # Command line
├── runtime/pclrt.c        # Standard library
├── test/                  # Example programs
├── guide/                 # Explanations of each phase
├── docs/                  # Language spec and progress notes
├── requirements.md
└── Makefile
```

## Authors

Anna Eirini Anagnostopoulou

Sotiris Gkiouleas

## Course

NTUA Electrical & Computer Engineering School
Compilers Course (2026)
Instructor: Kostis Sagonas
