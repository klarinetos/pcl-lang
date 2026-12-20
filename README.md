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

## Download

You do not need OCaml, or to build anything. Pick your system below. All files are on the
[releases page](https://github.com/klarinetos/pcl-lang/releases).

Afterwards, check it works. Save this as `hello.pcl`:

```
program hello;
begin
  writeString("Hello, world!\n")
end.
```

then compile and run it (on Windows the program is `a.exe`, not `a.out`):

```bash
pclc hello.pcl
./a.out
```

### macOS (Apple Silicon and Intel)

With [Homebrew](https://brew.sh):

```bash
brew install klarinetos/tap/pclc
```

Homebrew picks the right build for your Mac. Without Homebrew, install the compiler tools once
with `xcode-select --install`, then download the archive for your Mac (`arm64` for Apple
Silicon, `x86_64` for Intel):

```bash
curl -LO https://github.com/klarinetos/pcl-lang/releases/latest/download/pcl-lang-macos-arm64.tar.gz
tar -xzf pcl-lang-macos-arm64.tar.gz
export PATH="$PWD/pcl-lang-macos-arm64:$PATH"
```

Download with `curl` as above. A browser download is quarantined by macOS, which can refuse to
run `pclc`. Uninstall with `brew uninstall pclc`, or delete the folder.

### Debian and Ubuntu (x86-64 and ARM64)

```bash
curl -LO https://github.com/klarinetos/pcl-lang/releases/latest/download/pcl-lang-linux-x86_64.deb
sudo apt install ./pcl-lang-linux-x86_64.deb
```

On an ARM64 machine, use `pcl-lang-linux-arm64.deb`. `apt` also installs `gcc` for you.
Uninstall with `sudo apt remove pclc`.

### Other Linux (x86-64 and ARM64)

Install `gcc` with your package manager, then:

```bash
curl -LO https://github.com/klarinetos/pcl-lang/releases/latest/download/pcl-lang-linux-x86_64.tar.gz
tar -xzf pcl-lang-linux-x86_64.tar.gz
export PATH="$PWD/pcl-lang-linux-x86_64:$PATH"
```

Use `pcl-lang-linux-arm64.tar.gz` on ARM64. Keep the folder's contents together. To keep `pclc`
on your `PATH`, put the `export` line in your shell's startup file. If you use Homebrew on
Linux, `brew install klarinetos/tap/pclc` works too.

### Windows (x86-64)

Download `pcl-lang-windows-x86_64-setup.exe` and run it. It installs for your user only (no
administrator needed) and can add `pclc` to your `PATH`. Open a new terminal afterwards. To
uninstall, use *Installed apps* in Windows Settings.

The installer is not code-signed, so SmartScreen may warn: click *More info*, then *Run
anyway*.

If you would rather not install anything, download `pcl-lang-windows-x86_64.zip`, unzip it,
keep its contents together, and add the folder to your `PATH`. No gcc or MinGW is needed in
either case.

The Windows download includes an assembler, linker and libraries from
[MSYS2](https://www.msys2.org) in `mingw/`, under their own licenses; their source code is
`windows-toolchain-sources.tar` in the same release. You do not need it to use `pclc`.

### Checking a download

You can check that a file was built by this repository's workflow with
`gh attestation verify <file> --repo klarinetos/pcl-lang`. GitHub also shows each file's
SHA-256 digest on the release page.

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

### macOS

```bash
xcode-select --install
brew install ocaml
```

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
| Linux ARM64 (cross-compiled from x86-64) | `make arm64` | `./pclc --arm64-linux program.pcl` |
| macOS Apple Silicon | `make` on the Mac | `./pclc program.pcl` |
| macOS Intel | `make` on the Mac | `./pclc program.pcl` |

On ARM64 Linux and on either kind of Mac, `make` and a plain `./pclc program.pcl` compile for that
machine.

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

## License

MIT, see [LICENSE](LICENSE).

## Authors

Anna Eirini Anagnostopoulou

Sotiris Gkiouleas

## Course

NTUA Electrical & Computer Engineering School
Compilers Course (2026)
Instructor: Kostis Sagonas
