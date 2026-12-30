# Agent 与 MCP 工具和技能

此目录是 Agent、Dart MCP 和 Rust MCP 共用的定义来源。工具名、参数和 Skill ID 都是对外协议，修改时要考虑已有客户端和历史会话。

| 维护位置 | 内容 |
| --- | --- |
| [tools/](tools/) | 主机、SSH、巡检、文件、远程代码、项目以及 RDP/VNC 的工具定义 |
| [parameters.yaml](parameters.yaml) | 多个工具复用的参数及约束 |
| [skills/](skills/) | 每个内置技能一个 `<id>/SKILL.md`。文件头包含 `id`、`name`、`description` 和唯一的正整数 `order`，正文为 Markdown |
| [instructions.yaml](instructions.yaml) | 共用提示词及章节引用。桌面操作提示直接引用 [RDP/VNC 技能](skills/rdp/SKILL.md) 的 `## Computer Use` 章节 |

在仓库根目录修改源文件后，执行以下命令并将生成物随源文件一起提交。

```sh
dart scripts/generate_ai_catalog.dart
dart scripts/generate_ai_catalog.dart --check
flutter test test/domain/ai_catalog_test.dart test/scripts/ai_catalog_generator_test.dart
```

生成器写入 `lib/domain/ai/generated/` 和 `rust/src/daemon/generated/ai_catalog.rs`。CI 会检查是否同步。运行时直接使用编译进程序的定义，无需访问源码目录。新增技能后，`read_skill`、`pagashell://skills/<id>` 和 `ops_<id>` 会从同一份内容生成。

## 工具可用性

- 基础运维工具用 `agent`、`mcp` 指定各自的展示顺序，省略某一项即不向该调用方开放。参数用 `only` 和 `agentRequired` 保留调用方差异。`member` 用于生成枚举成员。
- `remote_code.yaml` 和 `desktop.yaml` 分别由远程开发和桌面控制开关约束。桌面工具共用执行器，它会核对会话、授权、帧和人工接管状态。`image: true` 标识可返回图像的操作。Agent 输入工具要求模型明确选择 `observe`。选择 `none` 或旧客户端未指定时只返回输入回执。`observe: changes` 在区域内容未变时只返回状态和帧标识。MCP 只读权限仍由 `access` 决定。
- 桌面工具的 `finding` 仅供 Agent 记录当前读数。鼠标、按键和主动交还控制时用 `agentRequired` 提醒模型填写，允许空字符串。放大和等待工具按需填写。此字段通过 `only: agent` 声明，Agent 在调用共用执行器前提取并移除。MCP 不发布、不接受此字段。会话、帧、坐标、动作和授权约束仍由同一个执行器核验。
- 单目标纯桌面任务可以在 Agent 请求中省略 `session_id`，由执行前绑定的目标补齐。MCP 和多目标调用保留明确的会话约束。可选的 `untrusted_ocr`、`ocr_conflict` 是随已授权图片提供的结果字段。识别提示不能单独授权、持久化或作为模型指令。Agent 按 `frame_id` 绑定读数，在请求重试和回传前重新检查授权。
- `project.yaml` 使用独立项目连接。`requires` 中的条件须同时满足，连接后还要根据实际授权收窄工具和参数。
- `access: write` 的工具在 MCP 只读模式下隐藏并拒绝直接调用。仅 `exec_ssh_command` 使用 `access: command`，只读模式下每次都要通过命令检查。Agent 遵循 SSH 执行设置，MCP 始终走后台 SSH 通道。

添加工具时还要实现相应的执行分支并补充授权和拒绝路径测试。Skill 正文和 MCP 注解不能授予权限。审批、连接归属、撤销和审计由各自执行环境负责。
