# Build requirements

These are for building `pclc` from source. The prebuilt downloads need less; see the README.

`pclc` is written in OCaml. Each target also needs a C toolchain to build the runtime library
and to assemble and link your programs.

Package names below are for Ubuntu (including Ubuntu under WSL2 on Windows).

## All targets

```bash
sudo apt update
sudo apt install ocaml make gcc
```

`ocaml` provides `ocamlopt`, `ocamllex` and `ocamlyacc` (tested with 4.14). No opam packages
are needed.

## Optimization (`-O`)

`pclc -O` optimizes through LLVM, running its `opt` and `llc` from the PATH. LLVM 15 or later
is needed (tested with 18.1). Without `-O`, nothing below is needed.

```bash
sudo apt install llvm       # Ubuntu; on a Mac: brew install llvm, then add its bin/ to PATH
```

`make test` also runs every program with `-O` when `opt` and `llc` are found, and skips those
runs (with a note) when they are not.

## Per target

| Target | Extra packages | Build | Compile a program |
|---|---|---|---|
| Linux x86-64 (default) | none | `make` | `./pclc prog.pcl` |
| Windows x86-64 | `gcc-mingw-w64-x86-64` | `make windows` | `./pclc --windows prog.pcl` |
| Linux ARM64 | `gcc-aarch64-linux-gnu` | `make arm64` | `./pclc --arm64-linux prog.pcl` |
| macOS (Apple Silicon or Intel) | see below | `make` | `./pclc prog.pcl` |

The default output is `a.out`, or `a.exe` for Windows.

### Windows

Install WSL2 first (PowerShell as Administrator: `wsl --install -d Ubuntu`). `pclc` runs
inside WSL; only the programs it produces with `--windows` run natively on Windows.

### Linux ARM64

To run ARM64 programs on an x86-64 machine, also install the emulator:

```bash
sudo apt install qemu-user
qemu-aarch64 ./a.out
```

### macOS

Run everything on the Mac itself:

```bash
xcode-select --install      # clang (used as gcc), make, ar
brew install ocaml
```

A `pclc` built on a Mac compiles for that kind of Mac by default.

On an ARM64 Linux machine, plain `make` is enough: the default target is that machine.
