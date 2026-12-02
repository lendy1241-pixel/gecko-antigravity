# Gecko Antigravity (Based on Reynard 0.23.3 / Gecko 161.0)

基于 [551UK/Gecko-Webpage](https://github.com/551UK/Gecko-Webpage)（GPL-3.0）二次维护的自用版本，将底包从 `Reynard 0.19.0` 升级至 **`Reynard 0.23.3` TrollStore 版**（Firefox Gecko 161.0 内核，含 IME 输入法修复与 GPU 前台优先级优化），并将应用名称与桌面图标定制为 **Antigravity**。

> License: GNU General Public License v3.0 ([LICENSE](LICENSE)) — derived from `551UK/Gecko-Webpage` and built on top of `minh-ton/reynard-browser`.

---

## 特性摘要 / What's Upgraded

- **底包升级至 `Reynard-TrollStore.tipa` `0.23.3`**：
  - Gecko 161.0 内核，修复 `#518` / `#524` 等网页编辑器 IME 输入异常。
  - 默认启用 TrollStore `ts_ptrace_jit` 与完整私有权限（entitlements）。
  - 保留简体中文（`zh-Hans.lproj`）、繁体中文（`zh-Hant.lproj`）和英文语言包。
- **0.23.3 沉浸式全屏适配（源码 `src/`）**：
  - `GeckoKioskFixes.m`：在原有 `Reynard.BottomToolbar` 隐藏的基础上，补充了对 `Reynard.TopToolbar` 的高度归零 Hook、顶部安全区适配（避开刘海屏遮挡并恢复自适应状态栏）以及 Reynard 0.23.1+ 多窗口 `windows` 数据库表的异常标签恢复。
  - `GeckoKioskRuntime.m`：运行时检测 `Unknown Protocol` 页面并优先尝试原生返回或回退主页。
  - `GeckoKioskIMEFix.m`：修复 iOS 15 在空富文本编辑器（如 `antigravity.google.com`）首次拼音上屏后光标回跳 1 字的问题。
- **应用品牌定制**：
  - 默认应用名 `Antigravity`、默认主页 `https://antigravity.google.com`、白底不透明官方图标（24bpp RGB）。
  - Bundle ID 保持 `com.551uk.gwa.kiosk1`（可覆盖升级原 `Gecko-Webpage-1.ipa`，并与 Reynard 本体及 `Gecko-Webpage-2` 共存）。

---

## 方式一：GitHub Actions 云端自动升级与编译（推荐长期维护）

将本仓库推送到你自己的 GitHub 仓库后，当上游 `minh-ton/reynard-browser` 发布新版本（如 `0.24.0`）时：

1. 打开仓库的 **Actions** -> **Build and Release Antigravity Gecko IPA** -> **Run workflow**。
2. 填入新的 `reynard_version`（例如 `0.24.0`），确认 `reynard_asset` 为 `Reynard-TrollStore.tipa`（如需同时发布到 Releases，勾选 `publish_release`）。
3. Workflow 会在 `macos-15` Runner 上自动用 Xcode SDK 重新编译最新 `GeckoKiosk.dylib`、替换 Bundle ID / 图标 / `Info.plist`，并用 `ldid` 完整重签各个 Mach-O 后输出可安装 `.ipa`。

> 提示：如果想要多开第二个独立网页 App（例如 Gemini），只需在 `Run workflow` 时把 `app_name` 设为 `Gemini`、`default_url` 设为 `https://gemini.google.com`、`bundle_id_suffix` 设为 `kiosk2`（对应 `com.551uk.gwa.kiosk2`）。

---

## 方式二：Windows 本地快速打包

本地仅需 Node.js 与 Windows PowerShell（无需 Xcode 或 Python）：

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\build_local_win.ps1 `
  -BaseIpa .\cache\Reynard-TrollStore-0.23.3.tipa `
  -DylibFromIpa C:\Users\Kris\Downloads\Gecko-Webpage-1.ipa `
  -IconPath .\assets\antigravity-icon.png `
  -AppName "Antigravity" `
  -Url "https://antigravity.google.com" `
  -BundleId "com.551uk.gwa.kiosk1" `
  -OutputIpa C:\Users\Kris\Downloads\Antigravity-0.23.3.ipa
```

---

## iOS 15 TrollStore 安装与换绑网址

1. 将生成的 `.ipa` 传到 iPhone，使用 **TrollStore** 打开并安装（若之前装过 `Gecko-Webpage-1.ipa`，可直接覆盖安装保留已登录态）。
2. 在主屏幕**长按 Antigravity 图标**：
   - **Change Website**：绑定自定义直连地址（如 Antigravity Remote Control 链接）。
   - **Start New Session**：立即重新跳转至已保存的主页（保留 Cookies 与登录状态）。
