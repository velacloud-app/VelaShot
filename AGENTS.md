# VelaShot 开发与协作规范 (AGENTS.md)

**VelaTerm 官网**：跨产品引用使用 `https://term.velacloud.app/`。公司主页和下载镜像不变；独立站更新见同级 `site/README.md` 的「VelaTerm 独立站」，不要随本项目发布。

## 1. 项目概览与品牌定位

- **品牌与产品家族命名体系**：归属于 **VelaCloud**（`VelaCloud Infrastructure LLC`，官网 `https://velacloud.app/`）产品矩阵，遵循 **「工作室 → 旗舰 `Vela` + `Vela + 场景词` 衍生工具」** 命名规范。
  - **本产品**：**VelaShot**（`Vela + Shot`），面向 macOS 15.0+ 的开源原生截图、滚动长截图、离线 OCR 与悬浮贴图工具（Bundle ID `app.velacloud.velashot`，URL Scheme `velashot://`，`LSUIElement = true` 菜单栏常驻，开源协议 `MIT`）。
  - **产品定位**：融合 Snipaste Pro 级贴图与像素操控手感、Shottr 级滚动长截图 / 像素标尺 / 离线 OCR / 美化，保持极致启动速度、轻量包体与纯本地零遥测。
- **技术栈与工程基线**：
  - **100% 纯原生 SwiftPM 工程**（`Package.swift`，`swift-tools-version: 6.0`），**零 Electron、零第三方依赖**，仅链接 macOS 系统框架（`AppKit`、`SwiftUI`、`ScreenCaptureKit`、`Vision`、`CoreGraphics`、`CoreImage`、`Accelerate`、`Carbon`、`ApplicationServices`、`ServiceManagement`、`Security`）。
  - **权限最小化与透明引导**：仅在对应功能触发时按需申请系统权限——屏幕录制权限（`ScreenCaptureKit` 截图/长图）为必需项；辅助功能权限（`Accessibility` / `CGEvent` 仅用于自动滚动长图发送滚轮事件与精细 UI 元素探测）应设为**按需降级可选**（无权限时仍可手动滚动拼接与基础框选）。
  - **性能与体积预算**：发布包 `VelaShot.app` 目标 `< 10 MB`、空闲常驻零轮询 CPU、截图呼出延迟毫秒级。

## 2. 仓库结构与分层边界

```text
Sources/VelaShot/ (macOS 可执行目标: AppKit / SwiftUI / ScreenCaptureKit / Vision / CoreImage)
  ├── VelaShotApp.swift / AppCoordinator.swift -> 入口、委托托管设置窗口、MenuBarExtra 与全局状态编排
  ├── Engine/      -> 单实例锁 (flock)、Carbon 全局快捷键、开机自启 (SMAppService) 与 VelaCloud 自动更新器
  ├── Capture/     -> ScreenCaptureKit 抓取、多显示器协调、UI 元素/窗口探测、自动与手动滚动长图控制器
  ├── Overlay/     -> 全屏冻结选区遮罩、高帧率放大镜/取色器、屏幕像素标尺、即时浮动标注工具栏
  ├── Editor/      -> 非破坏性矢量标注画布、智能擦除/马赛克/聚光灯、Backdrop 背景美化与导出渲染管线
  ├── Pin/         -> 置顶悬浮贴图窗口 (NSPanel)、鼠标穿透、缩放/旋转/翻转/透明度、贴图分组与刷新贴图
  ├── OCR/         -> Apple Vision 纯本地离线文字识别与二维码解析
  ├── Views/       -> 菜单栏弹窗、偏好设置窗口（通用/快捷键/滚动/贴图/输出/权限/更新/关于）与 VelaCloud 主题
  └── Resources/   -> VelaShot.icns / VelaShotMark.png / VelaShotTray.png + zh-Hans.lproj & en.lproj
        ↓ (严格单向依赖)
Sources/VelaShotCore/ (纯 Swift 核心库: 仅依赖 Foundation，零 AppKit/SwiftUI/系统捕获依赖)
  ├── Models/      -> ShotConfig, CaptureRect, AnnotationElement, PinItem, PinGroup, ColorFormat, BackdropStyle
  ├── Stitching/   -> 滚动长图重叠位移检测、条带归一化互相关/哈希对齐、去重裁剪与拼接几何规划
  ├── Geometry/    -> 选区像素吸附/比例约束、像素标尺边缘探测纯算法、矢量标注命中测试与撤销/重做栈
  ├── Export/      -> 文件命名模板解析、输出尺寸与 Retina 1x 降采样计算、URL Scheme 路由解析
  ├── Persistence/ -> ConfigStore (原子 JSON 持久化)、MemoryLogRing (纯内存脱敏诊断日志)
  └── Updater/     -> SemanticVersion, UpdateFeedClient, UpdateManifest, UpdateStateMachine, UpdateSwapHelper
```

- **单向依赖约束**：`VelaShot` 依赖 `VelaShotCore`；`VelaShotCore` **不得**引入 `AppKit`、`SwiftUI`、`ScreenCaptureKit`、`Carbon` 或任何 UI/系统 Hook 框架，确保滚动拼接算法、矢量标注撤销栈、像素标尺几何、命名模板与配置持久化均可 100% 无头通过 `swift test` 验证。
- **其他关键路径**：
  - `Tests/VelaShotCoreTests/`：滚动拼接、几何与标尺计算、标注撤销栈、颜色格式、URL Scheme、更新器状态机与配置持久化单元测试及性能基准测试。
  - `branding/generate.swift`：纯 Swift CoreGraphics 品牌图标生成器。
  - `scripts/run-dev.sh`：开发态构建、原子组装并稳定签名 `dist/VelaShot.app`（保留 macOS TCC 屏幕录制信任）。
  - `scripts/package-app.sh`：Release 打包（`arm64` / `x86_64` / `universal`）、符号剥离、签名、可选公证、压缩 DMG 与 `.sha256` 校验。

## 3. 常用构建与验证命令

依赖 macOS 15.0+（Apple Silicon 优先）与 Swift 6 工具链：

```sh
# 1. 运行无头核心单元测试与性能基准测试（无 GUI、无权限弹窗）
swift test

# 2. 编译 Debug 可执行目标
swift build

# 3. 本地构建并签名 dist/VelaShot.app（不自动启动/重启正在运行的实例）
./scripts/run-dev.sh --no-launch
```

## 4. 版本号管理规则

用户可见版本以根目录 `version.json`（含 `version` 与 `build`）为唯一基准。调整版本时须同步更新全部版本落点（严禁篡改历史版本记录）：

1. `version.json`（每次版本号变更时同步将 `build` 递增 `+1`）
2. `Info.plist` 中的 `CFBundleShortVersionString` 与 `CFBundleVersion`（打包脚本自动从 `version.json` 同步并由 CI 校验一致性）
3. `Sources/VelaShot/AppCoordinator.swift` 中的兜底版本常量（`fallbackVersion` / `fallbackBuild`）
4. `CHANGELOG.md`（按 Keep a Changelog 记录变更，严禁篡改历史版本记录）

**递增策略**（全系统一三段式 `MAJOR.MINOR.PATCH`）：
- **日常代码变更**：每次有代码变更，交付或提交前**自行将小版本（第 3 位 `PATCH`）`+1`**（例如 `0.1.0` → `0.1.1`，`1.0.0` → `1.0.1`），无需等待提醒；同一次任务的多处改动合并递增一次，仅修改纯文档/规范文件且无代码改动时不触发递增。
- **大变更**：涉及核心模块新增、架构重构、UI/交互重大改版或跨模块重要能力升级时，将**中间版本号（第 2 位 `MINOR`）`+1` 并将小版本归零**（例如 `0.1.3` → `0.2.0`，`1.0.5` → `1.1.0`）。
- **生产落地**：**仅当用户明确提出「生产落地」时**，将**第一位主版本号（第 1 位 `MAJOR`）`+1` 并将后两位归零**（例如 `0.1.5` → `1.0.0`，`1.2.4` → `2.0.0`）；未收到该指令前严禁自行递增第一位。

## 5. 关键工程与安全约束

- **开源与隐私红线**：
  - 本项目采用 **MIT** 开源协议；严禁在源码、配置文件、日志、测试夹具或文档中写入真实密钥、Token、本机绝对个人路径或用户敏感数据。
  - **严禁将截图图像数据、OCR 识别原文、二维码内容或剪贴板原文写入磁盘日志**；`MemoryLogRing` 仅驻留内存并记录脱敏事件摘要。
  - 默认纯本地运行，绝不静默上传用户截图或发起遥测请求。
- **macOS TCC 签名稳定性**：
  - 开发组装 `dist/VelaShot.app` 时须保持一致的代码签名身份与 Bundle ID（`app.velacloud.velashot`），避免每次重编导致 macOS 屏幕录制权限失效。
- **滚动截图稳定性与安全边界**：
  - 滚动拼接引擎须设置最大帧数、最大画布高度与内存上限保护，检测到连续重复帧（滚动触底）或用户按 `Esc`/点击结束时立即干净收尾，不得死循环或内存失控。
- **测试隔离与验收边界**：
  - 自动化测试默认运行无头单测与合成图像夹具验证，严禁在测试中修改本机真实剪贴板内容、触发真实的屏幕录制/辅助功能 TCC 弹窗，或擅自终止用户正在运行的实例。
  - 无头单测通过仅代表核心算法与逻辑通过，不得夸大表述为已完成真机多显示器/Retina/TCC 交互验收。
