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
| `macos-x86_64` | `macos-15-intel` | `.tar.gz` |
| `windows-x86_64` | `windows-latest` | `.zip`, setup wizard |

Each one builds `pclc`, runs the tests, packages it, then **unpacks the package and uses it**.
On Windows that last step runs with no `gcc` of the machine's own.

The `check-linux` job installs each `.deb` on Debian and Ubuntu containers that have no `gcc`,
so `apt` must fetch it, and tries the archive there too.

The `release` job runs only for tags, after everything else succeeded. It creates a build
attestation and publishes. It is the only job allowed to write to the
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

## Checking a download: digests, attestations and signatures

These answer different questions about a file someone downloaded.

| Mechanism | Question it answers | Do we have it? |
|---|---|---|
| Digest (checksum) | Is this file the same, byte for byte, as the one listed? | Yes, GitHub shows it |
| Build attestation | Was this file built by this repository's workflow, from which commit? | Yes, for the `pcl-lang-*` files |
| Code signature | Does the operating system know who published this program? | No |

### Digests (checksums)

A digest such as SHA-256 is a short fingerprint computed from a file's contents. Changing even
one byte gives a completely different one. GitHub shows the digest next to every release file.

```bash
sha256sum pcl-lang-linux-x86_64.deb                     # Linux
shasum -a 256 pcl-lang-macos-arm64.tar.gz               # macOS
```

```powershell
Get-FileHash pcl-lang-windows-x86_64-setup.exe          # Windows
```

If the result equals the digest on the release page, the download is intact. This catches a
broken or swapped file, but not a release whose files and digests were both replaced by someone
with access to the repository.

Releases used to include a `SHA256SUMS` file listing all the digests for `sha256sum -c`. It was
removed: GitHub already publishes the same numbers, so it only added clutter.

### Build attestations

An attestation is a signed statement, made while the workflow runs, saying: the file with this
digest was built by this workflow, in this repository, from this commit. GitHub signs it with a
short-lived certificate tied to that workflow run and records it in a public log, so there is no
private key for us to keep or lose.

```bash
gh attestation verify pcl-lang-linux-x86_64.deb --repo klarinetos/pcl-lang
```

This needs the [GitHub CLI](https://cli.github.com), signed in. Success means the file really
came out of our build; a file built on someone's laptop, or altered afterwards, fails. It does
not say the program is free of bugs or that the source code is trustworthy.

In the workflow this is the `actions/attest-build-provenance` step, which needs the
`id-token: write` and `attestations: write` permissions. `windows-toolchain-sources.tar` is not
attested: it is other people's source code, which we did not build.

### Code signatures

This is a signature the operating system itself checks when a program starts. It needs a
certificate that identifies the publisher, which we have not bought (Windows) or enrolled for
(Apple's paid developer program). So:

- **Windows** SmartScreen warns "unknown publisher": click *More info*, then *Run anyway*.
- **macOS** may block a file downloaded with a browser:
  `xattr -dr com.apple.quarantine <folder>` removes the mark.

An attestation does not remove these warnings, because neither system looks at it.

### What checks itself

Homebrew compares each download with the digest written in the formula and refuses a mismatch.
`apt` installing a local `.deb` does not verify it, so check the digest or attestation first if
it matters.

## Homebrew

The formula lives in [klarinetos/homebrew-tap](https://github.com/klarinetos/homebrew-tap). A
daily workflow there runs `update.sh`, which rewrites it with the latest release's version and
digests, then tests `brew install` on macOS and Linux. After publishing a release you can run it
at once with `gh workflow run update.yml --repo klarinetos/homebrew-tap`.

## When a build fails

```bash
gh run list
gh run view <run id> --log-failed
```

Fix it, commit and push. A new version number is the clean way to fix a published release,
because someone may already have the old files. `v0.1.0` was nevertheless replaced a few times,
early on: moving a tag (`git tag -f`, `git push -f origin <tag>`) makes the workflow overwrite that
release's files.
