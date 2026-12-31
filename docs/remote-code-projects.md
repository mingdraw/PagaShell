# 远端代码开发与 PagaCode

从顶栏的代码图标打开「远端代码开发」标签，集中管理 Windows、macOS 和 Linux 主机上已登记的项目。检索、索引、文件修改与构建由项目所在主机上的 [PagaCode](https://github.com/mingdraw/PagaCode) 执行。PagaShell 根据项目保存的 SSH 服务配置，在使用项目时建立独立 SSH 通道并执行固定命令 `pagacode serve`，按需传递请求和结果。助手通过标准输入输出通信，无需先打开 SSH 终端，也无需远端监听端口、端口转发、本机挂载或项目副本。

「设置 → 实验性 → 远端代码开发」统一控制项目管理和[普通 SSH 终端工具](ai-agent.md#普通-ssh-终端工具)。开关默认开启，保留之前的 SSH 开发偏好。开启开关不会自动连接项目或授予代码读取权限。

**先确认数据边界。** 项目权限包括仅状态、目录和符号、允许代码片段。用户授予的内容可以到达本机客户端。使用内置 Agent 时，工具返回内容会发送到当前配置的模型服务。使用外部 harness 时，还要考虑该客户端的历史、日志和服务商。如果不允许源码离开堡垒机，请保留「仅状态」，并先确认状态数据也允许返回。若仅允许交互式终端，或禁止安装、执行助手，请先由管理方明确允许的接入方式。

## 快速开始

### 1. 在远端安装并登记目录

选择与远端操作系统和 CPU 架构相符的 `pagacode` 或 `pagacode.exe`。可在 [PagaCode 仓库](https://github.com/mingdraw/PagaCode) 使用 `cargo install --path . --locked` 构建安装，或通过获准渠道分发本机构建的对应平台包。非交互式 SSH 的 `PATH` 也必须能找到程序。不要把可执行文件放进可由项目补丁修改的目录。

在远端用和 SSH 连接相同的系统用户操作。以下示例按权限由低到高排列，选择符合项目策略的登记方式。

```text
pagacode --version
pagacode register demo "/srv/code/demo"
pagacode register web "/Users/dev/src/web" --view --sqlite
pagacode register api "D:\src\api" --code --write --fts
```

项目 ID、目录和权限由远端配置决定。`register` 拒绝覆盖同名项目。默认配置位于当前用户的 `~/.pagacode/projects.json`，Windows 位于 `%USERPROFILE%\.pagacode\projects.json`。可通过绝对路径环境变量 `PAGACODE_CONFIG` 指定。详细配置见 [PagaCode 安装与授权](https://github.com/mingdraw/PagaCode#权限与配置)。

#### Windows 主机

1. 请管理方按[微软安装说明](https://learn.microsoft.com/zh-cn/windows-server/administration/openssh/openssh_install_firstuse)确认 OpenSSH Server 已启用，账号获准打开普通 SSH 终端并执行非交互命令。仅有 RDP、仅允许 SFTP 或仅允许交互式终端时，需先由管理方提供获准的执行通道。
2. 将 `pagacode.exe` 所在的可信目录加入该 SSH 账号的 `PATH`，确保配置目录的 ACL 只允许该用户和可信管理员修改。以相同账号打开远端 PowerShell，按实际路径替换示例。下面按默认「仅状态」登记。

```powershell
Get-Service sshd
pagacode.exe --version
pagacode.exe register demo "C:\src\demo"
```

3. 从获准的客户端执行 `ssh -T user@host "pagacode --version"`，核对非交互登录也能找到助手。Windows OpenSSH 可使用其默认命令行或管理员[配置的 Shell](https://learn.microsoft.com/zh-cn/windows-server/administration/openssh/openssh-server-configuration)。登录脚本不能向标准输出写入欢迎语。PagaCode 项目工具不依赖 Bash、Python 或 WSL。
4. 在 PagaShell 中优先按 `demo` 连接。登记时可使用盘符路径，工具调用中的文件路径统一写成 `src/main.cpp` 等项目相对路径。编译器、Git 或语言服务器须安装在远端，配置中使用可信程序的绝对路径。

### 2. 在 PagaShell 连接项目

1. 确认「设置 → 实验性 → 远端代码开发」已开启。
2. 在「服务」中保存目标 SSH 服务及凭据。远端需允许独立的非交互执行通道。Mosh、Telnet、RDP、VNC 和本地终端不提供此通道。
3. 在设置中点击「打开远端代码开发」，点击顶栏代码图标，或在 Agent 输入框点击「+ → 管理项目」。三个入口会打开同一个工作区标签。选择「添加项目」，填入名称、SSH 服务、远端登记 ID 或已登记的绝对路径，选择允许返回的内容。使用 ID 可以避免在本机保存远端绝对路径。
4. 保存后点击「连接项目 → 查看项目」。页面显示远端系统、助手版本、索引模式、可用任务和语言。登记命令已经在远端建立首份索引，首次连接会复用它，后续由文件监听和增量扫描维护。按权限可查看文件、符号、正文、Git 差异和任务。
5. 切换标签保留草稿，关闭开发标签仍保留项目连接。「断开」会结束该项目当前的 SSH 和 MCP 连接。保存的项目仍可由客户端重新连接。要阻止后续连接，请移除项目或关闭实验开关。移除记录不会删除远端文件、索引或后台任务。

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

**外部客户端**　打开并解锁 PagaShell，在项目卡片点击「项目 MCP」。选择一种接入方式，预览后点击复制。预览和复制都不会建立 SSH 连接或改变项目权限。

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

重新加载客户端配置后，通过 `tools/list` 确认该项目的工具列表中有 `project_status` 即可，无需调用它。首次调用项目工具时按需建立独立 SSH 通道，首次信任主机指纹请在项目卡片点击「连接项目」。远端助手返回实际能力后，已初始化的客户端会收到工具列表变更通知。写入、回滚、启动或取消任务和语言查询仍需在 PagaShell 中逐次批准。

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
- `project_task_list` 在重连后可查询同一策略下的近期任务，`project_task_cancel` 请求取消指定任务。SSH 服务或操作系统可能在会话结束时终止子进程，此时重新查询会识别中断，不会自动重跑。工具只解析有限输出中的编译诊断、退出码和测试统计，默认不保留诊断原文。构建与语言服务以远端 SSH 用户权限运行，可以加载项目脚本、依赖或插件，仅批准可信项目。详细限制见 [PagaCode 协议](https://github.com/mingdraw/PagaCode/blob/main/docs/protocol.md)。

## 排查和开发验证

| 现象 | 检查点 |
| --- | --- |
| 无法启动助手 | 非交互 SSH 的 `PATH`、执行权限、是否允许 exec 通道、登录脚本是否向标准输出打印额外内容 |
| 项目尚未登记 | 登录用户、登记 ID、绝对目录与 `PAGACODE_CONFIG` 是否一致 |
| 授权失败或策略已变化 | 校对远端策略与本机选项，重新连接。不要改用更宽泛的终端工具 |
| 文件未返回 | 检查路径、忽略规则、凭据过滤、编码、2 MiB 文件上限及 `skipped`。敏感内容过滤可能误判，不能代替数据外发控制 |
| 缺少任务或 LSP 工具 | 检查本机执行选项、远端预设和语言映射、非交互式环境下的编译器路径 |
| MCP 命令启动失败 | 检查 PagaShell 已打开并解锁、实验开关已开启、项目仍存在，重新复制当前安装位置的配置。更新后请完全退出旧版并重新打开 |

在独立 PagaCode 仓库构建助手，用本地合成项目验证，不需要连接业务主机。下面的命令从 PagaShell 根目录执行。把 `PAGACODE_BIN` 和可选 `PAGACODE_CLANGD` 换成本机路径。

```sh
export PAGACODE_BIN=/absolute/path/to/PagaCode/target/debug/pagacode
export PAGACODE_CLANGD=/usr/bin/clangd
cargo test --manifest-path rust/Cargo.toml --locked pagacode -- --include-ignored
flutter test --no-pub test/application/code_projects_test.dart test/application/project_mcp_lifecycle_test.dart test/code_project_ui_test.dart
```

第一组使用本机回环 SSH 和真实助手。第二组覆盖 Drift、项目工具权限、内置 Agent、审批和界面。设置 `PAGACODE_BIN` 后额外启动真实助手进程，默认通过进程管道验证助手的 JSON Lines 协议。

以下命令在 macOS 上验证发布包的命令入口、进程内 Rust 服务、SSH 和真实助手。沿用上面的变量，每次运行都创建独立的空目录以隔离日常使用的工作区。Linux 可将应用和原生库路径替换为发布包内的可执行文件和 `.so` 文件。

```sh
flutter build macos --release --no-pub
app="$PWD/build/macos/Build/Products/Release/pagashell.app"
export PAGASHELL_TEST_NATIVE_LIBRARY="$app/Contents/Frameworks/rust_lib_pagashell.framework/rust_lib_pagashell"
PAGASHELL_DAEMON_DIR="$(mktemp -d /tmp/ps-mcp.XXXXXX)" \
  PAGASHELL_MCP_APP="$app/Contents/MacOS/pagashell" \
  flutter test --no-pub test/infrastructure/mcp_stdio_test.dart
flutter test --no-pub test/application/project_mcp_lifecycle_test.dart
```

测试在回环地址启动一次性 SSH 服务，生成临时主机密钥和凭据，并在连接时核验指纹。需要本机安装 Rust 工具链与 Git。测试使用合成项目，不读取已保存的 SSH 连接。只有设置 `PAGACODE_CLANGD` 时才会调用真实语言服务器。

要单独验证不依赖 Git 和编译器的项目操作，设置 `PAGACODE_BIN` 后运行以下用例。它按助手登记的绝对路径连接，覆盖中文目录、带空格的相对文件名、全文检索和逐次审批，并逐字节核对写入与回滚后的 CRLF 文件。Windows 本机执行时使用助手进程管道。在 macOS 或 Linux 上设置上面的原生库变量后，还会经过回环 SSH。

```sh
flutter test --no-pub test/application/project_mcp_lifecycle_test.dart --plain-name "registered Unicode directory"
```
