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

Watch it under the repository's **Actions** tab, or with `gh run watch`. When all three builds
pass, the release appears under **Releases** with one `.tar.gz` per platform. If any build
fails, nothing is published.

A version number is `major.minor.patch`. While it starts with `0.`, anything may still change;
raise the middle number for new features and the last one for bug fixes.

## What the workflow does

The `build` job runs once per row of its `matrix`:

| Name | Machine | `pclc` compiles for |
|---|---|---|
| `linux-x86_64` | `ubuntu-22.04` | x86-64 Linux, and Windows with `--windows` |
| `linux-arm64` | `ubuntu-22.04-arm` | ARM64 Linux |
| `macos-arm64` | `macos-15` (Apple Silicon) | ARM64 macOS |

Each one installs OCaml, runs `make` and `make test`, packs `pclc`, the runtime library, the
README and the examples into a `.tar.gz`, and uploads it as an *artifact* (a file kept with the
run). The `release` job starts only for tags and only after every build succeeded
(`needs: build`). It downloads the artifacts and calls `gh release create`. It is the only job
allowed to write to the repository.

Ubuntu 22.04 is deliberately not the newest: a program built on an older Linux runs on newer
ones, but not the other way round.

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

- **Windows:** there is no Windows `pclc`. Use the Linux x86-64 download inside WSL.
- **macOS:** the files are not signed, so macOS may refuse to run a browser download. Remove the
  mark with `xattr -dr com.apple.quarantine pcl-lang-macos-arm64`. `gcc` comes from
  `xcode-select --install`.

## When a build fails

```bash
gh run list
gh run view <run id> --log-failed
```

Fix it, commit and push. To redo a release whose tag points at a broken commit, make a new
version number instead of moving the tag: someone may already have the old one.
