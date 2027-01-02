# PagaShell

PagaShell 是一款面向 **macOS、Windows 和 Linux** 的开源本地桌面 SSH / SFTP 与远程桌面运维工作台（Flutter 界面 + Rust 协议与终端内核）。在一个无需账号、纯本机加密存储的工作台中集成 **工作区与调用统计、多机分屏同步输入、六合一运维工具箱、远端代码开发（PagaCode）、内置 AI 助手与原生 stdio MCP、SSH 免密部署与 Agent、双栏 SFTP（支持 SHA-256 快速校验续传）、RDP / VNC 远程桌面、端口转发（`-L` / `-R`）、X11 转发与全局动态代理**。

[下载最新版](https://github.com/mingdraw/PagaShell/releases/latest) · [使用指南](docs/user-guide.md) · [更新记录](CHANGELOG.md) · [问题反馈](https://github.com/mingdraw/PagaShell/issues)

<p align="center">
  <img src="docs/images/hero-workbench-split.png" alt="PagaShell 工作区浅色与深色模式总览" width="100%" />
</p>

## 核心特性

### 1. 工作区首页与系统托盘

- **统一工作区**：集中展示服务规模、凭证与网关统计，内置「最近连接」（支持按 `全部协议 / SSH / RDP / VNC / Telnet` 筛选）、「会话」与「标签列表」三个页签；顶部搜寻框与 `⌘K` / `Ctrl+Shift+K` 一键检索服务、切换窗格或发起 `user@host:port` 临时连接。
- **调用统计热图与后台概览**：右侧栏实时呈现端口转发、X11 转发、动态代理、免密部署及当前 SFTP 传输状态；下方实时统计最近 50 次 **Agent 模型**与 **MCP** 调用次数、成功率、耗时分布与峰值耗时。
- **最小化到托盘**　开启「关闭时最小化到托盘」后，关闭窗口会保留原有标签、连接和传输任务。主窗口、托盘和 Rust 后台服务在同一进程中运行。退出应用时转发、代理和 MCP 连接一并结束。
- **外观与语言**　可在自动、浅色、深色和玻璃主题间切换，支持简体中文、繁體中文和 English。

### 2. 多主机分屏、同步输入与多协议终端

- **嵌套分屏与拖拽编排**：支持任意方向的左右 / 上下嵌套分屏；直接从左侧服务栏将任意 SSH 服务拖到终端窗格四边即可按方向分屏，或将单个窗格移出到新标签、一键最大化专注查看。
- **多机同步输入（动画演示）**：开启工具栏「同步输入到此页签的所有窗格」后，当前键入与单行粘贴会实时广播到同页签全部就绪终端（窗格边框高亮提示），多行粘贴前先展示全部目标窗格二次确认，兼顾高效批量操作与安全边界。
- **命令历史与悬浮查找**：按 `⇧⌘R`（macOS）或 `Ctrl+Shift+R`（Windows/Linux）打开「命令历史」侧板，多词检索 Bash / Zsh / Fish / Ash / PowerShell 历史并支持收藏、`Enter` 填入或 `Shift+Enter` 执行；按 `⌘F` / `Ctrl+Shift+F` 呼出紧凑悬浮查找栏，支持大小写与正则匹配。
- **常用指令、本机终端与 Rust 内核**：内置系统、文件与日志、进程、网络、Docker、Kubernetes、数据库、Nginx、包管理与 Git 十大分类常用指令（支持自定义）；基于 Rust `alacritty_terminal` 内核与内置 Cascadia Mono / JetBrains Mono / Nerd Font，提供原生本机终端（PTY / ConPTY）。
- **[SSH 的 Mosh 模式](docs/user-guide.md#mosh)**：实验性开关默认开启，可在各 SSH 服务「高级选项」按需启用（可限制 UDP 端口范围）。PagaShell 内置独立 Rust Mosh 客户端，本机无需安装 `mosh-client`，弱网或休眠断网后可自动恢复原会话（不支持端口转发、X11 与 SFTP）。
- **[Telnet](docs/user-guide.md#telnet)** & **[会话录制与回放](docs/user-guide.md#录制与回放)**：支持明文 Telnet 终端连接（仅建议可信内网使用）；任意文本终端窗格均可通过 `⇧⌘M` / `Ctrl+Shift+M` 录制为 asciicast v2（`.cast`，默认存至用户主目录 `PagaShell/Recordings`），并在「会话回放」页签离线支持 `0.5×`–`4×` 调速及进度条跳转观看。

<p align="center">
  <img src="docs/images/demo-split-broadcast.gif" alt="PagaShell 多主机分屏同步输入演示" width="100%" />
</p>

### 3. 一体化终端运维工具箱（六大侧板）

连接 SSH 后，终端工具栏右侧提供六大即开即用的可视化运维侧板（均通过独立无 PTY 后台通道采集，混合主机分屏时随选中窗格自动切换目标）：

| 运维工具 | 核心能力 |
| --- | --- |
| **服务状态** | 实时展示系统版本、架构、负载与运行时长；CPU（支持展开单核）、内存、Swap、网络 I/O 与磁盘趋势图（悬停查看采样数值）及分盘容量。 |
| **Docker 管理** | 统一管理 Compose 编排（启停/重建/删除）、容器（启停/升级/删除）、镜像（清理未标记/未使用）、网络与存储卷；支持查看右侧容器详情格、直接打开**容器交互终端**或**实时日志标签**。 |
| **进程管理** | 按名称、PID 或用户搜索，按 CPU / 内存占比排序，查看可执行路径详情并经启动时间校验防 PID 复用后确认结束进程。 |
| **网络端口** | 合并展示 IPv4 / IPv6 监听绑定，按端口或进程检索、TCP/UDP 筛选，一键复制关联 PID 并跳转详情。 |
| **Linux 防火墙** | 自动识别 `firewalld`、`UFW`、`nftables`、`iptables`，查看服务状态、默认区域与端口规则（含关联进程提示），支持安全添加/删除规则及启停重载。 |
| **定时任务（Crontab）** | 解析当前用户与系统定时任务列表，支持**可视化表单**与**原文模式**双视图编辑、常见调度预设、禁用/恢复注释条目与一键保存验证。 |

<p align="center">
  <img src="docs/images/demo-ops-toolbox.gif" alt="PagaShell 一体化终端运维侧板与定时任务演示" width="100%" />
</p>

### 4. 远端代码开发（PagaCode 与 SSH 开发工具）

- **跨平台项目连接**。在「远端代码开发」中管理 Windows、Linux 与 macOS 的 PagaCode 节点。可通过独立 TLS 端口直连、SSH 跳板、PagaGateway 单机反连或内网转发接入。单机反连无需开发机开放端口。已有 SSH 项目继续按需使用 `pagacode serve`。
- **精细权限边界与完备工程能力**：支持按项目配置访问范围——默认仅暴露基础**状态**，按需开放**只读目录与符号**、**代码片段读取**、**补丁预览 / 应用 / 事务回滚**、**Git 状态与 Diff**、**语言查询（LSP）** 以及预设**构建 / 测试任务**运行。
- **Agent 与外部 MCP 双通道接入**：项目卡片提供「在 Agent 中引用」与「项目 MCP」入口；「设置 → 实验性 → 远端代码开发」开关默认开启（沿用已保存设置），同时控制内置 Agent 与 MCP 对普通 POSIX SSH 终端使用 `find / grep / read / replace / bash` 等远端开发工具。详见 [远端代码开发专题](docs/remote-code-projects.md)。

<p align="center">
  <img src="docs/images/remote-code-dev.png" alt="PagaShell 远端代码开发项目中心" width="100%" />
</p>

### 5. 内置 AI 运维助手与原生本机 MCP

- **内置 AI 运维助手**：支持 **OpenAI Chat Completions、OpenAI Responses、Anthropic Messages 与 Gemini API** 四种协议，流式输出并支持切换模型与思考强度。通过 `@` 引用一个或多个已打开会话、单个远端项目（或终端右键「引用选区到 Agent」），可后台读取指标与文件、执行命令，修改远程配置前展示精确 **Diff**、自动备份并支持一键**回滚**；默认「请求批准」，亦可切换「只读自动」（配备小模型辅助只读审查）或「完全访问」。
- **原生本机 stdio MCP（免端口免令牌）**　在「设置 → AI → MCP」复制 **MCP JSON** 手动配置，或复制**安装提示词**，粘贴到支持本机 MCP 的 AI 工具对话中，让它按自身格式完成接入。打开并解锁 PagaShell 后，客户端按需启动本机 `--mcp-stdio` 进程。访问权限默认只读，可按需切换为完全放行，由外部工具审批。保留调用审计与首页 50 次调用统计。详见 [AI 与 MCP 专题](docs/ai-agent.md)。

<p align="center">
  <img src="docs/images/ai-agent-workspace.png" alt="PagaShell AI 运维助手对话与配置 Diff 审阅" width="100%" />
</p>

<p align="center">
  <img src="docs/images/mcp-stdio-config.png" alt="PagaShell 的 MCP JSON 和安装提示词预览" width="100%" />
</p>

### 6. 多级跳板网关、端口转发（`-L` / `-R`）、X11 转发与全局动态代理

- **多级跳板与 Page 网关**：支持最多 **5 级 SSH 跳板串联**（自动校验循环引用与链路深度），亦支持配合 [PagaGateway](docs/page-gateway.md) 穿透无公网 IP 的内网节点，为 SSH、RDP、VNC 与端口转发统一提供上游通道。
- **端口转发中心（`-L` 本地转发 & `-R` 远程转发）**：按 SSH 服务集中管理映射并在关闭页签后后台持续运行；清晰区分 **本地转发（`-L`：本地监听访问远端）** 与 **远程转发（`-R`：远端监听将本机服务暴露给远端，含通配监听服务端配置提醒）**，支持方向筛选、跨服务搜索与端口冲突检测。
- **[X11 转发中心](docs/user-guide.md#x11-转发中心)**：自动探测本机 X Server，为可信 SSH 服务开启专用图形转发终端并展示运行状态，支持从中心与系统托盘按服务独立停止（停止转发后终端会话仍可继续保留）。
- **全局动态代理**：全应用统一提供本地 **HTTP(S)** 与 **SOCKS5** 入口，**关闭页签后台持续运行**；支持多 SSH / Page 网关拖拽排优先级与规则冲突提醒、「测试路由」即时验证、运行中热更新、**失败封闭策略**，一键复制终端代理命令、串联系统代理、按需安装原生 **TUN 虚拟网卡**（Windows Wintun / macOS utun / Linux TUN + 分域 DNS），以及导出 **Clash 扩展脚本** 与 **v2rayN 扩展配置**。详见 [动态代理文档](docs/dynamic-proxy.md)。

<p align="center">
  <img src="docs/images/port-forward-center.png" alt="PagaShell 端口转发中心（本地转发与远程转发）" width="49%" />
  <img src="docs/images/dynamic-proxy-center.png" alt="PagaShell 全局动态代理中心（浅色主题）" width="49%" />
</p>

### 7. SSH 密钥、免密部署中心与本机 SSH Agent

- **多认证方式与本机 SSH Agent**：支持密码、私钥、复用「凭证」以及 **本机 SSH Agent**（macOS/Linux `SSH_AUTH_SOCK` 含 1Password 等管理器、Windows OpenSSH Agent / Pageant），可在服务表单或「设置 → 安全 → SSH Agent」指定或筛选签名公钥。
- **离线密钥生成**：应用内离线生成 **Ed25519、ECDSA P-256 / P-384、RSA 3072 / 4096** 密钥对（可选口令与注释），直接存入凭据库，支持单行复制或导出 `.pub` 公钥。
- **免密部署中心**：支持从「本地私钥凭证」或「远端 SSH 服务（服务间互信）」提取公钥，经多级跳板批量写入多台目标主机 `authorized_keys`（服务间互信时私钥始终留在源服务器）；部署后可立即**验证免密登录**并按需切换目标服务认证方式。

<p align="center">
  <img src="docs/images/passwordless-deploy.png" alt="PagaShell 免密部署中心与免密登录验证" width="100%" />
</p>

### 8. 双栏 SFTP 文件传输（含 SHA-256 快速校验续传）

- **服务间传输**可点击右上角的文件夹图标「新建文件传输」，在新标签页的左右两栏分别选择 SSH 服务，或把服务从侧栏拖入对应栏。左栏也可以选择本机。选好两台服务后，PagaShell 立即尝试原生 SFTP 直连，优先使用私钥或本机 SSH Agent 签名，密码传递默认关闭。直连不可用时自动中转，也可点击状态手动切换中转。[查看使用方法和直连条件](docs/user-guide.md#服务间传输)
- **目录跟随与最近历史**：从 SSH 工具栏打开 SFTP 时自动定位到当前终端远端目录；两侧路径栏均支持面包屑导航、快捷键定位与最近目录历史。
- **完整远程管理与在线编辑**：支持大目录框选、按名称/大小/时间排序、隐藏文件独立开关、**软链接目标展示**、查看与修改 **POSIX 权限（`chmod`）**、同侧拖放移动，以及最大 2 MiB UTF-8 文本文件**在线查看编辑（带未保存提醒与 SHA-256 冲突检测）**。
- **并发调度与 SHA-256 快速断点续传**：支持双向拖放与递归目录传输（保留空目录），单会话 3 文件并发与分块并发下载；断线中断后在**重连同一服务器和账号**时自动校验续传，已传数据达到 **8 MiB** 时在支持的 Linux 主机上优先通过 SSH 比对 SHA-256 摘要，无法使用摘要时自动改用 SFTP 并发校验。

<p align="center">
  <img src="docs/images/sftp-file-transfer.png" alt="PagaShell 双栏 SFTP 文件管理与传输队列" width="100%" />
</p>

### 9. 原生远程桌面（RDP & VNC）

- **独立全屏窗口**　每个 RDP 或 VNC 会话都能单独全屏。切回 PagaShell 可以继续使用 Agent、终端或打开第二个桌面，原标签可定位全屏窗口或将画面移回。
- **[AI 远程桌面控制](docs/ai-agent.md#rdp-和-vnc-桌面排障)**　内置 Agent 和运维 MCP 可按服务名打开 RDP/VNC。经本地授权后，可按需查看画面并用独立指针在后台操作，切换应用或标签不打断共享。仅观察、逐次批准输入和连续控制都不限时，任务结束或对应 MCP 客户端断开后自动释放。控制期间点击「停止控制」即可恢复本机键鼠操作。实验开关默认开启，保留已保存的选择。
- **远端声音**可在「设置 → RDP」统一开关，也可在普通或全屏工具栏临时调整当前连接。RDP 支持本机静音和重连停收，支持 QEMU 音频扩展的 VNC 可直接切换接收状态。标准 VNC 仅提供响铃提示。
- **RDP（Windows 远程桌面）**：基于升级后的 **IronRDP 0.19** 内核，支持证书指纹核验、网络延迟与丢包帧率监测、**自适应画质**（切换不重连）、**硬件加速**（GPU 合成 + H.264 硬件解码）、动态分辨率、**本机输入法切换**、按需延迟传输双向文字/文件剪贴板与**本机文件夹磁盘映射**；在 **macOS、Windows 和 Linux 三平台** 均支持通过独立子进程隔离运行单会话。详见 [RDP 使用说明](docs/rdp-service.md)。
- **VNC（含 macOS 屏幕共享）**：支持标准 RFB 与 **macOS 屏幕共享 / 远程管理（Apple ARD 认证）**、Tight/JPEG、ZRLE、Zlib、Hextile 编码与局部低延迟刷新、自适应画质、动态分辨率、双向文本剪贴板与 macOS `Option` / `Command` 键位映射；支持 RDP/VNC 共用「连接默认全屏」与跨平台独立子进程隔离。详见 [VNC 使用说明](docs/vnc-service.md)。

### 10. 安全防护、标签色标与 16+ 客户端迁移

- **[应用主密码（Argon2id）](docs/user-guide.md#应用主密码)** 可在「设置 → 安全」启用主密码保护（默认关闭）。重新启动应用时需要解锁，从托盘恢复原窗口无需再次解锁。系统安全存储未解锁前不读取敏感凭据或开放 MCP。
- **服务标签与自定义色标**：在「设置 → 通用 → 标签与色标」维护调色板、标签淡色、重命名合并与删除；支持表单/右键快速打标及 `#tag` + 色标组合检索。
- **16+ 客户端导入与加密备份**：在「设置 → 数据与迁移」支持预览导入 **OpenSSH（`~/.ssh/config`）、Xshell、FinalShell、PuTTY / KiTTY、MobaXterm、Termius、Tabby / Terminus、Royal TSX / Royal TS、SecureCRT、WindTerm、Electerm、FileZilla、WinSCP、mRemoteNG、SuperPuTTY、Remmina** 及通用 CSV / JSON（保留文件夹与最多 5 级跳板链）；支持全量或单项导出 `.pagashell`（可选 PBKDF2 + AES-256-GCM 加密）与原格式私钥导出。

---

## 下载安装

从 [GitHub Releases](https://github.com/mingdraw/PagaShell/releases/latest) 选择对应系统与架构的安装包：`amd64` 对应 64 位 Intel/AMD，`arm64` 对应 Apple Silicon 及其他 64 位 ARM。

| 系统 | 安装方式 |
| --- | --- |
| **macOS** | 打开 `.dmg`，将 `PagaShell.app` 拖入「应用程序」。 |
| **Windows** | 将 `.zip` 完整解压到独立文件夹，运行 `pagashell.exe`，保留同目录 DLL 与 `data` 目录。 |
| **Linux** | 解压 `.tar.gz` 后运行 `./pagashell`，系统需安装 GTK 3、`libsecret` 与 ALSA 运行库（`libasound.so.2`）。 |

> **校验与安全提示**：发布页提供 `checksums.txt`，可用于核对安装包 SHA-256。macOS 发布包尚未公证，Windows 发布包未签名；Windows 首次运行若出现 SmartScreen 提示，请先核对下载来源与校验和，再选择「更多信息 → 仍要运行」。已安装版本可在「设置 → 关于」检查并安装更新（详见 [软件更新](docs/software-updates.md)）。

## 快速上手

首次使用或从 0.7.0 之前的版本升级时，在欢迎页选择语言、主题和模式。已有设置会自动选中，点击「开始使用」即可沿用。之后可随时在「设置 → 通用」中更改。

1. **新建或导入服务**：在左侧「服务」组点击 `+` 新建 SSH / RDP / VNC / Telnet，或在「设置 → 数据与迁移」一键导入已有客户端配置。SSH 服务默认启用普通 SSH，按需可在「高级选项」勾选 [Mosh](docs/user-guide.md#mosh)。
2. **首次连接与整理**：双击服务打开，或在工作区使用最近连接 / 筛选器连接。首次连接 SSH 时请核对服务器 SHA-256 指纹后点击「信任并连接」；建议配合标签与色标对生产/测试节点分层标记。
3. **高效日常操作**：按 `⌘K`（macOS）或 `Ctrl+Shift+K`（Windows/Linux）呼出命令面板搜索服务、切换分屏窗格或输入 `ops@server.example:2222` 临时连接；按 `⌘T` / `Ctrl+Shift+T` 快速打开本机终端；需要连接代码仓库或外部 AI 工具时，在顶栏打开「远端代码开发」或在「设置 → AI → MCP」复制 stdio 配置即可。

## 文档索引

完整的分步操作、快捷方式与专题说明请阅读 **[PagaShell 使用指南](docs/user-guide.md)**：

| 专题 | 说明与链接 |
| --- | --- |
| 完整功能使用指南 | [使用指南](docs/user-guide.md) |
| 远程桌面 | [RDP 远程桌面](docs/rdp-service.md) · [VNC 与 macOS 屏幕共享](docs/vnc-service.md) |
| 内网代理与网关部署 | [全局动态代理](docs/dynamic-proxy.md) · [Page 网关部署](docs/page-gateway.md) |
| AI、远端开发与 MCP | [Agent 配置、会话引用与本机 MCP](docs/ai-agent.md) · [远端代码开发](docs/remote-code-projects.md) |
| 备份迁移、安全与更新 | [配置导入导出与私钥导出](docs/configuration-transfer.md) · [软件更新](docs/software-updates.md) · [macOS 钥匙串](docs/macos-keychain.md) |
| 终端内核与架构设计 | [终端前端组件](docs/terminal-component.md) · [Rust 终端内核](docs/terminal-rust-core.md) · [Rust 服务性能测试记录](docs/daemon-performance.md) · [性能验证记录](docs/performance.md) · [架构设计](docs/DESIGN.md) |

## 数据与隐私

- **纯本地存储**：服务、标签、网关与规则配置保存在本机数据库；密码、私钥、私钥口令、API Key 与 Agent 历史记录通过系统钥匙串或凭据保险库加密保存；可在设置中启用 Argon2id 应用主密码。
- **零遥测与本地日志边界**：不收集任何使用遥测，不依赖云端账号。Agent 与 MCP 的调用记录和统计日志保存在用户主目录 `PagaShell/logs` 下（每类保留最近 50 条）供本地查看与跨重启恢复，系统会自动遮盖可识别凭据，但对话、命令输出与代码片段仍可能以明文保存，分享前请自行检查。
- **AI 与 MCP 数据边界**　使用内置 Agent 时，当前对话及引用的会话或项目片段会发送至你配置的模型 API。外部工具经本机 `--mcp-stdio` 通信，默认只读。经单独授权的桌面截图会交给模型 API 或发起请求的 MCP 客户端，请先隐藏敏感信息。

## 许可证与致谢

### 开源许可证

PagaShell 基于 [MIT License](LICENSE) 开源。

### 参考与致谢

- **终端组件与解析内核**：前端终端组件参考并改造自 [TerminalStudio/xterm.dart](https://github.com/TerminalStudio/xterm.dart/tree/25bc19e49d9e948ba45bdb185d534c26bb3df9b2)，终端状态解析与网格内核基于 [Alacritty](https://github.com/alacritty/alacritty) 的 [`alacritty_terminal`](https://crates.io/crates/alacritty_terminal/0.26.0)（详见 [终端组件文档](docs/terminal-component.md)）。
- **Mosh 客户端实现与依赖许可**：[Rust Mosh 客户端](rust/src/mosh/) 根据 [Mosh 公开协议](https://mosh.org/mosh-paper.pdf)与[消息定义](https://github.com/mobile-shell/mosh/tree/mosh-1.4.0/src/protobufs)独立实现，使用通用的加密、压缩和序列化库；应用随附[相关依赖许可声明](assets/licenses/mosh-dependencies.txt)与 [Apache 2.0 许可全文](assets/licenses/Apache-2.0.txt)。
- **远程桌面协议与本地补丁**：RDP 与 VNC 协议栈分别基于 [IronRDP](https://github.com/Devolutions/IronRDP) 与 [vnc-rs](https://github.com/HsuJv/vnc-rs) 并结合本地性能与协议补丁构建（详见 [依赖补丁说明](rust/vendor/README.md)）。
- **内置字体**：随附 [Cascadia Mono](assets/fonts/LICENSE.CascadiaMono)（SIL OFL 1.1）、[JetBrains Mono](assets/fonts/LICENSE.JetBrainsMono)（SIL OFL 1.1）与 [Symbols Nerd Font](assets/fonts/LICENSE.SymbolsNerdFont)（详见 [内置字体说明](assets/fonts/README.md)）。

## 社区

欢迎前往 [LINUX DO](https://linux.do/) 社区分享与交流使用体验，或通过 [GitHub Issues](https://github.com/mingdraw/PagaShell/issues) 提交缺陷报告与功能建议。
