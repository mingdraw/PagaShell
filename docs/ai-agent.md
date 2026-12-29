# Agent 使用指南

Agent 可以巡检已连接的 SSH 服务器、后台执行命令，以及审阅、应用和回滚配置。开始使用前，需要配置自己的模型 API。

[返回使用指南](user-guide.md#agent)

## 选择模式

打开「设置 → 通用 → 外观与语言 → 模式」。默认的 **标准模式** 把 Agent 放在工作区右侧。选中 **AI 模式** 后，左侧显示对话列表，中间显示当前对话。两种模式共用同一个 Agent，切换模式保留当前草稿、审批、排队消息和连接。

- 打开 AI 模式时默认恢复上次查看的对话。首次使用或该记录已删除时，打开最近更新的对话。没有历史记录时显示欢迎页。已有草稿、当前对话或正在进行的请求会保留。点「新对话」可从空白页开始。
- 在欢迎页点击「服务器巡检」「日志分析」或「性能排查」，会把示例问题填入输入框。已有草稿时，问题会追加到末尾，确认后再点「发送」。对话区较窄时，「思考强度」和「发送」只显示图标，鼠标悬停可查看说明。
- 左侧「对话」按今天、昨天和更早分组，可搜索标题或模型。点对话右侧「…」可以重命名或删除。左侧「资源」提供服务、凭证和网关。直接把服务拖进输入区即可建立引用，需要核验主机指纹时会显示确认页。
- AI 模式的新对话收到首轮答复后，会使用本轮模型额外请求一次短标题，可能产生用量。仅附上首问的前 800 个字符，不附带终端输出、工具调用或回答。命名失败时保留首问摘要。后续消息不会改写标题，手动命名优先。标准模式、旧对话及远端项目临时对话不会触发此请求。
- 顶栏左右两端的分栏图标分别控制左侧导航和右侧工作区。拖动分隔线可调宽，收起工作区会保留连接。窗口较窄时，工作区滑入后覆盖对话，再次点右上角图标即可返回。开启系统的「减少动态效果」后，分栏会直接切换。
- 右侧只显示连接标签。没有活动连接时，可搜索服务、输入 `user@host:port` 临时连接，或在「最近连接」中按协议筛选。没有连接记录时，列表会显示已保存的服务。
- 没有管理标签时，顶栏显示当前对话标题。打开管理页后，顶栏左起第一个标签是「对话」图标，点击即可回到聊天，保留已打开的管理页和连接。此时标题悬浮在聊天区左上角，向上滚动的消息在标题下方逐渐淡出。点击标题旁的箭头可重命名或新建对话。
- 顶部管理标签和右侧连接标签可分别拖动排序。右键菜单中的「关闭右侧标签」「关闭其他标签」「关闭全部标签」只作用于所在的标签栏。标签较多时，可用滚轮或左右箭头浏览，也可从下拉列表直接切换。
- 在对话页展开右侧工作区后，macOS 上可用 `⌘W` 关闭当前连接标签。终端分屏时先关闭选中的窗格。RDP 和 VNC 会把按键传给远端。收起右栏后，`⌘W` 不会关闭后台连接。
- 在 macOS 上，按 `⌘W` 与点击当前工具标签的关闭按钮效果相同。关闭后优先选中右侧相邻的工具，右侧没有工具时选中左侧相邻的工具。关闭后台标签不会切换页面。关闭最后一个工具标签后恢复进入工具页前的视图，回到聊天页时左栏也会切回「对话」。
- 工具页和对话共用左栏，切换页面会保留栏宽和搜索内容。打开端口转发或 X11 转发时，左栏自动切到「资源」，可拖入 SSH 服务。打开动态代理时也会切到「资源」，可拖入网关。已收起的左栏会临时展开，返回聊天后恢复收起。其他工具保留当前选择。单独切换左栏的「对话」和「资源」不会离开当前工具页。点击顶栏「对话」图标会切回对话列表，在聊天页再次点击也有效。
- 打开终端后点击「引用到对话」，或在输入框通过 `@` 选择会话。引用仍然有效时，回复下方会按连接能力提供「查看终端」「查看文件」「查看监控」等入口。连接已替换或重新打开历史后，点击「重新引用会话」手动选择目标。
- 切换模式不会切换对话。AI 模式下，有请求正在进行时，新建或切到另一条对话前会提示停止当前请求并取消排队消息。

## 配置模型

1. 打开「设置 → AI」。标准模式也可从右侧助手的「AI 设置」进入。AI 模式下尚未配置模型时，可直接点击对话区的「配置 AI 模型」。
2. 选择「API 协议」：OpenAI Chat Completions、OpenAI Responses、Anthropic Messages 或 Gemini。填写服务商的「API 地址」和 API Key；远程地址使用 HTTPS，本机接口可使用 HTTP。
3. 填写「默认模型 ID」，或点击模型字段旁的刷新按钮获取列表、再选择模型。获取列表失败时仍可手动填写。
4. 点击「测试连接」，成功后保存。测试只用当前填写的配置，不保存配置或聊天记录。编辑同一 Gemini 服务时，可将 API Key 留空以继续使用已保存的 Key；切换协议或 Gemini 地址时请填写该服务的 Key。

使用 Gemini 兼容网关时，填写网关给出的版本路径，例如 `https://gateway.example.com/gemini/v1beta`，并按网关要求选择 `x-goog-api-key` 或 `Authorization: Bearer`。应用通过填写的地址访问网关，不预填任何官方地址或模型。模型 ID 使用网关提供的名称。

## 引用会话、远端项目和发送消息

- 在输入框输入 `@`，或点击「+」，从「会话」列表选择已打开的连接。一次可引用多个会话，引用成功后名称会高亮。
- 开启远端代码开发后，输入 `@` 和点击「+」都能看到「远端项目」。可按项目名、登记 ID、目录或主机地址搜索。点击「管理项目」可添加或编辑项目。
- 选择项目需要确认。通过 `@` 选择时，如果草稿没有绑定会话，确认后只移除当前查询，将其余文字带入临时项目对话。已绑定会话的草稿会在确认后清空。取消切换会保留草稿和引用。
- 按 `Esc` 关闭候选后，可以继续编辑本次 `@` 查询。点击「+」或输入新的 `@` 会再次打开候选。
- 若只想分享一段终端文字，可在终端选中内容后右键选择「引用选区到 Agent」。选区会添加到草稿，你可以编辑后再发送。
- 直接按 `Enter` 发送，按 `Shift+Enter` 换行。前一条消息还在执行时，后续消息会排队。
- 引用 SSH 会话后，Agent 会将该会话的相关信息发送给你配置的 API。是否附上近期终端输出取决于下方的 SSH 设置。引用 RDP 或 VNC 时只附带会话信息。查看画面或发送键鼠输入需要[另行授权](#rdp-和-vnc-桌面排障)。

## 选择 SSH 命令的执行位置

「设置 → AI」中的「Agent 在当前 SSH 会话中执行命令」只控制内置 Agent。首次使用时默认开启，升级后保留已保存的选择。

| 开关 | 执行命令 | 读取输出 |
|---|---|---|
| 开启 | 复用目标服务的 SSH 终端，优先使用当前匹配的窗格。尚未连接时自动打开终端。命令沿用该终端的工作目录和环境。 | 读取目标终端的屏幕和近期滚动记录，可能包含你手动执行的命令。屏幕停止变化不能证明命令成功。 |
| 关闭 | 复用 SSH 连接或建立后台连接，单独执行命令，无需打开终端标签。请使用绝对路径。 | 只读取对应连接最近一次后台命令的脱敏结果。没有结果时返回不可用，已有终端的屏幕内容不会被读取。 |

Agent 可以查找并打开已保存的服务，也可以从资源栏拖入服务。请明确指定目标服务。后台连接只接受已信任的主机指纹。

运维 MCP 始终通过后台 SSH 通道执行命令和读取结果。`connect_host` 和 `open_service` 连接普通 SSH 或使用其文件传输能力时，不打开标签，也不切换当前窗格。`exec_ssh_command` 和兼容命令 `send_terminal_command` 可用 `host_id` 自动连接，或用 `session_id` 复用已有连接。命令使用独立的执行通道，请使用绝对路径。`read_terminal_output` 只返回该连接上最近一次 MCP 后台命令的脱敏结果，不读取交互终端或 Agent 的输出。切换 Agent 开关不会断开 MCP 连接。

开关不改变审批权限。切换时会取消正在使用原执行方式的 Agent 请求，已经发到终端的命令仍需在终端处理。固定巡检、文件操作和远端项目工具继续使用各自的专用通道。

## 命令权限

| 模式 | 行为 |
|---|---|
| 请求批准（默认） | 固定巡检可自动读取。后台命令、终端输入、提权文件读取和配置修改需要确认。 |
| 只读自动 | 本地规则认可的检查及非交互提权读取可直接执行。本地无法判断的命令交给当前模型复核，确认只读后按照 SSH 开关执行。变更仍需确认。 |
| 完全访问 | 在只读自动基础上，还可直接执行本地白名单中的只读命令建议。启用前会提示确认。配置修改和其他命令仍需确认。 |

内置 Agent 会先在本机检查整条命令，包括参数、管道和串联操作。开启「只读自动」或「完全访问」后，下列巡检可直接执行，无需额外调用模型。选择「请求批准」时，卡片显示「只读检查」，仍由你决定是否执行。

| 巡检项目 | 示例 |
|---|---|
| 列出失败的服务和其他单元 | `systemctl --failed --no-legend` |
| 查看本次启动的最近 20 条错误日志 | `journalctl -p err -b -n 20 --no-pager` |
| 查询多个进程的内存和运行时间 | `ps -o pid,ppid,rss,etime,comm -p 123,456` |
| 查看 Docker 磁盘占用 | `docker system df` |

要让本地规则直接认出日志查询，请指定服务、内核或优先级，并用 `-n` 或 `--lines` 限制在 500 行以内。查询进程时可指定 `pid`、`rss`、`comm` 等列，避免输出可能含有凭据的完整命令行和环境变量。

本地无法判断的命令都会交给当前模型单独复核，包括未收录的程序、新参数和复杂管道，例如 `du -sh /srv/* 2>/dev/null | sort -hr | head -n 5`。模型需要判断整条命令，只有明确返回 `READ_ONLY` 时，Agent 才会自动执行原命令，卡片显示「模型复核只读」。如果模型不认可、无法判断、请求失败或超过 12 秒，Agent 会显示原审批卡。

明确识别出的变更、高风险操作、敏感文件访问和额外提权仍需人工批准。未确认只读的单行命令显示「未确认只读」，已识别的写操作显示「变更操作」。模型可能误判，需要逐条检查命令时请选择「请求批准」。

每次复核会单独调用一次当前模型，计入工作区的模型调用次数，服务商可能收费。除固定的判断指令外，复核只提交命令原文和传入的 Bash 位置参数，不附加聊天记录、主机信息、终端输出或工具。请勿在命令和参数中填写凭据。复核结果只用于本次操作，MCP 和 PagaCode 项目的权限保持独立。

手动批准高风险或多行命令时还会显示确认弹窗。多选会话后，Agent 仍须为每条操作指定一个目标。停止按钮取消当前请求和排队消息。已经发到交互终端的输入需在该终端处理。

### 后台命令与配置修改

1. 使用 `@` 引用目标，例如「全面巡检服务器状态与资源瓶颈」。Agent 可读取系统基线、进程、监听端口、Docker、目录和配置，再给出建议。
2. 关闭「Agent 在当前 SSH 会话中执行命令」后，命令走独立 SSH 通道。卡片提供实时输出、退出码、耗时及单命令中断。结束后可分别查看或复制标准输出、错误输出。后台时限为 1–600 秒。超时或取消会请求远端终止并关闭通道。重试前应检查服务和子进程状态。
3. 配置修改先展示精确 Diff、目标路径、提权及校验信息。应用时检查原文件 SHA-256，保留旧文件备份，再原子替换。需要重载或重启时会单独提出命令。语法校验失败时可直接从卡片回滚。应用或回滚时请避免同时在其他编辑器修改同一文件。
4. 回滚恢复原文件，或删除本次新建且没有再次修改的文件。若目标或备份已变更则停止。回滚文件不会自动恢复已加载的服务或内核配置。
5. 若需要交互输入，可用「改在终端运行」或「填入终端」将命令放进指定会话，由你检查后按回车。sudo 密码只在终端直接输入。

## 阅读回复和管理历史

- 回复在生成过程中按 Markdown 排版，可以直接选中和复制文字或代码。点击「复制回复」可复制原始 Markdown。
- 点击标题旁的箭头可展开或收起本轮的进度说明、思考、工具调用和命令。展开后按原顺序显示，各组「思考与工具调用」和命令输出仍可独立展开。最终回复、文件差异和回滚按钮不随记录收起。
- 思考和普通工具调用时标题显示「思考中」，执行命令时显示「执行命令中」。待批准的命令会保持可见。
- 最终回复完成后，记录自动收起，标题显示本轮用时。用时从任务开始运行算起，包含等待审批的时间，不计入排队和等待「继续执行」的时间。没有计时数据的旧记录仍显示「执行过程」。
- 上翻时保留阅读位置；点击「回到底部」或发送新消息可恢复跟随。重试历史消息时仍保留阅读位置。
- 对本轮已绑定的 RDP/VNC 会话，纯桌面工具调用不设步数上限。普通工具和混合调用仍按每轮 24 批计数。到达上限可点「继续执行」，在原模型和会话仍有效时保留已完成步骤。持续观察仍会产生模型用量，也受授权时长和服务商限制。
- 标题栏可新建对话。点击历史按钮可搜索、打开或删除历史对话。历史在本机加密保存。重新打开历史后，需要重新选择会话引用。

## 本机 MCP 命令（供 Codex 等外部工具调用）

运维工具和项目工具都通过 [MCP 标准输入输出](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio) 接入。外部客户端按需启动一个本机子进程，通过 `stdin` 发送请求并从 `stdout` 读取 JSON 响应，错误提示写入 `stderr`。无需 MCP 端口、令牌、启停开关或托盘菜单。

### 接入运维工具

1. 打开并解锁 PagaShell，进入「设置 → AI → MCP」。无需预先填写模型 API Key。只需要项目工具时，直接从[项目卡片](remote-code-projects.md)复制配置。
2. 选择客户端，查看下方的配置预览和目标文件。切换客户端不会改动剪贴板。确认后点击预览框右上角的「复制配置」。如果 JSON 中已有其他服务，请将新条目合并到现有的 `mcpServers` 中。升级时只替换旧的 PagaShell 条目，移除旧 URL、认证头或令牌环境变量配置。
3. 保存后在客户端重新连接。PagaShell 会根据当前安装位置生成 `command`，路径和参数分开填写。移动应用后请重新复制配置。

| 预览选项 | 配置位置 |
|---|---|
| Codex | [Codex](https://developers.openai.com/codex/config-reference/) 的 `~/.codex/config.toml` |
| Antigravity | [Antigravity](https://antigravity.google/docs/mcp/) 的 `~/.gemini/config/mcp_config.json` 或工作区内的 `.agents/mcp_config.json` |
| Claude | [Claude Code](https://code.claude.com/docs/en/mcp) 项目根目录下的 `.mcp.json`，或 [Claude Desktop](https://modelcontextprotocol.io/docs/2026-07-28/develop/connect-local-servers) 的 `claude_desktop_config.json` |
| MCP JSON | 其他支持 `mcpServers` 和本机 stdio 命令的客户端 |

以下是 macOS 上的 Codex 配置示例。

```toml
[mcp_servers.pagashell]
command = "/Applications/pagashell.app/Contents/MacOS/pagashell"
args = ["--mcp-stdio"]
```

每个客户端独立连接。最后一个运维客户端退出时，PagaShell 释放为运维工具建立的后台 SSH 连接，保留用户打开的终端。完全退出 PagaShell 会结束所有命令进程的连接。若提示工作区不可用，请先打开并解锁更新后的 PagaShell，再重新连接客户端。

在 Codex 中可用 `codex mcp list --json` 核对配置，确认传输方式为 `stdio`。要验证实际连接，请在客户端查看工具列表。运维入口应包含 `list_hosts`，仅状态项目应只列出 `project_status`。如果配置存在但清单为空，请完全退出旧版 PagaShell（包括托盘中的后台进程），打开新版并解锁，然后重新连接客户端。

### 安全与访问策略

- **本机访问范围**　工作区解锁后，同一系统账号下的程序都可调用命令。隐藏到托盘后，工作区在主进程中继续运行。命令通过本机套接字或命名管道连接主进程，进程间身份校验由 PagaShell 自动完成。
- **只读模式（默认）**　首次使用和从旧 HTTP 配置迁移时均采用只读模式。隐藏并拒绝 `edit_remote_file`、`rollback_remote_file`、`send_terminal_command`，`exec_ssh_command` 仅允许白名单只读命令。
- **完全放行**　仅在信任同一账号下的程序时选择。外部工具自行审批后台命令、配置编辑和回滚。选择会被保存。切换模式时，已初始化的客户端会收到 `notifications/tools/list_changed`，未自动更新工具列表时可重新连接。
- **凭据与主机指纹保护**　服务元数据不包含凭据和主机备注。文本工具会遮盖可识别的敏感赋值与私钥块，桌面截图中的内容不会自动打码。`connect_host` 仅支持已保存凭据且**主机指纹已在 PagaShell 中确认信任**的 SSH 服务，拒绝未信任或已变更指纹的主机。`edit_remote_file` 始终执行 SHA-256 核对、自动创建时间戳备份并拦截凭据类敏感文件。
- **能力清单**：
  - **Tools** 包括 `list_sessions`、`list_hosts`、`open_service`、`connect_host`、`inspect_server_profile`、`get_server_status`、`get_processes`、`get_network_ports`、`get_docker_resources`、`list_remote_dir`、`read_remote_file`、`read_terminal_output`、`read_skill`、`exec_ssh_command`，以及完全放行模式下的 `edit_remote_file`、`rollback_remote_file`、`send_terminal_command`。
  - **远程桌面**　实验开关开启时，运维 MCP 另外提供下表的 5 项观察与释放工具。完全放行模式再提供 3 项输入工具。项目 MCP 不提供桌面工具。
  - **Resources**：`pagashell://sessions`、`pagashell://hosts`、`pagashell://skills/<id>`。
  - **Prompts**：内置运维手册对应的 `ops_<skill_id>` 提示词模板。

## RDP 和 VNC 桌面排障

「设置 → 实验性 → AI 远程桌面控制」同时控制内置 Agent 与运维 MCP。没有保存过选择时默认开启，已关闭的选择会保留。启用后不会自动连接桌面、启动 MCP 客户端、截图或授予操作权限。

1. 可以直接说「打开已保存的 PC，用任务管理器检查 CPU、内存和 GPU，不修改设置」。Agent 能按服务名查找并打开 RDP 或 VNC，把就绪的桌面加入本轮。已连接时也可用 `@` 引用。同名服务需要先选定目标。运维 MCP 可用 `list_hosts`（`include_all: true`）和 `open_service`（`kind: "remoteDesktop"`），或从 `list_sessions` 取得已就绪桌面的 `session_id`。`supportsDesktop` 表示可调用桌面工具，`supportsOps` 表示支持 SSH 运维。
2. 遇到 RDP 证书确认时，请在 Agent 对话或目标桌面标签核对地址、异常原因和 SHA-256 指纹。MCP 发起的连接在 PagaShell 目标标签确认，提供进度令牌的客户端会收到等待确认的通知。证书异常或已变更时，「仅本次连接」不会覆盖已保存记录。审批最长等待 2 分钟。拒绝或取消后，旧卡片无法继续连接。
3. 连接后先收起含敏感信息的窗口。在可见的目标窗格核对请求方和用途后，单独授权画面与输入。**仅观察**允许获取画面。**逐次批准输入**会在鼠标、按键或文字操作前展示预览。**授权连续控制**允许当前调用方在授权期间继续操作。只需核对网络和分辨率时可调用 `desktop_status`，无需共享画面。
4. 授权后可以移动本机鼠标、切换应用或标签、最小化窗口。工具指针标有 Agent 或 MCP，直接使用远端坐标。逐次批准输入和连续控制期间，目标桌面暂停本机键鼠输入和剪贴板同步，其他桌面与本机应用仍可正常操作。
5. 仅观察时仍可手动操作目标桌面，点击「停止共享」结束观察。逐次批准输入或连续控制时，先点击「停止控制」再手动操作。共享状态和停止按钮位于桌面工具栏内，全屏时悬浮在右上角。主窗口右下角的后台共享面板也能单独停止某个会话。点击会话名可返回目标，用箭头可将面板移到顶部。停止后不再发送排队中的工具输入，已经发送的输入和图片无法撤回。

**模型选择**　建议使用同时支持工具调用与图像输入的多模态模型。Agent 根据当前模型服务提供的输入能力判断。明确不支持时会显示悬浮警告并停止视觉操作，仍可查看连接状态。能力未知时会提示并允许尝试，服务拒收截图时会提示检查模型或网关。PagaShell 无法直接判断外部 MCP 客户端所用的模型，首次授权卡片会提醒核对。

每个桌面同一时间只允许一个调用方。**三种授权均不限时**，持续到当前 Agent 任务结束、持有授权的 MCP 客户端断开，或用户、工具主动停止。关闭或重连桌面、关闭实验开关、撤销调用方权限也会释放授权。首次授权和单次输入审批各等待 60 秒。超时不会执行该请求，已有共享仍然有效。

向执行中的 Agent 任务插入指令，或混合任务因普通工具步数限制暂停后点击「继续执行」，仍属于同一任务。另发新任务要重新授权。MCP 取消单次调用会作废这次操作，已取得的授权仍然有效。指令更新、取消操作或远端分辨率变化后，工具需重新截图再操作。

桌面独立全屏时，切回主窗口使用 Agent 或其他标签不会结束该桌面的共享。原标签会显示请求和共享状态。可从原标签「定位全屏窗口」，在目标窗口核对并授权。两个窗口均可拒绝请求或停止共享。进入或退出全屏会保留同一桌面的授权，待批准的输入预览失效。

即使选择 Agent 完全访问或 MCP 完全放行，仍需在桌面本地授权。只读 MCP 不能申请控制。屏幕中的文字可能诱导错误操作，请将它当作待分析的数据。密码、验证码、解锁和提权交给本人处理。文本过滤和画面变化检查都无法识别所有敏感内容或误操作。

| 共享工具 | 作用 | 只读 MCP |
|---|---|---|
| `desktop_status` | 查看可见性、是否已获后台授权（`background`）、首帧、分辨率和已有网络指标。部分协议或服务端不提供全部指标 | 可用 |
| `desktop_screenshot` | 获取当前远程画面的 PNG、新 `frame_id` 和尺寸 | 本地授权后可用 |
| `desktop_zoom` | 按上一张图的 `x, y, width, height` 重新截取远端局部 | 本地授权后可用 |
| `desktop_wait` | 等待帧更新（`change`）或一段时间没有新帧（`stable`），最长 5 秒，返回新图和 `timed_out` | 本地授权后可用 |
| `desktop_mouse` | 移动、单击、双击、拖动、横向或纵向滚动 | 禁用 |
| `desktop_keyboard` | 发送单键或组合键，例如 `["Ctrl", "Shift", "Esc"]`，自动释放 | 禁用 |
| `desktop_type` | 直接发送一行 Unicode 文字，最多 1024 个 UTF-16 码元，不使用剪贴板，不附加回车 | 禁用 |
| `desktop_release` | 取消本调用方在指定桌面的等待和授权 | 可用 |

每次调用都必须指定 `session_id`。除状态与释放外还需提供简短的 `purpose`。输入、局部查看和等待都要携带最近一次返回的 `frame_id`，有效期 90 秒。坐标以返回图片左上角为 `(0, 0)`，使用该图的像素，无需换算窗口缩放或裁剪偏移。全图默认最长边 1280 像素，`max_edge` 可选 320 至 1600，图片超过 2 MiB 时会尝试降低分辨率。

建议每次只执行一个动作。例如先取图，用这张图的 `frame_id` 发送组合键，再用同一标识执行 `desktop_wait` 查看结果。每个标识最多发送一次输入。画面明显变化或标识过期时先重新观察。收到 `input_sent`、帧更新或超时都无法证明操作成功，结果不明时请勿重放输入。

**截图去向**　取图仅包含目标会话的远端像素，不包含本机窗口、工具栏或授权框。Agent 将图片附在紧接着的模型请求中，运维 MCP 将 PNG 作为 `image` 内容块交给请求客户端，客户端可能继续转发或保存。PagaShell 不把这些 PNG 存入对话历史或调用日志。模型从画面读出的文字、用户消息和回复仍可能留在对话中。请根据模型服务与外部客户端的数据策略决定是否共享。

## 远端代码开发

「设置 → 实验性 → 远端代码开发」统一控制 PagaCode 项目和普通 SSH 终端的开发工具。没有保存过选择时默认开启，升级保留原开关状态。启用时不自动连接项目或改变访问权限。

### 引用 PagaCode 项目

在 Windows、macOS 或 Linux 远端安装 [PagaCode](https://github.com/mingdraw/PagaCode) 并登记目录。Windows 可使用 OpenSSH Server 与 `pagacode.exe`，项目工具无需 Bash 或 Python。通过顶栏代码图标或 Agent 输入框的「+ → 管理项目」打开「远端代码开发」标签。保存后，点击项目卡片的「在 Agent 中引用」，或在 Agent 输入框输入 `@` 或点击「+」，从「远端项目」中选择项目。工具和返回内容仅限当前项目的授权范围。项目对话临时保存在内存中，退出项目时清空。

从项目卡片的「项目 MCP」复制配置，参数中会附带该项目的本机 ID。这个命令只提供目标项目的工具，运维权限不会扩大项目权限。请参阅[部署、授权与调用示例](remote-code-projects.md)。

### 普通 SSH 终端工具

在具备 POSIX 环境的主机上，也可直接引用终端使用下面五项工具。文件操作使用远端 POSIX 命令，搜索与查找通过 SSH 临时运行 Python 3.7+ 标准库脚本，命令执行使用远端 `/bin/bash`。无需安装常驻进程。

在「设置 → AI → MCP」可查看和修改外部工具的访问权限。使用内置 Agent 时，在输入框中键入 `@` 或点击「+ → 会话」，选择普通 SSH 终端。已引用的会话名称会在草稿中高亮显示。

外部 Agent 通过 MCP 调用 `list_sessions`，选择 `supportsRemoteCode` 为真的会话。也可以通过 `connect_host` 打开已信任的普通 SSH 服务。下面以 `ssn-1` 为例，请换成实际的 `session_id`。Mosh、Telnet、本地终端、SFTP 和远程桌面均不能用作目标。

| 工具 | 常用参数 | MCP 只读模式 |
|---|---|---|
| `find_remote_files` | `root` 为远端绝对目录，`globs` 支持文件名、相对路径、跨目录的 `**` 和以 `!` 开头的排除规则 | 可用 |
| `search_remote_code` | 默认按字面量逐行搜索 `pattern`，可用 `regex`、`ignore_case`、`context`，`mode` 可选 `content`、`files`、`count`（每文件匹配行数） | 可用 |
| `read_remote_code` | `path` 或最多 12 个 `files`，支持 `start_line`、`start_column`、`max_lines`、`encoding` 和 `if_sha256` | 可用 |
| `replace_remote_code` | 最多 12 个文件，传共享或逐文件的 `edits`，也可用 `content` 新建或覆盖。默认只预览 | 不可用 |
| `run_remote_bash` | `cwd`、`command` 和 `args`，默认超时 120 秒，可用 `timeout_secs` 调至 1–600 秒 | 不可用 |

在内置 Agent 中，`run_remote_bash` 同样使用上述命令权限。传入位置参数时，Agent 会把原始脚本和 `args` 一起复核，避免只根据脚本判断。实际执行保留指定的 `cwd` 和原始参数。会写入文件的构建、测试和脚本仍需批准。

### 在远端定位、修改和测试

以下 JSON 是 MCP `tools/call` 的 `params`。工具返回的 `structuredContent` 可直接解析，兼容客户端也能从 `content` 读取等价 JSON 文本。

1. 查找源码，然后限制搜索目录和返回条数。返回路径相对于 `root`，用于读写时需拼成绝对路径。

```json
{"name":"find_remote_files","arguments":{"session_id":"ssn-1","root":"/srv/app","globs":["**/*.go","!vendor/**"],"limit":20}}
```

```json
{"name":"search_remote_code","arguments":{"session_id":"ssn-1","root":"/srv/app","globs":["src/**/*.go"],"pattern":"timeoutSec","context":2,"limit":10}}
```

2. 只读取匹配位置附近的代码。需要再次核实时，可传上次返回的 `sha256` 作为 `if_sha256`，内容相同则只返回摘要和 `unchanged: true`。

```json
{"name":"read_remote_code","arguments":{"session_id":"ssn-1","files":[{"path":"/srv/app/src/client.go","start_line":20,"max_lines":30},{"path":"/srv/app/src/client_test.go","max_lines":40}]}}
```

3. 预览精确替换。默认要求各段旧文本唯一。需要全部替换时设置 `replace_all: true`，建议同时传 `expected_count` 限定匹配次数。

```json
{"name":"replace_remote_code","arguments":{"session_id":"ssn-1","files":[{"path":"/srv/app/src/client.go"},{"path":"/srv/app/src/client_test.go"}],"edits":[{"oldText":"timeoutSec = 3","newText":"timeoutSec = 5","expected_count":1}],"dry_run":true}}
```

4. 确认差异后再提交同一请求，将 `dry_run` 设为 `false`，把预览中各自的 `original_sha256` 填入对应文件的 `expected_sha256`。完整覆盖现有文件时必须提供摘要。新文件使用 `content` 和 `create_if_missing: true`，按需加 `create_parent_dirs: true`。工具不会提权。内置 Agent 还需提供 `purpose`，逐个文件审批差异。MCP 完全放行模式由外部工具审批。

5. 在指定目录执行测试。命令中用双引号包裹位置参数，路径、空格和引号由工具处理。命令在独立 SSH 通道执行，不向交互终端发送输入。

```json
{"name":"run_remote_bash","arguments":{"session_id":"ssn-1","cwd":"/srv/app","command":"go test ./... -run \"$1\"","args":["TestClientTimeout"],"timeout_secs":180,"max_output_chars":4000}}
```

检查 `exitCode`、`completionKnown`、`timedOut`、`cancelled` 以及独立的 `stdout`、`stderr`。收到 `next_offset` 时，传回同一 `session_id`、`output_id` 和 `offset` 续读，省略命令与目录。输出按先 stdout 后 stderr 分页，可把 `offset` 设为返回的 `stderr_offset` 直接查看诊断。命令日志可在缓存中保留最多 2 分钟。若提示 `output_expired` 或捕获已达上限，请先核实执行结果，避免为取日志重复执行构建或部署。

### 缓存、冲突与数据范围

- 查找和搜索用 `next_offset` 续页。读取用 `next_start_line` 及可能出现的 `next_column` 续页，行号和 UTF-16 列号从 1 开始。默认 UTF-8，也可指定 `gb18030`、`big5` 或 `windows-1252`。单文件文本上限 2 MiB，编码不能无损写回时会拒绝修改。
- 搜索默认跳过常见构建目录，可用 `include_generated: true` 纳入。跳过符号链接、已知凭据路径和无法解码的文本。出现 `skipped` 或 `incomplete` 时，请检查编码或缩小目录范围，不能据此断定全项目没有匹配。
- 内置 Agent 与 MCP 复用按连接隔离的本机内存缓存，预算约 12 MiB，最多 96 项。文件可直接复用 5 秒，查询结果可复用 30 秒，`refresh: true` 可强制核实。文件快照在 2 分钟内可通过原始字节的 SHA-256 复核。关闭开关或断开连接会清理相应缓存，写入和运行命令时也会使旧快照失效。
- 先预检整批内容，再逐文件校验当前摘要、备份并写入。批次中途失败时，请查阅 `applied`、`files` 与 `failed_path`，已写入的文件不会自动回退。内置 Agent 可点击变更卡回滚。MCP 可调用 `rollback_remote_file`，传入 `path`，将返回的 `sha256` 填入 `current_sha256`，将 `original_sha256` 填入 `backup_sha256` 并附上 `backup_path`。撤销新文件时省略两个备份参数。
- 关闭实验开关会断开 PagaCode 项目、结束项目 MCP 连接，拒绝新的终端开发工具请求，并尝试取消查询与 Bash。已发出的写入或远端子进程仍可能完成。原有 SSH 运维工具仍按各自权限工作。
- 缓存不写磁盘。所选代码片段、差异和日志会返回给调用方，内置 Agent 的上下文也会按原有机制进入本机加密历史。请只向获准访问项目的模型和客户端开放，避免在参数或命令中写入密钥。

<details>
<summary>接口、数据范围和开发验证</summary>

## 结构与边界

- `ShellPage` 的 `AgentWorkspace` 负责选择模式。标准模式中，服务栏、会话工作区和 Agent 独立分栏。左右栏使用相同的宽度过渡，动画只裁剪固定宽度的聊天。空间不足时临时收起左栏，关闭 Agent 或加宽窗口后恢复。此时点击左栏展开入口会收起 Agent 并恢复服务栏。Windows/Linux 窗口按钮固定在窗口右上角。
- AI 模式复用同一个 `AgentPanel`、`Sidebar` 和 `Workspace`。顶部管理标签和右栏连接标签共享会话控制器，右栏排序、快捷键和批量关闭只作用于连接。工作区收起时暂停可见页采样并隔离焦点。独立全屏不改变主窗口的对话和侧栏布局。模式、AI 分栏偏好和上次查看的本地对话 ID 写入 `app_settings` 的 `workspace_preferences`，右侧工作区的展开和放大状态仅在本次使用中生效。
- 「设置」标签的「AI」页提供 API 协议、地址、Key 和默认模型 ID，底部提供测试连接与保存。
- `AiSettingsController` 串行提交配置快照。`DriftAiSettingsRepository` 复用 `app_settings.ai_settings`，不修改 Drift schema。API Key 经现有 SecretStore 加密；替换前先记录待清理引用，再写新密文和提交引用，保存失败保留旧引用。新旧密文删除失败的引用持久化，后续编辑或重载重试。
- `AgentController` 构造注入 GetConnect、配置控制器、SecretStore、SessionController 和对话仓库，保留运行编排与生命周期。同一 Dart library 的 `agent_history.dart`、`agent_api.dart`、`agent_tools.dart`、`agent_queue.dart` 分别管理历史持久化、模型 API、工具执行与消息队列，API 部分直接使用注入的 GetConnect；`AgentApiCodec` 仅做 JSON 映射。AI 使用的 GetConnect 超时 90 秒，不跟随重定向，不调用 SDK 云服务、不引入遥测。
- 内置六项技能为 PagaShell 使用、SSH 运维、Linux 系统调优、数据库运维、软件安装与部署、RDP/VNC 运维。模型通过 `read_skill` 按需加载。
- 内置 Agent 和运维 MCP 复用 `DesktopTool` 的声明和 `DesktopTools` 的执行与授权流程。Rust 从本机 UI 快照接收声明，独立检查运维访问模式和就绪会话，并按实际 MCP 连接分配调用方标识。画面只在显式请求时从现有纹理或 Flutter 绘制表面裁剪、缩放和编码。输入经过同一会话的输入队列，在发送前再次检查授权。
- Agent 回复通过纯 Dart `markdown` 解析 GitHub Flavored Markdown，再映射为原生组件，支持标题、粗体/斜体/删除线、行内代码、嵌套有序/无序列表、任务列表、引用、分隔线及表格。正文可选择，宽表格横向滚动，代码块保留语言、原文复制和横向滚动；用户消息保留原文。历史存储仍保存原始消息，恢复时重新渲染。链接与图片显示可复制的标签和地址，不自动跳转或加载远程图片，HTML 作为文本显示。

## 协议

| 设置格式 | 请求 | 鉴权 | 工具结果 |
|---|---|---|---|
| OpenAI Chat Completions | `POST /v1/chat/completions`；`messages` 含 system | `Authorization: Bearer` | assistant `tool_calls` 与 tool `tool_call_id` |
| OpenAI Responses | `POST /v1/responses`；`instructions`、`input`、`store: false` | `Authorization: Bearer` | `function_call` 与 `function_call_output` 通过 `call_id` 关联；保留并回放 reasoning 和原始 output 项目 |
| Anthropic Messages | `POST /v1/messages`；顶层 `system`、自动读取的 `max_tokens` | `x-api-key`、`anthropic-version: 2023-06-01` | assistant `tool_use` 与 user `tool_result` |
| Gemini | `POST /v1beta/models/{id}:generateContent` 或 `:streamGenerateContent?alt=sse`；`systemInstruction` 和 `contents` | `x-goog-api-key` 或 `Authorization: Bearer` | model `functionCall` 与 user `functionResponse`；保留原始 part 和思考签名 |

地址可为根路径、版本路径或完整接口，归一化已知接口后缀时保留自定义路径前缀。新建地址为空，切换协议不改写输入值。模型 ID 可手动填写，也可按当前地址和鉴权获取 `/models` 目录。Gemini 的根地址默认使用 `/v1beta`，支持 `pageToken` 分页，过滤明确不支持 `generateContent` 的模型。修改地址、协议、鉴权方式或 Key 会清除旧候选并忽略迟到结果。目录失败不阻止手动保存。

刷新按钮位于默认模型 ID 标签行最右侧，输入框与其他字段等高。设置页的「测试连接」使用尚未保存的配置发起模型请求；符合复用条件时，Key 留空会使用保险库中已保存的 Key。测试不保存配置或 Key、不写入聊天记录，也不执行返回的工具调用。测试期间显示进行状态并禁用重复测试与保存，仍可关闭设置标签；修改连接字段后清除旧测试结果。保存后保留表单，显示结果并清空 Key 输入。旧多配置数据以原先选中项作为当前 API，其他配置和密钥引用保留，继续使用原有密钥提交和清理事务。

Agent 输入框底栏显示当前模型并支持直接切换。首次拉取服务商的模型目录后会持久化缓存在本机配置中，后续打开面板或切换模型直接读取缓存、不重复请求；如需更新目录，可在「设置 → AI」点击默认模型旁的刷新按钮重新拉取。保存新的 API 地址、协议或 Key 后，旧服务商的缓存目录与能力缓存随之失效，迟到目录结果不污染新配置。

输入框的思考菜单和 `/reasoning` 会随当前模型变化。「自动」使用服务商的默认强度。模型目录明确给出档位时，菜单只列出当前协议能使用的档位，明确不支持调整时仅保留「自动」。只有思考开关的模型可用 `/reasoning on` 和 `/reasoning off`。切换模型或刷新目录后，已选档位不可用时会回到「自动」。档位信息随模型目录缓存在本机。

如果目录只返回模型名，应用按已知型号推断可选档位。无法识别的 OpenAI 或 Anthropic 兼容模型保留低、中、高三个常用档位，实际支持情况取决于网关。无法识别的 Gemini 模型使用「自动」。可在「设置 → AI」刷新模型目录重新获取能力。

Chat Completions 使用 `reasoning_effort`，仅有开关的模型使用 `thinking.type`。Responses 使用 `reasoning.effort`。Gemini 通过 `generationConfig.thinkingConfig.thinkingLevel` 指定档位。Anthropic 自适应模式使用 `thinking.type: adaptive` 与 `output_config.effort`。仅支持旧式 `enabled` 的模型将低、中、高映射为内部预算 1024、8192、32768，始终小于服务商返回的输出上限。

没有用户可配的输出上限，存量 `maxTokens` 字段读取时忽略，下次保存不再写入。OpenAI 两种格式均省略输出 Token 上限参数。Anthropic Messages 要求 `max_tokens`，自动使用模型目录返回的正整数最大值，未缓存时先从 `GET /v1/models/{model_id}` 读取，再尝试列表。旧式思考预算所需的上限随档位一起缓存。第三方兼容服务未提供能力时省略参数，允许采用服务端默认值。若该服务同时强制要求 `max_tokens`，会明确提示模型接口缺少能力信息，不使用固定 4096 截断。模型与服务商自身的长度限制仍然有效。

四种协议的聊天请求都支持 SSE，收到文字即增量显示。兼容接口可直接返回完整 JSON，明确拒绝流式请求时会以普通 JSON 重试。工具调用在收到完整回复、校验参数后开始。流出错或手动停止时保留已接收的文字，并标记「已中断」。服务商返回的思考文本或摘要可在「思考与工具调用」中展开；工具记录显示目标、耗时、输出字数或取消状态，签名、加密数据和原始工具输出不在此处展示。

每段执行最多 24 批工具调用，单次模型响应最多接受 8 个工具。每批工具结果与调用 ID 完整配对后写入历史。单个工具输出上限为 24,000 字符，缩略保留首尾。Responses 原始 output 和加密 reasoning、Anthropic 思考签名、Gemini 原始 parts 只在匹配的配置下回传。切换到其他 Gemini 模型或网关后，将过去的工具结果作为文本提供。错误提示不回显请求头或服务端原文。

参考 [OpenAI Chat Completions](https://developers.openai.com/api/reference/resources/chat/subresources/completions/methods/create)、[OpenAI 思考参数](https://developers.openai.com/api/docs/guides/reasoning)、[Responses 迁移与无状态工具往返](https://developers.openai.com/api/docs/guides/migrate-to-responses)、[Anthropic effort](https://platform.claude.com/docs/en/build-with-claude/effort)、[思考与工具往返](https://platform.claude.com/docs/en/build-with-claude/thinking-tool-workflows) 与 [Anthropic 模型能力](https://platform.claude.com/docs/en/api/models/list)。
Gemini 格式参考 [内容生成接口](https://ai.google.dev/gemini-api/docs/generate-content/text-generation) 和 [思考签名](https://ai.google.dev/gemini-api/docs/generate-content/thought-signatures)。

### 输入框快捷指令

在标准模式或 AI 模式的对话输入框开头输入 `/`，用上下键选择指令，按 Enter 执行、Tab 补全或 Esc 收起。也可直接点击候选项。指令在客户端处理，不作为聊天消息发送。像 `/var/log` 这样的路径和多行脚本仍可正常发送。如果要把 `/compact` 等指令原文发给模型，在斜杠前加一个空格即可。

| 指令 | 作用 | 示例 |
| --- | --- | --- |
| `/model`、`/模型` | 打开当前服务商的模型列表，也可直接指定列表中的模型 ID | `/model deepseek-v4.1-flash` |
| `/reasoning`、`/effort`、`/思考` | 打开思考强度菜单，也可直接选择当前模型支持的档位 | `/reasoning high`、`/思考 中`、`/effort auto` |
| `/compact`、`/压缩` | 立即压缩当前会话的历史上下文 | `/压缩` |

模型和思考强度与底栏选择器共用设置，只影响之后发送的消息。当前模型不支持的选项不会生效。

### 长对话与输入缓存

悬停在模型名称左侧的圆环上，可查看当前上下文用量、占比和模型上限。用量达到 80% 时，圆环和百分比显示警示色。达到 95% 时显示红色，Agent 会在下一次请求主模型前自动压缩可缩减的历史。

新会话从 0 开始。发送时先估算本次请求的输入，收到完整回复后优先取服务商返回的总 Token 数，或将该次输入和输出相加。用量统计不完整、切换到其他模型或刚压缩完时，界面会标明估算。对话区的累计输入与缓存命中率单独统计。

AI 模式下，缓存命中率以纯文字显示在会话标题行的右侧。没有其他标签时，标题移到窗口顶栏，原来的标题行保留渐变背景和命中率。标准模式下，命中率显示在工具按钮旁，左侧显示当前会话标题，新建会话显示「AI助手」。空间不足时优先保留百分比，悬停可查看完整统计。

模型上限优先使用服务商返回的输入上限，随模型目录缓存在本机。部分模型在服务商未提供上限时使用公开规格估算压缩时机，并在提示框标明来源。实际容量取决于当前网关。其他模型显示已用量和“模型未提供上限”，此时可手动压缩，或由服务端明确报告超限后触发压缩。可以到「设置 → AI」刷新模型目录。公开规格参考 [DeepSeek](https://api-docs.deepseek.com/zh-cn/quick_start/pricing/)、[GLM](https://docs.z.ai/guides/llm/glm-4.7)、[Kimi](https://www.kimi.com/en/help/kimi-api/api-model-selection)、[MiniMax](https://platform.minimax.io/docs/guides/text-generation)、[GPT](https://developers.openai.com/api/docs/models/gpt-5)、[Gemini](https://ai.google.dev/gemini-api/docs/models/gemini-2.5-pro) 和 [Claude](https://platform.claude.com/docs/en/about-claude/models/overview) 的模型说明。

在一轮对话完成后，点击圆环选择「压缩上下文」，或发送 `/compact`、`/压缩`，可在自动压缩前主动整理历史。如果只有最近一轮很长，也可以将该轮归入摘要。历史较短、摘要无法缩小用量时保留原文。压缩期间可以停止，也可以继续发送消息排队。

每次请求主模型前，Agent 根据同一模型最近一次报告的用量，补算新消息、工具结果、系统提示、工具定义和终端快照的变化。以 100,000 Token 的窗口为例，预计输入达到 95,000 Token 才触发自动压缩。短命令和对话轮数没有单独的压缩阈值。压缩完成后会重新估算用量。

Agent 优先压缩较早的完整轮次，保留最近的对话和本轮问题。单轮工具输出过长时会缩短结果，必要时将完整工具批次归入摘要。服务端明确报告上下文超限时，Agent 尝试缩小输入并重试一次。当前问题本身放不下时会提示缩短消息。

远程压缩期间，会话中显示「正在远程压缩上下文」。完成后，聊天记录会标明本次使用了远程压缩、本地压缩，或远程压缩未生效后改用本地压缩。原始问答和标题保持不变，提示文字不会发送给模型。

- **远程压缩**使用当前配置的模型、服务地址和凭据。Responses 使用 [Responses Compact](https://developers.openai.com/api/reference/resources/responses/methods/compact)，支持按需压缩的 Claude Messages 使用[签名摘要](https://platform.claude.com/docs/en/build-with-claude/compaction-on-demand)。压缩会额外请求一次模型服务，可能产生费用。换用其他模型、服务地址或凭据后，只复用本地摘要。
- **本地压缩**适用于普通 Chat Completions、Gemini generateContent、没有原生压缩能力的网关，以及远程超时、拒绝或未返回有效摘要的情况。摘要保留原始目标、近期问题、部分结论、工具名和可识别的执行状态。压缩可能省略细节，重要信息可重新引用。摘要不会授予任何操作权限。
- **输入缓存**依赖服务端复用相同的请求前缀。Agent 保持工具定义和系统说明稳定，变化的终端快照放在本轮用户消息末尾，不写入后续轮次。对 DeepSeek、GLM、Kimi 和 MiniMax 等兼容模型，按原序回传同一模型返回的 `reasoning_content` 和工具调用参数。支持的 GLM 官方接口还会启用保留思考。GPT 使用稳定的缓存键，Claude 使用临时缓存，Gemini 使用隐式缓存。网关明确拒绝可选参数时自动移除。
- **命中率**按本次对话的主模型请求累计，包含工具续答。将服务商报告的缓存读取 Token 之和除以对应请求的输入 Token 之和。未报告缓存用量的请求只计入输入总数。Claude 的输入总量包含未缓存输入、写入与读取。悬停在对话区的统计文字上可查看明细。压缩、命名及命令复核等独立调用不包含在此统计中。切换服务、工具范围或压缩历史后，命中率可能暂时降低。

缓存机制参考 [DeepSeek 上下文缓存](https://api-docs.deepseek.com/zh-cn/guides/kv_cache/)、[GLM 保留思考](https://docs.z.ai/guides/capabilities/thinking-mode)、[Kimi 上下文缓存](https://www.kimi.com/academy/best-practices-for-context-caching)、[MiniMax 兼容协议](https://platform.minimax.io/docs/api-reference/text-openai-api)、[OpenAI 提示缓存](https://developers.openai.com/api/docs/guides/prompt-caching)、[Claude 提示缓存](https://platform.claude.com/docs/en/build-with-claude/prompt-caching) 和 [Gemini 缓存](https://ai.google.dev/gemini-api/docs/caching)。

## 数据与操作

默认仅发送用户消息及技能说明。点击输入框左下角的「+」或输入 `@` 可查看会话和已启用的远端项目。在 `@` 后输入名称、地址、项目目录或登记 ID 可筛选候选，支持空格分词和中文组词。点击候选项即可选择，也可按上下键跨组定位，用 Enter 或 Tab 确认，按 Escape 关闭。

会话显示为「名称 · 终端 / 远程桌面」。选择会话后用高亮的 `@服务名` 替换当前查询或选区，保留两侧草稿并将光标放在尾随空格后；同名会话用类型和序号区分。可在同一输入框引用多个会话，不显示额外会话标签。引用保留真实文本，删改任意字符即取消该处高亮与关联；手工补回、粘贴或撤销不会重新绑定，其他引用继续有效，同一会话的有效引用按 ID 去重。每轮在异步请求前固定所有引用的 session、terminal 和 engine，切换活动页签或编辑下一条草稿不改变目标。关闭或重连使对应引用失效，保留文字但取消高亮，需重新选择；会话绑定仅在运行内存保存。发送后清空草稿；失败或取消的消息可在原连接仍有效时重试。

思考强度与审核模式是全局偏好，选择后串行保存到 `app_settings.ai_settings`；新建、恢复历史、切换目标和重启均沿用最近选择。旧配置默认自动思考与请求批准。保存失败保留当前选择并提示重试，退出前等待保存队列并重试。具体会话与待批准命令句柄不会随偏好恢复。

Enter 直接发送消息，Shift+Enter 在光标或选区插入换行；保留 Cmd/Ctrl+Enter 发送。候选 Popover 打开时 Enter/Tab 先选择候选；中文等输入法仍在组词时 Enter 不触发发送。

运行模型请求、调用工具或等待命令批准时仍可继续发送，消息按 FIFO 排队。每次发送立即清空草稿并展示用户消息，分别标记处理中、排队中、请求失败或已取消，回复和工具记录放在对应用户消息之后；输入框上方显示排队数量及停止按钮，底部始终保留发送按钮。一条消息的完整工具轮次结束后才执行下一条；未来消息不提前进入当前模型上下文。单条失败保留脱敏错误，后续排队消息继续执行。

每条消息在提交时固定文本、引用标签、会话连接、模型配置与密钥引用、思考强度和审核模式。排队期间仍可编辑下一条草稿、选择会话及修改模式。放宽权限不会自动批准之前的命令。复核期间切回「请求批准」或切换模型，旧的复核结论不能放行命令。轮到执行时重新校验原连接，开启终端执行时才读取最新终端输出。排队会话已关闭或同 ID 重连时该条失败，需重新选择后发送。

消息列表在底部跟随新输出。浏览历史时，重试及持续输出都保留阅读位置；发送新消息、滚到底部或点击「回到底部」可恢复跟随。

引用会话后发送白名单元数据（会话 ID、引用名称、hostname、port、协议、页签、连接状态、是否经网关）。开启终端执行时，从各 SSH 会话的当前屏幕和近期滚动记录读取输出。每个会话默认最近 120 行，工具最多 200 行、16000 字符。`read_terminal_output` 可重新读取，或最多等候 5 秒获取新输出，不注入探测命令，也不重复订阅 SSH 输出流。切入 alternate screen 时读取当前屏幕。输出作为不可信数据处理，可能包含后台活动或用户自行显示的内容。只有所选会话的输出会发送到配置的 API。会话上下文不读取凭据保险库中的密码、私钥、主机备注或桌面图像。桌面截图需用单独的工具在授权后获取。SSH 状态通过现有只读状态通道采集。单次 Linux CPU 无百分比，不能解释成 0%。已发送的上下文仍在当前对话中，点击新对话后不再用于新的请求，旧记录保留在历史管理中。

读写工具使用 `session_id` 指定本轮已引用的可用 SSH 会话。只引用一个会话时可省略；多个会话时必须精确指定。审批和真正执行前均核对原连接身份，重连后需要重新引用。配置文件走固定后台脚本；内容通过 stdin 传输，不进入远端进程参数。拒绝凭据路径、私钥以及检测到的常见密码或令牌字段。操作要求绝对路径、普通 UTF-8 文本文件（最多 2 MiB），不修改末端符号链接。提权使用 `sudo -n`；目录必须具备安全的属主及写权限。

| 工具 | 用途 |
|---|---|
| `read_skill` | 按 ID 加载一项内置运维手册 |
| `get_workspace_context` | 读取本轮引用的会话信息 |
| `inspect_server_profile` | 读取 OS、硬件、包管理器、句柄、sysctl 和已安装服务 |
| `get_server_status` | 读取负载、内存、Swap、文件系统和存储 |
| `get_processes` | 按 CPU 或内存列出进程，不返回命令行参数 |
| `get_network_ports` | 读取监听端口及已知关联进程 |
| `get_docker_resources` | 读取指定类型的资源列表或精确 ID 的概要，不读容器环境变量 |
| `list_remote_dir` | 通过 SFTP 读取绝对路径的目录条目 |
| `read_remote_file` | 按行读取文本与 SHA-256，可申请非交互提权 |
| `exec_ssh_command` | 按 SSH 设置执行命令，返回终端快照或后台执行结果 |
| `edit_remote_file` | 预览并批准精准替换或整文件写入；支持备份和指定的配置校验 |
| `read_terminal_output` | 获取指定会话的终端输出或最近一次后台命令的结果 |
| `propose_ssh_command` | 提交命令建议，按 SSH 设置执行 |

发送输入前开始观察终端变化，输出安静 600ms 或观察达到 8 秒后将近期输出返回模型继续分析；超时无新输出也明确记录，不自动重复发送。输出变化、安静或超时均不证明命令完成或成功，长任务可由读取工具继续观察。停止、清空或原会话失效会解除批准/输出等待并丢弃迟到回复，不撤销已排入终端的输入。RDP 和 VNC 的输入通过上方桌面工具发送，独立于 SSH 命令通道。

停止、新建、切换或删除当前对话、退出以及正在运行的目标会话失效，都会取消当前消息及全部待执行消息，使运行代次失效；迟到响应不追加消息或调用工具。已打开的 SSE 响应会停止读取；已发出的请求可能仍在服务商运行。

## 调用日志

工作区分别显示 Agent 和 MCP 最近 50 次调用。日志保存在用户主目录下的 `PagaShell/logs`，每次调用写一个 JSON 文件。第 51 次调用写入后，自动删除同类中最旧的一条。重启时只读取统计摘要，不会重新执行命令。

- `agent-*.json` 记录对话模型请求和只读复核。流式回复合并后保存，回退到普通请求时，两次尝试保存在同一条记录中。停止时保留已收到的正文。测试连接和获取模型列表不计入统计。
- `mcp-*.json` 记录外部客户端发起的运维和远端项目工具调用，包含工具名、参数、结果和错误信息。被权限或审批拒绝的调用单独标为 `denied`。
- 提供桌面工具的 Agent 请求省略请求与响应正文。运维 MCP 的桌面工具日志省略参数和返回内容，保留调用摘要。桌面输入工具的原始参数也会从 Agent 的工具历史中移除。

文件中的 `audit` 是结束时间、耗时和结果等摘要，`details` 是请求和响应明细。日志独立于加密的历史对话，删除对话不会删除对应的排查日志。日志不收集请求头，会遮盖可识别的凭据和私钥。其余内容以明文保存，可能包含提问、终端输出、代码和文件路径，请勿直接公开。需要清理时，完全退出 PagaShell 后删除对应的日志文件即可。

## 历史对话

标题右侧的历史入口管理所有非空对话，按更新时间倒序显示标题、模型、时间和消息数，可打开继续或确认删除。新建对话会保留旧记录，失败和停止的请求也保留可见内容；空对话不创建历史项。恢复时使用当前 AI 设置中的默认模型并沿用全局思考强度和审核模式，清除原会话绑定，需重新用 `@` 选择会话。历史命令只读展示目标、用途和结果状态，不恢复执行句柄。

`DriftAgentConversationRepository` 按对话复用 `app_settings` 记录，无 schema 变更。标题、可见消息、已提交的模型上下文与协议原始思考块整体使用 AES-256-GCM 加密；独立数据密钥存 SecretStore，记录 ID 用作认证数据。中断时历史记录已完成工具及未确认结果的状态，保持调用和结果成对。重启后保留退出码、Diff 摘要、备份和回滚状态；卡片只读，连接和审批不会恢复。保存和删除串行执行，失败时保留可重试的快照。

请求状态及脱敏错误随用户消息保存。未完成和待执行消息恢复为已取消，保留提交原文；不持久化队列中的连接句柄和执行授权，打开历史或重启均不会自动重发。

窗口关闭和系统退出先停止当前 Agent 轮次并等待对话、模式偏好的本地写入队列完成，不等待服务商的迟到请求。保存失败时保留窗口，可取消退出后重试，也可明确选择丢弃未保存数据退出。已成功删除的 ID 会过滤迟到读取和重试快照，避免重新出现在列表或数据库中。

## 验证入口

```bash
flutter analyze --no-pub
flutter test --no-pub test/application/remote_code_tools_test.dart test/application/mcp_server_controller_test.dart
flutter test --no-pub test/application/ai_settings_controller_test.dart test/application/agent_controller_test.dart test/application/agent_queue_test.dart test/infrastructure/agent_http_test.dart test/infrastructure/agent_stream_http_test.dart test/infrastructure/agent_conversation_repository_test.dart test/agent_input_controller_test.dart test/agent_message_body_test.dart test/agent_ui_test.dart test/theme_mode_test.dart
```

本机 HTTP 契约测试真实经过 GetConnect，覆盖四种协议的模型目录、设置默认模型、思考参数、技能往返及后续聊天。队列控制器与组件测试覆盖四种协议连续发送、完整轮次顺序、上下文隔离、每条配置和会话快照、审批等待期间排队、单条失败后继续、取消整队、同步状态通知取消、同 ID 重连、迟到响应隔离及历史恢复不重发。控制器和组件测试还覆盖 `@` 分组 Popover 的独立宽度、会话命名、同名会话引用与目标 ID 映射、输入框内多引用高亮、删改解除关联、整段删除、输入法组词和重连失效、中英文长列表键盘定位、反复开关、模式持久化及保存失败重试、Enter/Shift+Enter 和输入法组词、审核模式切换、目标固定、批准/拒绝/停止、完全访问与输出返回模型、输出限额、重连失效，以及直接设置表单、复用 Key、迟到目录结果、思考签名回传、聊天、折叠保留输入、拖宽、800×600 macOS/Windows/Linux 主题布局及语言切换。历史测试覆盖新建保留、恢复续聊、删除当前和旧对话、保存失败重试、迟到响应隔离、只读命令恢复、数据库关闭重开及密文/密钥异常。它们不代表真实第三方服务商、Windows/Linux 原生运行或真实远程命令执行验收。实际服务商需在设置中提供用户自己的 URL、模型 ID 和 API Key 后测试连接。

</details>
