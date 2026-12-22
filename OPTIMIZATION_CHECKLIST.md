# ImageOptim 优化清单

> 生成日期：2026-10-21 ｜ 最近更新：2026-12-01 ｜ 基线 commit：`0c97f82` ｜ 未完成 1 项
> 状态图例：⬜ 待开始 ｜ 🟡 进行中
> 维护方式：改状态时同步勾选 `- [ ]`→`- [x]`；**完成项从本文档删除**，只在文末「变更记录」留一行归档，并更新下方「进度总览」

## 进度总览

| 优先级 | 总数 | ⬜ 待开始 | 🟡 进行中 |
| --- | --- | --- | --- |
| P2 工程质量 | 1 | 0 | 1 |
| **合计** | **1** | **0** | **1** |

> 已归档：OPT-01~OPT-35（除 OPT-19）、OPT-36~OPT-48，明细见 `git log` 与文末「变更记录」。

## 清单索引

| ID | 优先级 | 端 | 摘要 | 工作量 | 状态 |
| --- | --- | --- | --- | --- | --- |
| OPT-19 | P2 | 双端 | 双端算法漂移风险（macOS 侧读契约） | L | 🟡 |

工作量：S ≈ 半天内，M ≈ 1~2 天，L ≈ 3 天以上

---

## P2 工程质量

### 🟡 OPT-19 双端算法漂移风险（macOS 侧读契约）

- [ ] 待完成（Windows 侧已完成，macOS 侧待接）
  - [x] 新增双端契约 `shared/toolchain.json`，**内容以 Windows 实现为基准**
  - [x] Windows 侧改为契约驱动：`Toolchain.Build()` 读取内嵌资源，`Job.BuildWorkers` 不再硬编码
  - [x] **等价性验证**：2 万随机偏好组合 × 4 文件类型 = 8 万组比对旧/新工具链签名，0 差异（过程中修正 GIF `unless` else 分支求值时机 bug）
  - [x] **把 macOS 的已知差异写进契约**：`platformDeviations` 记录 macOS 的 level 递增、基于 level 的工具抑制、Guetzli 额外要求 `!hasBeenRunBefore`、有损工具直接进 runFirst、无 jpegli
  - [x] **一致性校验脚本 `scripts/check-toolchain.py`**：校验契约结构、条件词汇、偏好项名、工具 id 登记、macOS Worker 覆盖；已做负向测试
  - [x] **接入两条 CI**
  - [x] Windows 侧契约结构已进单测（`ToolchainContractTests`：资源可解析、类型覆盖、id 唯一、条件well-formed、setFlags 白名单）
  - [ ] **剩余主项（macOS 侧读契约）**：`Job+Workers.m` 的 `switch (input->fileType)` 改为读同一份 JSON，并把 `shared/toolchain.json` 加进 app target 的 Copy Bundle Resources
  - [ ] **剩余（长期守护）**：macOS 侧断言"构建出的工具链 == 契约"
- **未做原因**：macOS 若严格按 Windows 契约建链会丢掉上面几条调优，属行为回归，需要先定"契约 + 平台偏差"的分层方式；且改动需真机构建验证
- **注意**：`setFlags` / `when` 里的新工具 id 若忘了在 `Toolchain.Create()` 登记，只会打 Debug 日志并跳过，不会崩——加新工具时要两处都改
- **位置**：`shared/toolchain.json`、`win/ImageOptim/Toolchain.cs`、`imageoptim/Backend/Job+Workers.m` ↔ `win/ImageOptim/Job.Run.cs`

---

## 建议执行顺序

1. **OPT-19**（需真机构建 + 行为回归评估，单独一轮）

> OPT-42、OPT-48 已完成并归档：`ReplaceFile` / `BackupStore` 补了 9 个用例，`Job.Run.cs` 的进程预算与 UI 线程相关的部分仍靠 CI 集成验证。

## 变更记录

| 日期 | 变更类型 | 变更内容 | 作者 |
| --- | --- | --- | --- |
| 2026-10-21 | 首次生成 | 基于 commit `91df81a` 静态通读双端源码，梳理 29 项优化（P0×9 / P1×9 / P2×6 / P3×5），全部标记为待开始 | - |
| 2026-10-21 | 第十批修复（续） | OPT-19 推进：契约新增 `platformDeviations` 记录 macOS 有意差异；新增 `scripts/check-toolchain.py` 做契约↔两端实现一致性校验（结构/词汇/偏好项名/工厂登记/macOS Worker 覆盖），并接入两条 CI；已负向测试确认会失败。**macOS 侧读契约未做** | - |
| 2026-10-21 | 第十批修复 | OPT-19（以 Windows 为基准）：新增 `shared/toolchain.json` 双端契约 + `win/ImageOptim/Toolchain.cs` 契约驱动构建器；8 万组等价性验证 0 差异（过程中抓出并修正 GIF `unless` else 分支求值时机 bug）。**macOS 侧待接** | - |
| 2026-10-21 | 第九批修复 | OPT-30（对齐 macOS 两阶段执行：`MakesNonOptimizingModifications` 的工具串行先跑，其余无损工具并行优化其产物）。**行为变更：开启有损压缩时 Windows 产物会变小** | - |
| 2026-10-21 | 第八批修复 | OPT-13（全局进程预算 + 文件内工具并行）；**修正原判断**：Windows 各工具本就吃原始 input，并行不改变产物。新发现 OPT-30 | - |
| 2026-10-21 | 第七批修复 | OPT-24（macOS 测试接入 CI）：新增共享 scheme `BackendTests.xcscheme`；`.gitignore` 去掉 `*.xcscheme` 改为忽略 `xcuserdata/`；workflow 增加 `xcodebuild test`（ad-hoc 签名 + `-destination 'platform=macOS'`） | - |
| 2026-10-21 | 第六批修复 | OPT-23（`Job.RunAsync`→`Run`；`File.m` 的 `%d` 改 `%lu`+`IOWarn`；清 6 处死代码）、OPT-17（`CountFiles`→`Scan` 复用结果，合并两份重复递归）、OPT-18（信号量异步等 + `LongRunning` 专用线程） | - |
| 2026-10-21 | 第五批修复 | OPT-22（`IODebug`/`IOWarn` 改 `do{}while(0)`）、OPT-20（macOS `CC_MD5`→`CC_SHA256`，哈希 16→32 字节，版本前缀 "3"→"4"）、OPT-21（缓存启动修剪 2 万条 + WAL + `INSERT OR REPLACE`，删死方法 `hasResultWithFileSize:`） | - |
| 2026-10-21 | 第四批修复（P3 清零） | OPT-27（新增 `build-macos.yml`，实测出"必须禁签名"与"必须装 Rust"两个硬前提）、OPT-28（release 清理只作用于带 exe 附件的 release + paginate）、OPT-29（csproj 版本号改为从 `release.xcconfig` 读取） | - |
| 2026-10-21 | 第 3.5 批修复（macOS P0 清零） | OPT-05（扩展 UI 切回主线程）、OPT-06（保存改 1MB 分块搬运）、OPT-07（**复核为误报**：`nextInsertRow` 全在主线程；实际修掉空批次注册 undo、越界旧值残留两点，补线程断言） | - |
| 2026-10-21 | 第三批修复 | OPT-14（`BulkObservableCollection` 批量通知）、OPT-15（`JobItem` 用 `Interlocked` 合并 UI 通知）、OPT-16（状态栏脏标记）、OPT-11 部分完成 | - |
| 2026-10-21 | 第二批修复 | OPT-10（macOS 路径索引改字典，O(n²)→O(1)）、OPT-12（删 KVO 日志）、OPT-25（10 个工具锁定真实 SHA-256；查出 pngcrush/svgo 下载源早已 404，标 Unavailable）、OPT-26（csproj 加缺失判定条件） | - |
| 2026-10-21 | 第一批修复 | OPT-01/02/03/04 完成；随改动一并完成 OPT-08（`Stop()` 锁外触发事件）、OPT-09（停止后清理临时文件）；OPT-23 清掉 Windows 侧 2 项死代码 | - |
| 2026-11-27 | 第十/十一批修复 | **OPT-11 完成**（macOS 状态栏改真增量：`IMStatusTotals` + 逐 proxy KVO、加减法维护 sum、max 惰性重算）。**OPT-31**（新增 `win/ImageOptim/Log.cs`，32 处裸 catch 改为带上下文日志）。**OPT-32**（Windows 缓存哈希 MD5→SHA-256，版本字节 3→4）。**OPT-33**（`Worker.m` 修复结果写入竞态：`markResultForSkippingSize:` 由调用方在锁内传值；另两处 FIXME 复核后改注释） | - |
| 2026-11-27 | 第十二批修复 | **OPT-34**（双端 Job 拆文件）：Windows `Job.cs` 913 行 → `partial` 四件（267/341/286/74）；macOS `Job.m` 1005 行 → 438 + `Job+Saving.m` 296 + `Job+Workers.m` 315 + 新增 `JobPrivate.h`；新文件登记进 `ImageOptim.xcodeproj`。**OPT-35**（供应链）：`pngout` 下载锁 SHA-256；`SvgoEnabled` 默认 `false`；README 新增第三方依赖台账 | - |
| 2026-11-30 | 发布链路 | `build-windows.yml` 增加发版：tag 时 `Compress-Archive` 打 `ImageOptim.exe + Tools/` → `softprops/action-gh-release@v2` → 删除除最新 2 个之外的 `v*` release | - |
| 2026-11-30 | 发布链路（续） | macOS 补发版：tag 时编 Release → ad-hoc `codesign` → `hdiutil` 打 dmg → `gh release upload --clobber`；macOS job 加 `contents: write`、超时 90→120；新增 cargo / nuget / Tools 缓存 | - |
| 2026-11-30 | 交互与崩溃修复 | **OPT-14 回归修复**：`BulkObservableCollection.AddRange` 发多元素通知让 WPF `CollectionView` 抛 `NotSupportedException`（拖入多文件窗口消失），改为多元素走 `Reset`。新增全局异常兜底（`DispatcherUnhandledException` / `AppDomain.UnhandledException` / `TaskScheduler.UnobservedTaskException`）。新增双击行在资源管理器中定位 | - |
| 2026-11-30 | 交互：Ctrl+V 贴入 | 列表支持 Ctrl+V 加入文件/文件夹：`ApplicationCommands.Paste` + 剪贴板 `GetFileDropList`，复用 `AddPathsAsync`；`Paste_CanExecute` 恒 true（读剪贴板是跨进程调用不能放 CanExecute）；`Window_Drop` / `BrowseFiles_Click` 重复代码收敛 | - |
| 2026-11-30 | 回收站选项 | 「压缩后剔除原文件」下新增「放入回收站」默认勾选（`RemoveOriginalToRecycleBin`），新增 `FileTrash.cs` 统一删除出口（回收站不可用时退回 `File.Delete` 并记日志）；移入回收站后搬运失败会从备份还原 | - |
| 2026-11-30 | UI 误导修复（JPEG 工具） | 单一工具模式下 4 个 JPEG 勾选框置灰并说明失效原因；「仅使用 Guetzli」质量 < 85 时自动抬到 85；空工具链补针对性错误文案 | - |
| 2026-11-30 | UI：文件夹按钮 + 图标按钮 | 底栏新增「添加文件夹」（`OpenFolderDialog`）；所有按钮改 `IconButton` 图标样式（Segoe MDL2 Assets + ToolTip + `AutomationProperties.Name`） | - |
| 2026-11-30 | 清单重构 | 全工程复查：**删除已完成 34 项的详细条目**（明细留在上文历史行），新增本轮发现的 13 项风险清单（OPT-36~OPT-48），并把 OPT-19/24/32 的遗留子项拆成独立条目（OPT-19 保留为唯一进行中项）。复查中核实并撤销两条误报：`.gitignore` 已覆盖 `win/ImageOptim/bin|obj`；release 清理已按 `v*` 过滤（但仍有连带删除 macOS 资产的问题，转记为 OPT-47） | - |
| 2026-11-30 | 优化第 1~5 批（P0→P3） | **OPT-36**（`PngoutWorker.m`：`performSelector:afterDelay:` 在无 RunLoop 的 GCD 队列线程上不触发 → 改 `dispatch_after` + `dispatch_block_create` 看门狗，SIGINT 后 5s 宽限再 SIGKILL，删除 `parseLine` 里的 RunLoop poke）。**OPT-37/39**（`ResultsCache.cs`：临时文件 + `fs.Flush(true)` + `File.Move(overwrite)` 原子落盘，写盘全程 `_saveLock` 串行化；新增 `Queue` 记录写入顺序做 FIFO 淘汰到 2 万条；构造函数可注入目录/上限以便测试）。**OPT-38**（`Job+Saving.m`：随机名兜底改递增探测到 10 万次，失败返回 nil 由调用方报错，去掉 `arc4random`）。**OPT-40**（`Worker.cs`：stdin 写入改后台 Task，避免管道写满/进程早退时阻塞主流程）。**OPT-43**（`BackendTests.m`：写死 `<=5552` 改性质断言——必须变小、非空、至少省 5%，删掉两处恒真断言）。**OPT-44**（`DragDropImageView.m` / `FilesController.m` / `ImageOptimController.m` / `Job.m`：8 处 `performSelector*` 改 GCD，新增 `addURLsInBackground:` 统一入口 + `@autoreleasepool`）。**OPT-41**（新增 `win/ImageOptim.Tests` xunit 工程 + 3 个测试类 16 个用例，`ResultsCache`/`Toolchain` 加最小可测 API，接入 `build-windows.yml`）。**OPT-45**（两条 workflow 的 7 个 Actions 全部锁 commit SHA，Rust 从 `@stable` 固定到 `1.100.1`）。**OPT-46**（新增 `scripts/check-submodules.sh`，只拦"被跟踪的第三方源码被改写"，接入 macOS CI；`pngquant/src/Cargo.lock` 这类未跟踪产物属正常）。**OPT-47**（`build-windows.yml` 清理改为只删本平台 `ImageOptim-win-*` 附件，不再整条删 release，避免连带删掉 macOS 的 dmg）。**验证**：7 个改动的 `.m` 全部通过 `clang -fsyntax-only -fobjc-arc -fblocks -fmodules -Wall`（0 error 0 新增 warning），`scripts/check-submodules.sh` 通过，两份 YAML 通过 `yaml.safe_load`。**未验证**：本机无 .NET SDK，测试工程与 WPF 改动待 CI；整包 `xcodebuild` 仍受本机缺 `cargo` 阻塞，pngout 超时行为待真机喂大图实测 | - |
| 2026-11-30 | 优化第 6 批（OPT-42） | **OPT-42**：`BackupStore` 从静态类改为可注入实例（目录 + 保留期），新增 `BackupStore.Default` 供生产使用，调用点改 3 处；`Job.ReplaceFile` 改 `internal static`（csproj 加 `InternalsVisibleTo`），并把兜底路径从「直接 `File.Copy` 覆盖目标」改为「先复制到目标目录的 `.imageoptim.tmp` 再原子 `Move`」——原兜底会在复制失败时截断用户原图，正是 OPT-03 要消除的窗口。新增 `BackupStoreTests`（5 例：目录与扩展名、路径唯一、幂等删除、只清过期、目录缺失不抛）与 `ReplaceFileTests`（4 例：覆盖并移走源、目标不存在时新建、无中转残留、连续替换取最新）。**验证**：C# 侧本机无 .NET SDK，仅静态审阅，待 CI `dotnet test`。 | - |
| 2026-11-30 | 优化第 7 批（OPT-48） | **OPT-48**（按决策：pngcrush 换源、svgo 收敛为 macOS 专有）。**pngcrush**：旧 URL `pmt.sourceforge.io/pngcrush-1.8.13-win64.zip` 指向的版本在 SourceForge files 区压根不存在（最新只到 1.8.11，且是裸 exe 不是 zip）。实测 `https://downloads.sourceforge.net/project/pmt/pngcrush-executables/1.8.11/pngcrush_1_8_11_w64.exe` → 200 / 447,488 字节 / PE32+ x86-64，SHA-256 锁定 `196f868188f2393dbea39d331402c7b0debc5192e30cd0185fd32c0739bfdb65`；另配同哈希的 `master.dl.sourceforge.net` 镜像兜底，`IsZip=false`。**svgo**：Windows 侧整体移除——删 `SvgoWorker.cs`、`Preferences.SvgoEnabled`、`PrefsWindow` 勾选框、`Toolchain.Create()` 登记、ps1 下载段与已无用的 `Unavailable` 分支；契约条目加 `platforms: ["macos"]` + `note`，`legend` 补字段说明，`platformDeviations.win` 记入"没有 svgo"，`ToolSpec` 新增 `Platforms`。**校验**：`check-toolchain.py` 支持 `platforms`——平台专有工具的 `pref` 改在 macOS 源码的 `NSUserDefaults` 键里校验，Windows 工厂多登记/少登记均报 ERROR；`ToolchainContractTests` 加"平台值合法"与"svgo 必须 macOS 专有"两条断言；README 依赖台账同步。**验证**：`check-toolchain.py` 0 error（仅 2 个既存 jpegli 警告）；新 pngcrush 源实测下载 + `shasum -a 256` 比对一致；`.ps1` 复查仍为纯 ASCII（PowerShell 5.1 编码坑）；两组负向测试（把 svgo 加回 Windows 工厂、改成双平台）均按预期报错。**未验证**：本机无 PowerShell/dotnet，ps1 与 C# 编译待 CI。 | - |
| 2026-12-01 | JPEG 策略（各自最优，不追求双端对齐） | 产品决策：**不做双端对齐，各端用自己能拿到的最优方案**。据此做三处改动。**macOS 无损路线**：新增 `JpegtranWorker` 的 `progressive` 变体（`initWithDefaults:progressive:file:`，命令行加 `-progressive`，`settingsIdentifier = strip*2 + progressive`），`Job+Workers.m` 在开启 jpegtran 时同时投递 baseline 与 progressive 两个 worker 并行竞争——大图通常再省 2~8%，小图可能略大，但采纳规则是"体积最小者胜"，因此不可能比原来更差；`bestToolName` 显示为 `MozJPEG progressive` 便于区分。**Windows 无损路线**：`JpegtranWorker.cs` 加 `progressive` 构造参数，契约新增两处 `jpegtran_progressive` 条目（MozJpeg 单选模式 + Best 模式），`Toolchain.Create()` 与 `check-toolchain.py` 的 macOS 映射同步登记（脚本 17 个 id / Windows 16 / 0 error）。**Windows Guetzli**：补上 macOS 早已有的 sRGB 预处理——`PrepareSrgbPng` 用 WPF/WIC 解码，仅当带 ICC 或本身是 CMYK 时 `ColorConvertedBitmap` 转到 sRGB 并存临时 PNG 作为 guetzli 输入，失败或无 ICC 时回退原文件；`SettingsIdentifier` 低位标记预处理版本以作废旧缓存。**Windows jpegli**：`SettingsIdentifier` 去掉 strip 位（cjpegli 没有剥离开关，该位只会白丢缓存），并在注释里写明"剥离元数据由阶段二的 jpegtran `-copy none` 兜底"。**未做**：macOS 未引入 jpegli（需额外打 libjxl 二进制，且会改变默认产物为有损）；Windows 未改 jpegli 默认 q92、也未加 progressive 编码（cjpegli 的对应开关未经验证，不猜参数）。**验证**：`JpegtranWorker.m` / `Job+Workers.m` 通过 `clang -fsyntax-only -fobjc-arc -fblocks -fmodules -Wall`（0 error 0 warning）；`check-toolchain.py` 0 error；C# 侧仅静态审阅 + 括号配平（本机无 .NET SDK，待 CI）。 | - |
