<div align="center">

# 🛡️ Gemini LocalFS MCP

**100% Google-Compliant Local Filesystem MCP Server for Gemini Web & Windows Desktop (Spark / Connected Apps)**

**专为 Gemini 官方网页端 & Windows 客户端（Spark / 关联应用）打造的 100% 合规本地文件 MCP 工具**

[![Version](https://img.shields.io/badge/Version-0.5.0--fullsuite-orange.svg)](#)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](./LICENSE)
[![Node.js](https://img.shields.io/badge/Node.js-18%2B%20(Zero%20Deps)-339933.svg)](https://nodejs.org/)
[![MCP](https://img.shields.io/badge/MCP-Streamable%20HTTP%20%2B%20OAuth%202.1-6366f1.svg)](https://modelcontextprotocol.io/)
[![Platform](https://img.shields.io/badge/Platform-Windows-0078d4.svg)](#)

[**简体中文**](#简体中文) | [**English**](#english)

</div>

---

<a id="简体中文"></a>

## 🇨🇳 简体中文

### ✨ 项目简介

**Gemini LocalFS MCP** 是一个零外部依赖的本地文件系统 MCP 服务器，通过 Gemini 官方原生的 **「关联应用 → 自定义 MCP 服务器」** 通道，让 **Gemini 网页端** 与 **Gemini Windows 客户端** 安全、合规地读取、搜索、创建与局部编辑你电脑上的本地文件。

> **为什么安全合规？**
> 本项目**不提取 Cookie、不逆向接口、不注入网页 DOM、不修改客户端**，100% 遵循 Google 官方公开的 **MCP Streamable HTTP + OAuth 2.1（PKCE + 动态注册）** 规范，账号零封禁风险。*(注：当前为 `v0.2.0` 工作台升级版，欢迎反馈改进)*

### 🚀 核心特性

- **100% 零依赖 Node.js 实现**：无需 `npm install`，直接运行在原生 Node.js 18+ 上。
- **完整 OAuth 2.1 安全握手**：内置 RFC 9728（受保护资源发现）、RFC 8414（授权服务器发现）、RFC 7591（动态客户端注册 + Google 官方回调域名白名单）、PKCE S256 强制校验、Refresh Token 轮换与 **一次性 6 位 PIN 授权（用后即焚 + 防爆破锁定）**。
- **Tailscale Funnel 永久固定域名**：免费自动分配 `https://<你的设备>.<tailnet>.ts.net/mcp` 固定 HTTPS 入口，在 Gemini 中绑定一次即可长期复用，配合本地 **AES-256-GCM 加密持久化**，重启电脑无需重复绑定。
- **Gemini 常驻药丸工作台 + 三档权限审批**（[overlay.ps1](./overlay.ps1)）：
  - ✨ **常驻玻璃药丸（免终端操作）**：仅在 Gemini 窗口处于前台时自动贴附输入框右上方（支持跨多屏自动跟随、拖放调整位置与右键复位），实时显示连接状态、工作脉冲与 4 秒心跳计数；轻点展开即可**热切换工作区目录**、**预览文件 Diff 改动**、**一键撤销文件修改**、打开管理台或后台静默重启；
  - 🔒 **只读模式 (`read_only`)**：仅允许读取主工作区，任何写入或越界操作均需人工审批；
  - ⚖️ **自主处理 (`auto_workspace`，默认)**：主工作区内自由读写，访问工作区外路径或执行命令时自动弹出审批卡片（支持单次放行 / 信任该目录 / 拒绝）；
  - 🔓 **完全放行 (`full_access`)**：常规路径与命令免批执行，但仍保留系统硬禁区防护。
- **多模态看图 & 零依赖 Office 文档直读**：
  - 内置 `read_media_file`（魔数双重校验图片/音频，以 MCP 原生 `image`/`audio` 多模态块直传 Gemini 视觉看图）；
  - `read_file` / `read_multiple_files` 原生零依赖提取 `.docx`、`.xlsx`、`.pptx` 结构化文本（内置防 Zip Bomb 限流），并支持 `tail_lines` 大日志尾部秒读。
- **高级代码编辑、批量操作 & 正则检索**：
  - `edit_file` 支持 **CRLF/LF 行尾自动容错对齐**、`edits` 单文件多处原子替换与 `dry_run` Unified Diff 预览；
  - 支持 `read_multiple_files` 批量并行读取、`get_file_info`（含流式 `SHA-256` 校验和与行数统计）、`create_directory`、`move_file`（移动/重命名/复制，完整接入快照一键撤销）、`compare_files` 双文件行级 Diff，以及 `search_files` 通配符过滤（`*.ts`）、正则搜索与上下文行展示。
- **自动快照回滚、改动 Diff 预览 & 持久化项目记忆**：
  - 每次 `write_file` / `edit_file` / `delete_file` 均自动记录快照，支持在工作台点击 **`📝 预览`**（或在本机管理台）查看彩色行级 Diff 差异，并一键或定向撤销；
  - 内置 `read_memory` / `save_memory`（跨项目 `.data/memory.md` 与项目内 `.gemini-memory.md`），新开对话也能瞬间衔接上下文。
- **长任务异步响应与 SSE 进度心跳**：
  - `run_command` 异步执行不阻塞服务与悬浮窗通信；长耗时工具调用或等待审批时自动升级 Streamable HTTP SSE 流，定期推送 `notifications/progress` / `notifications/message` 与保活心跳；
- **多道防误删 / 防逃逸安全锁**：
  - 强制隔离系统敏感目录（`C:\Windows`、`.ssh`、`.aws`、浏览器配置目录、本服务自身目录等）；
  - 修改/覆写文件前自动备份到 `.data/backups/`；
  - 删除文件不会永久清空，而是移入 `.data/trash/` 回收站；
  - 内置独立本机管理台（仅绑定 `127.0.0.1:8788`，物理隔离绝不暴露公网）及 Windows WPF 悬浮选项卡（[overlay.ps1](./overlay.ps1)）。

### 🏗️ 架构一览

```text
Gemini 网页端 / Windows 客户端 (Connected Apps / Spark)
        │  官方标准 MCP Streamable HTTP + OAuth 2.1 (HTTPS)
        ▼
Tailscale Funnel (https://<device>.<tailnet>.ts.net/mcp)
        │  仅转发本地 127.0.0.1:8787
        ▼
server.mjs (零依赖 Node.js MCP + OAuth 2.1 + 沙箱策略引擎)
   ├── 127.0.0.1:8787  ──▶ 对外 MCP / OAuth 端点
   └── 127.0.0.1:8788  ──▶ 本机物理隔离管理台 ◀── overlay.ps1 (Windows 悬浮审批窗)
        │
        ▼
你的授权工作区目录 (自动备份 .data/backups/ · 回收站 .data/trash/)
```

### 📦 提供的 MCP 工具

| 工具名 | 功能说明 |
|---|---|
| `open_permission_panel` | 打开交互式三档权限控制与实时审批面板 |
| `get_workspace_info` | 查看当前授权工作区、权限档位与安全限制 |
| `list_directory` | 列出目录内容（支持递归浏览） |
| `read_file` | 读取文本及 `.docx`/`.xlsx`/`.pptx` 文档（支持行号分页与 `tail_lines` 大日志尾部秒读） |
| `read_multiple_files` | 单次批量读取多个文本或 Office 文件（大幅减少多轮网络往返） |
| `read_media_file` | 读取本地图片/音频并以 MCP 原生多模态内容块返回（供 Gemini 视觉直接看截图/设计稿） |
| `get_file_info` | 查看文件/目录元数据、行数、换行格式及流式 `SHA-256` 校验和 |
| `write_file` | 创建、覆盖或追加写入文件（覆写前自动备份） |
| `edit_file` | 精准局部替换（支持 CRLF/LF 自动对齐、`edits` 多处批量替换与 `dry_run` Diff 预览） |
| `create_directory` | 递归创建新文件夹 |
| `move_file` | 移动、重命名或复制（`copy: true`）文件/目录（支持快照一键撤销） |
| `delete_file` | 安全删除文件（移入 `.data/trash/` 回收站） |
| `compare_files` | 对比两个文本或 Office 文件的行级 Unified Diff 差异 |
| `search_files` | 搜索文件名或代码内容（支持 `file_pattern` 通配符、`is_regex` 正则与 `context_lines` 上下文） |
| `get_directory_tree` | 输出紧凑项目目录树（自动跳过 `node_modules`/`.git`/`.venv`/`dist` 等噪音目录） |
| `list_snapshots` | 列出最近可回滚的文件修改/删除快照 |
| `undo_file_change` | 一键撤销最近一次（或指定 ID）文件写入、编辑或删除操作 |
| `read_memory` | 读取跨项目全局记忆（`.data/memory.md`）与当前工作区记忆（`.gemini-memory.md`） |
| `save_memory` | 将偏好、项目约定或踩坑笔记写入持久化记忆文件 |
| `run_command` | 执行本机 PowerShell 或 Git 命令（支持超时与输出截断；非「完全放行」档位下每次执行均需弹窗人工审批） |

### ⚡ 快速开始（真正零前置一键跑起）

#### 🤖 懒人推荐：扔给 AI Agent 一键自动部署
如果你正在用 **Antigravity / Claude Code / Codex / Cursor / OpenCode** 等 Coding Agent，直接复制下面这句话发给它即可全自动部署：

```text
请帮我从 https://github.com/biu00/gemini-local-fs-mcp 克隆并部署 Gemini LocalFS MCP：
1. 克隆仓库到合适的目录，并用 PowerShell 运行 `powershell -ExecutionPolicy Bypass -File .\start.ps1`；
2. 脚本会自动通过 winget 安装缺失的 Node.js 与 Tailscale，并在未登录时拉起 Tailscale 登录（需要我手动在浏览器点击登录或开通 Funnel 链接时请暂停提醒我）；
3. 启动成功后，把终端输出的「Gemini 绑定入口 URL」和「6 位一次性授权 PIN」直接发给我。
```

#### 🛠️ 手动一键启动（脚本自动装依赖）
- **环境要求**：Windows 10 / 11（`start.ps1` 会自动检测并通过 `winget` 一键安装缺失的 **Node.js LTS** 与 **Tailscale** 客户端，未登录时自动拉起浏览器登录，**无需手动提前安装**）。

#### 步骤 1：获取代码（克隆或下载 Release 压缩包）
```powershell
git clone https://github.com/biu00/gemini-local-fs-mcp.git
cd gemini-local-fs-mcp
```
*(可选)* 复制 `config.example.json` 为 `config.json` 并修改 `workspaceDir` 为你想授权的目录（默认首次运行 `.\start.ps1` 会自动生成 `config.json` 并动态识别你的 Tailscale 域名）。

#### 步骤 2：一键启动（自动装前置 + 自动拉起登录 + 后台运行）
```powershell
.\start.ps1
# 若 Windows PowerShell 5.1 首次提示「在此系统上禁止运行脚本」，请用以下命令运行：
powershell -ExecutionPolicy Bypass -File .\start.ps1
```
- 若本机未装 Node.js / Tailscale，脚本会自动调用 `winget` 安装；若 Tailscale 尚未登录，会自动打开浏览器等你点完登录后无缝继续；
- 启动后会后台静默运行 `server.mjs` + `overlay.ps1` 悬浮窗 + `tailscale funnel --bg 8787`，并默认配置开机无感自启（不需要自启可加 `-NoAutostart`）；
- 记下终端面板直接打印的 **Gemini 绑定入口**（如 `https://your-pc.tailxxxx.ts.net/mcp`）与 **一次性 6 位授权 PIN**（后续也可随时在 `http://127.0.0.1:8788` 查看或刷新 PIN）。

#### 步骤 3：在 Gemini 中绑定 MCP 服务器
1. 打开 **Gemini 网页端** 或 **Gemini Windows 客户端**；
2. 进入 **自定义 → 关联应用 → `+ 自定义` → 连接到 MCP 服务器**；
3. 填入你的 `https://your-pc.tailxxxx.ts.net/mcp`（**其他设置留空即可**），点击下一步；
4. 在弹出的授权页面输入 **6 位 PIN** 并点击确认授权；
5. 绑定一次后，**网页端与客户端自动同步生效**！

#### 停止与卸载自启
```powershell
# 停止后台服务与 Tailscale Funnel 转发
.\stop.ps1

# 停止服务并同时移除开机自启
.\stop.ps1 -RemoveAutostart
```

### 🛡️ 功能与危险边界说明

| 维度 | 说明 |
|---|---|
| **已实现能力** | 授权工作区内文件浏览、分段读取、创建/覆盖、局部精准替换、软删除、文件名/内容搜索，以及本机 PowerShell / Git 命令执行（`run_command`）与 Windows 悬浮三档权限审批窗。 |
| **内置安全护栏** | ① 文件工具硬拦截系统目录（`C:\Windows`、`.ssh`、`.aws`、浏览器配置、本服务源码与 `.data/`）；② 写/改前自动备份到 `.data/backups/`，删文件移入 `.data/trash/`；③ 默认 `auto_workspace` 档位下，**工作区外文件访问**与**每一条 `run_command` 命令**均强制弹窗人工审批；④ OAuth 2.1 + PKCE S256 + 一次性 6 位 PIN 防爆破。 |
| **明确危险边界（必读）** | ① **`run_command` 运行在当前 Windows 用户权限下，并非 OS 级沙箱容器**：虽然对受保护路径做了显式字符串拦截，但 PowerShell 理论上仍可能通过脚本/混淆间接读写当前用户有权限的文件或访问网络；② **开启 `full_access` 将跳过命令与越界审批**：若在对话中让 Gemini 浏览不可信网页或处理陌生文档，存在 **提示词注入（Prompt Injection）** 触发危险命令的风险；③ **仅限个人本机自用**：请勿将本服务暴露给多人共用或部署在生产服务器。 |

### ⚠️ 安全提示与常见问题（FAQ）
- **不要把 `.data/` 和 `config.json` 提交到公开仓库**（已在 `.gitignore` 中自动忽略）。
- **关于 `run_command`（PowerShell / Git）安全提醒**：PowerShell 命令具有较高本机执行权限。**日常请务必保持默认的「自主处理」或「只读」审批模式**，每次在悬浮卡片确认命令内容后再放行；除非完全信任当前会话上下文，**请勿随意开启「完全放行 (`full_access`)」**，以防外部网页/文档中的提示词注入风险。
- **如果使用代理软件的 TUN 模式**：请将 `100.64.0.0/10` 与 `*.ts.net` 加入代理直连/绕过规则，避免与 Tailscale 路由冲突。
- **Q：在 Gemini Windows 客户端删除并重新绑定同一个 MCP 网址时，提示「必须关联账号才能使用此自定义应用。请重试」怎么办？**
  - **A**：这是 Gemini Windows 客户端（BETA）自身的 OAuth 回调缓存问题。解决方法：① 确认默认浏览器已登录与客户端**相同的 Google 账号**；② 直接在 **Chrome 浏览器打开 `https://gemini.google.com`** 完成绑定（网页端绑好后，重启 Windows 客户端即自动同步生效）；③ 或彻底退出并重开 Gemini Windows 客户端再试。
- `run_command` 属于**本机命令执行**能力：非「完全放行」档位下每次调用都会挂起，等你在悬浮卡片点击「单次放行」（同一命令 5 分钟内可复用一次）；命令文本中出现本服务源码目录或 `.data` 会被直接拒绝（防止用一条 shell 命令绕过文件层硬禁区）；默认超时 60 秒、输出上限 200KB。

---

<a id="english"></a>

## 🇬🇧 English

### ✨ Overview

**Gemini LocalFS MCP** is a zero-dependency local filesystem MCP server built specifically for **Google Gemini Web** and the **Gemini Windows Desktop App (Spark / Connected Apps)**. It lets Gemini safely read, search, create, and edit local files through Google's official custom MCP connector.

> **100% Google ToS Compliant:**
> No cookie extraction, no reverse-engineered APIs, no browser DOM injection, and no client patching. It speaks standard **MCP Streamable HTTP + OAuth 2.1 (PKCE + Dynamic Client Registration)** directly through Gemini's official Connected Apps interface. *(Note: Current release `v0.2.0` adds the Gemini dock pill workbench, hot workspace switching, snapshot undo, and persistent memory.)*

### 🚀 Features

- **Zero External Dependencies**: Pure Node.js (18+) using built-in modules only — no `npm install` needed.
- **Full OAuth 2.1 Security Stack**: Implements RFC 9728 (Protected Resource Metadata), RFC 8414 (Authorization Server Metadata), RFC 7591 (Dynamic Client Registration with Google callback allowlist), mandatory PKCE S256, Refresh Token Rotation, and a **one-time 6-digit PIN consent gate** (auto-burned after single use + brute-force lockout).
- **Permanent HTTPS via Tailscale Funnel**: Uses your free Tailscale Funnel domain (`https://<device>.<tailnet>.ts.net/mcp`) with **AES-256-GCM encrypted token persistence**, so you only bind once in Gemini and stay connected across reboots.
- **Gemini Floating Dock Pill + 3-Tier Permission Overlay** ([overlay.ps1](./overlay.ps1)):
  - ✨ **Auto-Docking Pill (Zero Terminal, Zero System Tray)**: Appears automatically near the Gemini input box only when Gemini is in the foreground (supports multi-monitor tracking, drag-offset following, and right-click reset), with live connection dot, spinner, and 4s heartbeat feedback. Click to expand for **hot workspace switching**, **file diff preview**, **one-click undo**, admin console, or silent restart.
  - 🔒 **Read-Only (`read_only`)**: Read-only inside workspace; writes or external paths require approval.
  - ⚖️ **Auto Workspace (`auto_workspace`, default)**: Autonomous read/write inside workspace; out-of-workspace paths and commands trigger an interactive approval card (Allow Once / Trust Directory / Deny).
  - 🔓 **Full Access (`full_access`)**: Streamlined access with hard-blocked system/credential directories always protected.
- **Multi-Modal Vision & Zero-Dep Office Parsing**:
  - `read_media_file` validates magic bytes and returns native MCP `image`/`audio` content blocks so Gemini Vision can inspect local screenshots and UI mockups directly.
  - `read_file` and `read_multiple_files` natively extract structured text from `.docx`, `.xlsx`, and `.pptx` (with Zip-Bomb protection) and support `tail_lines` for large log files.
- **Surgical Batch Editing, File Ops & Regex Grep**:
  - `edit_file` supports automatic **CRLF/LF line-ending tolerance**, multi-hunk `edits` arrays, and `dry_run` Unified Diff previews.
  - Includes `read_multiple_files`, `get_file_info` (with streaming `SHA-256` checksums), `create_directory`, `move_file` (move/rename/copy integrated with snapshot undo), `compare_files`, and `search_files` with glob `file_pattern`, `is_regex`, and `context_lines`.
- **Snapshot Diff Preview, Undo & Persistent Memory**:
  - Every `write_file`, `edit_file`, and `delete_file` records an automatic snapshot; inspect line-level diffs directly via **`📝 预览`** in the workbench (or in the local admin console) and revert any change via the overlay or `undo_file_change`.
  - Built-in `read_memory` / `save_memory` (`.data/memory.md` + workspace `.gemini-memory.md`) keeps context across new Gemini chats.
- **Non-Blocking Execution & SSE Progress Heartbeats**:
  - `run_command` runs asynchronously without blocking the server or overlay; long-running tool calls and approval waits automatically upgrade `POST /mcp` to an SSE stream emitting `notifications/progress`, `notifications/message`, and keepalive heartbeats.
- **Built-in Safety Nets**:
  - Hard-blocks sensitive paths (`C:\Windows`, `.ssh`, `.aws`, browser profiles, and this server's own directory to prevent self-modification).
  - Auto-backups to `.data/backups/` before overwriting or editing files.
  - Soft-delete moves files to `.data/trash/` instead of permanent deletion.
  - Localhost-only admin console (`127.0.0.1:8788`, never exposed via Funnel) + native Windows WPF floating overlay ([overlay.ps1](./overlay.ps1)).

### 📦 Available MCP Tools

| Tool | Description |
|---|---|
| `open_permission_panel` | Opens the interactive 3-tier permission & approval control panel |
| `get_workspace_info` | Returns workspace path, active permission mode, and safety limits |
| `list_directory` | Lists directory entries (supports recursive listing) |
| `read_file` | Reads UTF-8 text and `.docx`/`.xlsx`/`.pptx` documents (with line slicing & `tail_lines`) |
| `read_multiple_files` | Reads up to 20 text/Office files in a single round-trip |
| `read_media_file` | Reads local images/audio as native MCP multimodal blocks for Gemini Vision |
| `get_file_info` | Returns file/directory metadata, line counts, EOL style, and `SHA-256` hash |
| `write_file` | Creates, overwrites, or appends files (auto-backup before overwrite) |
| `edit_file` | Targeted replacement with CRLF/LF auto-alignment, multi-edit `edits` array & `dry_run` diff |
| `create_directory` | Recursively creates new directories |
| `move_file` | Moves, renames, or copies (`copy: true`) files/folders with snapshot undo support |
| `delete_file` | Soft-deletes a file by moving it into `.data/trash/` |
| `compare_files` | Computes line-level Unified Diff between two text or Office files |
| `search_files` | Searches by filename or content with `file_pattern` globs, `is_regex`, and `context_lines` |
| `get_directory_tree` | Outputs a compact project tree (auto-ignoring `node_modules`, `.git`, `.venv`, `dist`) |
| `list_snapshots` | Lists recent undoable file-change snapshots |
| `undo_file_change` | Reverts the latest (or specified) `write_file`, `edit_file`, or `delete_file` change |
| `read_memory` | Reads persistent global (`.data/memory.md`) and workspace (`.gemini-memory.md`) memory |
| `save_memory` | Saves preferences or project notes into persistent memory files |
| `run_command` | Runs local PowerShell or Git commands (with timeout & output caps; requires interactive approval unless in `full_access` mode) |

### ⚡ Quick Start (Zero-Friction Auto-Bootstrap)

#### 🤖 One-Prompt AI Agent Deployment (Recommended)
Using **Antigravity / Claude Code / Codex / Cursor / OpenCode**? Just paste this prompt to your Agent:

```text
Please clone and deploy Gemini LocalFS MCP from https://github.com/biu00/gemini-local-fs-mcp:
1. Clone the repo and run `powershell -ExecutionPolicy Bypass -File .\start.ps1`.
2. The script automatically installs Node.js and Tailscale via winget if missing and launches Tailscale login — pause and prompt me whenever I need to sign in to Tailscale or click Enable on the Funnel link in my browser.
3. Once running, give me the printed Gemini MCP endpoint URL and the 6-digit one-time PIN.
```

#### 🛠️ Manual One-Click Launch
- **Prerequisites**: Windows 10 / 11 only — `start.ps1` automatically installs missing **Node.js LTS** and **Tailscale** via `winget`, and guides you through Tailscale sign-in automatically.

#### 1. Clone the repository (or download the Release zip)
```powershell
git clone https://github.com/biu00/gemini-local-fs-mcp.git
cd gemini-local-fs-mcp
```
*(Optional)* Copy `config.example.json` to `config.json` and customize `workspaceDir`. If omitted, `start.ps1` automatically creates `config.json` and detects your Tailscale Funnel hostname on first launch.

#### 2. Run one-click bootstrap & launch
```powershell
.\start.ps1
# If Windows PowerShell 5.1 blocks script execution by default policy, run:
powershell -ExecutionPolicy Bypass -File .\start.ps1
```
*(Use `.\start.ps1 -NoAutostart` if you do not want Windows startup autolaunch.)*

#### 3. Connect in Gemini
1. Open **Gemini Web** (`gemini.google.com`) or the **Gemini Windows Desktop App**.
2. Go to **Customize → Connected Apps → `+ Custom` → Connect to MCP server**.
3. Enter `https://<your-device>.<tailnet>.ts.net/mcp` (leave OAuth Client ID/Secret blank for automatic DCR) and click **Next**.
4. Enter the **6-digit one-time PIN** (printed directly in the `start.ps1` startup banner, or viewable anytime at `http://127.0.0.1:8788`) on the authorization page and confirm.
5. Once connected, it syncs automatically across both Gemini Web and Desktop!

#### Stop / Remove Autostart
```powershell
.\stop.ps1
.\stop.ps1 -RemoveAutostart
```

### 🛡️ Capabilities & Risk Boundaries

| Area | Details |
|---|---|
| **Capabilities** | Directory listing, line-range file reading, create/overwrite, targeted edits, soft-delete, filename/content search, local PowerShell & Git execution (`run_command`), and a Windows floating 3-tier approval overlay. |
| **Built-in Safeguards** | 1) File tools hard-block system/credential paths (`C:\Windows`, `.ssh`, `.aws`, browser profiles, server source & `.data/`); 2) Auto-backup to `.data/backups/` before overwrite/edit, soft-delete to `.data/trash/`; 3) Under default `auto_workspace` mode, **all out-of-workspace file access and every `run_command` call require explicit human approval**; 4) OAuth 2.1 + PKCE S256 + one-time 6-digit PIN with lockout. |
| **Risk Boundaries (Read Carefully)** | 1) **`run_command` runs with your current Windows user privileges (not an OS/VM sandbox)**: despite explicit protected-path checks, obfuscated or indirect PowerShell commands can still access files or network resources available to your user account; 2) **`full_access` bypasses approval prompts**: browsing untrusted web pages or opening untrusted documents in Gemini while in `full_access` mode carries **Prompt Injection** risk; 3) **Personal local use only**: do not share your endpoint with other users or deploy on production servers. |

### ⚠️ Security Notice & Troubleshooting (FAQ)
- **`run_command` Safety Warning**: PowerShell commands can execute arbitrary local actions. **Always keep the default `auto_workspace` or `read_only` approval mode** and review commands in the approval card before allowing them. Avoid leaving `full_access` enabled when working with untrusted web pages or files (prompt injection risk).
- **VPN / TUN Mode**: Add `100.64.0.0/10` and `*.ts.net` to your proxy bypass/direct list so Tailscale routing is not disrupted.
- **Q: Re-linking the same MCP URL in the Gemini Windows Desktop App fails with `"Account linking is required to use this custom app. Please try again."`?**
  - **A**: This is a known OAuth callback cache quirk in the Gemini Windows BETA client. Make sure your default browser is signed into the **same Google account**, then link the MCP URL once in **Chrome at `https://gemini.google.com`** — once linked on web, restart the Windows Desktop App and it will sync automatically.

### 📄 License

MIT License — see [LICENSE](./LICENSE).
