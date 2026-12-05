# VelaShot 方案可落地性评审与分阶段实施计划（Implementation Plan v1.0）

> **评审基线**：[README.md](../README.md) · [AGENTS.md](../AGENTS.md)  
> **实测开发环境**：macOS 27.2.1（Apple Silicon `arm64`）· Apple Swift 6.4.2 · `MacOSX.sdk`（已验证内置 `ScreenCaptureKit`、`Vision`、`CoreImage`、`Accelerate`、`Carbon`、`ServiceManagement`）  
> **核心目标**：打造开源（MIT）、纯原生、毫秒级响应的 macOS 截图工具——以 **Snipaste Pro 级贴图手感 + 稳定可靠的滚动长截图** 为 P0 交付核心，以 **像素标尺 + 离线 OCR/QR + 聚光灯/智能擦除 + Backdrop + URL Scheme** 为 P1 进阶能力，按 **M0 → M7 连续推进完成首版**。  
> **工程原则**：每个里程碑（M0–M7）均做到 **可编译、有无头单测、可实机运行验证、可独立 Git 提交**。

---

## 零、已对齐核心设计决策（Design Decisions Locked）

| 决策维度 | 最终锁定方案 |
| :--- | :--- |
| **主交互模型** | **混合模式**：常规静态截图 100% 保持 Snipaste 全屏原地秒标秒走；滚动长截图完成、开启 Backdrop 美化或主动点击精修时，进入可滚动/可缩放独立编辑窗。 |
| **默认全局快捷键** | **`⌥` 组合键家族**：`⌥A` 截图、`⌥S` 贴图、`⌥L` 滚动长截图、`⌥O` 离线 OCR、`⇧⌥X` 解除鼠标穿透（零冲突 `VelaSpot` `⌥Space` 与系统快捷键）；设置内置一键切换 `F1/F3` Snipaste 经典预设。 |
| **滚动长截图交互** | **双轨无缝**：框选完毕即进入手动滚动实时拼接就绪态（零辅助功能权限）；按 `Space` 或点浮条按钮一键自动滚动（需可选辅助功能权限），动鼠标或再按 `Space` 随时暂停接管。 |
| **滚动重点场景** | 浏览器长网页（Sticky 顶栏/悬浮钮）、聊天记录（微信/飞书/Slack/Telegram）、IDE 与终端（Cursor/Xcode/VS Code/iTerm2）、长文档与后台长表格（Notion/飞书文档/PDF/后台表）全覆盖。 |
| **悬浮贴图（Pin）默认手感** | 双击默认关闭/隐藏（设置可改折叠缩略图）；默认跟随所有桌面空间（含全屏上方，单图可切锁定当前空间）；M5 一次做全鼠标穿透、贴图分组/Solo、刷新贴图保留标注、文本/色卡贴图。 |
| **确认截图输出与 Retina** | 确认截图（`Enter`/双击）默认仅写剪贴板（`⌘S` 保存，设置可选自动归档目录）；默认保留 Retina 2x 原清晰度，工具条提供一键 `1x` Lanczos 降采样按钮。 |
| **单窗口截图外观** | 默认基于 `SCContentFilter(desktopIndependentWindow:)` 捕获独立窗口本体（**保留原生透明圆角、无外扩阴影、不混入背后杂物**），一键可补柔和阴影或进 Backdrop；拖动选区边角后自动转冻结屏自由裁剪。 |
| **首版功能范围** | P0（M0–M5）+ 全部 5 项 P1（M6：离线 Vision OCR/QR、像素标尺、聚光灯/智能擦除/像素幕帘、Backdrop、`velashot://`）+ 设置台/打包（M7）**连续一口气做完首版**。 |
| **视觉与网络边界** | 图标对齐 `VelaSpot`/`VelaTap` 家族语言（海青圆角底 + 深海蓝取景框 + 瓷白准星/光圈 + 单色菜单栏模板）；截图/OCR 100% 离线（不做云端图床），M7 复用 VelaCloud 零依赖原生自动更新（严格 HTTPS + SHA-256 + 原子替换，默认可关闭）。 |

---

## 一、方案与架构可落地性评审

### 1.1 总体结论

**整体架构高度可落地（综合可行性：高）**。本工作区已有同构纯 SwiftPM 菜单栏应用（`VelaSpot`、`VelaTap`）验证了「无 Xcode 工程文件 + 纯 SwiftPM + `scripts/run-dev.sh` 稳定签名组装 `.app`」的完整链路。但在真正编码前，**有 6 个关键技术难点必须提前通过架构修正封堵风险**，否则会在滚动截图、多屏 Retina 坐标、内存驻留与 macOS TCC 权限上踩坑。

### 1.2 逐模块可落地性评估矩阵

| 模块 / 能力 | 可落地性 | 关键系统框架 / 机制 | 核心难点与前置架构修正 |
| :--- | :---: | :--- | :--- |
| **纯 SwiftPM 工程与 `< 10 MB` 体积** | ★★★★★ | SwiftPM 6 + `run-dev.sh` + `package-app.sh` | 零第三方依赖，预计 Release 包体仅 `3–5 MB`；开发期须沿用 `VelaSpot` 的稳定签名机制，避免重编导致 TCC 屏幕录制掉权。 |
| **静态截图 / 窗口识别 / 多窗口组合** | ★★★★★ | `ScreenCaptureKit`（`SCScreenshotManager`）+ `CGWindowList` | macOS 15+ 已废弃 `CGWindowListCreateImage`，必须全面采用 `ScreenCaptureKit`；借助 `SCContentFilter` 原生排除自身浮窗，支持无辅助功能权限的窗口探测与多窗口组合。 |
| **多显示器与 Retina 坐标系统** | ★★★★☆ | `NSScreen` + `CGDisplay` + 强类型坐标层 | AppKit（左下角逻辑点）、CGDisplay/AX（主屏左上角逻辑点）、PixelBuffer（物理像素）三套坐标极易混用，**必须**在 `VelaShotCore` 中用强类型坐标包装隔离并单测覆盖。 |
| **滚动长截图（核心痛点）** | ★★★☆☆ → **★★★★☆**（经架构修正） | `SCStream` + `VelaShotCore/Stitching` + 可选 `CGEvent` | 技术复杂度最高。必须采用 **「手动滚动优先（零 AX 权限）+ 自动滚动增强」双轨制**、**Append-Only 条带延迟合成（`O(N)` 内存）**、**帧间行差静止带自动剔除（解决固定顶栏/底栏/滚动条）** 与 **粗到精条带匹配**。 |
| **Snipaste Pro 级悬浮贴图（Pin）** | ★★★★★ | Borderless `NSPanel` + 矢量叠加 + `SCScreenshotManager` | 鼠标穿透（`ignoresMouseEvents = true`）必须配全局快捷键 + 菜单栏退出兜底；**刷新贴图保留标注** 通过存储 `sourceGlobalRect` + 归一化矢量标注即可干净实现。 |
| **非破坏性矢量标注 / 打码 / Backdrop** | ★★★★★ | `CoreGraphics` + `CoreImage` (`CIPixellate`/`CIGaussianBlur`) | 数据模型、命中测试与 Undo/Redo 栈全部沉入 `VelaShotCore`；**智能擦除（Smart Erase）** 按 `< 10 MB` 约束不引入大体积 ML 模型，改用局部边界采样与背景梯度插值（覆盖常规 UI 文字/红点擦除，复杂图回退马赛克/模糊）。 |
| **屏幕像素标尺（Screen Ruler）** | ★★★★★ | 纯像素边缘梯度扫描（`VelaShotCore`） | 对抓帧 `PixelBuffer` 做四向色差/梯度扫描即得 UI 元素间距，零系统权限、零外部依赖、100% 单元测试可测。 |
| **离线 OCR 与二维码识别** | ★★★★★ | Apple `Vision` (`VNRecognizeTextRequest` / `VNDetectBarcodesRequest`) | Apple Silicon 神经网络引擎原生加速（80–250ms），支持中英混排与二维码，完全离线零包体增量。 |
| **精细 UI 子控件探测 & 自动滚动** | ★★★★☆ | 可选 `Accessibility` (`AXUIElement` / `CGEvent`) | 设为**可选增强权限**，沿用 `VelaTap` 0.25s AX IPC 超时保护；未授权时静默降级为窗口级探测 + 手动滚动长截图，绝不阻断核心主流程。 |

### 1.3 必须前置落地的 6 项架构修正

1. **纯 `Foundation` 像素缓冲抽象（守住单向依赖红线）**
   - `AGENTS.md` 规定 `VelaShotCore` 严禁引入 `AppKit`/`CoreGraphics`/`ScreenCaptureKit`，但滚动拼接与像素标尺需要像素输入。
   - **修正**：在 `VelaShotCore/Models/PixelBuffer.swift` 定义纯值类型 `PixelBuffer`（`width`、`height`、`bytesPerRow`、`format: .rgba8 / .luma8`、`bytes: [UInt8]`）。由 `VelaShot` 适配层负责 `CGImage` / `CVPixelBuffer` 与 `PixelBuffer` 的双向转换，使滚动拼接和像素标尺能够用合成图像夹具 100% 无头跑通 `swift test`。
2. **滚动长截图采用 `O(N)` Append-Only Strip 模型，禁止每帧全量重绘**
   - 若每帧创建一个越来越高的 `CGContext` 拷贝整张长图，200 帧后时间复杂度退化为 `O(N²)`、内存抖动剧烈。
   - **修正**：拼接器只追加保存每一帧的新增像素条带切片 `[StitchedStrip]` 与偏移元数据；实时预览条仅保留等比缩小后的预览条带（宽约 `180–220pt`）；仅在用户结束录制时分配一次最终画布完成拼接，同时强制设置上限护栏（默认最大高度 `30,000 px` / 最大帧数 `300` / 最大条带内存 `300 MB`）。
3. **固定顶栏/底栏（Sticky Header/Footer）与覆盖滚动条剔除**
   - 网页导航栏、Slack/微信聊天顶栏、悬浮按钮、右侧滚动条在滚动期间保持静止，会直接破坏朴素的模板匹配。
   - **修正**：每次对齐前先计算相邻两帧的行级 L1 差异曲线 `rowDiff[y]` 与列级差异曲线 `colDiff[x]`，自动检出顶部静止高度 `stickyTop`、底部静止高度 `stickyBottom` 与右侧静止滚动条宽度 `scrollbarRight`；位移估计严格在活动区 `[stickyTop, H - stickyBottom)` 内执行；最终合成时首帧保留 `stickyTop`，中间帧仅拼接活动区增量，末帧补齐 `stickyBottom`。
4. **强类型多屏坐标体系（彻底消灭 Retina 与负坐标偏移）**
   - 在 `VelaShotCore/Geometry/CoordinateSpace.swift` 显式区分：
     - `AppKitRect`（左下角原点，单位 `pt`，用于 `NSWindow` / `NSPanel` 布局）
     - `DisplayGlobalRect`（主屏左上角原点，单位 `pt`，用于 `SCDisplay` / `CGWindow` / `AXUIElement` / `PinItem.sourceGlobalRect`）
     - `PixelRect`（单屏局部左上角原点，单位 `px`，用于 `CGImage` 裁剪、放大镜、像素标尺）
   - 配套多屏布局描述符 `DisplayLayoutSnapshot`，提供纯函数双向换算与边界裁剪。
5. **截图历史回放（History Playback）有界内存设计**
   - 全屏 5K/Retina 多显示器原始抓帧单次可达 `30–60 MB`，绝不可全量保留历史原图。
   - **修正**：历史记录（默认最多 `15` 条，总内存上限 `128 MB` LRU 淘汰）仅保存「选区几何坐标（用于快速复现选区框）+ 已裁剪结果图 + 矢量标注数据」，退出截图态后立即释放全屏冻结底图缓冲。
6. **已知系统边界与透明降级策略**
   - **DRM / 受保护内容**（如 Apple TV+、Netflix 受保护播放层）：系统级 `ScreenCaptureKit` 会返回黑屏，属于 macOS 安全策略，文档与 UI 如实提示，不试图绕过。
   - **极端虚拟列表 / 3D Canvas / 横向滚动**：P0 聚焦垂直滚动长截图；遇到低置信度拼接帧时拒绝盲目错拼，在实时预览提供「接缝提示 + 截后顶部/底部裁剪」兜底，横向滚动留至后续迭代。
   - **macOS 15+ 屏幕录制周期性系统复核**：属 OS 级策略，通过稳定签名 + 启动前静默状态探测 + 清晰引导页将打扰降至最低。

---

## 二、核心架构与模块蓝图

```text
┌───────────────────────────────────────────────────────────────────────────┐
│                         Sources/VelaShot (App 层)                         │
│  AppCoordinator · SingleInstanceLock · Carbon HotkeyManager · MenuBarUI   │
├───────────────┬───────────────┬──────────────┬──────────────┬─────────────┤
│   Capture/    │   Overlay/    │   Editor/    │     Pin/     │    OCR/     │
│ SCK 抓帧与流  │ 全屏冻结遮罩  │ 矢量画布渲染 │ 置顶 NSPanel │ Apple Vision│
│ 窗口/AX探测   │ 放大镜/取色器 │ 打码/擦除    │ 穿透/组/刷新 │ 离线 OCR/QR │
│ 滚动双轨控制  │ 像素标尺 HUD  │ Backdrop/导出│ 文本/色卡贴图│             │
└───────────────┴───────────────┴──────────────┴──────────────┴─────────────┘
                                      │ 严格单向依赖（仅值类型与纯算法调用）
                                      ▼
┌───────────────────────────────────────────────────────────────────────────┐
│                   Sources/VelaShotCore (纯 Foundation 库)                  │
│  Models/      PixelBuffer · ShotConfig · AnnotationElement · PinGroup     │
│  Stitching/   StickyBandDetector · StripAligner · ScrollStitchSession     │
│  Geometry/    CoordinateSpace · SelectionSnapper · PixelRulerEngine       │
│               AnnotationDocument (HitTest + Undo/Redo Stack)              │
│  Export/      FileNameTemplate · DownscalePlanner · URLRouteParser        │
│  Persistence/ ConfigStore (原子 JSON) · MemoryLogRing (纯内存脱敏日志)     │
└───────────────────────────────────────────────────────────────────────────┘
```

### 关键数据流概览

1. **常规截图闭环**：`Hotkey` → `CaptureEngine` 并发抓全屏（排除 VelaShot 窗口）→ `OverlayController` 冻结全屏显示选区/窗口高亮/放大镜 → 选定区域进入就地标注或直接动作（复制 / 保存 / 贴图 / OCR / 美化）→ 释放全屏冻结缓冲。
2. **滚动长截图闭环**：`Hotkey`（或在选区工具栏切入滚动模式）→ 框定目标滚动区域 → 启动 `SCStream`（仅采集目标区域，排除 VelaShot 边框与浮动状态条）→ 手动滚轮或自动 `CGEvent` 滚轮驱动 → 帧经 `PixelBuffer` 送入 `ScrollStitchSession`（静止带剔除 → 粗精位移估计 → Strip 追加 → 缩略预览更新）→ 触底/按 `Enter`/`Esc` 结束 → 一次性合成长图 → 进入裁剪/标注/导出/贴图。
3. **刷新贴图闭环**：用户在置顶贴图按刷新快捷键 → 读取 `PinItem.sourceGlobalRect` + 归一化 `[AnnotationElement]` → `SCScreenshotManager` 排除全部贴图窗重新抓取原坐标区域 → 替换底图并重绘矢量标注层。

---

## 三、分阶段实施计划（M0–M7）

### 总览排期与里程碑

| 里程碑 | 阶段定位 | 核心目标 | 预估周期 | 关键可验证产出 |
| :-: | :-: | :--- | :-: | :--- |
| **M0** | 底座 | SwiftPM 工程、图标生成流水线、稳定签名 `.app` 与菜单栏空壳 | 0.5–1 天 | `swift build && swift test` 绿灯；`dist/VelaShot.app` 带 Vela 双帆图标常驻菜单栏 |
| **M1** | 核心算法 | `VelaShotCore` 纯 Swift 核心库（含**滚动拼接算法**、坐标系、标注栈、配置持久化） | 2 天 | `VelaShotCoreTests` ≥ 60 个边界单测全绿（含固定顶栏/滚动条/触底合成长图夹具） |
| **M2** | P0 截图 | `ScreenCaptureKit` 静态截图、全屏冻结选区、窗口探测、像素微调/取色、历史回放 | 2 天 | 多屏 Retina 毫秒级呼出、窗口/多窗口探测、`C` 取色、方向键微调、`,`/`.` 历史回放 |
| **M3** | **P0 痛点** | **滚动长截图全链路（手动滚动 + 自动滚动 + 实时缩略预览 + 截后裁剪）** | 2.5 天 | 网页/微信/Slack/终端/长文档稳定拼接，自动识别固定顶栏与触底，零卡顿无崩内存 |
| **M4** | P0 标注 | 非破坏性矢量标注工具栏、马赛克/高斯模糊、二次编辑与高质量导出 | 2 天 | 8 类基础标注 + 序号 + 双打码可任意选中/移动/撤销，剪贴板/保存/1x 降采样闭环 |
| **M5** | **P0 灵魂** | **Snipaste Pro 级悬浮贴图（变换、鼠标穿透、贴图分组、刷新保留标注、文本/色卡）** | 2 天 | **P0 MVP 里程碑达成**：日常主力替代 Snipaste Pro + 彻底解决滚动截图痛点 |
| **M6** | P1 进阶 | 屏幕像素标尺、离线 Vision OCR/QR、聚光灯、智能擦除、Backdrop 美化与 `velashot://` | 2.5 天 | 补齐 Shottr 标志性能力，支持对接 `VelaSpot` / `VelaTap` / Shortcuts |
| **M7** | 发布打磨 | VelaCloud 设置工作台、中英双语、跨 App 兼容验收与开源 Release 打包脚本 | 1.5 天 | 10+ 场景实机验收矩阵通过；`scripts/package-app.sh` 产出 `< 10 MB` 签名 DMG |

> **周期估算**：**P0 MVP（M0–M5）合计约 11 个开发日**；**完整 P0 + P1 开源首版（M0–M7）约 15 个开发日**。

---

### 详细里程碑拆解

#### M0：工程脚手架、品牌资产与稳定签名壳
**核心任务**
1. 创建 `Package.swift`（`swift-tools-version: 6.0`，`platforms: [.macOS(.v15)]`，拆分为 `VelaShotCore` library、`VelaShot` executable、`VelaShotCoreTests` testTarget，默认本地化 `zh-Hans`）。
2. 创建 `Info.plist`：配置 `CFBundleIdentifier = app.velacloud.velashot`、`LSUIElement = true`、`NSScreenCaptureUsageDescription`、`CFBundleURLTypes`（`velashot://`）与中英本地化列表。
3. 编写 `branding/generate.swift`：纯 CoreGraphics 对齐 `VelaSpot`/`VelaTap` 家族视觉语言，绘制 **海青圆角底（`#26B8AB`）+ 深海蓝取景框（`#123747`）+ 瓷白准星/光圈**，生成 `VelaShot.icns`、`VelaShotMark.png`、`VelaShotTray.png`（菜单栏单色模板图标）。
4. 创建 `scripts/run-dev.sh`：参考 `VelaSpot/scripts/run-dev.sh`，支持 `--no-launch` / `--release` / `--sign-identity`，通过同卷临时 staging 原子替换 `dist/VelaShot.app` 并自动选择本机稳定签名证书（保活 macOS TCC 屏幕录制信任）。
5. 落地最小可运行壳层：`SingleInstanceLock`（`flock` 防重）、`VelaShotApp`（`MenuBarExtra` 状态栏菜单）、`CarbonHotkeyManager`（默认绑定 `⌥A` 截图 / `⌥S` 贴图 / `⌥L` 滚动 / `⌥O` OCR / `⇧⌥X` 解除穿透，内置 `F1/F3` 预设，零辅助功能权限）。

**验收标准**
- `swift branding/generate.swift`、`swift build`、`swift test`、`./scripts/run-dev.sh --no-launch` 全部通过。
- `dist/VelaShot.app` 信息完整且包体 `< 5 MB`。

---

#### M1：`VelaShotCore` 纯 Swift 核心库与滚动拼接引擎（无头先验）
**核心任务**
1. **基础模型与存储**：
   - `PixelBuffer`（纯 Swift RGBA8 / Luma8 像素缓冲与行切片工具）；
   - `ShotConfig`（快捷键映射、滚动参数、导出格式/命名模板、Retina 1x 策略、贴图行为、主题）；
   - `ConfigStore`（临时文件 + 原子替换 JSON 持久化 + 损坏回退默认）；
   - `MemoryLogRing`（300 条纯内存脱敏环形诊断日志）。
2. **多屏强类型坐标系（`CoordinateSpace`）**：
   - `AppKitRect` / `DisplayGlobalRect` / `PixelRect` 相互转换、副屏负坐标支持、异构缩放比（1x/2x）裁剪与比例锁（`Shift` 正方形/等比、`Alt` 中心缩放）。
3. **滚动长截图拼接核心（`VelaShotCore/Stitching/`）**：
   - `StickyBandDetector`：基于相邻帧行差/列差检测顶部固定栏、底部固定栏与右侧滚动条宽度；
   - `StripAligner`：粗阶段（1D 行均值+梯度签名快速搜索候选位移，抗闪烁光标）+ 精阶段（活动区内多条带 SAD/NCC 精排与置信度打分）；
   - `ScrollStitchSession`：维护 `Append-Only` 切片数组 `[StitchedStrip]`、连续重复帧触底判定、最大高度/帧数/内存熔断护栏、首帧保顶栏 + 末帧补底栏的最终合成规划器。
4. **矢量标注文档与贴图状态机**：
   - `AnnotationDocument`：矢量元素模型（Rect/Ellipse/Line/Arrow/Freehand/Highlighter/Text/StepCounter/Mosaic/Blur/Spotlight/Erase/Ruler）、命中测试、控制点拖拽变换、完整 Undo/Redo 命令栈；
   - `PinGroupStore`：贴图分组、Solo 独显、批量显隐、层级状态管理；
   - `ColorFormatter`（HEX / RGB / HSL / SwiftUI Color）、`FileNameTemplate`（`{date}`/`{time}`/`{app}`/`{w}x{h}`）、`URLRouteParser`（`velashot://capture/...`）。

**验收标准**
- `VelaShotCoreTests` 覆盖 ≥ 60 个单元测试，尤其包含**合成长图夹具测试**：
  - 常规匀速/变速垂直滚动零误差拼接；
  - 带 `80px` 固定顶栏 + `60px` 固定底栏 + `14px` 右侧滚动条的网页长图无重影拼接；
  - 含闪烁光标与低纹理空白区的鲁棒对齐；
  - 触底重复帧自动停止 & 超出最大高度安全熔断；
  - 异构多显示器（主屏 2x + 副屏 1x 负坐标）选区换算 0 像素误差。
- `swift test` 全绿且总耗时 `< 2s`。

---

#### M2：静态截图、全屏冻结选区与像素级操控（`Capture/` + `Overlay/`）
**核心任务**
1. **`PermissionManager`**：检测屏幕录制权限（`CGPreflightScreenCaptureAccess`）与可选辅助功能权限（`AXIsProcessTrusted`），提供无侵入引导面板与系统设置直达按钮。
2. **`ScreenCaptureService`**：
   - 基于 `SCShareableContent` + `SCScreenshotManager.captureImage` 并发捕获所有在线显示器，自动排除 VelaShot 自身窗口；
   - 单窗口选中默认走 `SCContentFilter(desktopIndependentWindow:)` 捕获窗口本体（保留原生透明圆角、不带外扩阴影、不混入背后壁纸）；用户拖动选区边角后自动转为冻结屏自由裁剪；
   - 窗口列表缓存与 Z-Order 命中（零辅助功能权限）；可选接入 `AXUIElementCopyElementAtPosition`（`0.25s` 超时保护）实现按钮/控件级自动框选。
3. **`CaptureOverlayController`**：
   - 为每块屏幕生成 `.screenSaver` 级无边框冻结 `NSPanel`，支持全屏 Space 覆盖；
   - 选区拖拽、角/边调整、**`Shift` 多窗口组合点选**、延时截图倒计时浮层（3s/5s）、重复上次选区；
   - 像素放大镜（15×15 像素网格实时预览）、方向键/WASD 1px 选区微调、`C` 键取色复制（`Shift` 轮换 HEX/RGB/HSL/SwiftUI）；
   - 有界历史回放（`,` / `.` 切换最近选区与历史截图，LRU 128 MB 上限）；
   - 退出截图态后立即释放所有全屏冻结底图。

**验收标准**
- 单屏/双屏混搭 Retina 下，按下热键 `< 120ms` 呈现冻结选区且像素清晰无偏移。
- 无辅助功能权限时，窗口自动识别、框选微调、取色、复制、保存全链路正常可用。
- 退出选区后进程常驻内存回落至正常基线（无冻结图泄露）。

---

#### M3：滚动长截图全链路（核心痛点交付）
**核心任务**
1. **`ScrollingCaptureController`**：
   - 支持两种入口：独立「滚动截图」全局快捷键，或常规选区浮动条一键切入「滚动长图」；
   - 选定目标区域后，隐藏全屏遮罩，仅保留**镂空高亮框（`ignoresMouseEvents = true`）+ 外部迷你控制浮条**（开始/暂停、切换手动/自动、当前高度与帧数、完成、取消），并在 `SCContentFilter` 中将它们从采样流中彻底排除；
   - 启动 `SCStream`（20–30 fps，限定 cropRect 至所选区域）将帧转换为 `PixelBuffer` 送入 `ScrollStitchSession`。
2. **双轨滚动驱动**：
   - **手动滚动模式（默认兜底，零辅助功能权限）**：用户自由滑动触控板/鼠标滚轮，实时增量拼接并刷新侧边实时长图缩略预览条；
   - **自动滚动模式（可选 Accessibility 权限）**：周期性向选区中心注入平滑 `CGEvent` 垂直滚轮事件，等待帧稳定后采样；检测到连续触底、按 `Esc`、点击或手动移动鼠标立即安全停止。
3. **截后独立编辑窗与输出（混合模式落地）**：
   - 结束后一次性合成高清 `CGImage`，自动打开可滚动/可缩放的独立编辑窗口，支持顶部/底部边缘快速裁剪微调，再无缝衔接 M4 矢量标注、Backdrop、复制剪贴板、本地保存或贴图。

**验收标准**
- 在 Safari / Chrome 网页（含 Sticky Navbar）、微信/Slack 聊天记录、Xcode/Cursor 长代码编辑器、macOS 终端中实测手动与自动滚动拼接顺畅、无固定栏重复堆叠、无明显断层。
- 连续滚至底部能自动停止，中途按 `Esc` 立即释放 `SCStream` 与条带缓存。

---

#### M4：非破坏性矢量标注与导出管线（`Editor/`）
**核心任务**
1. **就地浮动标注工具栏**：紧贴选区外沿自动避让屏幕边界，支持单键切工具、滚轮调线宽/字号、调色盘预设与最近颜色记忆。
2. **完整 P0 标注工具**：
   - 矩形、椭圆、直线、箭头（自定义箭头比例）、自由画笔、半透明荧光高亮、富样式文字（支持中文 IME 组字）、步骤序号（`1`–`9` 递增圆标）；
   - **隐私双打码**：区域/涂抹马赛克（`CIPixellate`）与高斯模糊（`CIGaussianBlur`），基于底层原图非破坏性实时合成。
3. **二次编辑与撤销栈**：点击任意已有标注即可选中移动、缩放、调色、改字或方向键 1px 微调；`⌘Z` / `⇧⌘Z` 完整撤销重做。
4. **导出引擎**：
   - 一键复制剪贴板（PNG / TIFF 兼容微信、飞书、Slack、浏览器粘贴）、自动或弹窗保存（PNG / JPG / WebP/TIFF，质量滑块）、按命名模板保存、一键 2x → 1x Lanczos 降采样、快捷拖拽缩略图到其他 App。

**验收标准**
- 全部 P0 标注可反复选中二次修改与撤销，导出图像清晰无锯齿，中文输入法在文字标注中正常组字不误提交。

---

#### M5：Snipaste Pro 级悬浮贴图系统（`Pin/` —— P0 MVP 封板）
**核心任务**
1. **`PinWindowController`（置顶悬浮窗）**：
   - 无边框 `NSPanel`（轻盈阴影 + 悬浮态微边框），支持贴图自截图或从剪贴板一键贴图（图片、纯文本卡片、HEX/RGB 色块卡）；
   - 完整操控：滚轮缩放（`0.1x–8x`）、`1`/`2` 旋转 90°、`3`/`4` 水平/垂直翻转、`⌘/⌃ + 滚轮` 调透明度（`0.15–1.0`）、双击折叠为紧凑缩略图、右键快捷菜单、可选跟随全桌面空间或锁定当前空间。
2. **鼠标穿透（Mouse Through）**：
   - 快捷键（如聚焦贴图按 `X`）开启 `ignoresMouseEvents = true`，窗口呈轻量虚线提示边；
   - 通过全局快捷键（如 `⇧⌥X`）或菜单栏一键解除穿透，杜绝「穿进去关不掉」。
3. **贴图分组（Paste Groups）与 Solo 模式**：
   - 支持新建/切换贴图组、整组一键隐藏/显示、Solo 独显当前贴图。
4. **贴图二次标注 & 刷新贴图（Snipaste Pro 核心能力）**：
   - 贴图内按 `Space` 就地进入 M4 矢量标注编辑模式；
   - 按刷新快捷键重新通过 `SCScreenshotManager` 抓取原 `sourceGlobalRect`（自动排除贴图窗自身），替换底图并**原样保留所有已有矢量标注**！

**验收标准**
- 多张贴图同时缩放/旋转/穿透/分组/折叠流畅稳定；修改底层窗口内容后执行「刷新贴图」，底图即时更新且原箭头/文字标注位置丝毫不偏。
- **至此 P0 MVP 完成，可在日常工作中主力替代 Snipaste Pro 并获得原生滚动长截图！**

---

#### M6：P1 开发者与效率进阶能力（对标 Shottr 亮点 + 生态联动）
**核心任务**
1. **屏幕像素标尺（`PixelRulerEngine` + Overlay HUD）**：截图中按方向键实时向四向扫描像素边界并显示精确 `pt`/`px` 间距，点击即印刻为矢量测量标注。
2. **纯本地离线 OCR & 二维码识别（`VisionOCRService`）**：
   - 支持独立 OCR 快捷键框选即复制，或在选区/贴图工具栏一键提取文字；
   - 自动同步检测二维码（支持一键复制链接或打开）；所有文本与图像纯内存处理，零磁盘日志留痕。
3. **高级标注与隐私增强**：
   - **聚光灯（Spotlight）**：暗化背景并高亮一个或多个区域，数字键 `1–9` 调节压暗深度；
   - **智能擦除（Smart Erase）**：局部边界像素采样 + 背景渐变插值抹除纯色/浅渐变 UI 文字或元素；
   - **像素幕帘（Curtain）**：一键横向/纵向遮罩隐藏敏感数据块。
4. **Backdrop 视觉美化**：选区或贴图一键套渐变/纯色底图、自定义内边距、圆角与柔和投影（内置 VelaCloud 深海蓝/海青主题预设）。
5. **`velashot://` URL Scheme**：支持 `velashot://capture/area`、`velashot://capture/scroll`、`velashot://capture/ocr`、`velashot://pin/clipboard`，便于联动 `VelaSpot` / `VelaTap` 与 Apple Shortcuts。

**验收标准**
- 像素标尺单测覆盖纯色块、带边框按钮、抗锯齿边界；Vision OCR 在中英代码截图与中文聊天截图中准确提取文字，二维码识别即时可用；URL Scheme 通过 `open "velashot://..."` 验证闭环。

---

#### M7：VelaCloud 桌面设置台、双语化、实机验收与开源发布打包
**核心任务**
1. **VelaCloud 同源 UI**：深海蓝（`#123747`）+ 海青（`#26B8AB`）+ 浅海雾色板，支持亮/暗模式；精简菜单栏弹窗 + `NavigationSplitView` 设置窗口（通用与开机自启 / 快捷键 / 滚动长图 / 贴图与分组 / 标注与导出 / 权限状态 / 关于）。
2. **中英双语本地化**：完整补齐 `zh-Hans.lproj/Localizable.strings` 与 `en.lproj/Localizable.strings`。
3. **跨 App 与多显示器实机验收矩阵**：覆盖 Safari、Chrome、微信/飞书/Slack、Xcode、Cursor、iTerm2/Terminal、Notion/Preview PDF、Apple Notes，以及双屏异构 DPI（2x + 1x）、全屏 Space、无辅助功能权限降级场景。
4. **应用内原生自动更新（复用 VelaCloud 统一方案）**：引入纯 `Foundation` 更新校验核心（`SemanticVersion` / `UpdateManifest` / 严格 HTTPS + SHA-256 校验）与 `UpdateManager` 流式下载 + 同卷原子替换 `.app`（默认可关闭；不做任何云端图床或截图上传）。
5. **开源发布构建脚本**：编写 `scripts/package-app.sh`（支持 `--arch arm64|universal`、符号剥离 `strip -x`、体积 `< 10 MB` 自动断言、签名/可选公证、压缩 DMG + `.sha256`），补充 GitHub CI（`swift test && swift build`）与开源贡献指引。

---

## 四、关键风险清单与缓解措施

| 风险项 | 影响等级 | 缓解方案 |
| :--- | :---: | :--- |
| **macOS 15+ 屏幕录制 TCC 重编掉权或定期系统弹窗** | 高 | `run-dev.sh` 自动复用本机稳定签名证书；固定 Bundle ID；提供轻量权限状态页与一键跳转系统设置。 |
| **滚动截图遇到 Sticky Header / 悬浮按钮 / 闪烁光标导致错拼** | 高 | M1 先行在 `VelaShotCore` 用合成长图测试集打磨 `StickyBandDetector` + `StripAligner`；保留「截后裁剪」与低置信度保护。 |
| **多屏异构 DPI 与负坐标导致选区/刷新贴图偏移** | 高 | 强制通过 `CoordinateSpace` 强类型换算，并在 `VelaShotCoreTests` 中固化多屏拓扑回归用例。 |
| **高分辨率抓帧与长图拼接造成内存峰值暴涨** | 中高 | 退出选区立即释放全屏冻结图；滚动拼接使用 Append-Only Strip + 300 MB/30,000 px 硬护栏；历史记录严格 128 MB LRU。 |
| **贴图开启鼠标穿透后无法点中关闭** | 中 | 强制绑定全局「切换/解除穿透」Carbon 快捷键 + 菜单栏「解除全部鼠标穿透」入口。 |
| **P2 录屏/带壳过早介入导致 P0 延期与包体膨胀** | 中 | 严格按 M0–M5（P0）→ M6–M7（P1）交付节奏推进；录屏/GIF 与设备外壳 Mockup 保持 P2，不提前引入复杂音视频编解码管线。 |

---

## 五、版本递增与交付约定

遵循 [AGENTS.md](../AGENTS.md) 全系语义化版本规则（以 [version.json](../version.json) 为唯一基准）：
- **常规阶段提交**：每完成一个可交付代码里程碑或修复，小版本（`PATCH`）`+1` 并同步递增 `build`、更新 `Info.plist` 与 `CHANGELOG.md`（纯文档阶段不递增版本）。
- **核心大里程碑（如 P0 MVP 封板、P1 完成）**：按大变更规则递增中间位（`MINOR`）`+1` 并将 `PATCH` 归零（如 `0.1.x` → `0.2.0`）。
- **生产落地（`1.0.0`）**：仅在明确收到「生产落地」指令后递增主版本号 `MAJOR`。
