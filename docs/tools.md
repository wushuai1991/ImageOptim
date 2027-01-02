# 优化工具说明

本文档列出 ImageOptim 内置的各优化工具（按处理格式分组）的特点与优缺点。触发条件、默认开关与平台差异以 `shared/toolchain.json`（双端契约）及两端实现为准；默认值来自 `imageoptim/defaults.plist` 与 `win/ImageOptim/Preferences.cs`。

## 总览

| 工具 | 处理格式 | 压缩类型 | 平台 | 默认开启 | 一句话定位 |
| --- | --- | --- | --- | --- | --- |
| pngquant | PNG | 有损（量化调色板） | macOS / Windows | 是（质量 31–99 时触发） | 把 24/32 位 PNG 量化成 256 色，体积降幅大 |
| PNG→JPEG | PNG | 有损格式转换 | macOS / Windows | 是 | 照片/截图类 PNG 转 JPEG，另存 .jpg |
| 尺寸缩放（Resize） | PNG/JPEG/GIF（BMP/WebP 经转 JPEG） | 有损（重编码） | macOS / Windows | 否 | 按比例/长边/宽高/适配框缩放像素尺寸，默认按比例 80% |
| OxiPNG | PNG | 无损 | macOS / Windows | 是 | 现代 Rust PNG 优化器，速度与压缩比平衡 |
| Pngcrush | PNG | 无损 | macOS / Windows | 否 | 老牌穷举式 PNG 优化器，慢但稳 |
| PNGOUT | PNG | 无损 | macOS / Windows | 是 | 压缩率强，带时间上限 |
| AdvPNG | PNG | 无损（Deflate 重压缩） | macOS / Windows | 是（需配合「剥离元信息」） | 只重压 zlib 流，快 |
| ZopfliPNG | PNG | 无损（有损模式下改透明像素） | macOS / Windows | 是 | 极限压缩，最慢 |
| SVGO | SVG | 无损 / 有损（插件集切换） | 仅 macOS | 是 | Node 生态插件化 SVG 压缩，压得狠 |
| Svgcleaner | SVG | 无损 / 有损 | macOS / Windows | 是 | Rust 单文件 SVG 清理器，双端一致 |
| MozJPEG（jpegtran） | JPEG | 无损 | macOS / Windows | 是（Best 模式） | 只重排熵编码/扫描，完全可逆 |
| JpegOptim | JPEG | 无损 / 有损 | macOS / Windows | 是（Best 模式） | 成熟 JPEG 优化器，可设质量上限 |
| Guetzli | JPEG | 有损 | macOS / Windows | 否 | 高质量下体积很小，但极慢 |
| jpegli | JPEG | 有损 | 仅 Windows | 是（Windows 默认 JPEG 工具） | 现代 JPEG 编码器，速度快、压缩率高 |
| Gifsicle | GIF | 无损（含隔行变体） | macOS / Windows | 是 | 无损优化 GIF 调色板/LZW/帧差分 |
| Giflossy（gifsicle_lossy） | GIF | 有损 | macOS / Windows | 是（质量 31–99 时触发） | 有损 GIF 压缩，体积降幅大 |
| BMP/WebP→JPEG | BMP / WebP | 有损格式转换 | macOS / Windows | 是 | BMP/WebP 唯一可用的处理路径 |

> 有损总开关关闭（`LossyEnabled=false`）时，任何会重编码像素的工具（pngquant、jpegli、Guetzli、giflossy、格式转换）都不会运行；PNG 侧有损与转 JPEG 启用后，其余 PNG 无损工具会被跳过（避免先损失再编码）。

## 像素尺寸缩放（Resize）

- **触发**：`ResizeEnabled`（默认关闭）且启用有损压缩（`LossyEnabled`）；SVG 为矢量图不参与。
- **模式**：`ResizeMode` = `Percent`（默认，`ResizePercent` 默认 80）、`LongEdge`（`ResizeLongEdge`）、`Width`（`ResizeWidth`）、`Height`（`ResizeHeight`）、`Box`（适配到 `ResizeWidth × ResizeHeight` 框内）；始终等比缩放。
- **高级参数**：`ResizeNoUpscale`（默认 true，不放大）、`ResizeFilter`（`Mitchell` 默认 / `CatmullRom` / `Linear` / `Nearest`）、`ResizeQuality`（JPEG 编码质量，0 表示沿用 `JpegOptimMaxQuality`）。
- **流程**：缩放是首个有损预处理（置位 `lossyConverted`），后续只跑无损工具，避免二次有损编码；同时开启「转 JPEG」时由转换工具一步完成缩放+转换。缩放结果即使字节没变小也会保存（强制采纳），可正常回退原图。
- **元信息**：缩放后通过 `ImageMetadata` 补回原图 EXIF/XMP/ICC/文本等；`Width`/`Height` 按 EXIF 方向换算显示方向上的宽高。
- **GIF**：由 gifsicle 自带 `--scale` / `--resize-fit` / `--resize-width` / `--resize-height` 完成。

## PNG

### pngquant（有损量化）

- **触发**：`LossyEnabled` 开、本次尚未跑过有损工具、`PngMinQuality` 在 31–99（默认 80）；启用 PNG→JPEG 转码时不运行。
- **行为**：`256` 色量化，`--quality 最小-最小+20`，`--skip-if-larger`，速度 `-s` 由优化级别换算（最高 `-s3`）；未要求剥离元信息时把 EXIF/文本从原图补回；量化成功后置位「已跑过有损」。
- **优点**：PNG 体积降幅最大的一档工具（照片/渐变图常能省 50%–70%）；产物仍是 PNG，可继续被后续无损工具压。
- **缺点**：有损，会出现色带/抖动/细节丢失，且不可逆；被量化过的图再做无损优化收益有限；`--skip-if-larger` 命中时会放弃产物（该图只能用无损工具处理）。

### PNG→JPEG（格式转换）

- **触发**：`LossyEnabled` 且 `ConvertToJpegEnabled`；质量复用 `JpegOptimMaxQuality`（默认 80）。
- **行为**：始终从原图直接编码（不经过其它 PNG 工具），透明通道先铺白底；产物为 JPEG，按偏好另存到 `jpg-tran` 子目录（默认）并可移除原图。
- **优点**：不透明照片/截图类 PNG 往往省 80% 以上；复用现有 JPEG 质量设置，无额外参数。
- **缺点**：有损且换格式，透明区域变白底、不再支持透明；产物路径/文件名变化（`xxx.jpg`）；动画 WebP 不参与转换（会丢动效，直接跳过）。

### OxiPNG（无损）

- **触发**：`OptiPngEnabled`（默认开），且未启用有损/转 JPEG。
- **行为**：`-o2`–`-o6`（随机优化级别递增）、`-i0`（不输出隔行）；`LossyEnabled` 时加 `-a`（改写全透明像素颜色，严格说非无损）；开启剥离元信息时加 `--strip=safe`。
- **优点**：Rust 实现、维护活跃，速度快且安全，通常是 PNG 无损的默认首选；级别随重复优化自动提高。
- **缺点**：极限压缩率略逊于 Zopfli/PNGOUT；`-a` 模式并非严格无损；重复优化时 `-o` 级别递增会越来越慢。

### Pngcrush（无损）

- **触发**：`PngCrush2Enabled`（默认关闭），且未启用有损/转 JPEG；macOS 上级别 < 2 且启用 OxiPNG 时会跳过。
- **行为**：`-reduce -cc -nofilecheck -bail`；小文件或级别 ≥6 且非大图时加 `-brute`；启用剥离时 `-rem alla`；`LossyEnabled` 时加 `-blacken`（改写全透明像素颜色，严格说非无损）。
- **优点**：老牌工具，`-brute` 穷举滤镜与压缩策略，输出非常稳定、兼容性好。
- **缺点**：慢（`-brute` 尤甚），压缩比已落后于新一代优化器；默认关闭；产物过小（≤70 字节，疑似只写了文件头）会被丢弃。

### PNGOUT（无损）

- **触发**：`PngOutEnabled`（默认开），且未启用有损/转 JPEG；macOS 上级别 < 4 且启用 Zopfli 时会跳过（契约抑制规则）。
- **行为**：`-r` 递归、`-s0/1/2` 档位（级别 ≥4 用 `-s0`）、未剥离元信息时 `-k1`（保留 chunk）；按级别和文件大小计算时间上限，大图档位自动升一级。
- **优点**：压缩率强，尤其小图表现好；有时间上限，不会无限卡住。
- **缺点**：闭源、预编译二进制、版本基本停更；超时或异常退出时无产物；大图较慢。

### AdvPNG（无损 Deflate 重压缩）

- **触发**：`AdvPngEnabled`（默认开）且 `PngOutRemoveChunks`（剥离元信息，默认关）同时成立；未启用有损/转 JPEG。
- **行为**：`-1`–`-4`（来自优化级别）加 `-z`，只重压 PNG 里的 zlib 流，不重排图像数据。
- **优点**：快、纯无损，适合作为快速的一遍压缩。
- **缺点**：只动 Deflate 数据，不优化 filter/扫描结构，压缩幅度有限；需要打开「剥离元信息」才会运行。

### ZopfliPNG（无损 / 极限压缩）

- **触发**：`ZopfliEnabled`（默认开），且未启用有损/转 JPEG。
- **行为**：`-y`，`--iterations` 随级别增加、`--timelimit` 设上限、`--filters` 按文件大小切换（`0pme`/`p`/`bp`）；`LossyEnabled` 时加 `--lossy_transparent`（改写透明像素颜色）；未剥离元信息时 `--keepchunks` 保留常见元数据块；重新优化时切换 `alternativeStrategy` 改策略。
- **优点**：PNG 无损压缩率的顶级水平，适合发布前的最终压缩；有时间上限保护。
- **缺点**：最慢且内存占用高，批量处理费时费电；结果受时间上限影响（不保证全局最优）；`--lossy_transparent` 并非严格无损；重复优化结果可能不同。

## SVG

### SVGO（仅 macOS）

- **触发**：`SvgoEnabled`，且平台为 macOS（Windows 无单文件可执行程序，整体移除）。
- **行为**：调用系统 Node（`/usr/local/bin/node` 或 `/opt/homebrew/bin/node`）执行内置 `svgo.js`；`LossyEnabled` 开时使用完整插件集（含裁剪数值精度、合并路径、删 `viewBox` 等），关闭时只用「lite」结构清理插件；两类模式都不删注释/标题/描述/metadata。
- **优点**：插件丰富、压缩幅度大，SVG 清理能力最全面。
- **缺点**：依赖外部 Node 运行时，未安装 Node 时静默跳过；Windows 不可用；有损模式可能改变几何精度或影响渲染（如删 `viewBox`、合并路径）；Node 启动开销较大。

### Svgcleaner（双端）

- **触发**：`SvgcleanerEnabled`（默认开）。
- **行为**：有损模式使用默认清理参数（允许产物变大，裁剪坐标精度）；无损模式 `--no-defaults`、各精度参数开到 12，只做不改几何与颜色的结构清理；两种模式都保留注释/标题/描述/metadata。
- **优点**：Rust 单文件、速度较快、无外部依赖，双端行为一致，是 Windows 端唯一 SVG 工具。
- **缺点**：有损模式会裁剪精度且允许体积增大；无损模式因关闭默认清理，压缩幅度相对保守。

## JPEG

JPEG 工具通过「JPEG 工具模式」（`JpegToolMode`）选择：`Best`（混合最优，跑所有启用的工具取体积最小者）、`Jpegli`、`MozJpeg`、`JpegOptim`、`Guetzli`（单一工具）。Windows 默认 `Jpegli`，macOS 默认 `JpegOptim`。

### MozJPEG（jpegtran，无损）

- **触发**：`Best` 模式且 `JpegTranEnabled`，或 `MozJpeg` 模式；jpegli/Guetzli 模式在关闭有损时回退到它。
- **行为**：`-optimize -copy none/all`（默认保留元信息，`JpegTranStripAll` 时剥离）；同时生成 baseline 与 `-progressive` 两个变体并行竞争，体积更小者胜（不会变差）。
- **优点**：完全无损（只重排熵编码与扫描组织，DCT 系数不变）；渐进式通常再省几个百分点。
- **缺点**：不重新压缩像素，压缩幅度有限（通常 5%–15%）；渐进式对大图解码稍慢；改写会丢失非标准冗余数据（若未保留）。

### JpegOptim（无损 / 有损）

- **触发**：`JpegOptim` 模式，或 `Best` 模式且 `JpegOptimEnabled`。
- **行为**：有损总开关关闭或质量设为 100 时只做无损优化（`--all-normal`）；`LossyEnabled` 开且质量在 11–99 时加 `-m质量` 重编码并用 `--all-progressive`；`JpegTranStripAll` 控制 `--strip-all/--strip-none`；有损模式下至少缩小 5% 才采纳。
- **优点**：成熟稳健；可设置质量上限；无损模式与渐进式输出兼顾。
- **缺点**：有损模式会重编码（多次使用有代际损失）；默认质量 80 对细节/文字图可能偏激进；5% 阈值下小图可能被放弃。

### Guetzli（有损）

- **触发**：`Guetzli` 模式且 `LossyEnabled` 开、质量设置 ≥80，或 `Best` 模式且 `GuetzliEnabled`（默认关闭）且本次尚未跑有损工具；macOS 上重新优化同一文件时跳过。
- **行为**：质量取 `max(84, JpegOptimMaxQuality)`，`--memlimit 2000/6000`，超时 30 分钟；带 ICC 或 CMYK 的输入先转 sRGB；大图在串行队列（macOS）中执行，避免并发吃爆内存；未剥离元信息时补回 EXIF/ICC。
- **优点**：在高质量（84–90+）下体积通常明显小于同类编码器，观感自然；不需要用户调很多参数。
- **缺点**：极慢且吃内存（单图可耗时数分钟），大图风险高；没有无损模式；质量下限 84，低于 80 的偏好时不会运行；多次优化收益递减。

### jpegli（仅 Windows，有损）

- **触发**：Windows 默认 `Jpegli` 模式且 `LossyEnabled` 开，或 `Best` 模式且 `JpegliEnabled`。
- **行为**：调用 `cjpegli` 重新编码，质量取 `JpegOptimMaxQuality`，质量 ≥90 时强制 4:4:4 色度采样；未剥离元信息时补回 EXIF/XMP/IPTC/ICC。
- **优点**：现代 JPEG 编码器，速度与压缩率平衡好，是 Windows 端默认 JPEG 工具。
- **缺点**：macOS 无此工具（需额外打 libjxl 二进制）；有损且重编码；质量 <90 时默认 4:2:0 会牺牲色度细节。

## GIF

### Gifsicle（无损）

- **触发**：`GifsicleEnabled`（默认开）；有损关闭或质量不在 31–99 时走无损路径。级别（`AdvPngLevel`）>1 时会额外生成隔行（interlaced）变体。
- **行为**：`-O3 --careful --same-delay --same-loopcount --no-warnings`，`--interlace/--no-interlace` 取决于变体；`--careful` 用于规避 Safari/Preview 的解码兼容问题。
- **优点**：无损优化调色板、LZW 与帧差分；保留动画延迟与循环次数；兼容性处理到位。
- **缺点**：优化幅度有限（通常只有几个百分点），照片类 GIF 效果不佳；隔行变体对解码器有额外要求。

### Giflossy（gifsicle_lossy，有损）

- **触发**：`GifsicleEnabled`、`LossyEnabled` 开、本次尚未跑有损工具、`GifQuality` 在 31–99（默认 80）。
- **行为**：`--lossy=N` 由质量换算（`(100-quality)^1.8/5`），并对小图/中图降低有损强度；产物须满足明显更小（按质量加权的阈值）才采纳。
- **优点**：大尺寸动画 GIF 体积降幅显著；按文件大小自动收窄有损强度，减少小图过度劣化。
- **缺点**：有损，可能引入颜色抖动/噪点；不达标时直接放弃产物；每张图只跑一次有损。

## BMP / WebP

### BMP→JPEG / WebP→JPEG

- **触发**：`LossyEnabled` 且 `ConvertToJpegEnabled`；不满足时 BMP/WebP 会报错提示开启有损与转换。
- **行为**：解码后编码为 JPEG（macOS 经 ImageIO，Windows 经 SkiaSharp 按像素 1:1 输出，不受 DPI 影响），质量复用 `JpegOptimMaxQuality`，透明区域铺白底；Windows 缺 WebP 系统解码器时退回 `dwebp.exe` 解码；动画 WebP 直接跳过。
- **优点**：BMP/WebP 没有可用的无损优化路径，转 JPEG 是唯一能显著减小体积的方式。
- **缺点**：有损且换格式；依赖系统编解码器（Windows 可能需要 `dwebp` 兜底）；WebP 的 alpha/动画信息会丢失。

## 平台差异与注意事项

- **仅 macOS**：SVGO（依赖 Node）、Zopfli 重新优化时切换策略、PNG 级别递增与级别抑制（level < 4 且开 Zopfli 跳过 PNGOUT；level < 2 且开 OxiPNG 跳过 Pngcrush）、Guetzli 跳过重复优化、MozJPEG progressive 变体。
- **仅 Windows**：jpegli（`cjpegli`）、无 SVGO（由 Svgcleaner 覆盖 SVG）、无级别递增/级别抑制。
- **注释**：部分工具带「改写全透明像素颜色」的参数（pngquant 不涉及、OxiPNG `-a`、Pngcrush `-blacken`、Zopfli `--lossy_transparent`），它们在 `LossyEnabled` 开时生效，严格意义上不是完全无损。
- **元信息**：`PngOutRemoveChunks`（PNG）与 `JpegTranStripAll`（JPEG）默认关闭即保留元数据；开启后多数工具会剥离对应 chunk/EXIF。
- 调整工具行为需同时改 `shared/toolchain.json` 与两端实现，并跑 `python3 scripts/check-toolchain.py .` 校验。
