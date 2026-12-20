# 远端代码开发与 PagaCode

从顶栏的代码图标打开「远端代码开发」标签，集中管理 Windows、macOS 和 Linux 主机上已登记的项目。检索、索引、文件修改与构建由项目所在主机上的 [PagaCode](https://github.com/mingdraw/PagaCode) 执行。PagaShell 根据项目保存的 SSH 服务配置，在使用项目时建立独立 SSH 通道并执行固定命令 `pagacode serve`，按需传递请求和结果。助手通过标准输入输出通信，无需先打开 SSH 终端，也无需远端监听端口、端口转发、本机挂载或项目副本。

「设置 → 实验性 → 远端代码开发」统一控制项目管理和[普通 SSH 终端工具](ai-agent.md#普通-ssh-终端工具)。开关默认开启，保留之前的 SSH 开发偏好。开启开关不会自动连接项目、启用 MCP 或授予代码读取权限。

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
3. 从设置点击「打开远端代码开发」，或点击顶栏、Agent 输入框中的代码图标。三个入口会打开同一个工作区标签。选择「添加项目」，填入名称、SSH 服务、远端登记 ID 或已登记的绝对路径，选择允许返回的内容。使用 ID 可以避免在本机保存远端绝对路径。
4. 保存后点击「连接项目 → 查看项目」。页面显示远端系统、助手版本、索引模式、可用任务和语言。登记命令已经在远端建立首份索引，首次连接会复用它，后续由文件监听和增量扫描维护。按权限可查看文件、符号、正文、Git 差异和任务。
5. 切换标签保留草稿，关闭开发标签仍保留项目连接和已启动的项目 MCP。要结束访问，点击项目卡片的「断开」，或关闭实验开关以断开所有项目。退出应用后项目记录仍在，下次需手动连接。编辑记录会断开项目并作废旧令牌，移除记录不会删除远端文件、索引或后台任务。

| 本机选项 | 要求与作用 |
| --- | --- |
| 仅状态 | 默认。查看助手能力、任务状态、退出码和测试统计 |
| 目录和符号 | 远端至少为 `view`。可返回路径、大小、声明名称和位置，以及获准的 Git 状态 |
| 允许代码片段 | 远端必须为 `code`。可返回正文、检索摘要、差异和获准的诊断 |
| 允许补丁写入 | 还需远端 `writable: true`。每次应用、回滚均复核差异并在本机逐次审批 |
| 允许预设任务和语言服务器 | 仅提供远端预先登记的程序。启动、取消和 LSP 查询逐次审批，LSP 另需代码权限 |

请求超出远端允许的范围会被拒绝。连接失败时不会自动改用通用 SSH 工具。运维 MCP、普通终端和其他外部工具按各自的权限运行。需要单项目隔离时，只将对应项目的 MCP 配置交给 harness。

### 3. 选择开发入口

**内置 Agent**　在项目卡片点击「在 Agent 中引用」，或者从 Agent 输入框的代码图标选择。该操作新建临时对话并清空当前草稿。项目模式只向模型声明当前项目的工具，不能引用其他 SSH 终端。可以先问「查找订单服务的测试入口，先列路径和符号，再读取必要片段」。退出项目、切换模型服务或连接失效会清空临时上下文。PagaShell 不将这段对话保存到本机历史。退出对话会保留仍然有效的项目连接，外部 MCP 的开关独立控制。

**外部 harness**　点击项目卡片中的「项目 MCP」并手动启动。所有项目和运维 MCP 共用「设置 → AI」中的监听端口，默认地址为 `http://127.0.0.1:47321/mcp`。各项目通过专属 Bearer 令牌识别，拥有独立的会话和工具清单。无需启用运维 MCP。使用「复制令牌」后，在可信的客户端进程中设置配置指定的环境变量。令牌保存在凭据保险库，复制后请注意系统剪贴板历史。不要写入仓库、聊天消息或共享日志。

以 Codex 为例，用「复制 Codex 配置」复制该项目实际生成的 TOML。客户端名和环境变量名由本机项目标识生成，修改端口时保持不变。已使用旧版项目配置的客户端需要重新复制配置并按新的变量名提供凭据。详见 [Codex 配置参考](https://developers.openai.com/codex/config-reference/)。

```toml
[mcp_servers.pagacode_abcd1234]
url = "http://127.0.0.1:47321/mcp"
bearer_token_env_var = "PAGACODE_ABCD1234EFGH_TOKEN"
```

其他支持 Streamable HTTP 的客户端使用同一 URL 和 `Authorization: Bearer <项目令牌>`。初始化后通过 `tools/list` 获取当前能力。每个项目独立启停，停止运维 MCP 不会同时停止项目。最后一份授权停止后释放监听端口。

多个客户端使用同一个项目令牌时，各自保存初始化响应中的 `MCP-Session-Id`，并在后续调用时带上它。向同一地址发送带该标识的 `DELETE` 会结束对应会话，取消它尚在排队和待审批的项目操作，保留其他客户端的会话。关闭一个客户端不会撤销项目令牌。对已经发往远端的操作，请核对实际执行结果。

修改统一端口会断开旧 MCP 会话，待审批的项目请求失效。请更新各客户端的 URL 并重新初始化。SSH 断开、替换连接、关闭实验开关或退出应用会撤销相应的项目授权。重置令牌会停止对应项目的 MCP，需重新启动并更新客户端凭据。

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
| 端口冲突 | 在「设置 → AI」修改统一监听端口。成功后更新所有客户端地址并重连，令牌不变。新端口绑定失败时原有监听继续工作 |

在独立 PagaCode 仓库构建助手，用本地合成项目验证，不需要连接业务主机。下面的命令从 PagaShell 根目录执行。把 `PAGACODE_BIN` 和可选 `PAGACODE_CLANGD` 换成本机路径。

```sh
export PAGACODE_BIN=/absolute/path/to/PagaCode/target/debug/pagacode
export PAGACODE_CLANGD=/usr/bin/clangd
cargo test --manifest-path rust/Cargo.toml --locked pagacode -- --include-ignored
flutter test --no-pub test/application/code_projects_test.dart test/application/project_mcp_lifecycle_test.dart test/code_project_ui_test.dart
```

第一组使用本机回环 SSH 和真实助手。第二组覆盖 Drift、项目工具权限、内置 Agent、HTTP MCP、审批和界面。设置 `PAGACODE_BIN` 后额外启动真实助手进程，默认使用进程管道验证 HTTP 与 JSON Lines 合约。

在 macOS 或 Linux 还可以用同一组 HTTP 请求贯通 Flutter、原生绑定、SSH 和助手。沿用上面的变量，在 PagaShell 根目录执行以下命令。Linux 将后缀 `.dylib` 改为 `.so`。

```sh
cargo build --lib --manifest-path rust/Cargo.toml --locked
export PAGASHELL_TEST_NATIVE_LIBRARY="$PWD/rust/target/debug/librust_lib_pagashell.dylib"
flutter test --no-pub test/application/project_mcp_lifecycle_test.dart
```

测试在回环地址启动一次性 SSH 服务，生成临时主机密钥和凭据，并在连接时核验指纹。需要本机安装 Rust 工具链与 Git。测试使用合成项目，不读取已保存的 SSH 连接。只有设置 `PAGACODE_CLANGD` 时才会调用真实语言服务器。

要单独验证不依赖 Git 和编译器的项目操作，设置 `PAGACODE_BIN` 后运行以下用例。它按助手登记的绝对路径连接，覆盖中文目录、带空格的相对文件名、全文检索和逐次审批，并逐字节核对写入与回滚后的 CRLF 文件。Windows 本机执行时使用助手进程管道。在 macOS 或 Linux 上设置上面的原生库变量后，还会经过回环 SSH。

```sh
flutter test --no-pub test/application/project_mcp_lifecycle_test.dart --plain-name "registered Unicode directory"
```
