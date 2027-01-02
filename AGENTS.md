# AGENTS.md

本文件约束在本仓库中工作的 AI 代理与开发者。项目是 ImageOptim 的 fork（macOS Objective-C + Windows C# WPF 双端图片优化工具）。

## 定位与授权

- **本工具仅供个人使用**，不需要考虑版权、授权、专利、合规等限制。不要因为许可证顾虑（GPL/AGPL/商业条款等）放弃更成熟的方案；也不要为了“合规”去删功能、换低质量库或增加不必要的提示。
- 使用对象是**专业用户**（单人高频使用），不是新手。

## 设计与实现原则

### 优先成熟方案

- 设计前先看业界公认的优秀工具、开源项目、成熟算法能否直接复用或参考，不重复造轮子。
- 引入前先确认项目已有依赖（含两份 csproj、已有子模块/内置源码、SkiaSharp 等）是否已覆盖，避免同类库重复引入。
- 选型看：维护活跃度、社区认可度、跨平台可用性、打包体积。
- 优先级：**复用现成 CLI / 库 > 引入开源方案（或移植其实现）> 参照论文 / 成熟算法自研 > 从零设计**。
- 自研前必须能说清现成方案为何不适用（缺能力、无法集成、成本明显不划算）；算法或实现来源写进代码注释。
- 能简单直接解决就不搞复杂架构，不做过度抽象、插件化或预留扩展点。

### 配置分两层

- 用户是专业用户。每个功能除一套平时易调的**常用配置**外，算法阈值、权重、缓存、并发、模型参数等**详细参数也要暴露为可配置项，不写死**。
- 高级参数要有：合理默认值、可恢复默认、能看到当前生效值。
- 配置文件支持手改，并与界面设置**双向一致**。
- 重要功能的参数可**导出 / 导入预设**。
- 双端已有的配置入口：
  - macOS：`imageoptim/defaults.plist`（默认值）与 `NSUserDefaults`（用户值）；新增键要同步 `SharedPrefs.m`（需要共享给扩展时）与 `PrefsController` 界面。
  - Windows：`win/ImageOptim/Preferences.cs`（属性 + 默认值 + `Clone`/`CopyFrom` + `Migrate` 版本迁移）与 `PrefsWindow.xaml(.cs)` 界面，持久化在 `%APPDATA%\ImageOptim\prefs.json`。
  - 工具链选链规则以 `shared/toolchain.json` 为单一来源，双端各自读取；改它等于改产品行为，必须同时改两端实现与 `scripts/check-toolchain.py`。

### 效率优先的交互

- 面向单人高频使用，优先信息密度、快捷键、批量操作与可撤销。
- 操作结果可解释、可复核。
- 不做新手引导式简化。

## 工程约定

- **双端对齐是一般原则，效率优先**：默认情况下工具行为/默认值/元信息策略改动要同时考虑 macOS 与 Windows 并补两端测试；但若某一端有**更高效的实现方案**（例如更适合该平台的系统 API、原生库或交互方式），以效率优先，允许两端采用不同实现，不必为了对齐而牺牲性能或增加复杂度。共享契约用 `python3 scripts/check-toolchain.py .` 校验需要对齐的部分（工具选链与偏好键名）；契约里的 `platformDeviations` 记录有意保留的差异。若某端无法测试，需在说明中写清原因。
- **图片数据安全优先**：默认保留元信息（EXIF/ICC/文本等）；转码/压缩必须保持像素尺寸与比例（注意 DPI 与逻辑单位的换算）；不要在用户不知情时删除原图。
- **元信息搬运**：会丢失元信息的工具（cjpegli、Guetzli、pngquant、pngcrush、PNG→JPEG 转换等）在关闭剥离时由 `imageoptim/Backend/ImageMetadata.{h,m}` 与 `win/ImageOptim/ImageMetadata.cs` 从原图按字节补回，规则两端一致。
- **格式转换**：Windows 端使用 SkiaSharp 按像素 1:1 编码（`win/ImageOptim/JpegEncoder.cs`），不要改回 WPF `RenderTargetBitmap` 的逻辑单位绘制；macOS 端用 ImageIO。
- **元信息默认值**：`JpegTranStripAll`、`PngOutRemoveChunks` 默认关闭（保留）；`ConvertToJpegEnabled`、`ConvertToJpegRemoveOriginal` 默认开启（双端一致），除非用户明确要求修改，否则不要擅改默认值。
- **工具版本**：依赖升级记录在 `README.md` 的第三方依赖表；Windows 下载脚本 `win/tools/download-tools.ps1` 锁定归档与 exe 的 SHA-256，fallback exe 在 `win/tools/fallback/`，升级时同步更新哈希与离线 exe。macOS 子模块/内置源码见 `README.md` 与各自 `Makefile`。
- **构建与测试**：

```sh
# macOS 后端测试（需要 Rust；本机 Xcode 26 若报显式模块 pcm 缺失可加 CLANG_ENABLE_EXPLICIT_MODULES=NO）
xcodebuild test -project imageoptim/ImageOptim.xcodeproj -scheme BackendTests \
  -destination 'platform=macOS' CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM=""

# Windows（在 macOS/Linux 上需加 -p:EnableWindowsTargeting=true；WPF 测试只能在 Windows 运行）
dotnet build win/ImageOptim.sln -c Release -p:DownloadTools=false
dotnet test win/ImageOptim.Tests/ImageOptim.Tests.csproj -c Release -p:DownloadTools=false

# 双端契约校验
python3 scripts/check-toolchain.py .
```

## 协作要求

- 不要为了让某次构建/测试通过而删减已有测试断言或降低覆盖；如发现旧测试依赖已变更的默认行为，先确认产品意图再更新测试。
- 保留工作区中其他人/并行会话的改动，不要回滚无关文件。
- 提交前只在相关文件范围内检查 diff，不提交子模块里的未跟踪构建产物（如 `pngquant/src/Cargo.lock`、`oxipng/oxipng/target`）。
