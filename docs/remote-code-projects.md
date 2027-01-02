# 远端代码开发与 PagaCode

从顶栏代码图标打开「远端代码开发」，管理 Windows、macOS 和 Linux 上已登记的项目。检索、索引、文件修改与构建在开发机上的 [PagaCode](https://github.com/mingdraw/PagaCode) 中执行。一个节点可以绑定多个项目。项目各有独立权限、连接和审批，使用时无需挂载目录或复制工作区。

| 网络条件 | 建议选项 | 开发机要求 |
| --- | --- | --- |
| 局域网或 VPN 互通 | 直连 | 可访问节点的 TCP 端口，默认 `9443` |
| 单台机器只能向外连 | PagaGateway 中转 → 单机反连 | 可访问 Page Server，无需入站端口或另装 Go Client |
| 一个内网跳板可达多台机器 | PagaGateway 中转 → 经内网跳板转发 | 跳板上的 Page Client 可访问每台节点的端口 |
| 只能经现有 SSH 跳板访问 | 直连 → 选择 SSH 网关 | 跳板允许 TCP 转发，开发机无需 SSH 服务 |
| 已使用 SSH 且希望按需运行助手 | SSH 服务 | 非交互登录可执行 `pagacode serve`，无需启动节点 |

「设置 → 实验性 → 远端代码开发」统一控制项目管理和[普通 SSH 终端工具](ai-agent.md#普通-ssh-终端工具)。开关默认开启，保留之前的 SSH 开发偏好。开启开关不会自动连接项目或授予代码读取权限。

**先确认数据边界。** 项目权限包括仅状态、目录和符号、允许代码片段。用户授予的内容可以到达本机客户端。使用内置 Agent 时，工具返回内容会发送到当前配置的模型服务。使用外部 harness 时，还要考虑该客户端的历史、日志和服务商。如果不允许源码离开堡垒机，请保留「仅状态」，并先确认状态数据也允许返回。若仅允许交互式终端，或禁止安装、执行助手，请先由管理方明确允许的接入方式。

## 快速开始

### 1. 在远端安装并登记目录

节点需要 PagaCode 0.2.0 或更新版本。可在 [PagaCode 仓库](https://github.com/mingdraw/PagaCode) 使用 `cargo install --path . --locked` 构建安装，或使用适合开发机系统和架构的程序。请把程序放在项目目录外的可信位置。

用实际运行助手的系统用户操作。以下示例按权限由低到高排列，选择符合项目策略的登记方式。

```text
pagacode --version
pagacode register demo "/srv/code/demo"
pagacode register web "/Users/dev/src/web" --view --sqlite
pagacode register api "D:\src\api" --code --write --fts
```

项目 ID、目录和权限由远端配置决定。`register` 拒绝覆盖同名项目。默认配置位于当前用户的 `~/.pagacode/projects.json`，Windows 位于 `%USERPROFILE%\.pagacode\projects.json`。可通过绝对路径环境变量 `PAGACODE_CONFIG` 指定。详细配置见 [PagaCode 安装与授权](https://github.com/mingdraw/PagaCode#权限与配置)。

#### 在 Windows 普通用户会话中直连

在 PowerShell 中执行以下命令。若已经登记对应项目，跳过首行。Windows 节点不需要 `ssh enable`、管理员权限、WSL 或 Python。

```powershell
.\pagacode.exe register demo "C:\src\demo" --code
.\pagacode.exe daemon init
.\pagacode.exe daemon start
```

Linux 和 macOS 使用同样的子命令，将程序名改为 `pagacode`。默认监听 `0.0.0.0:9443`，也可指定 `--listen 192.168.1.50:9443` 绑定局域网地址。只允许可信来源访问。启动命令不改动系统防火墙。关闭终端或断开 RDP 后，节点可在该用户的登录会话中继续运行。注销、重启、睡眠或系统回收已断开的会话都会影响可用性。

#### 在 PagaGateway 后使用节点

先在 [PagaGateway Server](https://github.com/mingdraw/PagaGateway#接入-pagacode-远端开发) 为开发机或内网跳板分配独立的 Client ID、`client_token` 和 `access_token`。推荐启用 Page TLS。

**单机反连**。使用以下初始化命令替代直连的 `daemon init`，替换服务器、Client ID 和 Page Server 的实际证书指纹，按提示输入 `client_token`。

```sh
pagacode daemon init --relay relay.example.com:7443 --client-id win-office --relay-fingerprint SHA256:SERVER_SHA256
pagacode daemon start
pagacode daemon status
```

只配置 `--relay` 时开发机无监听端口。`status` 的 Relay 状态应为 `online`，Server 的 `pagagateway server clients` 能看到 `pagacode-` 开头的版本。单机反连只接受 `pagacode.page:9443`，无需为其配置 DNS。若还需要直连，可在同一次初始化中加 `--listen IP:9443`。

**内网跳板转发**。开发机按直连方式启动。跳板运行 `pagagateway client`，将 `10.0.0.50:9443` 或批准的网段加入 `allowed_targets`。在 PagaShell 选择「经内网跳板转发」，填开发机内网地址和端口。跳板和节点同机时也可只允许 `127.0.0.1:9443` 并让节点监听回环。

两种模式均在 PagaShell 的 **Page 网关** 中填写 Server、Client ID、Server 指纹和 `access_token`。网关指纹留空即使用明文 Page TCP，网关凭据会明文传输。节点本身始终使用 TLS 1.3。网关不可用、凭据错误或目标被拒绝时连接失败，不会改走直连。

#### 沿用已保存的 SSH 服务

已有项目自动沿用原 SSH 服务和项目 ID。检查 `ssh -T user@host "pagacode --version"` 可用，确保非交互式 SSH 的 `PATH` 能找到助手，登录脚本不向标准输出写入欢迎语。该模式无需运行 `daemon init`。Windows 可使用已有的 OpenSSH Server。

### 2. 在 PagaShell 连接项目

1. 确认「设置 → 实验性 → 远端代码开发」已开启。
2. 打开「远端代码开发 → 添加节点」。可粘贴 `daemon init` 摘要填写参数，再补充开发机真实地址或选择 Page 网关。也可手填，节点令牌使用 `Access Token` 行中仅显示一次的 `pc_…`。令牌存入保险库。请勿分享摘要，使用后清除剪贴板内容。
3. 选择「添加项目」，选用已保存节点或新建节点，也可选「SSH 服务」。填写项目名称、远端登记 ID 或绝对目录。用 ID 可以避免在本机保存绝对路径。工具中的文件路径统一使用 `src/main.cpp` 等相对路径。
4. 点击「连接项目」。首次核验时对照开发机 `pagacode daemon status` 显示的指纹。粘贴摘要不会自动信任证书。SSH 跳板还需独立核验 SSH 主机密钥。连接后可查看系统、版本、索引、任务和项目工具。
5. 关闭标签会保留项目连接。「断开」会结束该项目当前的传输和 MCP 连接。要阻止后续连接，请移除项目或关闭实验开关。移除本机记录不会删除远端文件、索引或后台任务。

在「PagaCode 节点」视图，可点击盾牌按钮「测试连接并核验证书」。这一步检查网络、网关和节点证书，无需绑定项目，也不会发送节点令牌。令牌与项目权限在连接项目时验证。

编辑节点会断开关联的所有项目。访问令牌留空保留原值。轮换请在开发机执行 `pagacode daemon rotate-token`，再更新节点。先移除或改绑关联项目才能删除节点，删除时一并擦除保险库内的令牌。开发机上的进程可用 `daemon stop` 和 `daemon restart` 管理。

| 本机选项 | 要求与作用 |
| --- | --- |
| 仅状态 | 默认。查看助手能力、任务状态、退出码和测试统计 |
| 目录和符号 | 远端至少为 `view`。可返回路径、大小、声明名称和位置，以及获准的 Git 状态 |
| 允许代码片段 | 远端必须为 `code`。可返回正文、检索摘要、差异和获准的诊断 |
| 允许补丁写入 | 还需远端 `writable: true`。每次应用、回滚均复核差异并在本机逐次审批 |
| 允许预设任务和语言服务器 | 仅提供远端预先登记的程序。启动、取消和 LSP 查询逐次审批，LSP 另需代码权限 |

请求超出远端允许的范围会被拒绝。连接失败时不会自动改用通用 SSH 工具。每个项目命令只提供该项目的工具。MCP 和普通终端按各自的权限运行。同一系统账号下的其他程序也能启动命令，请只为已保存的项目选择必要的访问权限。

### 3. 选择开发入口

**内置 Agent**　在 Agent 输入框输入 `@` 或点击「+」，从「远端项目」中选择已保存的项目。可按项目名、目录、登记 ID 或主机地址搜索。也可以在项目卡片点击「在 Agent 中引用」。

确认后会新建临时对话。用 `@` 选择项目且没有绑定会话时，保留查询以外的草稿文字。其他入口或已绑定会话的草稿会在确认后清空。取消则保留原草稿。项目模式只向模型声明当前项目的工具，不能引用其他 SSH 终端。可以先问「查找订单服务的测试入口，先列路径和符号，再读取必要片段」。退出项目、切换模型服务或连接失效会清空临时上下文。PagaShell 不将这段对话保存到本机历史。退出对话会保留仍然有效的项目连接。

**外部客户端**　打开并解锁 PagaShell，在项目卡片点击「项目 MCP」。选择一种接入方式，预览后点击复制。配置只引用本机项目 ID，不包含节点令牌。预览和复制不会建立连接或改变项目权限。

- **MCP JSON（默认）**　点击「复制配置」，将当前项目的条目合并到客户端的 `mcpServers` 中。升级时只替换该项目的旧条目，移除其中的旧 URL 和令牌环境变量配置。
- **安装提示词**　点击「复制提示词」，粘贴到支持本机 MCP 的 AI 工具对话中。提示词附带同一份 JSON，要求客户端只配置当前项目，保留其他服务、项目权限和审批设置。

以下是 macOS 上的示例。请使用预览中的服务名、应用路径和完整参数。`--mcp-stdio` 后的本机项目 ID 用于选择已保存的项目，省略它会进入运维 MCP。无需填写远端路径或 SSH 凭据。

```json
{
  "mcpServers": {
    "pagacode_abcd1234": {
      "type": "stdio",
      "command": "/Applications/PagaShell.app/Contents/MacOS/pagashell",
      "args": ["--mcp-stdio", "abcd1234EFGH5678IJKL90"]
    }
  }
}
```

重新加载客户端配置后，通过 `tools/list` 确认项目工具列表中有 `project_status` 即可。首次调用时按需建立所选通道。后台 MCP 只接受已信任的身份，请先在项目卡片核验指纹。远端助手返回实际能力后，已初始化的客户端会收到工具列表变更通知。写入、回滚、启动或取消任务和语言查询仍需在 PagaShell 中逐次批准。

每个命令进程对应一个客户端连接。结束进程或关闭标准输入会取消这个连接尚在排队和待审批的操作。客户端也可用 `notifications/cancelled` 取消单次请求。其他客户端可以继续工作。对已经发往远端的操作，请核对实际执行结果。

编辑项目会结束旧连接。使用原项目 ID 重连时，客户端受新权限约束。移除项目后旧 ID 失效，重新添加项目需要重新复制配置。关闭实验开关或完全退出应用会结束所有项目连接。

## 以较少上下文完成一次改动

工具名都以 `project_` 开头，下面的 JSON 是各个工具的 `arguments`。文件路径相对于登记根目录，统一使用 `/`。行号和 UTF-16 列号从 1 开始。

| 顺序 | 工具 | 参数示例 |
| --- | --- | --- |
| 1 | `project_status` | `{}` |
| 2 | `project_search` | `{"kind":"symbol","query":"calculate","glob":"**/*.java","limit":8}` |
| 3 | `project_read` | `{"files":[{"path":"src/Price.java","symbol":"calculate"}]}` |
| 4 | `project_preview` | `{"files":[{"path":"src/Price.java","expected_sha256":"<步骤 3 返回的 SHA-256>","edits":[{"old_text":"return amount;","new_text":"return amount.stripTrailingZeros();"}]}]}` |
| 5 | `project_apply` | `{"change_id":"<预览返回的 ID>"}` |
| 6 | `project_task_start` | `{"name":"test"}` |
| 7 | `project_task_status` | `{"task_id":"<启动时返回的 ID>"}` |
| 8 | `project_git_diff` | `{"path":"src/Price.java"}` |

- 查询范围可使用 `file`、`symbol`、`text`。分页传回 `revision` 和 `offset`，`offset` 取上次的 `next_offset`。若提供 `next_path`，把它作为 `start_path` 一起传回。遇到 `stale_cursor` 重新检索。上次的 `result_sha256` 可作为 `if_result_sha256`，在结果未变时省掉重复的命中列表。
- 单批最多 12 个文件范围，`start_line`、`max_lines`、`start_column` 支持按需读取。过长会返回 `next_start_line` 和可选的 `next_column`。重查相同片段可传 `if_sha256`。PagaShell 仅在当前连接内保存最近 12 份小片段，每次命中也会远端复核哈希。显式条件读取可以让模型只收到 `unchanged` 标记。
- `project_refresh` 用于强制重建索引。日常由助手监听更新，监听器不可用时按需重扫。登记摘要会识别常见源码、配置和文档语言。支持语法解析的语言建立符号、引用和调用关系，其他语言保留文件和正文索引。`memory` 不落索引，`sqlite` 复用文件与符号信息，`fts` 额外启用 SQLite FTS5 三字符索引。FTS 数据仍需按源码同级保护。大仓库遇到 `incomplete` 时检查游标及跳过数量，必要时按子模块登记。
- 预览不写盘。精确替换默认期望一次命中，多处替换须注明 `expected_count`。`project_apply` 在审批后复核原文。多文件部分失败时先核对 `files`、`count`、`error` 和 `failed_path`。`project_rollback` 使用同一 `change_id`，仅能在原连接存活且文件版本仍匹配时反向恢复。预览最多保留 4 份、10 分钟，已应用记录最多 8 份、1 小时。审批两分钟未处理会失效。连接中断后请先核实远端实际状态。
- `project_git_status` 返回文件和 Git 两位状态。`project_git_diff` 默认查看未暂存差异，`staged: true` 查看已暂存差异。需登记普通 Git 仓库根目录，并在配置中提供可信 Git 程序的绝对路径。
- `project_lsp` 支持 `definition`、`references`、`hover`、`diagnostic`。例如 `{"method":"hover","path":"src/main.c","line":2,"column":24}`。诊断需要服务器支持拉取式诊断。
- `project_task_list` 在重连后可查询同一策略下的近期任务，`project_task_cancel` 请求取消指定任务。系统可能在会话结束时终止子进程，重新查询会识别中断，不会自动重跑。工具只解析有限输出中的编译诊断、退出码和测试统计，默认不保留诊断原文。构建与语言服务以助手运行账号的权限执行，可以加载项目脚本、依赖或插件，仅批准可信项目。详细限制见 [PagaCode 协议](https://github.com/mingdraw/PagaCode/blob/main/docs/protocol.md)。

## 排查和开发验证

| 现象 | 检查点 |
| --- | --- |
| 无法连接节点 | 检查 `daemon status`、监听地址、路由和入站策略。`0.0.0.0` 不能作为连接地址 |
| 证书变化 | 暂停连接。独立核实换证或重装原因后，在「设置 → 可信主机 → PAGACODE」移除旧记录，再通过项目重新确认 |
| 鉴权失败 | 检查 Page 的 `access_token`、Client 端 `client_token`、节点 `pc_…` 令牌是否混填 |
| Page 离线或拒绝目标 | 查看 `server clients`，检查反连与转发模式、Client ID、Server 指纹和跳板的 `allowed_targets` |
| SSH 无法启动助手 | 非交互 SSH 的 `PATH`、执行权限、是否允许 exec 通道、登录脚本是否向标准输出打印额外内容 |
| 项目尚未登记 | 登录用户、登记 ID、绝对目录与 `PAGACODE_CONFIG` 是否一致 |
| 授权失败或策略已变化 | 校对远端策略与本机选项，重新连接。不要改用更宽泛的终端工具 |
| 文件未返回 | 检查路径、忽略规则、凭据过滤、编码、2 MiB 文件上限及 `skipped`。敏感内容过滤可能误判，不能代替数据外发控制 |
| 缺少任务或 LSP 工具 | 检查本机执行选项、远端预设和语言映射、非交互式环境下的编译器路径 |
| MCP 命令启动失败 | 检查 PagaShell 已打开并解锁、实验开关已开启、项目仍存在，重新复制当前安装位置的配置。更新后请完全退出旧版并重新打开 |

### 节点模式验证范围

2027-01-02 使用 PagaCode 0.2.0、PagaGateway 和临时项目验证。所有连接均在隔离的回环网络中建立，未连接业务网关。

| 环境 | 实际验证 |
| --- | --- |
| macOS ARM64 | 四条节点链路、传统 SSH、打包后的本机 MCP 命令、桌面与外部客户端分别审批写入及回滚 |
| Linux x64 GNU | QEMU 内以普通用户运行 PagaShell Rust 引擎、PagaCode 和 PagaGateway。11 项节点用例全部通过，含四条链路、证书变更拦截、心跳及网关重启恢复。未启动 Flutter 桌面 |
| Windows x64 | PagaCode 交叉构建与 Rust 引擎编译检查通过。还需在 Windows 实机验证 NTFS 权限、断开 RDP 后重连和实际入站策略 |

### 复验命令

在 PagaCode 仓库运行 `cargo build --locked`，在 PagaGateway 仓库运行 `go build -o pagagateway ./cmd/pagagateway`。下面的命令从 PagaShell 根目录执行。将环境变量替换为可执行文件的绝对路径。`PAGACODE_CLANGD` 可选。

```sh
export PAGACODE_BIN=/absolute/path/to/PagaCode/target/debug/pagacode
export PAGAGATEWAY_BIN=/absolute/path/to/PagaGateway/pagagateway
export PAGACODE_CLANGD=/usr/bin/clangd
cargo test --manifest-path rust/Cargo.toml --locked pagacode -- --include-ignored
flutter test --no-pub test/application/code_node_test.dart test/application/code_projects_test.dart test/application/project_mcp_lifecycle_test.dart test/code_project_ui_test.dart
```

Rust 用例在回环地址验证节点直连、SSH 跳板、Page 单机反连与内网转发，覆盖证书核验、令牌撤销、保活与网关重启。只运行节点相关用例可把过滤词改为 `daemon::native_pagacode`。Flutter 用例覆盖 Drift、保险库、项目工具权限、内置 Agent、审批和小窗口界面。设置 `PAGACODE_BIN` 后还会通过进程管道验证传统 JSON Lines 协议。

在 macOS 上可进一步验证 Flutter、Rust 与真实节点之间的通信。此用例创建临时目录并启动仅限回环地址的节点，核验证书后执行文件读取、补丁审批、写入和逐字节回滚。

```sh
cargo build --manifest-path rust/Cargo.toml --locked --lib
PAGASHELL_DAEMON_DIR="$(mktemp -d /tmp/ps-node.XXXXXX)" \
  PAGASHELL_TEST_NATIVE_LIBRARY="$PWD/rust/target/debug/librust_lib_pagashell.dylib" \
  flutter test --no-pub test/infrastructure/code_node_native_test.dart
```

以下命令在 macOS 上验证发布包的命令入口、进程内 Rust 服务、SSH 和真实助手。沿用上面的变量，每次运行都创建独立的空目录以隔离日常使用的工作区。Linux 可将应用和原生库路径替换为发布包内的可执行文件和 `.so` 文件。

```sh
flutter build macos --release --no-pub
app="$PWD/build/macos/Build/Products/Release/pagashell.app"
export PAGASHELL_TEST_NATIVE_LIBRARY="$app/Contents/Frameworks/rust_lib_pagashell.framework/rust_lib_pagashell"
PAGASHELL_DAEMON_DIR="$(mktemp -d /tmp/ps-node-mcp.XXXXXX)" \
  PAGASHELL_MCP_APP="$app/Contents/MacOS/pagashell" \
  flutter test --no-pub test/infrastructure/code_node_native_test.dart
PAGASHELL_DAEMON_DIR="$(mktemp -d /tmp/ps-mcp.XXXXXX)" \
  PAGASHELL_MCP_APP="$app/Contents/MacOS/pagashell" \
  flutter test --no-pub test/infrastructure/mcp_stdio_test.dart
flutter test --no-pub test/application/project_mcp_lifecycle_test.dart
```

设置 `PAGASHELL_MCP_APP` 后，节点测试还会断开桌面项目，通过打包后的 `--mcp-stdio` 单独连接并重复审批、写入和回滚，再验证更新节点凭据会关闭外部进程。SSH 测试在回环地址启动一次性 SSH 服务，生成临时主机密钥和凭据，并在连接时核验指纹。需要本机安装 Rust 工具链与 Git。测试使用合成项目，不读取已保存的 SSH 连接。只有设置 `PAGACODE_CLANGD` 时才会调用真实语言服务器。

要单独验证不依赖 Git 和编译器的项目操作，设置 `PAGACODE_BIN` 后运行以下用例。它按助手登记的绝对路径连接，覆盖中文目录、带空格的相对文件名、全文检索和逐次审批，并逐字节核对写入与回滚后的 CRLF 文件。Windows 本机执行时使用助手进程管道。在 macOS 或 Linux 上设置上面的原生库变量后，还会经过回环 SSH。

```sh
flutter test --no-pub test/application/project_mcp_lifecycle_test.dart --plain-name "registered Unicode directory"
```
