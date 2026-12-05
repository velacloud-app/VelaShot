# VelaShot 首版并发开发与六维专项审计优化报告（v0.2.0 build 2）

> **日期**：2026-12-02  
> **版本基线**：`0.2.0`（`build: 2`）· Bundle ID `app.velacloud.velashot` · URL Scheme `velashot://` · License `MIT`  
> **工程规模**：55 个源码/测试/脚本/资源/文档文件，共 35,525 行 Swift 代码（纯原生 SwiftPM，零第三方依赖）

---

## 一、全量验证结果（均已实测通过）

| 验证项 | 命令 / 指标 | 结果 |
| :--- | :--- | :---: |
| **核心层依赖隔离** | `Sources/VelaShotCore/**` 仅导入 `Foundation` | **PASS（0 违规）** |
| **全量无头单元测试** | `swift test`（`CoreModulesTests` 74 + `StitchingTests` 31 + `UpdaterTests` 28） | **PASS（133 / 133，8.81s，0 失败）** |
| **Debug 编译质量** | `swift build` | **PASS（0 Error，0 Warning）** |
| **开发包组装与校验** | `./scripts/run-dev.sh --no-launch` + `codesign --verify --strict` | **PASS（v0.2.0 build 2，13.51 MB Debug）** |
| **Release 打包与体积门禁** | `./scripts/package-app.sh --arch arm64 --skip-dmg --sign-identity -` | **PASS（4.74 MB / 预算 10.00 MB）** |
| **Bundle 洁净度** | 无嵌套 `_CodeSignature`、无重复 `VelaShot.icns` | **PASS（`BUNDLE_CLEAN_OK`）** |
| **配置/双语/脚本语法** | `plutil -lint Info.plist *.strings` + 336/336 键值对称 + `bash -n scripts/*.sh` | **PASS** |
| **磁盘空间巡检** | `/System/Volumes/Data`（启动时 96% 触发自动清理 Go/Homebrew 缓存） | **94%（可用 12 GiB，< 96% 红线）** |

> **验收边界说明**：以上结果代表无头核心算法/状态机单测、Swift 编译、严格本地签名（ad-hoc）与 Release 体积/资源结构验证全部通过；真机交互态（屏幕录制/辅助功能 TCC 弹窗、多显示器异构 DPI 实操、真实 App 滚动长图手感与 Apple Developer ID 公证）需在本地启动 `dist/VelaShot.app` 后开展真机交互验收。

---

## 二、六维专项审计发现与已落地修复清单

### 1. 架构师审计（Architecture, Concurrency & Security）
- **贴图 ↔ 编辑器双重烘焙与 1x 缩水（P0）**：修正 `EditorLaunchRequest.onCommitEdits` 为 4 元组 `(CGImage, Double, [AnnotationElement], Bool)`；非 Backdrop 模式下始终传递未烘焙 `trimmedBaseImage` + 矢量标注与真实 `outputScale`，彻底杜绝反复编辑累积烘焙与 2x→1x 尺寸减半；编辑已有贴图时 `⌘T`/`Enter` 直接原地提交，不再复制新贴图。
- **全屏 `IOSurface` 内存滞留（P0）**：重写 `AnnotationCanvasRenderer.crop(image:pixelRect:)` 强制物化紧凑独立位图，避免 `CGImage.cropping(to:)` 在历史记录、编辑器和贴图中隐式持有 59–81 MB 的 5K 全屏 `IOSurface`。
- **AppKit 菜单栏偏移（P0）**：为 `OverlayPanel`、`NonActivatingScrollHUDPanel`、`PinPanel` 覆写 `constrainFrameRect(_:to:) { frameRect }` 并在提级后重设 frame，消除顶边与菜单栏 24–37pt 偏移。
- **Retina `pointPixelScale` 缩放对齐 & 跨屏裁剪（P1）**：`ScreenCaptureService` 依据实际抓帧像素重算 `DisplayDescriptor.scaleFactor`，`captureGlobalRect` 排除自身 PID 并支持跨多显示器拼接；被屏边裁切的单窗口自动回退冻结屏裁剪以防标注偏移。
- **Swift 6 并发与异步竞争（P1）**：消除全部 `NSEvent` `Sendable` 及 `nonisolated` 静态属性告警；为延时倒计时与异步捕获收尾加入 `sessionGeneration` 与可取消 `Task`；`CarbonHotkeyManager` 隔离至 `@MainActor`；`ScrollStreamOutputBridge` 标记 `@unchecked Sendable`。
- **更新包符号链接逃逸与验签失败残留（P1）**：`UpdateBundleValidator` 拦截 `.app` / `Contents` / `Info.plist` / `MacOS` 符号链接并强制路径 containment；`UpdateManager` 在验签/校验失败时立即删除下载包并清空 Finder 展示引用。

### 2. 运维与工程化审计（DevOps, Packaging & Lifecycle）
- **版本多落点同步（P0）**：统一 `version.json`、`Info.plist`、`CHANGELOG.md`、`AppCoordinator` 与 `UpdateFeedClient` UA 至 `0.2.0`（`build: 2`），并在 `.github/workflows/ci.yml` 增加版本一致性、Foundation-only 导入与 Release 体积门禁。
- **SwiftPM 嵌套 `_CodeSignature` 与重复 1.62 MB 图标（P0/P1）**：`Package.swift` 排除 `Resources/VelaShot.icns`；`run-dev.sh` 与 `package-app.sh` 自动剔除 `VelaShot_VelaShot.bundle/Contents/_CodeSignature`、移除弃用 `--deep` 并执行 `codesign --verify --strict`，使 Release 包体压至 **4.74 MB**。
- **`UpdateManager` 签名校验 Fail-Closed & 安全挂载（P0/P1）**：运行中 `.app` 签名不可读时直接 fail-closed 拒绝安装；非 ad-hoc 安装强制校验 `anchor apple generic` + `subject.OU`（无 Team ID 的本地证书校验叶证书 SHA-256 指纹）；`hdiutil attach` 使用 `0o700` 私有 `-mountroot`；`UpdateSwapHelper` 强制 `PARENT_PID` 纯数字校验与时间戳防撞备份路径；`inspectInstallTarget` 额外校验目标 `.app` 可写性。
- **启动/退出与脚本原子性（P1）**：`VelaShotAppDelegate` 先拿 `SingleInstanceLock`（返回类型化 `AcquireResult`）再初始化 `AppCoordinator`，复用 `deliverImmediately: true`；`run-dev.sh` 仅精准停止目标路径实例并等待退出后原子替换；`package-app.sh` 先验体积与签名、TMP 组装 DMG 再落盘；`CarbonHotkeyManager.tearDown()` 与 `ScrollingCaptureController` 同步 `removeStreamOutput` 保障干净退出；补齐 `.gitignore` 敏感与发布产物忽略规则。

### 3. 性能与内存审计（Performance & Memory）
- **120Hz 主线程 AX IPC 自死锁消除（P0）**：`WindowCandidate` 记录 `ownerPID`，Overlay 将 AX 控件探测迁至后台串行队列（35ms 节流合并、丢弃在途旧请求）并定向查询 `AXUIElementCreateApplication(ownerPID)`，绝不阻塞 `@MainActor` 或命中 VelaShot 自身遮罩。
- **O(patch) ROI 隐私打码与超长图兼容（P0）**：`.smartErase` / `.mosaic` / `.gaussianBlur` 直接从 `ctx.data` 切取带边距局部 ROI 渲染，彻底取消循环内全画布 `ctx.makeImage()` 拷贝，并支持 >16,384 px 滚动长图分带 Lanczos 降采样。
- **像素标尺 81 MB → O(W+H)（P1）**：新增 `AnnotationCanvasRenderer.measureRulerCross` 仅扫描 1px 十字线，取消每次按 `⌥`/`R` 时 5K 全屏 `PixelBuffer` 拷贝。
- **滚动拼接 CPU/内存减负（P1）**：新增 `ScrollStitchSession.appendFrame(_:ignoreBottomOut:)`，将每帧 `toLuma8` 从 3× 降至 1×、`StickyBandDetector` 从 2× 降至 1×；实时缩略图新增 `maxTailHeight: 900` 实现 O(1) 尾部预览；`ScrollStitchWorker` 仅在有效位移时节流派发 `@MainActor` 更新；`globalMouseMonitor` 仅在自动滚动期间挂载。
- **编辑器、贴图与剪贴板优化（P1/P2）**：无底层滤镜/Backdrop 时短路复用原图；关闭编辑器统一执行 `teardownWindowResources()` 释放全部视图与撤销栈；拖拽缩放改用静态 `AnnotationDocument.resizedElement`；`PinManager.syncPublishedState` 增加差值守卫消除 600Hz SwiftUI 刷新风暴；`PinWindowController` 原子更新底图与防抖阴影刷新；超 16 MP 长图复制剪贴板跳过 300 MB 非压缩 TIFF 编码。

### 4. 测试与质量审计（QA & Testing）
- **核心边界 Bug 修复（P0）**：
  - `PixelBuffer.cropped(x:y:width:height:)` 修复负起点未缩减宽高的像素偏移问题；
  - `FileNameTemplate` 修复 `". .secret"` 前导点绕过（隐藏文件）与 APFS 255 UTF-8 字节上限（防长 CJK/Emoji 触发 `ENAMETOOLONG`）；
  - `ShotConfig` 与 `ScrollCaptureConfig` 新增向后兼容 `init(from decoder:)` + 数值边界钳制；
  - `StripAligner` 新增反向（向上滚动）检测守卫，防止手动误回滚触发误匹配。
- **消除脆弱定时断言与补齐单测（P0/P1）**：`UpdaterTests` 引入确定性注入时钟与 `withCheckedContinuation` HTTP 屏障；单测总数由 112 扩充至 **133 项**（新增 `PixelBuffer` 负起点/步幅、向上滚动恢复、移动滚动条、暗色固定表头+噪点、`maxTailHeight`、3 屏 `primaryOverlapDisplay`、1px 标尺与智能擦除、符号链接逃逸拦截、空格路径交换脚本等），100% 无头零外部副作用。

### 5. UI 与视觉设计审计（UI, A11y & Localization）
- **全局语言切换统一（P1）**：移除 Overlay / Editor / ScrollHUD / Pin 四处旁路实现，统一走 `L10n.tr`/`L10n.format`（336 组 `zh-Hans`/`en` 键值 100% 对称），补全 28+ 处工具提示、预设名、默认分组与 HUD 文案本地化。
- **WCAG AA 对比度与高对比度边界（P1）**：暗色工具栏与完成按钮 `#2ED3C4` 背景改用深海蓝 `#08191C` 文字（7.7–9.6:1）；浅色主题 `warning`/`success`/`subtle` 调深达标 ≥4.5:1；鼠标穿透虚线框与滚动区域边框增加深海蓝 `#0E2D3B` 双层描边，在纯白网页上同样清晰；放大镜准星升级双色描边并加宽至 `184pt`。
- **布局与无障碍（P1/P2）**：`EditorWindowController` 最小宽度提至 `840pt` 消除约束冲突；`ScrollControlBarView` 改用短状态徽标与动态宽度避免英文截断；设置窗口改用惰性居中 `NSWindow`（彻底消除启动闪窗与冷启动无响应）；全量 AppKit 色块/滑块/按钮与 SwiftUI 步进器/热键录制器补齐 `accessibilityLabel` 与 `.textSelection(.enabled)`；`ToastHUDController` 区分成功/信息/警告/错误图标与可点击操作按钮；品牌图标微调至 81.6% macOS HIG 网格与 72×72 精准 2x/4x 菜单栏模板图。

### 6. 使用体验与交互审计（UX & Ergonomics）
- **滚动长截图零 AX 快捷键 + 焦点自愈（P0）**：滚动期间注册临时 Carbon 热键（`Space`/`Return`/小键盘回车/`Esc`），无辅助功能权限也能控制且绝不把按键泄漏到微信/终端/浏览器；点「自动滚动」时若鼠标在控制条上自动平滑归位至选区中心（含 180ms 宽限防自停）；`⌥L` 拉完选区直接进入手动滚动就绪并恢复原前台应用焦距；取消对 20fps 重复帧的误触底判定。
- **Caps Lock & 小键盘回车全链路兼容（P0）**：全部快捷键判断收敛为 `.intersection([.command, .option, .control, .shift])`。
- **热键录制器防冲突与防泄漏（P0）**：统一由单一 `activeRecordingAction` 管理，录制期间暂停全局 Carbon 热键、拒绝裸 `Shift+字母`，并在关闭/失焦/切页时清理监听。
- **中文输入法与误触保护（P0/P1）**：`OverlayPanel` 降级至 `.statusWindow + 1`（`26`）让第三方中文输入法候选窗与 Toast 正常显示在遮罩上方；`OverlayFloatingToolbar` 吞噬背景点击防止误触清空标注；CJK/多行文本改用 CoreText 精确测宽并实时同步颜色字号；补齐隐藏标准 `Edit` 菜单支持文本框内 `⌘C`/`⌘V`/`⌘A`。
- **Snipaste Pro 级高频手感打磨（P1/P2）**：贴图点击自动激活接收 `⌘R`/`⌘C`/`⌘S`/`Space`/`1-4`/`X`/`Esc`；新增最近关闭贴图 5 步恢复栈；新增菜单栏 Solo 模式退出横幅、设置页贴图分组重命名/删除与计数、文本/色卡贴图快捷复制、单窗口一键阴影切换与 `Tab` 控件/窗口切换、历史回放真正显示裁剪图、滚动/Backdrop/裁剪后自动禁刷防错毁长图、顶裁剪同步平移标注与 `-10/-1/+1/+10` 精调、触控板高精度滚轮累加器、单键工具切换、权限页一键重启以及 OCR 二维码链接一键打开按钮。
