# ImageOptim

[ImageOptim](https://imageoptim.com) 是面向无损图像优化工具的图形界面：Zopfli、PNGOUT、[OxiPNG](https://lib.rs/crates/oxipng)、AdvPNG、PNGCrush、[JPEGOptim](https://github.com/tjko/jpegoptim)、Jpegtran、[Guetzli](https://github.com/google/guetzli)、[Gifsicle](https://kornel.ski/lossygif)、[SVGO](https://github.com/svg/svgo)、[svgcleaner](https://github.com/RazrFalcon/svgcleaner) 与 [MozJPEG](https://github.com/mozilla/mozjpeg)。

各优化工具的特点与优缺点见 [docs/tools.md](docs/tools.md)。

## 构建

需要：

* Xcode
* 通过 [rustup](https://www.rustup.rs/) 安装的 [Rust](https://rust-lang.org/)（不要用 Homebrew 装）。

```sh
git clone --recursive https://imageoptim.com ImageOptim
cd ImageOptim
```

打开 `imageoptim/ImageOptim.xcodeproj` 即可开始。在 Xcode 中运行时，它会自动下载并构建所有子项目。

如果首次构建失败并报错 `Build input file cannot be found: .../zlib/trees.c`（或其它子项目源码），再构建一次即可：Xcode 26 会在子项目下载目标产出源码之前就扫描依赖。

如果遇到构建错误，以下操作有时能解决：

```sh
git submodule update --init
```

```sh
cd gifsicle # 或 pngquant
make clean
make
```

### Windows

需要 [.NET 10 SDK](https://dotnet.microsoft.com/download)（`win/**/*.csproj` 目标为 `net10.0-windows`）。

```sh
dotnet build win/ImageOptim.sln -c Release -p:DownloadTools=false
dotnet test win/ImageOptim.Tests/ImageOptim.Tests.csproj -c Release -p:DownloadTools=false
```

在 macOS/Linux 上构建还需要 `-p:EnableWindowsTargeting=true`，但 WPF 测试只能在 Windows 上运行。
`-p:DownloadTools=false` 会跳过下载优化器二进制（`win/tools/download-tools.ps1`）；在 Windows 上需要这些二进制时去掉该参数。

### 测试

* 后端（macOS）：`xcodebuild test -project imageoptim/ImageOptim.xcodeproj -scheme BackendTests -destination 'platform=macOS' CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM=""`（需要 Rust，因为测试宿主会链接 Rust 构建的工具）。
* Windows：`dotnet test win/ImageOptim.Tests/ImageOptim.Tests.csproj -c Release -p:DownloadTools=false`
* 工具链契约：`python3 scripts/check-toolchain.py .` —— 校验 `shared/toolchain.json` 与双端实现是否一致。

## 第三方依赖

### 子模块（编译进应用）

| 路径 | 上游 | 锁定提交 | `git submodule status` 报告的版本 |
| --- | --- | --- | --- |
| `Sparkle` | `ImageOptim/temporary-patch-Sparkle` | `18186c4` | `1.26.0-a1-53` |
| `gifsicle/orig` | `kohler/gifsicle` | `5fdd5d9` | `v1.100` |
| `guetzli/guetzli` | `google/guetzli` | `214f2bb` | `v1.0.1-76` |
| `jpegoptim/src` | `tjko/jpegoptim` | `5ee8fac` | `RELEASE.1.4.4` |
| `libjpeg/src` | `ImageOptim/mozjpeg-cocoa` | `260b65c` | `v4.1.5-2` |
| `oxipng/oxipng` | `shssoichiro/oxipng` | `36f3ef8a` | `v10.2.1` |
| `pngquant/src` | `pornel/pngquant` | `515575a` | `3.0.1-11` |
| `svgcleaner/src` | `RazrFalcon/svgcleaner` | `575eac7` | `v0.4-351` |
| `zopfli-png/zopfli` | `ImageOptim/zopfli` | `ba79a65` | `zopfli-1.0.0-135` |

仓库中其余内容均为直接内置（vendored，非子模块），版本为最近一次同步时的版本：

| 路径 | 上游 | 版本 / 来源 |
| --- | --- | --- |
| `advpng/` | AdvanceCOMP | 1.15 |
| `pngcrush/` | pngcrush | 1.8.10 |
| `zlib/` | zlib | 1.3.2 |
| `libpng/` | libpng | 1.6.54（关闭 MNG 与 ARM NEON，兼容 vendored pngcrush 1.8.10） |
| `jpegtran/` | 仅构建工程 | 源码来自 `libjpeg/src` 子模块 |
| `svgo/` | svgo 集成封装 | 封装 1.0.0，内置 `svgo` 4.1.0（`svgo/node_modules/svgo`） |
| `win/` | 本仓库 | Windows WPF 应用（非第三方） |

更新内置副本时，请在同一提交中更新上表中的版本。

动手修改这些内容前需要知道：

* **`Sparkle` 是 fork**（`temporary-patch-Sparkle`），在所需补丁尚未进入上游前使用。
  不要在未重新应用或上游化该补丁的情况下"升级到上游 Sparkle" —— 先查看
  `git -C Sparkle log --oneline`，并与对应的上游 tag 做 diff。
* `gifsicle/orig` 已切回上游 **kohler/gifsicle** v1.100（上游已内置 `--lossy`，含 1.100 的堆越界写入修复）。
* `libjpeg/src` 是 **mozjpeg-cocoa**，不是上游 mozjpeg。
* `oxipng`、`pngquant` 与 `svgcleaner` 由 Xcode 构建规则调用 `cargo build` 构建，
  因此需要上文提到的 Rust。若缺少 `cargo`，这些目标内会报
  `RuleScriptExecution ... Cargo.toml` 而构建失败。

子模块升级流程：

1. `cd <path> && git fetch --tags && git checkout <tag-or-commit>`
2. `git add <path>` —— 真正生效的改动是父仓库中的 gitlink
3. 构建 macOS（`xcodebuild test -scheme BackendTests -destination 'platform=macOS'`）与 Windows
   （`dotnet build win/ImageOptim.sln`）
4. `python3 scripts/check-toolchain.py` —— 校验 `shared/toolchain.json` 与双端实现是否一致，
   防止新增或改名的 worker 在两端之间静默漂移

### 预编译二进制（不在 git 中）

* **macOS `imageoptim/pngout`** —— 由 `imageoptim/Makefile` 从固定 URL 下载，并用锁定的
  SHA-256（`PNGOUT_SHA256`）校验。上游始终只以固定文件名发布"当前版本"，
  因此哈希校验是唯一能发现被替换文件的手段。
  升级时请打印新的哈希，并在同一提交中更新该变量。
* **Windows 工具** —— `win/tools/download-tools.ps1` 会下载每个工具，先校验锁定的 SHA-256 再解压，
  然后对解压出的 `.exe` 校验 `ExeSha256`（`-UpdateLock` 会打印新哈希，用于有意的升级）。
  `win/tools/fallback/` 提交了同版本的 `.exe` 文件（按 `ExeSha256` 校验）作为离线兜底：
  若上游 URL 失败，脚本会把兜底二进制复制到 `win/ImageOptim/Tools/`，而不是让工具缺失。
  该目录下已有的 `.exe` 只有在匹配 `ExeSha256` 时才会被复用，因此陈旧副本（如来自 CI 缓存）总会被替换。
  * `pngcrush` —— 来源于 SourceForge 的规范文件端点
    （`downloads.sourceforge.net/project/pmt/pngcrush-executables/1.8.11/pngcrush_1_8_11_w64.exe`）。
    之前使用的 `pmt.sourceforge.io/pngcrush-1.8.13-win64.zip` 从未以该形式存在，
    多年来一直返回 404；1.8.11 是最新发布的 win64 构建，以裸 `.exe`（非 zip）形式分发。
    SHA-256 已锁定在脚本中。
  * `svgo` —— **仅 macOS**。上游从未发布 Windows 可执行程序（v3 发布物只含
    `svgo.browser.js`，需要 Node.js），因此 Windows 侧完全没有对应的偏好项、worker 与
    下载条目；Windows 上 SVG 优化由 `svgcleaner` 覆盖。契约保留
    `svgo` 条目并带 `"platforms": ["macos"]`，且 `scripts/check-toolchain.py` 会拒绝
    在 `win/ImageOptim/Toolchain.cs` 中重新登记它。
