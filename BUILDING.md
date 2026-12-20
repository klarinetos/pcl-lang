# Building pclc from source

Most people do not need this: see the [README](README.md) to install a prebuilt `pclc`. Build
from source if you want to change the compiler, or run it on a system we do not publish a
download for.

## Requirements

You need OCaml 4.14 or newer (with `ocamllex` and `ocamlyacc`, which come with it), `make` and
`gcc`. No opam packages are needed. Extra packages for other targets are listed in
[requirements.md](requirements.md).

### Linux (Ubuntu)

```bash
sudo apt update
sudo apt install ocaml make gcc
```

### macOS

```bash
xcode-select --install
brew install ocaml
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

`pclc` built this way is a Linux program, so always run it through `wsl`. To produce programs
that run on Windows itself, see [Targets](#targets).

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

## Targets

| Target | Build | Compile a program |
|---|---|---|
| Linux x86-64 (default) | `make` | `./pclc program.pcl` |
| Windows x86-64 (`.exe`) | `make windows` | `./pclc --windows program.pcl` |
| Linux ARM64 (cross-compiled from x86-64) | `make arm64` | `./pclc --arm64-linux program.pcl` |
| macOS Apple Silicon | `make` on the Mac | `./pclc program.pcl` |
| macOS Intel | `make` on the Mac | `./pclc program.pcl` |

On ARM64 Linux and on either kind of Mac, `make` and a plain `./pclc program.pcl` compile for
that machine.

Building a program for another system (cross-compiling) works for Windows and ARM64 Linux,
because MinGW and `aarch64-linux-gnu-gcc` are available on Linux. It does not work for macOS:
`--mac` (Apple Silicon) and `--mac-intel` still write correct macOS assembly on any system, and
`-f` prints it, but turning it into an executable needs Apple's linker and libraries, so that
last step only works on a Mac. We keep the flags because they were how the Mac backends were
written and checked before CI could run on Macs.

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
│   ├── codegen.ml         # x86-64 code generation (Linux, Windows, Intel Mac)
│   ├── codegen_arm64.ml   # ARM64 code generation
│   └── main.ml            # Command line
├── runtime/pclrt.c        # Standard library
├── test/                  # Example programs and the test script
├── packaging/             # .deb and Windows installer
├── guide/                 # Explanations of each phase
├── docs/                  # Language spec and progress notes
├── requirements.md
└── Makefile
```
