# pcl-lang

A compiler for the PCL programming language, written in OCaml. It generates assembly directly
for Linux, macOS and Windows, on x86-64 and ARM64. With `-O` it optimizes through LLVM
instead, which must then be installed.

PCL is a statically-typed, procedural language with Pascal-like syntax: basic types (`integer`,
`real`, `boolean`, `char`), arrays, pointers and dynamic memory, nested procedures and
functions with recursion, and a small standard library. This compiler implements the PCL
specification for NTUA's Compilers course.

```pcl
program hello;
begin
  writeString("Hello, world!\n")
end.
```

## Install

You do not need OCaml, or to build anything. All files are on the
[releases page](https://github.com/klarinetos/pcl-lang/releases).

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

## Use

Save the program above as `hello.pcl`, then:

```bash
pclc hello.pcl
./a.out          # on Windows: .\a.exe
```

Compiling `hello.pcl` produces:
- `hello.imm` - intermediate code (quadruples, numbered, in the course book's notation), next to
  the source
- `hello.asm` - assembly for your system, next to the source
- `a.out` (`a.exe` on Windows) - the executable, in the current directory

Options:

```bash
pclc -o name hello.pcl    # name the executable
pclc -O hello.pcl         # optimize, through LLVM (needs opt and llc on the PATH)
pclc -i < hello.pcl       # print intermediate code (quadruples, in the course book's notation)
pclc -f < hello.pcl       # print assembly to stdout (optimized with -O)
pclc --emit-llvm < hello.pcl   # print the program as LLVM IR (optimized with -O)
```

By default `pclc` compiles for the machine it runs on. `--windows` and `--arm64-linux` build a
program for another system, which needs a cross-compiler; see
[BUILDING.md](BUILDING.md#targets). `--mac` and `--mac-intel` only write macOS assembly (use
`-f` to print it) unless you run `pclc` on a Mac; there is no way yet to build a Mac program
from another system. The exit code is 0 on success and non-zero if compilation
fails. More example programs are in [test/](test/).

## Limitations

- Optimization (`-O`) needs LLVM 15 or later (tested with 18): `sudo apt install llvm` on
  Ubuntu. Without `-O`, LLVM is not used. The intermediate code (`.imm`, `-i`) is the same
  with or without `-O`; the optimizing happens in LLVM.
- No runtime checks: an out-of-range array index or a `nil` dereference is not detected.
- Integer constants above 2^62 - 1 are rejected (the compiler's own integer limit), though
  integers are 64 bits at run time.
- `writeReal` prints in C's `%g` format, plus `.0` on a whole number (`2.0`, not `2`).

## Developing

To build `pclc` from source, run the tests, or see how the code is laid out, read
[BUILDING.md](BUILDING.md). The language itself is described in [docs/SPEC.md](docs/SPEC.md),
and [guide/](guide/) explains each compiler phase.

## License

MIT, see [LICENSE](LICENSE).

## Authors

Anna Eirini Anagnostopoulou

Sotiris Gkiouleas

## Course

NTUA Electrical & Computer Engineering School
Compilers Course (2026)
Instructor: Kostis Sagonas
