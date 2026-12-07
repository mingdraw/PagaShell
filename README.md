# PagaShell

PagaShell 是一款面向 **macOS、Windows 和 Linux** 的开源桌面服务器与远程桌面运维工具（Flutter 界面 + Rust 协议与终端内核）。在一个本地优先的桌面工作台中集成 **SSH / 本机终端、SFTP 文件传输、RDP / VNC 远程桌面、全局动态代理中心、端口转发中心、Linux 运维工具箱与 AI Agent / 本地 MCP 服务**——所有配置与凭据均保存在本机，无需注册账号。

[下载最新版](https://github.com/mingdraw/PagaShell/releases/latest) · [使用指南](docs/user-guide.md) · [更新记录](CHANGELOG.md) · [问题反馈](https://github.com/mingdraw/PagaShell/issues)

<p align="center">
  <img src="docs/images/hero-split-broadcast.png" alt="PagaShell 多窗格分屏、同步输入与常用指令面板" width="100%" />
</p>

## 核心特性

### 1. 多窗格分屏、同步输入与本机终端

- **嵌套分屏与拖拽编排**：支持任意方向的左右 / 上下嵌套分屏；也可直接把左侧服务拖到当前终端窗格四边按放置方向分屏，或将单个窗格移出到新标签、临时最大化查看。
- **同标签同步输入**：开启工具栏「同步输入」后，当前键入的命令会实时同步到同页签内的全部就绪终端（如同时在多台 Web 节点排查或发布），支持多行粘贴目标确认。
- **终端底部常用指令**：内置系统、文件与日志、进程与服务、网络、Docker、Kubernetes、数据库、Nginx、包管理与 Git 等十大分类速查指令，支持搜索、一键填入终端并在「设置 → 常用指令」自定义分组。
- **Rust 终端内核与字体外观**：基于 `alacritty_terminal` 解析 ANSI 与 Unicode，内置 Cascadia Mono、JetBrains Mono 与 Nerd Font 符号（亦可选本机等宽字体），支持在「设置 → 终端」实时预览配色、字号（pt）、字重、行高与光标样式，以及终端内容查找与历史输出保留。
- **本机终端**：直接从窗口顶栏或快捷键打开本机 Shell（macOS/Linux PTY、Windows ConPTY），同样支持多标签与分屏。

### 2. 一体化终端运维工具箱

连接 SSH 后，终端工具栏右侧提供即开即用的五大运维侧板（与终端状态独立保活，混合主机分屏时随选中窗格自动切换目标）：

| 运维工具 | 核心能力 |
| --- | --- |
| **服务状态** | 实时展示系统版本、架构、负载与运行时长；CPU、内存、Swap、网络 I/O 与磁盘趋势图（悬停查看采样数值）及分盘容量。 |
| **Docker 管理** | 管理 Compose 编排（启停/重建/删除）、容器（启停/升级/删除）、镜像（清理未标记/未使用）、网络与存储卷；支持直接打开**容器交互终端**、**容器实时日志标签**与右侧**容器详情格**。 |
| **进程管理** | 按名称、PID 或用户搜索，按 CPU / 内存排序，查看可执行路径等详情并确认后结束进程。 |
| **网络端口** | 按端口或进程搜索，按 TCP / UDP 筛选，合并展示 IPv4/IPv6 监听地址并支持复制关联 PID。 |
| **Linux 防火墙** | 自动识别 `firewalld`、`UFW`、`nftables`、`iptables`，查看服务状态、区域与端口规则，并按后端支持添加/删除端口规则或启停重载。 |

<p align="center">
  <img src="docs/images/ops-server-status.png" alt="服务器状态监控侧板与趋势图" width="49%" />
  <img src="docs/images/ops-docker.png" alt="Docker 管理侧板与容器详情检查器" width="49%" />
</p>

### 3. 全局动态代理中心 & 端口转发中心

- **全局动态代理中心**：顶栏与系统托盘直达，全应用统一提供本地 **HTTP(S)** 与 **SOCKS5** 入口，**关闭页签后仍在后台持续运行**。
  - **多网关优先级分流**：可同时接入多个 **SSH 网关** 与 **[Page 网关](docs/page-gateway.md)**，通过拖拽调整匹配优先级。
  - **规则管理与热更新**：支持逐条或批量编辑（域名全匹配、前缀、后缀与 IP/CIDR），自动高亮被高优先级覆盖的冲突规则，支持「测试路由」预览命中结果；运行中支持热更新网关、规则与接管方式，无需重连。
  - **失败封闭策略**：某条网关断线时，命中该网关的流量立即返回错误，绝不静默回退直连或串流，并支持在中心单独重连。
  - **系统代理串联与原生虚拟网卡（TUN）**：支持接管系统代理并**串联已有手动系统代理**（停止时还原）；亦可在中心按需安装原生虚拟网卡驱动（Windows Wintun / macOS utun / Linux TUN），配合**分域 DNS** 让未配置代理的终端或客户端透明访问内网域名。
  - **外部客户端联合导出**：支持一键导出 **Clash 扩展脚本** 与 **v2rayN 扩展配置（V2Ray/Xray JSON）**。
- **端口转发中心**：按 SSH 服务集中管理本地端口映射，支持跨服务搜索与本地端口冲突检测、单服务卡片独立启停，关闭中心页签后转发同样在后台持续运行。

<p align="center">
  <img src="docs/images/dynamic-proxy-center.png" alt="全局动态代理中心（浅色主题）" width="100%" />
</p>

### 4. 双栏 SFTP 文件传输

- **目录跟随与历史**：从 SSH 终端工具栏打开 SFTP 时自动跳转到当前 Shell 目录；两侧路径栏均支持面包屑导航、快捷键编辑路径与**最近目录历史**。
- **完整远程文件操作**：支持双栏筛选与排序、隐藏文件开关、显示**软链接目标**、**查看与修改远程 POSIX 权限**、同侧拖放移动、新建目录，以及最大 2 MiB UTF-8 文本文件**在线查看与编辑**。
- **高可靠传输队列**：支持双向拖放与批量上传/下载文件夹（保留空目录），单会话 3 文件并发与分块下载，中断或取消后支持校验续传；底部队列实时展示速率、已传大小与剩余时间。

<p align="center">
  <img src="docs/images/sftp-file-transfer.png" alt="双栏 SFTP 文件浏览与实时传输进度队列" width="100%" />
</p>

### 5. 原生远程桌面（RDP & VNC）

- **RDP（Windows 远程桌面）**：支持证书指纹核验、网络信号/延迟与传输速率监测、**自适应画质**（自动/高画质/均衡/流畅）、**硬件加速**（GPU 合成与 H.264 硬件解码）、动态分辨率、**远端键盘 / 本机输入法切换**、按需延迟传输的双向文字与文件剪贴板，以及**本地文件夹磁盘映射**（可在远端「此电脑」直接读写指定本机目录）；Windows 下每个会话运行在独立子进程，隔离故障。详见 [RDP 使用说明](docs/rdp-service.md)。
- **VNC（含 macOS 屏幕共享）**：支持标准 RFB 与 **macOS 屏幕共享 / 远程管理（Apple ARD 账号密码认证）**，支持 Tight/JPEG、ZRLE、Zlib、Hextile 等编码、网络延迟与自适应画质、动态分辨率、双向文本剪贴板、macOS `Option` / `Command` 键位映射及全屏控制栏。详见 [VNC 使用说明](docs/vnc-service.md)。

### 6. AI 运维助手与本地 MCP 服务

- **内置 AI 运维助手**：支持 **OpenAI Chat Completions、OpenAI Responses、Anthropic Messages 与 Gemini API** 四种协议，流式输出并可展开「思考与工具调用」。
  - 在输入框通过 `@` 引用一个或多个已打开会话（或在终端右键「引用选区到 Agent」），直接巡检服务器状态、进程、端口、Docker 与远程配置文件。
  - **独立命令通道与配置 Diff 审阅**：后台命令不占用交互终端、支持单独中断与退出码展示；修改远程配置前展示精确 Diff、自动备份并校验 SHA-256，支持一键回滚。
  - **三档审核模式**：提供「请求批准（默认）」「只读自动」「完全访问」三档策略，聊天记录在本机加密保存。详见 [Agent 专题](docs/ai-agent.md)。
- **本地 MCP 服务**：可在「设置 → AI」开启纯本地 **MCP Streamable HTTP** 服务（仅绑定 `127.0.0.1`、Bearer 令牌鉴权、支持只读模式与审计日志），一键复制配置供 **OpenAI Codex CLI、Claude Code、Cursor** 等外部工具直接复用 PagaShell 已建立的 SSH 会话。

<p align="center">
  <img src="docs/images/ai-agent-workspace.png" alt="AI 运维助手对话、巡检与配置 Diff 审阅" width="100%" />
</p>

### 7. 从常见 SSH 客户端一键导入与工作区定制

- **16+ 工具批量迁移**：在「设置 → 数据与迁移」支持自动识别并预览导入 **OpenSSH（`~/.ssh/config`）、Xshell、FinalShell、PuTTY / KiTTY、MobaXterm、Termius、Tabby / Terminus、Royal TSX / Royal TS、SecureCRT、WindTerm、Electerm、FileZilla、WinSCP、mRemoteNG、SuperPuTTY、Remmina** 及通用 CSV / JSON 导出文件，保留目录层级与单跳网关，并可显式勾选将私钥或密码安全存入本机凭据库。
- **加密备份与单项导出**：支持全局或侧栏单个服务 / 凭证 / 网关 / 文件夹导出为 `.pagashell` 文件（可选 PBKDF2 + AES-256-GCM 加密迁移）以及原格式私钥导出。详见 [配置导入和导出](docs/configuration-transfer.md)。
- **工作区效率体验**：支持全局命令面板（`⌘K` / `Ctrl+Shift+K`）、全部工作区可自定义的快捷键（`设置 → 快捷键`）、系统托盘常驻与状态指示、浅色 / 深色 / 跟随系统主题，以及简体中文 / 英文界面。

---

## 下载安装

从 [GitHub Releases](https://github.com/mingdraw/PagaShell/releases/latest) 选择对应系统与架构的安装包：`amd64` 对应 64 位 Intel/AMD，`arm64` 对应 Apple Silicon 及其他 64 位 ARM。

| 系统 | 安装方式 |
| --- | --- |
| **macOS** | 打开 `.dmg`，将 `PagaShell.app` 拖入「应用程序」。 |
| **Windows** | 将 `.zip` 完整解压到独立文件夹，运行 `pagashell.exe`，保留同目录 DLL 与 `data` 目录。 |
| **Linux** | 解压 `.tar.gz` 后运行 `./pagashell`，系统需安装 GTK 3 与 `libsecret`。 |

> **校验与安全提示**：发布页提供 `checksums.txt`，可用于核对安装包 SHA-256。macOS 发布包尚未公证，Windows 发布包未签名；Windows 首次运行若出现 SmartScreen 提示，请先核对下载来源与校验和，再选择「更多信息 → 仍要运行」。已安装版本可在「设置 → 关于」检查并安装更新（详见[软件更新](docs/software-updates.md)）。

## 快速上手

1. **新建或导入服务**：在左侧「服务」组菜单选择「新建服务」（SSH / RDP / VNC），或打开「设置 → 数据与迁移」一键导入已有 SSH 工具配置；需要复用密码或私钥时，可在左侧「凭证」组创建对应协议的凭证。
2. **首次连接**：点击「保存并连接」或双击服务项；首次连接 SSH 时核对服务器 SHA-256 指纹后选择「信任并连接」。
3. **快捷操作**：按 `⌘K`（macOS）或 `Ctrl+Shift+K`（Windows/Linux）打开命令面板搜索服务、切换分屏窗格或发起临时连接（如 `ops@server.example:2222`）；按 `⌘T` / `Ctrl+Shift+T` 快速打开本机终端。

## 文档索引

完整的安装后配置、操作流程与快捷键说明请阅读 **[PagaShell 使用指南](docs/user-guide.md)**：

| 专题 | 说明与链接 |
| --- | --- |
| 快速上手与完整操作 | [使用指南](docs/user-guide.md) |
| 远程桌面 | [RDP 远程桌面](docs/rdp-service.md) · [VNC 与 macOS 屏幕共享](docs/vnc-service.md) |
| 内网代理与转发 | [全局动态代理中心](docs/dynamic-proxy.md) · [Page 网关部署](docs/page-gateway.md) |
| AI 与外部工具集成 | [Agent 配置、会话引用与本地 MCP 服务](docs/ai-agent.md) |
| 本机管理与升级 | [配置导入导出与私钥导出](docs/configuration-transfer.md) · [软件更新](docs/software-updates.md) |

## 数据与隐私

- **纯本地存储**：服务配置、标签与规则保存在本机数据库；密码、私钥、私钥口令、API Key 与 MCP Bearer 令牌通过系统钥匙串 / 凭据保险库加密保存，Agent 聊天历史亦在本机加密保存。
- **无遥测、无云账号**：不收集任何使用遥测，不依赖第三方账号登录。
- **AI 数据范围**：仅在你主动使用 AI Agent 时，将当前消息及所引用会话的相关上下文发送到你自行配置的模型 API 服务；在默认「请求批准」模式下，所有非只读命令与配置修改均需你确认后执行。

## 反馈与贡献

- 欢迎在 [GitHub Issues](https://github.com/mingdraw/PagaShell/issues) 提交缺陷报告或功能建议。
- 开发环境、代码规范与构建测试命令请参考 [贡献指南](CONTRIBUTING.md)，系统架构与模块划分见 [设计文档](docs/DESIGN.md)。
- 终端前端组件参考并改造自 [TerminalStudio/xterm.dart](https://github.com/TerminalStudio/xterm.dart/tree/25bc19e49d9e948ba45bdb185d534c26bb3df9b2)，终端状态解析内核使用 `alacritty_terminal`，详见 [终端组件文档](docs/terminal-component.md)。

## 许可证

[MIT](LICENSE)
