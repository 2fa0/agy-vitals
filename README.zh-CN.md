# agy-vitals — Google Antigravity 状态与额度监控套件

[English](./README.md) | 简体中文

> **让 Google Antigravity（macOS 刘海状态栏 · Desktop 2.0 · `agy` CLI）的每一次生成都看得见。**
> 实时查看 **输出速度 (`tok/s`)**、**缓存命中率**、**上下文与压缩曲线**、**按模型用量统计**，以及 **5h / 周额度的具体本地重置时间**——100% 本地只读，零外部联网。

<p align="left">
  <img src="https://img.shields.io/badge/Platform-macOS%20%7C%20Linux%20%7C%20Windows-blue?style=flat-square" alt="Platform" />
  <img src="https://img.shields.io/badge/Built%20with-Zig%20%2B%20Swift-f59e0b?style=flat-square" alt="Built with Zig + Swift" />
  <img src="https://img.shields.io/badge/Network-100%25%20Local-16a34a?style=flat-square" alt="100% Local" />
</p>

## 实景预览（macOS 刘海 · Desktop · CLI）

<p align="center">
  <strong>macOS 刘海状态栏（Dynamic Island）</strong><br />
  <sub>紧凑态实时速度 / 上下文环 · 悬停展开多任务与额度 · 自动避让其他刘海工具</sub><br /><br />
  <img src="./desktop-panel/assets/notch-preview.png" alt="macOS 刘海状态栏实景预览" width="100%" />
</p>

<table>
  <tr>
    <td width="50%" align="center">
      <strong>Antigravity 2.0 Desktop 右侧常驻面板</strong><br />
      <sub>与对话并排展示 · 实时速度 · 交互式趋势图 · 可视化设置</sub>
    </td>
    <td width="50%" align="center">
      <strong>Antigravity CLI (<code>agy</code>) 终端状态栏</strong><br />
      <sub>单二进制 · 零依赖 · 终端底部原生集成</sub>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <img src="./desktop-panel/assets/desktop-preview.png" alt="AGY Desktop Status 右侧常驻面板实景预览" width="100%" />
    </td>
    <td width="50%">
      <img src="./desktop-panel/assets/cli-preview.png" alt="agy-statusline CLI 终端状态栏实景预览" width="100%" />
    </td>
  </tr>
</table>

---

## 为什么选择 agy-vitals？

| 你关心的问题 | 默认状态 / 常见脚本 | `agy-vitals` |
| :--- | :--- | :--- |
| **macOS 刘海沉浸监控** | 切走窗口或全屏写代码时看不到生成进度 | **原生 Swift 刘海状态栏**：紧凑态常显速度 / 上下文环，悬停展开多任务、当前工具与额度，空闲可自动隐入物理刘海 |
| **三端一体体验** | 只顾一头，或需要外接悬浮窗 / 浏览器 | **刘海 + Desktop + CLI 一次装齐**：macOS 刘海状态栏 + 桌面端右侧常驻面板 + 终端底部状态栏 |
| **模型到底快不快** | 只能等整轮结束看总耗时 | **生成中实时测速 (`≈ tok/s`)**：流式输出每秒刷新，低于 `50 tok/s` 自动黄底提示，附 12 次趋势图 |
| **卡住了还是在等首字** | 只能干等，分不清排队、跑工具还是出错 | **四态胶囊 + 人话说明**：直接告诉你是在等首字、跑本地工具、重算缓存还是异常中断 |
| **额度什么时候恢复** | 只显示“还剩 2 天 4 小时”，得自己心算 | **绝对本地重置时间**：直接换算成 `今天 11:29` / `周一 11/23 11:29`，自动区分 Gemini / Claude 3p |
| **上下文与缓存** | 只看一个当前百分比 | **120 次上下文曲线 + 压缩标记**：看清何时触发 `CHECKPOINT`，并按模型拆分 Token、缓存命中率与均速 |
| **资源占用** | 常驻 Node.js / Python 动辄几十上百 MB | **Zig 原生极轻量**：CLI 约 `582 KB` 用完即退，桌面端常驻内存实测仅 **`3.3–6.8 MB RSS`** |

---

## 隐私与安全声明

> [!IMPORTANT]
> **100% 本地只读 · 零外部网络请求 · 零凭据接触**
>
> - **仅用官方扩展入口**：基于 Antigravity 官方 `statusLine` 协议（CLI）与 `Plugin / UI Sidecar (AUX_PANE) + Lifecycle Hooks`（Desktop）构建，不修改客户端任何文件。
> - **零网络外联**：不发起任何 HTTP / HTTPS / WebSocket 请求，不收集、不上传任何对话或环境数据。
> - **不碰账号与凭据**：不读取 OAuth Token、Cookie、Session Key 或 API 密钥；不探测未公开内部 RPC，不绕过任何配额限制。
> - **严格只读本地数据**：仅以只读模式（`mode=ro` / `PRAGMA query_only = ON`）读取本地会话记录与 CLI 写入的纯数值额度快照（`quota.json`，仅含百分比与重置时间戳）。

---

## 30 秒快速安装

一条命令同时安装 **Desktop 右侧面板** 与 **CLI 状态栏**（自动校验 SHA256、处理系统安全拦截并自检）：

**macOS / Linux：**

```sh
curl -fsSL https://raw.githubusercontent.com/2fa0/agy-vitals/main/install.sh | bash
```

**Windows (PowerShell)：**

```powershell
irm https://raw.githubusercontent.com/2fa0/agy-vitals/main/install.ps1 | iex
```

- Homebrew（macOS / Linux CLI + macOS 刘海）：`brew install 2fa0/tap/agy-vitals`
- 只装一端：
  - macOS / Linux：`... | bash -s -- --panel-only` 或 `--cli-only`
  - Windows：`& ([scriptblock]::Create((irm https://raw.githubusercontent.com/2fa0/agy-vitals/main/install.ps1))) -PanelOnly`（或 `-CliOnly`）
- 升级 / 重装：再跑一次同一条命令即可
- 卸载（保留 `config.json` 与 `quota.json`）：
  - macOS / Linux：`... | bash -s -- --uninstall`
  - Windows：`& ([scriptblock]::Create((irm https://raw.githubusercontent.com/2fa0/agy-vitals/main/install.ps1))) -Uninstall`

### 装完后启用（2 步）

1. **Desktop 面板 & macOS 刘海**：重启 Antigravity Desktop，在任意对话右上角辅助栏点击 **`+` → `AGY Status`**；macOS 13+ 会自动在屏幕顶部拉起刘海状态栏，可在面板「设置」页或右键刘海菜单调整。
2. **CLI 状态栏**：将安装器输出的 `statusLine` 配置加入 `~/.gemini/antigravity-cli/settings.json`（Windows 为 `%USERPROFILE%\.gemini\antigravity-cli\settings.json`）：

```json
{
  "statusLine": {
    "type": "command",
    "command": "~/.gemini/antigravity-cli/agy-statusline",
    "stack_with_default": true
  }
}
```

> Windows 下的 `command` 请使用安装器最后打印出的完整路径（含 `.exe` 且反斜杠转义，例如 `"C:\\Users\\你的用户名\\.gemini\\antigravity-cli\\agy-statusline.exe"`）。

macOS 13+ 的 CLI 安装包也包含刘海程序；启用上述状态栏后，下一次刷新会自动启动，无需安装或运行 Desktop。CLI 刘海独立常驻，可从菜单暂时隐藏或关闭；关闭 Desktop 不会让它退出。点击任务会激活该会话记录的终端应用，暂不定位到具体标签页。自定义 CLI 目录时使用 `AGY_CLI_DIR`（Windows 也可传 `-CliDir`）安装，并使用安装器输出的状态栏命令。

### 遇到问题？先跑一键诊断

```sh
# macOS / Linux
curl -fsSL https://raw.githubusercontent.com/2fa0/agy-vitals/main/install.sh | bash -s -- --doctor
```

```powershell
# Windows (PowerShell)
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/2fa0/agy-vitals/main/install.ps1))) -Doctor
```

会自动检查安装路径、二进制自检、Hook 路径、macOS `quarantine`、代码签名与 Gatekeeper / MDM 策略（支持 `--doctor --json` / `-Doctor -Json` 输出结构化错误码）。

---

<details>
<summary>进阶：个性化配置（<code>config.json</code>）、Windows / 手动安装、macOS 签名说明与源码构建</summary>

### 1. 个性化配置（`~/.gemini/agy-statusline/config.json`）

首次安装会自动生成默认配置，修改保存后**约一个轮询周期内生效**，无需重启 Antigravity（完整字段见 [config.example.json](./config.example.json)）：

```json
{
  "enabled": true,
  "layout": "compact",
  "pollSec": 0,
  "lowSpeedWarnTokS": 50,
  "cli": { "theme": "auto" },
  "thresholds": { "waitSec": 20, "stallSec": 25, "toolGraceSec": 120 },
  "modules": { "session": true, "quota": true, "history": true, "context": true, "models": true },
  "debug": false
}
```

- `layout`：`compact` 仅显示状态胶囊；`detailed` 额外展示完整原因行。
- `pollSec`：`0` 表示自适应轮询（生成中 `1s`，活跃 `3–10s`，空闲 `15s`，隐藏时暂停）。
- `modules`：可逐项关闭不需要的模块（关闭 `quota` 后连额度文件都不会读取）。
- `cli.theme`：支持 `auto`（默认，优先响应 `NO_COLOR`，再按终端 `COLORFGBG` 颜色索引启发式识别浅色背景并保守回退 `dark`）、`dark`、`light`（浅色终端 256 色预设）、`plain`（沿用终端默认前景色、无背景色块、低速以粗体标记）或 `ansi`（与 `plain` 同样保持透明背景、无背景色块，仅对 Gemini / Argon / Claude 额度组使用标准 16 色 ANSI 前景色高亮）。显式配置 `dark`/`light`/`plain`/`ansi` 时优先级高于 `NO_COLOR`。下次刷新 CLI 状态栏时生效。若只安装了 CLI，可新建此文件并写入 `{"cli":{"theme":"light"}}`。设置非空的 `AGY_STATUSLINE_SETTINGS` 可指定其他配置路径。

### 2. 手动下载 Releases 安装

如需离线安装或固定版本，可前往 [Releases](https://github.com/2fa0/agy-vitals/releases) 下载对应包：
- **桌面端面板**：`agy-desktop-status-plugin.tar.gz`（macOS/Linux 运行 `./install.sh`）或 `agy-desktop-status-plugin.zip`（Windows PowerShell 运行 `powershell -ExecutionPolicy Bypass -File .\install.ps1`）。
- **CLI 状态栏**：下载对应平台压缩包解压，并在 `settings.json` 的 `statusLine.command` 填入可执行文件路径（也可通过 `AGY_STATUSLINE_TAG=v0.6.0` 或 Windows 的 `-Tag v0.6.0` 指定版本安装）。

### 3. macOS 安全与 Gatekeeper 说明

本项目使用 **ad-hoc 代码签名**（未经过 Apple Developer ID 公证）：
- 使用上方 `curl ... | bash` 安装不会带 `quarantine` 属性，开箱即用。
- 若通过浏览器手动下载压缩包解压，macOS 会打上 `com.apple.quarantine` 导致被 Gatekeeper 拦截；运行 `./install.sh` 或执行 `xattr -dr com.apple.quarantine ~/.gemini/config/plugins/agy-desktop-status ~/.gemini/antigravity-cli` 即可清除。
- 若设备受企业 MDM 策略限制强制要求 Developer ID，`--doctor` 会直接提示 `mdm_requires_developer_id`，需联系 IT 按 CDHash 加白名单。

### 4. 从源码构建与架构详情

需要 **Zig 0.14.1**（macOS / Linux 需系统 C 编译器与 SQLite 开发库；Windows 只需 Zig，脚本自动下载 SQLite amalgamation）：

```sh
# macOS / Linux
./build.sh                       # 构建 CLI
cd desktop-panel && ./build.sh   # 构建桌面端后台
```

```powershell
# Windows (PowerShell)
.\build.ps1                      # 同时构建 CLI 与桌面端后台
```

Linux / Windows 静态交叉编译配置见 [`.github/workflows/release.yml`](.github/workflows/release.yml)；桌面端架构、状态机与统计口径详情请参阅 [desktop-panel/README.md](./desktop-panel/README.md)。

</details>
