# Builds and Releases Walkthrough

How `.github/workflows/release.yml` builds, tests and publishes `pclc`. A one-time reference,
not kept in sync.

## The idea

GitHub Actions runs the steps in the workflow file on machines GitHub provides (free for public
repositories). Nothing is built on anyone's laptop, so a release always comes from a clean
checkout that passed the tests.

- **Push to `main` or `releases`:** build and test on all three platforms.
- **Push a tag starting with `v`:** the same, then publish a release.

## Making a release

```bash
git checkout main
git pull
git tag v0.2.0
git push origin v0.2.0
```

Watch it under the repository's **Actions** tab, or with `gh run watch`. When every job
passes, the release appears under **Releases** with the downloads for each platform. If anything
fails, nothing is published.

A version number is `major.minor.patch`. While it starts with `0.`, anything may still change;
raise the middle number for new features and the last one for bug fixes.

## What the workflow does

The `build` job runs once per row of its `matrix`:

| Name | Machine | Packages |
|---|---|---|
| `linux-x86_64` | `ubuntu-22.04` | `.tar.gz`, `.deb` |
| `linux-arm64` | `ubuntu-22.04-arm` | `.tar.gz`, `.deb` |
| `macos-arm64` | `macos-15` (Apple Silicon) | `.tar.gz` |
| `windows-x86_64` | `windows-latest` | `.zip`, setup wizard |

Each one builds `pclc`, runs the tests, packages it, then **unpacks the package and uses it**.
On Windows that last step runs with no `gcc` of the machine's own.

The `check-linux` job installs each `.deb` on Debian and Ubuntu containers that have no `gcc`,
so `apt` must fetch it, and tries the archive there too.

The `release` job runs only for tags, after everything else succeeded. It writes `SHA256SUMS`,
creates a build attestation and publishes. It is the only job allowed to write to the
repository.

Ubuntu 22.04 is deliberately not the newest: a program built on an older Linux runs on newer
ones, but not the other way round.

## The Windows bundle

`test/bundle_mingw.sh` copies the assembler, linker and libraries from a fresh MSYS2
installation into `mingw/`, where `pclc.exe` looks first. Several of them are GPL, which
requires offering their source code: the script records each MSYS2 package it copied from,
downloads that exact version's source archive, includes the license texts, and the release
attaches the archives, packed together as `windows-toolchain-sources.tar`. If a source or a required license is missing, the build fails.

## The Windows setup wizard

`packaging/pclc.iss` is an [Inno Setup](https://jrsoftware.org/isinfo.php) script that packs
the same files as the zip. It installs into `%LOCALAPPDATA%\Programs\pclc` without
administrator rights, optionally adds that folder to the user's `PATH`, and its uninstaller
removes both. The workflow installs it silently, compiles a program with the installed `pclc`,
uninstalls it, and checks that nothing was left behind.

## One `pclc` per platform

`pclc` compiles for the machine it was built on by default. The Makefile writes `uname`'s
answer to `src/host.ml`, and `main.ml` picks the target from it. `--windows`, `--mac` and
`--arm64-linux` still override it.

## Using a download

```bash
tar -xzf pcl-lang-linux-x86_64.tar.gz
cd pcl-lang-linux-x86_64
./pclc examples/hello.pcl
./a.out
```

`gcc` is still needed, because `pclc` uses it to assemble and link. Keep `libpclrt.a` next to
`pclc`.

- **Windows:** unzip and run `pclc.exe`; nothing else is needed.
- **macOS:** the files are not signed, so macOS may refuse to run a browser download. Remove the
  mark with `xattr -dr com.apple.quarantine pcl-lang-macos-arm64`. `gcc` comes from
  `xcode-select --install`.

## When a build fails

```bash
gh run list
gh run view <run id> --log-failed
```

Fix it, commit and push. A new version number is the clean way to fix a published release,
because someone may already have the old files. `v0.1.0` was nevertheless replaced once, early
on: moving a tag (`git tag -f`, `git push -f origin <tag>`) makes the workflow overwrite that
release's files.
