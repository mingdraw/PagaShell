# PagaShell 架构与设计文档

> 基于 Flutter 与 Rust 内核的纯本地桌面服务器及远程桌面运维工作台（macOS / Windows / Linux）。
>
> 当前状态：v0.4.9+ · 2026-12

[返回 README](../README.md) · [使用指南](user-guide.md) · [更新记录](../CHANGELOG.md) · [贡献指南](../CONTRIBUTING.md)

[1. 产品定位与核心原则](#1-产品定位与核心原则) · [2. 功能架构与模块设计](#2-功能架构与模块设计) · [3. 技术选型与风险对策](#3-技术选型与风险对策) · [4. 系统分层与核心运行时](#4-系统分层与核心运行时) · [5. 数据模型与存储边界](#5-数据模型与存储边界) · [6. 桌面 UI 布局与交互规范](#6-桌面-ui-布局与交互规范) · [7. 项目目录结构](#7-项目目录结构) · [8. 开源规范与 CI/CD](#8-开源规范与-cicd) · [9. 演进现状与后续规划](#9-演进现状与后续规划)

### 专题文档索引

| 专题 | 内容范围 | 文档 |
| --- | --- | --- |
| 终端内核与前端 | Rust 终端内核与 Flutter 终端组件改造说明 | [Rust 终端内核](terminal-rust-core.md) · [终端组件说明](terminal-component.md) |
| 性能 | macOS 空载内存与终端组帧对照 | [性能验证记录](performance.md) |
| 远程桌面 | RDP 与 VNC（含 macOS 屏幕共享）协议及性能边界 | [RDP 远程桌面](rdp-service.md) · [VNC 远程桌面](vnc-service.md) |
| 内网访问与代理 | Page 网关部署、全局动态代理中心、系统代理与虚拟网卡 | [Page 网关](page-gateway.md) · [全局动态代理](dynamic-proxy.md) |
| AI 与外部集成 | AI 运维助手架构、协议规范与本机 MCP 命令 | [AI Agent 专题](ai-agent.md) |
| 安全、迁移与更新 | macOS 保险库、配置导入导出与桌面应用内更新 | [macOS 凭据保险库](macos-keychain.md) · [配置迁移](configuration-transfer.md) · [软件更新](software-updates.md) |

---

## 1. 产品定位与核心原则

**一句话定位**：本地优先、原生性能、全功能整合的跨平台桌面运维工作台——将 **SSH / 本机终端、SFTP 文件传输、RDP / VNC 远程桌面、全局动态代理中心、端口转发中心、Linux 运维侧板与 AI Agent / 本地 MCP 服务** 集成到同一个开源桌面应用中。

### 核心原则

1. **本地优先（Local-first）**：主机、凭证、网关与规则全量保存在本机，无账号体系或云同步。跨设备迁移通过 `.pagashell` 配置文件导出/导入完成（可选 PBKDF2 + AES-256-GCM 加密）；AI Agent 仅在用户主动发送消息时向自配模型 API 发送对话及主动引用的会话上下文。
2. **安全默认（Secure by default）**：敏感凭据与 API Key 仅入系统钥匙串 / 保险库，绝不进入普通数据库或日志；SSH 连接严格核验主机指纹，RDP 校验证书链与域名；动态代理遵循失败封闭策略，绝不静默回退直连；支持单格式私钥按严格权限导出。
3. **Rust 原生内核**：SSH / SFTP、终端状态机（`alacritty_terminal`）、RDP（`IronRDP`）、VNC（`vnc-rs`）、本地 PTY 与多网关动态代理 / 虚拟网卡（`virtual_adapter`）均由 Rust 实现并经 `flutter_rust_bridge` 接入，密集 I/O 与解析在 Rust `tokio` 运行时中执行，不阻塞 Dart UI 线程。
4. **开源透明**：无遥测、无闭源服务依赖，除用户主动触发的软件更新检查与自配 AI API 请求外不发起额外外部通信。

### 1.1 竞品对照

| 产品 | 平台 | 开源 | 常见痛点 |
| --- | --- | --- | --- |
| Termius | 全平台 | ❌ | 同步、SFTP 等核心功能订阅制，数据依赖云端 |
| Xshell / Xftp | 仅 Windows | ❌ | 不跨平台，商业授权受限 |
| FinalShell | 三平台 | ❌ | 闭源，架构与界面较陈旧 |
| Tabby | 三平台 | ✅ | Electron 运行时，内存占用偏高，SFTP 能力较弱 |
| WindTerm | 三平台 | 部分 | 半开源，维护节奏不确定 |
| Electerm | 三平台 | ✅ | Electron 渲染与大输出性能受限 |

**PagaShell 的差异化**：Flutter 原生桌面渲染 + Rust 协议/终端/桌面内核；SSH + SFTP + RDP/VNC + 运维工具箱 + 多网关动态代理 + AI/MCP 一体化；完全免费开源且纯本地托管。

---

## 2. 功能架构与模块设计

### 2.1 服务、凭证与网关管理

- **三栏独立目录树**：侧边栏内置「服务」「凭证」「网关」三个不可删除的根组，支持无限级嵌套文件夹、混合排序（边缘调整顺序、拖入文件夹自动展开、拖回根组）及多词模糊搜索。同级下强制名称唯一，删除文件夹时将子项上移父级并自动解决命名冲突（追加 ` (2)` 等后缀）。
- **按协议隔离的服务与凭证**：服务与凭证均显式区分 `SSH` / `RDP` / `VNC`。服务可选择直接保存登录信息或绑定可复用的同协议凭证；RDP 支持可选 Windows 域，VNC 支持标准密码以及 macOS 屏幕共享的 ARD 系统用户名 + 密码认证。
- **多级链式跳板机（SSH / Page）**支持为 SSH 网关设置上级网关，最多串联 5 跳。Page 网关可作为首跳，由内网 Client 反连 PagaGateway 的中转 Server，支持固定 TLS 证书指纹。各服务可独立绑定网关，SSH、SFTP、RDP、VNC 与端口转发均可沿用该链路。连接从最外层逐跳建立，分别核验各 SSH 跳板与目标 SSH 主机的指纹。[Page 网关说明](page-gateway.md)
- **SSH 密钥生成与免密部署**支持在本机生成 Ed25519、ECDSA 或 RSA 密钥对，并将私钥和可选口令存入凭据保险库。「免密部署」标签可从本机私钥凭证派生公钥，也可选择远程源 SSH 服务的已有公钥或在源服务生成新密钥。部署时批量写入所选目标 SSH 账号的 `~/.ssh/authorized_keys`，跳过已存在的公钥并逐台显示结果。
- **命令面板与临时连接**：`⌘K`（macOS）/ `Ctrl+Shift+K`（Windows/Linux）支持搜索服务、已打开标签和分屏窗格，选中 SSH 服务可快捷新建会话或直达文件传输；直接输入 `user@host:port` 或 `ssh -p 2222 user@host` 可发起不入库的临时连接。

### 2.2 SSH 终端与本机终端

- **双层终端架构**：`lib/terminal/`（`paga_terminal`）负责 Flutter 自绘、字形缓存、光标/选区、输入法（IME）与滚轮手势；`rust/src/terminal/` 基于 `alacritty_terminal 0.26.0` 维护网格状态、10k 行回滚、重排与约 16 ms 节流的增量帧推送（见 [Rust 终端内核](terminal-rust-core.md) 与 [终端组件说明](terminal-component.md)）。
- **嵌套分屏与同标签同步输入**：工具栏支持同主机左右/上下分屏，也支持从左侧栏拖入其他 SSH 服务按四边方向构建混合主机分屏；窗格支持独立关闭、移出到新标签（保留连接与历史输出）以及单窗格最大化/还原。同一标签存在多个就绪窗格时，可开启「同步输入」向同页签所有窗格广播键盘输入与确认后的多行粘贴。
- **终端底部常用指令**：内置十大分类（系统、文件与日志、进程与服务、网络、Docker、Kubernetes、数据库、Nginx、包管理、Git）运维速查命令库，支持关键词检索、一键填入当前聚焦终端（保留回车前检查）及在「设置 → 常用指令」自定义分组排序。
- **外观实时预览与查找**：内置 Cascadia Mono、JetBrains Mono 与 Symbols Nerd Font（亦可选本机等宽字体），在「设置 → 终端」提供即时预览，支持 pt 字号（8–24 pt）、字重、行高、光标样式与 6 套内置深色配色方案；支持页内输出搜索（`⌘F` / `Ctrl+Shift+F`）与断开后保留历史 / 自动关闭窗格切换。
- **本机终端**：顶栏与快捷键（`⌘T` / `Ctrl+Shift+T`）可打开本机 Shell（Unix 使用 `portable-pty`，Windows 使用原生 Win32 ConPTY `windows_pty.rs`），复用终端渲染、查找、分屏与同步输入，退出后支持保留历史与原位重启。

### 2.3 一体化终端运维侧板

连接 SSH 后，终端右侧可展开五个运维侧板，共用可调宽侧栏、页签独立无 PTY 后台 SSH 通道以及右侧「详情格」；混合主机分屏时，随选中窗格自动切换目标主机的数据源与状态，并在侧栏收起、窗体最小化或隐藏时自动暂停采样。

| 侧板模块 | 采集与控制机制 |
| --- | --- |
| **服务状态** | 面向 Linux（`/proc`）与 macOS（Mach/JXA），每 3s 采样 CPU/内存/网络/磁盘增量、每 30s 采集分盘拓扑与容量，绘制趋势折线图与悬停数值提示。 |
| **进程管理** | 每 3s 采样进程列表（不读取命令行参数），支持名称/PID/用户检索及 CPU/内存排序；结束进程前强制二次核对 `PID + 启动时间` 防止 PID 复用误杀。 |
| **网络端口** | Linux 优先 `ss`（回退 `lsof`）、macOS 使用 `lsof` 采集 TCP LISTEN 与未连接 UDP 绑定，合并 IPv4/IPv6 展示，支持关联进程 PID 复制及确认后安全批量终止。 |
| **Docker 管理** | 涵盖编排（Compose）、容器、镜像、网络、存储卷五类标签；通过无 PTY `docker system dial-stdio` 调用 Engine HTTP API；支持容器启停/升级（含安全备份与自动回滚）/删除、Compose 启停/重建/删除、镜像清理；运行容器支持打开独立**容器交互终端**与**容器实时日志**标签页。 |
| **Linux 防火墙** | 自动识别激活后端（`firewalld`、`UFW`、`nftables`、`iptables`），展示运行状态、默认区域、规则及端口关联进程，按后端能力支持增删规则与启停/重载服务（均需确认）。 |

### 2.4 双栏 SFTP 文件传输

- **文件传输入口**共用双栏界面。主窗口右上角的「新建文件传输」每次创建独立标签，两栏初始为空，可按任意顺序选择或拖入不同的 SSH 服务。左栏也支持本机。从具体服务打开时沿用右栏固定该服务、左栏默认为本机的布局。
- **连接与队列**由文件标签管理。标签按服务 ID 保留各自的 SSH 连接和 SFTP 浏览状态。排队时保存两端服务、方向和路径，换栏后原任务仍使用原连接，重连只恢复涉及该服务的任务。关闭标签先停止任务，再释放该标签持有的所有连接及各自的网关链。
- **服务间预连接**在两栏选好 SSH 服务后启动。Rust 按两端 SSH 会话 ID 共享一条原生 OpenSSH `sftp` 连接，选择服务、反向拖放和并发目录任务会等待同一次认证。优先尝试能复用本机签名的方向，该方向失败或 450 毫秒后仍未就绪时并行尝试另一方向。每个方向先尝试本机签名，再尝试远端已有密钥。自动探测共享 3 秒预算，手动重新检测共享 10 秒预算，另计退出和通道清理。登录前固定对端主机公钥，校验发起端 Shell 与 SFTP 能看到同一临时文件。此时不会创建目标文件。
- **连接复用**通过同一批处理客户端串行执行 `put/get` 和 `reput/reget`，方向取决于发起端与本次源服务的关系。每次发命令前检查规范路径和两端文件属性。目标端 SFTP 句柄提供进度，完成时核对命令结果、源文件状态和目标大小。单个路径不适合批处理时只中转该文件。连接闲置时每 20 秒检查一次。切换服务或手动中转会停止状态观察，未使用的直连在约一分钟后回收。任一会话关闭会清理两端的关联记录与原生进程。
- **单次签名**复用实际登录成功的私钥或 Agent 身份。每次尝试在发起端的私有临时目录中申请独立的 Unix 套接字转发。Rust 核对 OpenSSH `session-bind@openssh.com` 的主机签名，仅接受目标主机公钥、账号、会话标识、算法与用户公钥匹配的 `publickey-hostbound-v00@openssh.com` 登录请求。每个套接字只接受一个连接、一次签名，登录结束、取消或超时即撤销。私钥和口令不离开本机，不开放通用 Agent 转发。
- **密码授权**默认关闭。界面仅保留对应两条连接的单向弱引用，下一批首次启动时使用，队列重试不继承。公钥方式均不可用后，受信任的发起端才可通过 OpenSSH `SSH_ASKPASS` 请求一次密码。响应经加密的 SSH 控制通道和私有命名管道传递，不进入命令行、环境变量、普通文件或任务历史。
- **服务间中转**复用两条 SSH 连接，在各自独立的 SFTP 文件通道之间建立有界内存管道。读写并行，各端从 4 个在途请求起步，根据响应时间在 2 至 32 个之间调节，每块最多 128 KiB。管道缓存 2 块，目标端写入变慢时限制源端预读。按顺序确认写入后才推进进度。直连不可用时自动中转，保留结果直到手动重新检测或任一端重连。手动中转按服务对保存，入队批次持有自己的设置，跳过直连与密码授权。
- **中转恢复**以队首请求连续 30 秒没有响应为超时条件。文件通道中断时并行检查两端，健康的 SSH 连接继续复用，失效端共享同一次重连。若无法确认目标写句柄已关闭，先更换目标连接。按 1、3、8 秒退避，最多自动恢复 3 次，等待两端就绪后在原任务上校验续传。认证、主机密钥、文件冲突和权限错误交给用户处理。已确认退出的直连客户端可以在校验后转入中转，无法确认退出时保留失败任务。
- **目录跟随与历史**：从 SSH 终端打开 SFTP 时通过独立探针读取当前 Shell 目录并自动跳转；支持路径面包屑、快捷编辑路径（`⌘L` / `Ctrl+L`）以及两侧独立的「最近目录」历史（本地跨服务共享，远程按标签隔离）。
- **远程文件与权限操作**：支持筛选、排序、隐藏文件开关、显示软链接目标、新建目录、同侧拖放移动、修改远程 POSIX 权限（`chmod` 八进制与复选框），以及最大 2 MiB UTF-8 文本文件在线查看/编辑（含未保存提醒与远端版本冲突校验）。
- **并发队列与校验续传**使用独立 SFTP 通道，支持双向拖放及递归目录传输（保留空目录）。单会话默认最多 3 个文件并发，已知大小下载最多同时读取 16 块并按序落盘。失败或取消后保留已写入内容，重试时检查两端元信息并完整校验已传部分。已传至少 8 MiB 时，可在同一 SSH 连接上通过只读命令分块核对 SHA-256。无法确认远端文件路径或摘要不可用时，通过 SFTP 并发回读并逐字节比较，每个文件最多同时读取 64 块、合计 8 MiB。校验进度单独显示，校验通过后才续写。

### 2.5 远程桌面（RDP & VNC）

- **独立全屏**　`RdpDesktopWindows` 以会话 ID 与连接实例管理窗口。原生端给同一 Flutter 引擎添加视图，`ViewAnchor` 将独立视图放在主工作区的可见性控制之外。带有稳定键的 `RdpDesktopPanel` 在视图之间迁移，复用纹理、订阅与输入队列。`pagashell/desktopWindows` 通道只负责窗口控制和状态事件。平台不支持额外视图或全屏失败时保留原标签。macOS 和 Windows 在 Flutter 3.50 依赖运行时探测的引擎接口，升级 SDK 时要复测原生窗口。
- **[AI 远程桌面控制](ai-agent.md#rdp-和-vnc-桌面排障)**　实验开关默认开启，保留用户选择。内置 Agent 与运维 MCP 共用一套声明、按连接隔离的授权和执行器。可按名称打开已保存的桌面，RDP 证书核验绑定原始工具请求，由用户在会话内确认。授权后保留已有帧流，按需从原生纹理或 Flutter 表面离屏合成截图。工具指针独立于系统鼠标，键鼠操作复用目标桌面输入队列。仅观察、逐次批准输入和连续控制均绑定 Agent 任务或 MCP 客户端连接，无固定时限。仅观察允许本机操作，后两种模式阻断目标桌面的本机输入。停止控制时撤销尚未发出的工具操作。项目 MCP 无桌面权限。
- **RDP**：基于补丁版 `IronRDP` 实现，支持 NLA / TLS 证书指纹核验、网络 RTT/丢包采样与自适应画质、可选硬件加速（`ironrdp-egfx-native`：GPU 合成 + OpenH264 解码）、性能模式、动态分辨率、本机输入法 / 远端键盘切换、延迟按需文件剪贴板（`ironrdp-cliprdr`），以及每服务最多 16 个**本机文件夹磁盘映射**（`ironrdp-rdpdr`）。详见 [RDP 远程桌面](rdp-service.md)。
- **VNC**：基于补丁版 `vnc-rs` 实现，支持 RFB 3.3/3.7/3.8 与 **macOS 屏幕共享 / 远程管理（Apple ARD 安全类型 30）**、Tight/JPEG、ZRLE、RFB Zlib、Hextile 编码、网络延迟监测与自适应画质（含 RGB565 动态切换）、`ExtendedDesktopSize` 动态分辨率、双向文本剪贴板及 macOS `Option`/`Command` 键位映射。详见 [VNC 远程桌面](vnc-service.md)。
- **远端声音**由各自的 `desktop_worker` 处理。RDP 注册 RDPSND 和音频动态通道，VNC 在服务端确认 QEMU Audio 扩展后按需订阅，两者复用 Rust 有界队列、解码和本机播放线程。Flutter 只传递连接首选项与会话控制指令。RDP 静音可即时生效，修改通道协商需重连。
- **原生渲染与进程隔离**：两类桌面均支持 macOS/Linux/Windows 原生纹理直出（可回退 Flutter 绘制）；直连与网关 RDP/VNC 会话在 macOS、Windows、Linux 都运行于独立子进程 `desktop_worker`，桌面会话的卡死或异常退出不会阻塞主界面。SSH 网络、终端解析、SFTP 与运维通道继续由主 Rust 进程统一管理，保证终端工具和文件传输的会话状态一致。

### 2.6 全局动态代理中心 & 端口转发中心

与早期单网关右键打开独立代理页签不同，现已收口为全应用唯二的全局工作区中心（关闭中心标签页后，后台服务继续常驻，可从主窗口左上角图标或系统托盘菜单随时查看和启停）：

- **全局动态代理中心（`GlobalDynamicProxyController`）**：
  - 统一提供本机 `127.0.0.1` 的 **HTTP(S)**（Hyper 流式转发与 CONNECT 隧道，无需本机代理证书）与 **SOCKS5** 入口。
  - 接入多个 SSH / Page 网关并拖拽排序，支持「规则分流」与「全局出口」、规则逐条/批量编辑、高优先级覆盖冲突高亮、「测试路由」预览，以及运行中网关/规则/模式的原子热更新。
  - **失败封闭**：任一启用网关断线时，命中该网关的流量立即返回错误（如 `502`），绝不静默回退直连或串流，支持单网关单独重连。
  - **系统代理串联与原生虚拟网卡（TUN）**：支持接管系统代理并串联原有手动上游代理（macOS Authorization Services、Windows WinINet、Linux GNOME GSettings / KDE KConfig）；支持在中心按需安装、增量热更新（`reconfigure`）与卸载 `virtual_adapter` 虚拟网卡组件（Windows 签名 Wintun、macOS `utun`、Linux TUN + 分域 DNS），并支持联合导出 **Clash 扩展脚本** 与 **v2rayN 扩展配置**。详见 [全局动态代理](dynamic-proxy.md)。
- **端口转发中心（`GlobalPortForwardController`）**：
  - 面向左侧「服务」中的 SSH 服务集中管理本地转发（`-L`）和远程端口转发（`-R`），支持从侧栏拖入或下拉添加服务、全局搜索、单条映射启停、编辑监听地址与备注，以及每张服务卡片独立启停。
  - 本地转发由 PagaShell 所在机器监听，远程端口转发由目标 SSH 服务器监听，并经 SSH 隧道把流量送到 PagaShell 所在机器可访问的地址和端口。本地监听端口由应用检查冲突，远程监听由 SSH 服务器根据端口占用和转发策略决定是否接受。

### 2.7 AI 运维助手与本机 MCP 命令

- **界面模式与四协议接入**　标准模式在工作区右侧展示 Agent。AI 模式以对话为主，按需展开右侧工作区。两种模式共用一个 Agent，通过 `GetConnect` 对接 **OpenAI Chat Completions、OpenAI Responses、Anthropic Messages 与 Gemini API**（支持模型目录拉取缓存、SSE 流式输出与思考强度映射）。
- **多会话引用与工具调用**　输入框 `@` 或 `+` 支持引用多个已连接会话（终端右键支持「引用选区到 Agent」）。内置 6 项按需运维技能（PagaShell 使用、SSH 运维、Linux 系统调优、数据库运维、软件安装与部署、RDP/VNC 运维）。纯桌面操作不限步数，普通及混合工具调用每轮最多 24 批。非交互命令走独立 SSH 通道，修改远程配置前生成精准 Diff、校验 SHA-256 并自动备份以支持一键回滚。提供「请求批准（默认）」「只读自动」「完全访问」三档模式。
- **本机 MCP 命令**　外部客户端启动 `pagashell --mcp-stdio [项目 ID]`。原生入口将标准输入输出接入已运行的 PagaShell，不创建 Flutter 窗口。主进程中的 Rust 服务验证本机连接身份和工作区就绪状态，按命令参数选择运维或单项目工具，按行解析 JSON-RPC。命令连接只接受 MCP 消息。每个范围最多 32 个客户端和 8 个并发工具、资源或提示请求，单行输入上限 4 MiB。详见 [AI Agent 专题](ai-agent.md)。
- **访问控制**　同一系统账号下的程序可调用本机命令，无需配置 MCP 令牌。运维默认只读。项目 ID 用于路由，权限取决于本机项目设置和远端助手策略，写入与程序执行还需本机逐次审批。退出命令会取消该连接未完成的请求，断开项目会结束该项目的全部命令连接。

### 2.8 安全存储、配置迁移、客户端导入与更新

- **加密边界**　凭据明文、API Key 与 Agent 对话加密密钥均由 `SecretStore` 托管（macOS 使用 Login Keychain 托管主密钥 + `credentials.vault` AES-256-GCM 密文文件，Windows/Linux 直接使用 DPAPI / Secret Service，见 [macOS 凭据保险库](macos-keychain.md)）。
- **本机 SSH Agent**：SSH 凭证可选 Agent 签名，使用 Unix 套接字、Windows 本机 OpenSSH 命名管道或 Pageant。Rust 在 SSH 主机指纹确认后请求签名。凭证仅保存用户名和可选的公钥指纹，端点是本机设置。详见 [使用本机 SSH Agent](user-guide.md#使用本机-ssh-agent)。
- **配置导入导出**：支持全局与侧栏单项/文件夹导出为 `.pagashell` 文件（可选 PBKDF2-HMAC-SHA256 60 万次迭代 + AES-256-GCM 加密），导入时按 ID 合并更新、保留本机独有项与目录层级并重新分配安全密文引用；私钥凭证支持按原格式导出（POSIX 权限 `600`）。详见 [配置迁移](configuration-transfer.md)。
- **16+ SSH 客户端导入**支持自动识别并预览导入 OpenSSH、Xshell、FinalShell、PuTTY/KiTTY、MobaXterm、Termius、Tabby/Terminus、Royal TSX/TS、SecureCRT、WindTerm、Electerm、FileZilla、WinSCP、mRemoteNG、SuperPuTTY、Remmina 及通用 CSV/JSON，解析器位于 `lib/domain/import/parsers/`。导入可保留文件夹层级和可解析的跳板配置，支持 OpenSSH `ProxyJump` 与 Electerm 的多级链路。私钥与密码须经用户勾选后才入库校验。
- **软件更新**：从 GitHub Releases 检查元数据与校验和，下载后通过原生更新器替换并保留启动失败回滚备份（详见 [软件更新](software-updates.md)）。

### 2.9 终端扩展与应用解锁

- **Telnet** 作为 `ServiceType` 存入服务目录，使用 `SessionKind.terminal`，包含 Telnet 服务时导出配置版本 7。Telnet 使用 Tokio TCP 和跨包协商状态机，复用本地引擎的帧、输入、重连和释放流程，不绑定应用内 SSH 凭据、跳板机、命令历史或 SFTP。
- **回放入口** 位于顶栏末尾，打开独立的「会话回放」页签。顶栏按左侧栏宽度将放不下的按钮收进「更多工具」菜单。
- **会话录制与回放** 在 `TerminalCore` 接收输出、尺寸变化时按窗格采集，异步写入 [asciicast v2](https://docs.asciinema.org/manual/asciicast/v2/) 文件。仅用户主动开启的窗格会写入，用户输入不会作为独立事件保存。回放使用隔离的终端内核，忽略输入和终端应答。
- **录制目录与列表** 默认目录为当前用户主目录下的 `PagaShell/Recordings`。终端设置可覆盖目录。本机开始录制及成功打开第三方文件时，`RecordingLibrary` 将路径、加入时间和来源写入本机设置。更换目录或文件丢失不清除索引。
- **可选应用主密码** 在 `AppBinding.dependencies()` 前校验，避免未解锁时初始化工作区并接受 MCP 命令连接。采用 [RFC 9106 第二组推荐参数](https://www.rfc-editor.org/rfc/rfc9106.html#section-4) 的 Argon2id，64 MiB、3 轮、4 路并行、随机 16 字节盐和 32 字节输出。校验串独立保存于系统安全存储，校验失败时保持锁定。此功能保护应用启动入口，原有保险库主密钥和 SQLite 的加密边界保持不变。
- **明确不做**：Web 版、移动端、任何形式的云同步或自建账号体系。

---

## 3. 技术选型与风险对策

| 领域 | 当前选型 | 说明 |
| --- | --- | --- |
| 应用框架 | Flutter `3.50+` (stable) / Dart `^3.14.0` | 桌面三平台单代码库 |
| UI 组件库 | `shadcn_flutter ^0.0.55` | Neutral 浅色/深色主题、Geist 字体、Lucide 图标、ResizablePanel，无 Material/Cupertino 依赖 |
| SSH / SFTP 引擎 | Rust `russh 0.67` + `russh-sftp 4.0` + `tokio 1.55` | 经 `flutter_rust_bridge 2.13` + cargokit 自动编译接入，密集网络 I/O 不占用 Dart isolate |
| 终端内核与视图 | `rust/src/terminal/`（`alacritty_terminal 0.26.0`）+ `lib/terminal/`（`paga_terminal`） | Rust 解析与增量行流；Flutter 负责绘制、字形缓存、IME 与选区 |
| 本地终端 PTY | Unix `portable-pty 0.9` / Windows 原生 Win32 ConPTY | 与 SSH 终端共享渲染、查找与分屏基础设施 |
| 远程桌面 | `IronRDP 0.19.0`（含 OpenH264、`ironrdp-egfx-native`、`ironrdp-rdpdr` 及[本地补丁](../rust/vendor/README.md)）+ `vnc-rs` | 原生桌面流、纹理渲染与三端独立工作子进程 `desktop_worker` |
| 动态代理与虚拟网卡 | Rust `hyper 1.x` + `ipnet` + `rust/virtual_adapter` | 独立助手二进制实现 Windows Wintun、macOS `utun`、Linux TUN 与分域 DNS |
| 状态、路由与 HTTP | `get ^4.7.3`（GetX Rx/Obx、`GetPageRoute`、`AppTranslations`、`GetConnect`） | 构造注入依赖、原生路由与中英文翻译（中文原文为键）；AI/更新请求经 `AppConnect` |
| 本地数据库 | `drift ^2.35` + `drift_flutter`（SQLite schema 21） | 元数据、已知主机、应用偏好与加密后的 AI 对话记录 |
| 安全存储与加密 | `flutter_secure_storage ^11.2` + `cryptography ^2.9` + `crypto ^3.0` | AES-256-GCM 凭据保险库、会话记录加密与 PBKDF2 配置加密 |
| 桌面集成与文件 | `window_manager ^0.7` + 原生窗口/托盘通道 + `file_drop ^1.0.2` | 自定义隐藏标题栏、系统托盘图标/菜单、系统拖放与文件选择器 |
| 格式解析 | `markdown ^7.3`、`xml ^7.0`、`yaml ^3.1` | Agent GFM 原生渲染与多客户端 SSH 导入解析 |

### 关键风险与对策

| 风险 | 对策 |
| --- | --- |
| Rust FFI 跨平台构建复杂 | cargokit 将 Cargo 构建融入 `flutter build`；CI 缓存依赖并在 `CONTRIBUTING.md` 明确工具链要求 |
| 首次连接与中间人风险 | 先握手获取主机指纹或 TLS 证书并由用户确认后再提交凭据；指纹变更默认强拦截 |
| 终端高频输出卡顿 | Rust 限制 10k 行回滚并以约 16 ms 合并增量行推送，Flutter 复用按行段落缓存与帧 ACK 背压 |
| 桌面远程会话阻塞或崩溃 | macOS、Windows、Linux 将 RDP/VNC 隔离至 `desktop_worker` 子进程，支持单标签重连与限超时销毁 |
| 代理异常停止残留系统网络设置 | 系统代理与虚拟网卡均采用租约（Lease）模型，监听与清理分阶段回滚，退出时校验并提示恢复状态 |

---

## 4. 系统分层与核心运行时

依赖方向为 **Presentation → Application → Domain ← Infrastructure → Rust Engine / Helper**。

Flutter 负责界面渲染、交互状态与引擎接口适配。Rust 引擎与后台服务共用桌面应用的主进程。远程桌面工作进程、虚拟网卡助手和按需启动的 MCP 命令各自保留原有隔离边界。

```
┌───────────────────────────────────────────────────────────────────┐
│  Presentation (Flutter / shadcn_flutter Widgets)                  │
│  Shell · Sidebar · Terminal/Ops · SFTP · RDP/VNC · Proxy · Agent  │
├───────────────────────────────────────────────────────────────────┤
│  Application (GetX Controllers & AppBinding)                      │
│  SessionController · TransferController · GlobalDynamicProxyCtrl  │
│  GlobalPortForwardCtrl · AgentController · McpServerController    │
├───────────────────────────────────────────────────────────────────┤
│  Domain (纯 Dart，零 Flutter 依赖)                                 │
│  Entities (Host, Identity, GlobalDynamicProxyConfig, ...)         │
│  Interfaces (SshEngine, RdpEngine, VncEngine, ProxyTun, ...)      │
│  Services & Importers (HostTree, IdentityTree, 16+ SSH Parsers)   │
├───────────────────────────────────────────────────────────────────┤
│  Infrastructure                                                   │
│  RustSshEngine (FRB) · Drift (SQLite) · SecretStore / Vault       │
│  SystemProxy / ProxyTun · RustDaemonClient   · NativeTray/Window  │
├───────────────────────────────────────────────────────────────────┤
│  Rust Workspace (rust/)                                           │
│  russh + russh-sftp · alacritty_terminal · IronRDP / vnc-rs       │
│  hyper Proxy · desktop_worker · virtual_adapter (Wintun/utun/TUN) │
└───────────────────────────────────────────────────────────────────┘
```

### 4.1 核心运行时对象

- **进程生命周期**　主窗口持有原生托盘。隐藏窗口保留 Flutter 引擎和所有会话，恢复时直接显示原窗口。正常退出会停止转发、X11、代理和 MCP，并释放单实例锁及本机通信端点。强制终止后，下一次启动在取得锁后重新建立端点。
- **进程内服务**　`RustDaemonClient` 通过 FRB 和内存通道访问同进程的 `DaemonHub`。本地套接字或命名管道仅用于唤醒已有窗口和连接 MCP 命令，外部连接不能提交配置、凭据或退出指令。
- **界面同步**　启动时发送完整配置，窗口就绪后用 `sync.ui_delta` 合并焦点和托盘偏好。Rust 通过 `tray.state` 推送菜单变更，由主窗口更新原生托盘。服务运行状态通知只刷新显示，避免反向触发配置同步。
- **运维采样**。服务器状态、进程和监听端口的解析由 Rust 引擎和 MCP 共用。每个可见面板最多有一次采样在途。差分只使用同一 SSH 连接上最近一次被面板接受的样本，隐藏、重连或采样失败后重新建立基线。Rust 持有进程及端口表、排序索引和异步筛选结果，Flutter 按 64 行读取，单个视图最多缓存 4 页。趋势图只保留 24 个绘图数据点。
- **`SessionController` 与 `_SessionRuntime`** 通过 `SessionKind` 统一管理工作区标签。`Session` 为不可变快照供 UI 订阅。凭据、网关、流订阅与清理任务集中于内部 `_SessionRuntime`。
- **`SessionTab` / `SessionLayout`**：描述多标签页与二叉嵌套分屏树，追踪焦点窗格与同标签广播输入目标。
- **`SessionPhase` 状态机**：`connecting → hostKeyPending / credentialsPending / authenticating → ready → reconnecting → stopping → failed / closed`。
- **`TransferController`**：全局 SFTP 传输队列控制器，负责单会话 3 文件并发调度、3 秒滑动窗口速率统计、取消与校验续传（队列保留在运行内存，支持按任务重试）。
- **`GlobalDynamicProxyController` & `GlobalPortForwardController`**：与标签页生命周期解耦的全局控制器，独立管理本地监听、多网关连接保活、系统代理 / 虚拟网卡租约、实时流量采样与退出清理。
- **`AgentController` 与 `McpServerController`**　分别负责内置 AI 对话队列、工具循环和加密历史，以及运维 MCP 权限同步、审计记录和交互式终端回调。
- **`SystemTrayController` 与 `AppUpdateController`**　负责三平台系统托盘状态同步（代理、端口转发或 X11 转发运行中标绿点）与应用更新下载安装校验。

### 4.2 核心建立时序

```
连接服务（SSH / RDP / VNC）
 → 构造 SessionSnapshot，进入 SessionController._openSession
 → 若绑定网关：
     ├─ SSH 网关 → 握手 → 核验网关指纹 → 认证 → direct-tcpip 隧道
     └─ Page 网关 → 校验中转指纹(可选 TLS) → 访问令牌 → 内网 Client 隧道
 → 目标握手与身份核验：
     ├─ SSH → 对照 KnownHostRepository；未知则弹窗确认后存库，变更则拒绝
     ├─ RDP → 校验 TLS 证书链/指纹；异常时允许单次确认例外
     └─ VNC → RFB 握手（标准 VNC 密码 / Apple ARD 账号密码）
 → 按 SessionKind 启动交互终端、SFTP、RDP 表面或 VNC 表面

连接服务（Telnet）
 → 按服务 ID 聚焦已有终端，或通过 SessionController.openTerminalService 新建会话
 → Telnet 直连 TCP 并协商终端参数
 → 通过本地终端引擎转发帧、输入和尺寸变化

全局动态代理启动
 → 校验端口与规则 → 探测已有上游系统代理（若启用串联）
 → 若启用虚拟网卡：prepareGlobal → 解析网关控制直连地址（防隧道自环）
 → 并行/依次连接各启用网关（核验指纹、失败封闭标记）
 → Rust 启动统一 HTTP(S) / SOCKS5 监听并加载路由表
 → 应用系统代理租约 → 启用虚拟网卡路由与分域 DNS → 启动流量采样
```

---

## 5. 数据模型与存储边界

当前数据库（`AppDatabase`）位于系统应用支持目录，**Drift schema 版本为 `23`**，包含 6 张核心表：

| 表名 | 用途说明 |
| --- | --- |
| `Folders` | 服务与网关的嵌套文件夹（通过 `isGateway` 隔离目录空间），保存 `parentId` 与 `sortOrder` |
| `IdentityFolders` | 凭证分组文件夹，独立于服务与网关目录空间 |
| `Hosts` | 服务与网关元数据（`isGateway`、`gatewayType`、`gatewayId`、`identityId`、标签/色标/备注、`rdpDomain`、`rdpDriveMappingsJson`、`pageClientId`、`pageServerFingerprint`、历史 `proxyConfigJson`） |
| `Identities` | 可复用登录身份元数据（`username`、`authType`、`serviceType`、`rdpDomain`、`secretRef`、`folderId`、`sortOrder`） |
| `KnownHosts` | 按 `(hostname, port, protocol)` 联合主键存储已信任的 SSH 主机公钥摘要与 RDP 证书指纹 |
| `AppSettings` | 键值对配置表，存储所有非敏感偏好及独立加密的对话数据 |

### `AppSettings` 存储范围与加密边界

- **应用偏好与中心配置**涵盖主题/语言/关闭行为、侧栏显隐与面板尺寸、终端外观（字体/字号/配色/光标）、RDP 性能偏好和 RDP/VNC 共用的全屏与声音偏好、常用指令自定义分组、自定义快捷键覆盖、窗口位置尺寸、`GlobalDynamicProxyConfig`（含已加入网关列表、优先级顺序与各网关规则）、`GlobalPortForwardConfig`（按服务保存本地和远程转发规则）、应用网络代理设置、AI 非敏感配置（协议/地址/模型/缓存列表/MCP 配置）及最近本地目录列表。
- **独立加密的 Agent 对话记录**：摘要（`agent.chat.summary.v1.<id>`）与正文（`agent.chat.v1.<id>`）分别使用 AES-256-GCM 加密后写入 `AppSettings`，其 256 位数据密钥通过 `SecretStore` 保管，列表页仅解密摘要以提升加载速度。
- **绝不入库的敏感数据**　密码、私钥、私钥口令、Page 访问令牌、应用代理密码与 AI API Key 全部经 `SecretStore` 存入本机保险库或系统钥匙串。
- **关键 Schema 演进**：v11 引入按协议隔离凭证与自动拆分迁移；v13/14 增加代理与 RDP 域字段；v20/21 引入 `rdpDriveMappingsJson` 并规范化映射名称（移除旧 `Paga-` 前缀）。

---

## 6. 桌面 UI 布局与交互规范

桌面框架隐藏系统原生标题栏（`TitleBarStyle.hidden`），统一使用 `shadcn_flutter` 与 `AppTheme`。在「设置 → 通用 → 外观与语言 → 模式」选择标准模式或 AI 模式。下图为默认的标准模式。

```
┌────────────────────────────────────────────────────────────────────────────┐
│ [● ● ●] [侧栏] [本机终端] [端口转发] [动态代理●]   │ [标签1] [标签2] [＋]   [AI] [⚙] │
├──────────────────┬───────────────────────────────────────┬─────────────────┤
│ 侧边栏 (可调宽/折叠)│ 会话工作区 (TabPane + Stack)            │ AI 助手 (可折叠)  │
│  🔍 搜索服务/凭证  │  ┌──────────────┬───────────────────┐ │  对话历史 / 新建   │
│  ▾ 服务           │  │ SSH 窗格 1    │ SSH 窗格 2 (分屏)  │ │                 │
│    ▾ 生产环境      │  │ (同步输入高亮) │                  │ │  @会话引用       │
│      prod-web-01 │  └──────────────┴───────────────────┘ │  Markdown + Diff│
│  ▾ 凭证           │  ┌─────────────────────────────────┐ │  命令/修改审批卡片 │
│  ▾ 网关           │  │ 底部抽屉: 常用指令 / SFTP 传输进度 │ │  [模型] [权限][发送]│
└──────────────────┴───────────────────────────────────────┴─────────────────┘
```

- **顶栏与跨平台窗口控制**：macOS 左侧为红黄绿交通灯留出 `AppTheme.windowHeaderHeight = 36` 齐平空间，紧邻侧栏开关与三大全局入口（本机终端、端口转发中心、动态代理中心状态按钮）；Windows / Linux 右上角渲染自定义最小化/最大化/关闭按钮；标题栏空白处支持拖拽窗口与双击最大化。
- **会话工作区与单例标签**：所有会话（SSH、本机终端、SFTP、RDP/VNC、容器终端/日志、动态代理中心、端口转发中心、单例设置标签）统一在中央 `TabPane` 中通过稳定 Key 保留状态。窗口变化只重排前台标签，后台标签切回时才采用新尺寸。
- **常驻工作区** 的固定图标标签独立于会话列表和排序，选中时左边缘与工作区边框连成直线，右侧保留普通标签的弧线。侧栏收起时，图标标签随工具栏位置向右避让。`SessionController.openWorkbench()` 取消当前会话选择，`Workspace` 在无活动标签时显示 `WorkbenchPage`。切到其他标签时释放页面订阅，保留列表的搜索、筛选和滚动位置。
- **工作区布局** 顶对齐，内容最大宽度 1200。页头显示应用图标、工作区摘要和常用操作，快速连接栏内提供命令面板入口。主列表在最近连接、会话、标签列表之间切换。会话按窗格计数，排除工具标签与全局中心。工作区宽度达到 900 时，右侧固定 304 宽的状态栏展示后台服务与工具、按 SFTP 会话汇总的传输进度。宽度不足时两张卡片移到主列表下方，按可用空间并排或上下排列。
- **调用统计** 位于主列表下方。Agent 的模型请求和 MCP 的外部工具调用分别滚动保留最近 50 条。Rust 将两类记录分开写入 `PagaShell/logs`。工作区只加载摘要，调用明细不进入界面状态或审计事件。
- **标准模式**　右侧 Agent 展开后空间不足时临时收起左侧服务栏，关闭 Agent 或拉宽窗口后恢复。
- **AI 模式**　默认显示左侧对话列表和中央对话，打开时恢复上次查看的本地对话。左栏支持新建、搜索、重命名对话和切换到资源树。新对话在首轮答复后由当前模型单独命名一次。顶栏默认显示当前对话标题。打开设置、全局中心、远端代码开发或回放等管理标签后，顶栏首位显示与左栏边界对齐的「对话」图标，复用标准工作台标签样式。标题悬浮在聊天区左上角，背景由上到下渐隐。对话和管理页共用同一左栏，保留搜索内容和用户设置的宽度。仅激活端口转发、X11 转发或动态代理中心时，左栏自动切换到「资源」以接收服务或网关拖放。用户仍可手动切换，临时展开不改写收起偏好。右栏按需展开，仅展示连接标签和快速连接。两种视图复用同一个 `Workspace`。空间不足时先临时隐藏左栏，再将连接工作区扩展到整窗。分栏宽度和左栏显隐独立保存，临时避让不改写用户偏好。
- **设置工作区**　设置以单例标签形式嵌入工作区，宽屏使用左侧导航栏，窄屏自动切换为顶部横向滚动导航，切换其他会话标签时保留当前设置分页与未保存草稿。

---

## 7. 项目目录结构

```text
PagaShell/
├── lib/
│   ├── main.dart                     # 入口：初始化 RustLib、真实用户目录与窗口配置
│   ├── app.dart                      # PagaShellApp：ShadcnApp 主题、GetX 路由与翻译挂载
│   ├── core/                         # AppInfo 等全局常量
│   ├── terminal/                     # 内部 paga_terminal 组件（渲染、字形缓存、输入、选区）
│   ├── domain/                       # 纯 Dart 领域层（无 Flutter 依赖）
│   │   ├── ai/                       # 对话模型、Diff、内置技能、命令风险分级
│   │   ├── entities/                 # Host, Identity, Folder, Proxy/Forward/Settings 实体
│   │   ├── forward/                  # 端口转发冲突检测
│   │   ├── import/                   # SSH 配置与 16+ 客户端导入解析器（parsers/）
│   │   ├── mcp/                      # MCP 模型与传输抽象
│   │   ├── proxy/                    # 动态代理、规则批量/预览、系统代理、TUN 接口
│   │   ├── rdp/ · vnc/               # 远程桌面引擎、剪贴板、分辨率与网络指标接口
│   │   ├── repositories/             # 数据仓库抽象接口
│   │   ├── services/                 # 树形排序与协议迁移领域服务
│   │   ├── ssh/                      # SshEngine、Docker、进程、端口、防火墙、状态接口
│   │   ├── terminal/                 # LocalTerminal、QuickCommand、TerminalFrame、字体接口
│   │   └── tray/ · updates/ · vault/ · window/
│   ├── application/                  # GetX 控制器与 AppBinding 依赖装配
│   │   ├── ai/                       # AgentController、AiSettingsController、SSE/Codec
│   │   ├── configuration/            # 配置导入导出与 SSH 工具迁移编排
│   │   ├── folders/ · hosts/ · gateways/ · identities/
│   │   ├── forward/ · proxy/         # 全局端口转发中心与动态代理中心控制器
│   │   ├── mcp/                      # McpServerController 与工具执行器
│   │   ├── network/                  # AppConnect 与应用代理桥接
│   │   ├── rdp/                      # 剪贴板与扫描码处理
│   │   ├── session/                  # SessionController、分屏布局、监控与 Docker 控制器
│   │   ├── settings/ · tray/ · transfer/ · updates/
│   ├── infrastructure/               # 基础设施实现层
│   │   ├── db/                       # Drift SQLite 定义（schema 21）与仓库实现
│   │   ├── files/                    # 本地文件系统与剪贴板实现
│   │   ├── daemon/                   # 进程内 Rust 服务连接与事件适配
│   │   ├── proxy/                    # 系统代理与 ProxyTun 助手管理
│   │   ├── ssh/                      # RustSshEngine、各运维输出解析器、RDP 位图缓存
│   │   ├── terminal/ · tray/ · updates/ · vault/ · window/
│   ├── presentation/                 # Flutter 桌面界面（shadcn_flutter）
│   │   ├── ai/ · components/ · configuration/ · folders/ · forward/ · gateways/
│   │   ├── hosts/ · identities/ · localization/ · navigation/ · proxy/ · rdp/
│   │   ├── settings/ · sftp/ · shell/ · ssh/ · terminal/ · theme/ · vnc/
│   └── src/rust/                     # flutter_rust_bridge 自动生成桥接代码（禁止手改）
├── rust/
│   ├── src/
│   │   ├── api/                      # FRB 导出接口：ssh, terminal, desktop, vnc, proxy, docker, firewall, agent_ops, page, local_terminal
│   │   ├── terminal/                 # alacritty_terminal 状态机、流控与追踪
│   │   ├── desktop_worker/           # 三端独立远程桌面子进程与 IPC
│   │   ├── daemon/mcp/               # 本机命令入口、stdio 协议与连接管理
│   │   ├── rdp.rs · vnc.rs · proxy.rs · page.rs · docker_*.rs ...
│   ├── virtual_adapter/              # 独立 Rust crate：Windows/macOS/Linux 虚拟网卡与分域 DNS 助手
│   └── vendor/                       # 补丁版 IronRDP、vnc-rs 等本地依赖
├── test/                             # 分层单元测试与组件测试（含 test/support/ 替身）
├── integration_test/                 # 桌面端原生行为与渲染集成测试
├── assets/                           # 内置终端字体（Cascadia/JetBrains/NerdFont）、图标与更新器资源
├── docs/                             # 设计文档、使用指南、专题文档与样例截图（docs/images/）
├── scripts/                          # 虚拟网卡构建/验收等工程脚本
├── .github/workflows/                # ci.yaml · release.yaml · windows-updater-test.yaml
└── macos/ · windows/ · linux/        # 桌面平台宿主工程
```

---

## 8. 开源规范与 CI/CD

- **开源协议**：MIT
- **提交与分支规范**：遵循 Conventional Commits（`feat:`、`fix:`、`docs:`、`perf:`、`test:`、`chore:`）；Windows 测试分支约定为 `test/windows`。
- **代码质量与静态检查**：
  - Dart 启用 `package:flutter_lints/flutter.yaml` 与严格类型分析（`strict-casts`、`strict-inference`、`strict-raw-types`，配合单引号、显式返回类型、尾随逗号等规则，见 `analysis_options.yaml`）。
  - Rust 强制执行 `cargo fmt --check` 与 `cargo clippy -- -D warnings`。
  - 所有生成代码（`*.g.dart`、`lib/src/rust/`、`rust/src/frb_generated.rs`）通过工具链重新生成，禁止手工修改。
- **测试体系**：
  - `flutter test`：覆盖 Domain 解析/迁移/规则预览、Application 控制器、Infrastructure 仓库/加密存储与 Presentation 组件测试（依赖接口注入与 `test/support/in_memory_binding.dart` 隔离原生依赖）。
  - `integration_test/`：独立验证 macOS/Windows 真机窗口布局、本地终端、Keychain/SecretStore、RDP/VNC 原生渲染及工作进程。
  - `cargo test`：验证终端帧编码、SFTP 分块、Docker CLI/Compose 解析、防火墙解析、动态代理分流及 RFB/VNC 协议状态机。
- **GitHub Actions（`.github/workflows/`）**：
  - `ci.yaml`：PR 与主分支自动执行 `flutter analyze`、`flutter test`、`cargo fmt` / `cargo clippy` / `cargo test` 及三平台构建校验。
  - `release.yaml`：Tag 触发 macOS（`.dmg`）、Windows（`.zip`）、Linux（`.tar.gz`）三平台发布产物、虚拟网卡助手打包与 `checksums.txt` 生成。
  - `windows-updater-test.yaml`：Windows 自动更新器专项回归验证。

---

## 9. 演进现状与后续规划

| 阶段 | 已交付能力 |
| --- | --- |
| **v0.1 – v0.3** | 三平台桌面壳、Drift + SecretStore 加密保险库、Rust SSH/SFTP 与 `alacritty_terminal` 集成、嵌套分屏、SFTP 递归/并发/断点续传、服务状态/进程/端口/Docker 监控与容器终端/日志、SSH 与 Page 网关、RDP/VNC 远程桌面、AI 运维助手与 `.pagashell` 加密迁移 |
| **v0.4.0 – v0.4.9+** | 全局动态代理中心（多网关拖拽分流、热更新、系统代理串联、原生虚拟网卡 + 分域 DNS、Clash/v2rayN 导出）、端口转发中心、Linux 防火墙面板、终端底部常用指令与外观实时预览、本机终端（Unix PTY / Windows ConPTY）、RDP 磁盘映射与硬件加速、VNC macOS 屏幕共享（ARD）、Gemini API 与本地 MCP 服务、自定义快捷键工作区设置页，以及 16+ 常见 SSH 工具一键导入 |
| **当前开发版** | 远程端口转发（`-R`）、多级链式跳板机、SSH 密钥生成与免密部署、本机 SSH Agent 密钥选择与 SSH 登录 |
| **当前开发版 · 终端与安全** | asciicast v2 会话录制与回放、可选应用主密码（Argon2id）、Telnet |

### 已定架构决策

- [x] **名称与协议**：PagaShell · MIT License
- [x] **分发渠道**：GitHub Releases 提供 macOS / Windows / Linux 独立归档包与 `checksums.txt`（内置应用内更新与回滚机制）
- [x] **存储与隐私原则**：不做账号体系与云同步，所有数据与对话记录本机托管；跨设备通过 `.pagashell` 加密包或客户端导出导入迁移
