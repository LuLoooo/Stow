# Stow

极简原生 macOS 菜单栏图标收纳应用（纯 Swift + AppKit + SwiftUI，零隐私权限）。

## 特性
- **双/三段式菜单栏收纳**：无需辅助功能或屏幕录制权限，按住 `⌘` 将图标拖至分隔符左侧即可收起。
- **永久隐藏区**：可选启用独立永久隐藏分隔符，按住 `⌥ + 左键` 或右键菜单临时全部展开。
- **悬停自动展开**：基于 `NSTrackingArea` 的零权限悬停展开（停留 0.3s 防误触）。
- **全局快捷键**：基于 Carbon `RegisterEventHotKey` 实现零权限全局快捷键（默认 `⌃⌥S`）。
- **多屏与唤醒稳定**：监听屏幕参数变化与休眠唤醒，自动重同步菜单栏状态。
- **原生体验**：`LSUIElement` 纯菜单栏常驻、开机自启（`SMAppService`）、自动收起定时器、多种 SF Symbol 图标风格切换。

## 运行环境
- macOS 13.0 (Ventura) 及以上
- Swift 5.9+

## 本地构建与打包
```bash
chmod +x build_app.sh
./build_app.sh
```
构建完成后会在当前目录生成已本地签名的 `Stow.app`，直接拖入 `/Applications` 即可使用。
