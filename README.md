# PagaShell

PagaShell 是一款面向 **macOS、Windows 和 Linux** 的开源桌面服务器与远程桌面运维工具（Flutter 界面 + Rust 协议与终端内核）。在一个本地优先的桌面工作台中集成 **SSH / 本机终端、多机分屏同步输入、一体化运维工具箱、SSH 密钥与免密部署、双栏 SFTP 文件传输、RDP / VNC 远程桌面、全局动态代理、本地与远程端口转发，以及 AI 运维助手 / 本地 MCP 服务**——所有配置与凭据均保存在本机，无需注册账号。

[下载最新版](https://github.com/mingdraw/PagaShell/releases/latest) · [使用指南](docs/user-guide.md) · [更新记录](CHANGELOG.md) · [问题反馈](https://github.com/mingdraw/PagaShell/issues)

<p align="center">
  <img src="docs/images/hero-workspace.png" alt="PagaShell 分屏终端、悬浮查找栏与命令历史工作区" width="100%" />
</p>

## 核心特性

### 1. 多主机分屏、同步输入与高效终端

- **嵌套分屏与拖拽编排**：支持任意方向的左右 / 上下嵌套分屏；直接从左侧服务栏将任意 SSH 服务拖到终端窗格四边即可按方向分屏，或将单个窗格移出到新标签、一键最大化专注查看。
- **多机同步输入（动画演示）**：开启工具栏「同步输入到此页签的所有窗格」后，当前键入与单行粘贴会实时广播到同页签全部就绪终端（窗格边框高亮提示），多行粘贴前先展示全部目标窗格二次确认，兼顾高效批量操作与安全边界。
- **命令历史与悬浮查找**：支持 `⇧⌘R` / `Ctrl+Shift+R` 打开「命令历史」侧板，多词搜索 Bash / Zsh / Fish / Ash / PowerShell 历史并按「最近 / 常用」排序，支持 `Enter` 填入或 `Shift+Enter` 执行及收藏；按 `⌘F` / `Ctrl+Shift+F` 呼出紧凑悬浮查找栏，不挤压终端布局，支持区分大小写与正则匹配。
- **底部常用指令与外观预览**：内置系统、文件与日志、进程、网络、Docker、Kubernetes、数据库、Nginx、包管理与 Git 等十大分类速查卡片（支持在「设置 → 常用指令」自定义）；基于 Rust `alacritty_terminal` 内核，内置 Cascadia Mono、JetBrains Mono 与 Nerd Font 符号（亦可选本机等宽字体），支持在「设置 → 终端」实时预览配色与字号。
- **原生本机终端**：顶栏与快捷键直达本机 Shell（macOS/Linux PTY、Windows ConPTY），同样支持多标签、分屏、同步输入与退出后快速重启。
- **[SSH 的 Mosh 模式](docs/user-guide.md#mosh)**　实验性总开关默认开启，可在各 SSH 服务的「高级选项」中按需启用 Mosh。PagaShell 内置自研 Rust 客户端，本机无需安装 `mosh-client`。复用 SSH 凭证登录后，通过 IPv4 或 IPv6 直连远端 `mosh-server` 的 UDP 端口，短暂断网后自动恢复原会话。此模式不支持端口转发、X11 转发和文件传输。
- **[Telnet](docs/user-guide.md#telnet)** 在「新建服务」中选择 Telnet，连接后在终端内交互登录。Telnet 使用明文传输，仅在可信网络中使用。
- **[会话录制与回放](docs/user-guide.md#录制与回放)** 按窗格自动保存至终端设置指定的目录。「会话回放」页签集中管理本机录制和打开过的第三方 asciicast v2 文件，支持离线调速和跳转。可在设置中启用 [Argon2id 应用主密码](docs/user-guide.md#应用主密码) 保护启动入口。

<p align="center">
  <img src="docs/images/demo-split-broadcast.gif" alt="PagaShell 多主机分屏同步输入演示" width="100%" />
</p>

### 2. 一体化终端运维工具箱

连接 SSH 后，终端工具栏右侧提供五大即开即用的可视化运维侧板（通过独立无 PTY 后台通道采集，混合主机分屏时随选中窗格自动切换目标）：

| 运维工具 | 核心能力 |
| --- | --- |
| **服务状态** | 实时展示系统版本、架构、负载与运行时长；CPU（支持展开单核）、内存、Swap、网络 I/O 与磁盘趋势图（悬停查看采样数值）及分盘容量。 |
| **Docker 管理** | 统一管理 Compose 编排（启停/重建/删除）、容器（启停/升级/删除）、镜像（清理未标记/未使用）、网络与存储卷；支持查看右侧**容器详情格**、直接打开**容器交互终端**或**实时日志标签**。 |
| **进程管理** | 按名称、PID 或用户搜索，按 CPU / 内存占比排序，查看可执行路径等详情并经启动时间校验防 PID 复用后确认结束进程。 |
| **网络端口** | 合并展示 IPv4/IPv6 监听绑定，按端口或进程搜索、TCP/UDP 筛选，一键复制关联 PID 并跳转详情。 |
| **Linux 防火墙** | 自动识别 `firewalld`、`UFW`、`nftables`、`iptables`，查看服务状态、默认区域与端口规则（含关联进程提示），支持安全添加/删除规则及启停重载。 |

<p align="center">
  <img src="docs/images/demo-ops-toolbox.gif" alt="PagaShell 一体化终端运维侧板与容器详情检查器演示" width="100%" />
</p>

### 3. 多级跳板网关、端口转发（-L / -R）、X11 转发与全局动态代理

- **多级跳板网关与 Page 网关**：支持最多 **5 级 SSH 跳板串联**（自动校验循环引用与链路深度），亦支持配合 [PagaGateway](docs/page-gateway.md) 穿透无公网 IP 的内网节点，为 SSH、RDP、VNC 与端口转发统一提供上游通道。
- **端口转发（支持 `-L` 本地转发与 `-R` 远程转发）**：按 SSH 服务集中管理映射（关闭页签后仍在后台持续运行）。清楚区分「**本地转发（`-L`：本地监听访问远端）**」与「**远程转发（`-R`：远端监听将本机或本机可达服务暴露给远端）**」，支持按方向筛选（全部 / 本地 / 远程）、跨服务搜索、本地端口冲突检测及单服务卡片独立启停。
- **[X11 转发中心](docs/user-guide.md#x11-转发中心)**　检测本机 X Server，按需为可信服务打开专用 SSH 终端，在本机显示远端图形窗口。可从系统托盘查看状态、按服务启停转发，停止后仍可继续使用终端。
- **全局动态代理**：顶栏与系统托盘直达，全应用统一提供本地 **HTTP(S)** 与 **SOCKS5** 入口，**关闭页签后后台持续运行**。
  - **多网关优先级分流与冲突检测**：同时接入多个 SSH / Page 网关并拖拽排序；自动标记低优先级被覆盖规则，提供「**测试路由**」即时预览命中结果；运行中热更新网关、规则与接管方式，无需重连，并恪守**失败封闭策略**（断线网关命中流量绝不静默回退直连）。
  - **终端命令、系统代理串联与原生虚拟网卡（TUN）**：提供一键「**复制终端代理命令**」；支持系统代理接管并**串联已有手动上游代理**；亦可在中心按需安装原生虚拟网卡（Windows Wintun / macOS utun / Linux TUN + 分域 DNS）让 CLI 与桌面程序透明访问内网。
  - **外部客户端导出**：支持一键导出 **Clash 扩展脚本** 与 **v2rayN 扩展配置（V2Ray/Xray JSON）**。详见 [动态代理文档](docs/dynamic-proxy.md)。

<p align="center">
  <img src="docs/images/port-forward-center.png" alt="PagaShell 端口转发中心（本地转发与远程转发）" width="49%" />
  <img src="docs/images/dynamic-proxy-center.png" alt="PagaShell 全局动态代理中心（浅色主题）" width="49%" />
</p>

### 4. SSH 密钥生成、批量免密部署与本机 SSH Agent

- **灵活认证与本机 SSH Agent**：每个 SSH 服务可直接配置密码、私钥或 **SSH Agent**，也可绑定可复用「凭证」；支持 macOS/Linux `SSH_AUTH_SOCK`（含 1Password 等管理器）与 Windows OpenSSH Agent / Pageant，并可在表单或「设置 → 安全 → SSH Agent」挑选签名公钥。
- **离线密钥生成**：在应用内离线生成 **Ed25519、ECDSA P-256 / P-384、RSA 3072 / 4096** 密钥对（可选口令与注释），直接存入凭据库，或单行复制 / 导出 `.pub` 公钥文件。
- **免密部署** 可从本地私钥凭证或远端 SSH 服务获取公钥，批量写入多台目标主机的 `authorized_keys`，支持多级跳板。部署本地凭证后可立即**验证免密登录**并切换目标服务的认证方式。使用远端 SSH 服务建立互信时，私钥始终留在源服务器。

<p align="center">
  <img src="docs/images/public-key-deploy.png" alt="PagaShell 免密部署与登录验证" width="100%" />
</p>

### 5. 双栏 SFTP 文件传输

- **目录跟随与最近历史**：从 SSH 终端工具栏打开 SFTP 时自动定位到当前 Shell 远程目录；两侧路径栏支持面包屑导航、快捷键编辑与**最近目录历史**。
- **完整远程文件管理**：支持大目录快速框选、按名称/大小/时间排序、隐藏文件独立开关、**软链接目标展示**、**查看与修改 POSIX 权限（`chmod`）**、同侧拖放移动，以及最大 2 MiB UTF-8 文本文件**在线查看编辑（带未保存提醒与冲突检测）**。
- **并发与断线自动续传**：支持双向拖放与递归目录传输（保留空目录），单会话 3 文件并发、分块并发下载；批处理完成自动合并刷新目录；因断线中断的任务在**重连同一服务器和账号后会自动校验已有字节并断点续传**。

<p align="center">
  <img src="docs/images/sftp-file-transfer.png" alt="PagaShell 双栏 SFTP 文件管理与传输队列" width="100%" />
</p>

### 6. 原生远程桌面（RDP & VNC）

- **RDP（Windows 远程桌面）**：支持证书指纹核验、网络信号/延迟与丢包帧率监测、**自适应画质**（切换画质时保持图形通道不重连）与**硬件加速**（GPU 合成 + H.264 硬件解码）、动态分辨率、**本机输入法切换**、按需延迟传输的双向文字与文件剪贴板，以及**指定本机文件夹磁盘映射**（在远端「此电脑」直接读写）；Windows 下每个会话在独立子进程运行。详见 [RDP 使用说明](docs/rdp-service.md)。
- **VNC（含 macOS 屏幕共享）**：支持标准 RFB 与 **macOS 屏幕共享 / 远程管理（Apple ARD 账号密码认证）**、Tight/JPEG、ZRLE、Zlib、Hextile 编码与**局部画面低延迟刷新**、自适应画质、动态分辨率、双向文本剪贴板与 macOS `Option` / `Command` 键位映射；支持在「设置 → RDP」开启 RDP 与 VNC 共用的「**连接默认全屏**」。详见 [VNC 使用说明](docs/vnc-service.md)。

### 7. AI 运维助手与本地 MCP 服务

- **内置 AI 运维助手**：支持 **OpenAI Chat Completions、OpenAI Responses、Anthropic Messages 与 Gemini API** 四种协议，流式输出并支持实时切换模型与思考强度。通过 `@` 引用一个或多个已打开会话（或终端右键「引用选区到 Agent」），即可读取状态、进程、端口、Docker 与远程文件，**后台独立通道执行命令**，修改远程配置前展示精确 **Diff**、自动备份并支持一键**回滚**；默认「请求批准」，亦可切至「只读自动」或「完全访问」。详见 [Agent 专题](docs/ai-agent.md)。
- **本地 MCP 服务**　在「设置 → AI」开启本地 **MCP Streamable HTTP** 服务（仅监听 `127.0.0.1`、Bearer 令牌鉴权、支持只读模式），一键复制配置给 **OpenAI Codex CLI、Claude Code、Cursor** 等外部工具直接复用 PagaShell 已建立的 SSH 会话。
- **[远端代码开发](docs/remote-code-projects.md)**　在独立标签中管理 Windows、macOS、Linux 主机上登记的项目。PagaCode 通过现有 SSH 连接提供文件与符号检索、补丁预览、Git 差异、语言查询和构建测试。项目默认仅返回状态。内置 Agent 可引用单个项目，外部工具通过统一的本机 MCP 端口和各项目专属令牌接入。该实验开关同时控制[普通 SSH 终端的开发工具](docs/ai-agent.md#普通-ssh-终端工具)，默认开启，沿用已保存的选择，不自动启动 MCP。

<p align="center">
  <img src="docs/images/ai-agent-workspace.png" alt="PagaShell AI 运维助手对话与配置 Diff 审阅" width="100%" />
</p>

### 8. 服务标签色标、客户端批量迁移与工作区定制

- **服务标签与自定义色标**：在「设置 → 通用 → 标签与色标」维护调色板、标签淡色、重命名合并与删除（标签淡色与服务图标色标相互独立）；支持表单与右键菜单快速打标，侧栏支持悬停/选中/聚焦展示（空间不足显示 `+N`）及**标签 + 色标 + `#tag` 组合筛选**。
- **16+ 客户端一键导入与加密备份**：在「设置 → 数据与迁移」支持预览导入 **OpenSSH（`~/.ssh/config`）、Xshell、FinalShell、PuTTY / KiTTY、MobaXterm、Termius、Tabby / Terminus、Royal TSX / Royal TS、SecureCRT、WindTerm、Electerm、FileZilla、WinSCP、mRemoteNG、SuperPuTTY、Remmina** 及通用 CSV / JSON（保留目录层级与最多 5 级跳板机）；支持全量或侧栏单项导出 `.pagashell`（可选 PBKDF2 + AES-256-GCM 加密）及原格式私钥导出。
- **多语言、主题与全局效率**：支持 **简体中文、繁體中文与 English** 界面切换；「自动 / 浅色 / 深色」主题单选卡片；命令面板（`⌘K` / `Ctrl+Shift+K`）、全部工作区自定义快捷键（`设置 → 快捷键`）以及带后台状态指示的系统托盘。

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

1. **新建或导入服务**　在左侧「服务」组点击 `+`，选择 SSH、RDP、VNC 或 Telnet。已有 SSH 客户端配置可从「设置 → 数据与迁移」导入。SSH 服务默认使用普通 SSH，按需开启 [Mosh](docs/user-guide.md#mosh)。
2. **首次连接与标签整理**　点击「保存并连接」或双击服务项。首次连接 SSH 服务时，核对服务器 SHA-256 指纹后选择「信任并连接」。可为服务添加标签与色标，便于侧栏筛选与快速分组。
3. **高效日常操作**：按 `⌘K`（macOS）或 `Ctrl+Shift+K`（Windows/Linux）打开命令面板搜索服务、切换分屏窗格或发起临时连接（如 `ops@server.example:2222`）；按 `⌘T` / `Ctrl+Shift+T` 快速打开本机终端。

## 文档索引

完整的分步操作、快捷方式与专题说明请阅读 **[PagaShell 使用指南](docs/user-guide.md)**：

| 专题 | 说明与链接 |
| --- | --- |
| 完整功能使用指南 | [使用指南](docs/user-guide.md) |
| 远程桌面 | [RDP 远程桌面](docs/rdp-service.md) · [VNC 与 macOS 屏幕共享](docs/vnc-service.md) |
| 内网代理与网关部署 | [全局动态代理](docs/dynamic-proxy.md) · [Page 网关部署](docs/page-gateway.md) |
| AI 与外部工具集成 | [Agent 配置、会话引用与本地 MCP 服务](docs/ai-agent.md) · [远端代码开发](docs/remote-code-projects.md) |
| 备份迁移、安全与更新 | [配置导入导出与私钥导出](docs/configuration-transfer.md) · [软件更新](docs/software-updates.md) · [macOS 钥匙串](docs/macos-keychain.md) |
| 终端核心与性能报告 | [终端前端组件](docs/terminal-component.md) · [Rust 终端内核](docs/terminal-rust-core.md) · [性能验证记录](docs/performance.md) |

## 数据与隐私

- **纯本地存储**：服务、标签、网关与规则配置保存在本机数据库；密码、私钥、私钥口令、API Key 与 MCP Bearer 令牌通过系统钥匙串 / 凭据保险库加密保存，Agent 聊天历史亦在本机加密保存。
- **无遥测、无云账号**：不收集任何使用遥测，不依赖第三方账号登录。
- **AI 数据范围**：仅在你主动使用 AI Agent 时，将当前消息及所引用会话的相关上下文发送到你自行配置的模型 API 服务；在默认「请求批准」模式下，所有非只读命令与配置修改均需你确认后执行。

## 反馈与贡献

- 欢迎在 [GitHub Issues](https://github.com/mingdraw/PagaShell/issues) 提交缺陷报告或功能建议。
- 开发环境、代码规范与构建测试命令请参考 [贡献指南](CONTRIBUTING.md)，系统架构与模块划分见 [设计文档](docs/DESIGN.md)。
- 终端前端组件参考并改造自 [TerminalStudio/xterm.dart](https://github.com/TerminalStudio/xterm.dart/tree/25bc19e49d9e948ba45bdb185d534c26bb3df9b2)，终端状态解析内核使用 `alacritty_terminal`，详见 [终端组件文档](docs/terminal-component.md)。

## 许可证

[MIT](LICENSE)

PagaShell 的 [Rust Mosh 客户端](rust/src/mosh/) 根据 [Mosh 公开协议](https://mosh.org/mosh-paper.pdf)和[消息定义](https://github.com/mobile-shell/mosh/tree/mosh-1.4.0/src/protobufs)独立实现，使用通用的加密、压缩和序列化库。应用随附[相关依赖的许可声明](assets/licenses/mosh-dependencies.txt)及 [Apache 2.0 许可全文](assets/licenses/Apache-2.0.txt)。
