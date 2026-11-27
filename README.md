# ImageOptim

[ImageOptim](https://imageoptim.com) is a GUI for lossless image optimization tools: Zopfli, PNGOUT, [OxiPNG](https://lib.rs/crates/oxipng), AdvPNG, PNGCrush, [JPEGOptim](https://github.com/tjko/jpegoptim), Jpegtran, [Guetzli](https://github.com/google/guetzli), [Gifsicle](https://kornel.ski/lossygif), [SVGO](https://github.com/svg/svgo), [svgcleaner](https://github.com/RazrFalcon/svgcleaner) and [MozJPEG](https://github.com/mozilla/mozjpeg).

## Building

Requires:

* Xcode
* [Rust](https://rust-lang.org/) installed via [rustup](https://www.rustup.rs/) (not Homebrew).

```sh
git clone --recursive https://imageoptim.com ImageOptim
cd ImageOptim
```

To get started, open `imageoptim/ImageOptim.xcodeproj`. It will automatically download and build all subprojects when run in Xcode.

If the first build fails with `Build input file cannot be found: .../zlib/trees.c` (or other subproject sources), just build again: Xcode 26 scans dependencies before the subproject download targets have produced the sources.

In case of build errors, these sometimes help:

```sh
git submodule update --init
```

```sh
cd gifsicle # or pngquant
make clean
make
```

## Third-party dependencies

### Submodules (compiled into the app)

| Path | Upstream | Pinned at | Version reported by `git submodule status` |
| --- | --- | --- | --- |
| `Sparkle` | `ImageOptim/temporary-patch-Sparkle` | `18186c4` | `1.26.0-a1-53` |
| `gifsicle/orig` | `pornel/giflossy` | `ad823b8` | `v1.88-90` |
| `guetzli/guetzli` | `google/guetzli` | `214f2bb` | `v1.0.1-76` |
| `jpegoptim/src` | `tjko/jpegoptim` | `5ee8fac` | `RELEASE.1.4.4` |
| `libjpeg/src` | `ImageOptim/mozjpeg-cocoa` | `260b65c` | `v4.1.5-2` |
| `oxipng/oxipng` | `shssoichiro/oxipng` | `e1db84f` | `v9.0.0` |
| `pngquant/src` | `pornel/pngquant` | `515575a` | `3.0.1-11` |
| `svgcleaner/src` | `RazrFalcon/svgcleaner` | `575eac7` | `v0.4-351` |
| `zopfli-png/zopfli` | `ImageOptim/zopfli` | `ba79a65` | `zopfli-1.0.0-135` |

Everything else in the tree (`advpng`, `pngcrush`, `jpegtran`, `libpng`, `zlib`, `svgo`, `win/`) is
vendored source, not a submodule.

Worth knowing before touching these:

* **`Sparkle` is a fork** (`temporary-patch-Sparkle`), used while the required patch is not upstream.
  Do not "upgrade to upstream Sparkle" without re-applying or upstreaming that patch first — check
  `git -C Sparkle log --oneline` and diff against the matching upstream tag.
* `gifsicle/orig` is **giflossy**, not upstream gifsicle (lossy GIF support).
* `libjpeg/src` is **mozjpeg-cocoa**, not upstream mozjpeg.
* `oxipng`, `pngquant` and `svgcleaner` are built by Xcode build rules that shell out to `cargo build`,
  hence the Rust requirement above. If `cargo` is missing the build fails inside those targets with
  `RuleScriptExecution ... Cargo.toml`.

Upgrade procedure for a submodule:

1. `cd <path> && git fetch --tags && git checkout <tag-or-commit>`
2. `git add <path>` — the change that matters is the gitlink in the parent repo
3. Build macOS (`xcodebuild test -scheme BackendTests -destination 'platform=macOS'`) and Windows
   (`dotnet build win/ImageOptim.sln`)
4. `python3 scripts/check-toolchain.py` — validates `shared/toolchain.json` against both
   implementations, so a new/renamed worker cannot silently drift between platforms

### Prebuilt binaries (not in git)

* **macOS `imageoptim/pngout`** — fetched by `imageoptim/Makefile` from a fixed URL and verified
  against a pinned SHA-256 (`PNGOUT_SHA256`). Upstream only ever publishes "the current version"
  under a stable filename, so the hash check is the only thing that catches a swapped payload.
  When upgrading, print the new hash and update the variable in the same commit.
* **Windows tools** — `win/tools/download-tools.ps1` downloads every tool and verifies a pinned
  SHA-256 before extracting (`-UpdateLock` prints the new hashes for a deliberate upgrade).
  Two tools are unavailable on Windows and are skipped by the script:
  * `pngcrush` — the upstream Windows zip (`pmt.sourceforge.io/pngcrush/pngcrush-1.8.13-win64.zip`)
    is gone; `PngCrush2Enabled` already defaults to `false`.
  * `svgo` — upstream never shipped a Windows executable (the v3 release only contains
    `svgo.browser.js`, which needs Node.js). `SvgoEnabled` therefore defaults to `false` on Windows;
    SVG optimization is covered by `svgcleaner`. The `svgo` entry stays in the toolchain contract
    because macOS still uses it.
