# VelaShot

> **Capture. Scroll. Pin.**
>
> 开源、原生、极速的 macOS 截图、滚动长截图与悬浮贴图工具 —— [VelaCloud](https://velacloud.app) 桌面效率工具。

[![License: MIT](https://img.shields.io/badge/License-MIT-26B8AB.svg)](./LICENSE)

---

## 核心定位

**VelaShot** 融合 **Snipaste Pro 的极致贴图与像素操控手感** 和 **Shottr 的滚动长截图、像素标尺、离线 OCR 与美化能力**，面向 macOS 15.0+ 采用 100% 纯原生 Swift 打造，完全开源、零遥测、轻量常驻菜单栏。

## 规划功能清单

### P0 · 核心截图、滚动长图与贴图基线
- **智能截图捕获**：区域框选、单窗口与 UI 控件元素自动探测、多窗口组合、延时截图、重复上次选区、截图历史回放。
- **滚动长截图（Scrolling Capture）**：自动滚动与手动辅助滚动拼接网页、聊天记录与长文档，支持实时预览与截后二次裁剪微调。
- **像素微调与取色**：高帧率像素放大镜、方向键像素级调选区、多格式取色复制（HEX / RGB / HSL / SwiftUI）。
- **极致悬浮贴图（Pin）**：一键将截图、剪贴板图片、纯文本、色值置顶悬浮；支持缩放、旋转、镜像翻转、透明度调节、**鼠标穿透**、**贴图分组**、**刷新贴图（保留已有标注）**。
- **非破坏性矢量标注**：矩形、椭圆、直线、箭头、自由画笔、荧光高亮、文字、步骤序号（1/2/3…）、马赛克与高斯模糊，支持选中后二次编辑。

### P1 · 开发者与效率进阶能力
- **屏幕像素标尺（Screen Ruler）**：方向键自动探测 UI 元素边缘像素间距，并可将测量标尺直接印刻到截图。
- **纯本地离线 OCR 与二维码识别**：基于 Apple `Vision` 框架完全本地识别文字与二维码，不上传任何图像至云端。
- **高级标注与脱敏**：聚光灯聚焦（Spotlight）、智能背景擦除（Erase）与像素幕帘（Curtain）。
- **背景美化（Backdrop）与 Retina 降采样**：一键添加渐变/纯色背景、圆角、阴影与内边距，支持 Retina 2x → 1x 降采样。
- **生态联动与自动化**：提供 `velashot://` URL Scheme，支持对接 `VelaSpot` / `VelaTap` / Apple Shortcuts。

### P2 · 按需扩展能力
- 贴图历史库管理、设备带壳截图（Mockup）、轻量区域录屏与 GIF 导出。

---

## 技术栈与工程原则

- **100% 纯原生 SwiftPM 工程**：面向 macOS 15.0+（Apple Silicon 优先），零 Electron、零第三方重型依赖，仅链接系统框架（`AppKit`、`SwiftUI`、`ScreenCaptureKit`、`Vision`、`CoreGraphics`、`CoreImage`、`Carbon`、`ServiceManagement`）。
- **严格分层架构**：纯 `Foundation` 核心算法与状态层（`VelaShotCore`，含滚动拼接匹配、矢量标注模型、像素标尺几何计算、配置与贴图组状态）独立可测；UI 与系统捕获层（`VelaShot`）单向依赖核心层。
- **隐私优先**：截图像素、剪贴板与 OCR 文本全部本地内存处理，绝不写入明文磁盘日志或上报任何遥测。
- **VelaCloud 视觉基线**：深海蓝（`#123747`）+ 海青（`#26B8AB`）+ 浅海雾色板，原生亮/暗模式与中/英双语支持。

---

## 开源许可

本项目基于 [MIT License](./LICENSE) 开源，版权归属于 **VelaCloud Infrastructure LLC**。

详细开发规范、分层边界与版本管理规则请参阅 [AGENTS.md](./AGENTS.md)。
