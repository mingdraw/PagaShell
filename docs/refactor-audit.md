# PagaShell 重构与兼容性核对

本文记录第一轮的历史结果。第二轮的改动、累计减量和复测结果见[架构重构核对](refactor-architecture.md)。

第一轮以 PagaShell 为范围，涉及 126 个实现文件和 21 个独立测试文件。以 `29297ce8f1cc754dab33cd5de4cce0e3ee34ab07` 为基线，剔除测试后的手写实现净减少 **6,085 行（2.60%）**。全库减半目标未达成。对外接口、已有能力和错误处理优先保留。

## 范围与计量

| 范围 | 原行数 | 当前行数 | 净减少 |
| --- | ---: | ---: | ---: |
| Dart 手写源码 | 154,210 | 150,801 | 3,409 |
| Rust 手写源码，含下述测试代码 | 93,246 | 91,087 | 2,159 |
| macOS、Windows 和 Linux 宿主 | 8,905 | 8,905 | 0 |
| 上述源码文件合计 | 256,361 | 250,793 | 5,568 |
| 手写实现，进一步剔除 Rust 文件内的测试代码与单独的测试模块 | 233,763 | 227,678 | 6,085 |
| 测试文件及内嵌测试 | 160,711 | 162,282 | −1,571 |
| 实现和测试合计 | 394,474 | 389,960 | 4,514 |

- 原始文件口径统计 `lib/**/*.dart`、`rust/src/**/*.rs`、`rust/virtual_adapter/**/*.rs` 和三个平台 Runner 目录的原生源码。排除 `.g.dart`、`lib/src/rust/`、`frb_generated.rs`、第三方源码、构建产物、文档、资源和配置。新增共享实现也计入当前行数。
- 独立测试包括 `test/`、`integration_test/` 下的 Dart 文件及 Rust 的 `*_tests.rs`、`tests.rs` 和 `tests/`。进一步用 Rust 语法树定位 `#[test]`、`#[tokio::test]`、`#[cfg(test)]` 和 `#[cfg(all(test, …))]` 限定的代码，并纳入仅供测试的 `mosh_live_test.rs`、`catalog_bench.rs`，合计从 22,598 行增至 23,115 行。物理行数包含注释和空行。
- 另按路径排序，忽略空行、整行 `//` 注释、导入导出和纯标点行，以连续五条相同的去首尾空白文本为起点，延长匹配，合并后续副本覆盖的原文行区间。重复候选从 7,805 行降至 5,391 行，减少 30.93%。当前 866 对候选中有 212 对涉及测试。对上述覆盖行剔除测试位置后，候选行从 6,413 降至 3,991。这个启发式指标会包含相似的数据定义，也会漏掉重命名后的语义重复。
- 实现行数减半需要降至最多 116,881 行，仍差 110,797 行。扫描结果没有提供足以继续安全删除这么多实现的证据。跨进程协议、平台差异、不同认证策略和兼容分支各自有可观察行为。

## 局部减量

以下行数按对应实现范围计算，已计入该范围新抽取的逻辑。局部比例仅描述表中列出的代码。

| 范围 | 原行数 | 当前行数 | 减少 |
| --- | ---: | ---: | ---: |
| [SSH 客户端导入解析器目录](../lib/domain/import/parsers/)，含新批次类和未改动文件 | 3,594 | 2,489 | 30.75% |
| [导入入口](../lib/domain/import/parsers/ssh_tool_import_dispatcher.dart) `parseSshToolImport` | 84 | 37 | 55.95% |
| [工具标签创建](../lib/application/session/session_controller.dart) 从 `_openTool` 到 `openProxy`，含新增 `_addIdleTab` | 116 | 49 | 57.76% |
| [桌面子进程首包](../rust/src/desktop_worker/entry.rs) 从读取首包到取得会话，加上原有两个握手函数或当前 `open_session` | 192 | 76 | 60.42% |
| [命令风险识别](../rust/src/daemon/ops_parsers.rs) 从单词匹配到高风险判定，含全部相关辅助函数 | 249 | 124 | 50.20% |

## 删除和合并的机制

### 导入和配置

| 位置 | 删除或合并的机制 | 保留的行为与边界 |
| --- | --- | --- |
| [导入入口](../lib/domain/import/parsers/ssh_tool_import_dispatcher.dart) | 每个来源重复传递文件和用户名的调用分支改为选择解析函数后调用一次 | 空文件仍抛原异常。扩展名、压缩包、内容检查和 OpenSSH 回退维持原优先级。Termius 和通用表格仍传来源参数。 |
| [ImportBatch](../lib/domain/import/parsers/import_batch.dart) | 合并散落的条目列表、跳过计数、加密标记和预览包装 | 仅在来源允许时忽略非 SSH 记录。保留只读结果、加密文件无条目提示和原容量检查时点。 |
| [ImportBatch.target 与 add](../lib/domain/import/parsers/import_batch.dart) | 地址解析、用户名与端口回退、私钥文件和内联内容的判定各保留一份 | 显式非法端口仍报错。地址无效时不解析跳板，跳板失败不会退回直连。显示名和原始路径按来源处理。 |
| [跳板和分组](../lib/domain/import/parsers/import_batch.dart) | 删除重复的逗号切分、累计层数和父级回溯循环 | 超出上限或有坏节点时拒绝整条跳板链。分组遇到环或未知父级时保留已解析路径，来源自行定义根。 |
| [Termius 和表格](../lib/domain/import/parsers/termius_and_table_parser.dart) | 去掉每个文件的中间结果类，直接汇入批次 | 保留单主机入口、表头别名优先级、多文件顺序和密码原始空白。 |
| [SecureCRT](../lib/domain/import/parsers/securecrt_parser.dart) | 删除 XML 中间批次，INI 和 XML 共同调用会话构造逻辑 | 仍区分缺省端口和十六进制端口，保留各自的文件夹来源。 |
| [Royal TSX](../lib/domain/import/parsers/royal_tsx_parser.dart) | 合并 XML 和 JSON 中的引用解析、目录和凭据汇总 | 保留回收站过滤、父级和凭据引用、XML 中的 URI 处理与 JSON 原值差异。 |
| [FileZilla、mRemoteNG、SuperPuTTY](../lib/domain/import/parsers/xml_clients_parser.dart) | 复用端点和预览生成，移除逐来源重复的错误条目构造 | 保留 FileZilla 的 Base64 与加密标记、各 XML 类型默认协议和端口。 |
| [Electerm](../lib/domain/import/parsers/electerm_parser.dart)、[Tabby](../lib/domain/import/parsers/tabby_parser.dart)、[FinalShell](../lib/domain/import/parsers/finalshell_parser.dart)、[WindTerm](../lib/domain/import/parsers/windterm_parser.dart) | 合并 JSON 数组、嵌套容器和单对象遍历 | 保留原始中转项、缺省与显式协议、分组环、非标准字段名、损坏记录回退和路径规则。 |
| [PuTTY](../lib/domain/import/parsers/putty_parser.dart)、[MobaXterm](../lib/domain/import/parsers/mobaxterm_parser.dart)、[Xshell](../lib/domain/import/parsers/xshell_parser.dart) | 统一记录校验、端点与错误归类 | 注册表十六进制、位置字段与 `__PIPE__` 转义、Xshell 的 2,048 项容量检查顺序不变。 |
| [WinSCP](../lib/domain/import/parsers/winscp_parser.dart)、[Remmina](../lib/domain/import/parsers/remmina_parser.dart) | 共用跳板目标构造，删除各自的重复回退分支 | WinSCP 按原格式解码，Remmina 保留原文。缺失端口和无效端口仍分开处理。 |
| [文本解码](../lib/domain/import/config_text_decoder.dart)、[格式辅助](../lib/domain/import/parsers/parser_helpers.dart)、[OpenSSH](../lib/domain/import/ssh_config_parser.dart) | 共用字符串列表处理，简化字节序、逐行扫描和有序去重 | 保留 BOM、非零缓冲区偏移、引号与换行、行号、身份文件次序和主机优先级。 |
| [导入模型](../lib/domain/import/ssh_tool_import.dart) | 删除多文件能力的第二套重复判断 | 对外 getter 和各来源的选择能力保持一致。 |
| [设置存储](../lib/infrastructure/db/drift_settings_repository.dart) | 合并快照读取、格式解析和重复写入流程 | 保留原 SQL 和读写时点。偏好写入使快照失效，录制写入维持原缓存行为。普通 JSON、对象损坏与严格代理配置分别处理。 |
| [标签](../lib/domain/entities/host_label_catalog.dart)、[常用指令](../lib/domain/terminal/quick_command.dart)、[托盘](../lib/domain/tray/system_tray.dart)、[系统代理](../lib/domain/proxy/system_proxy.dart)、[标签选择器](../lib/presentation/hosts/host_tag_combobox.dart) | 用已有的列表相等工具替代多套逐项循环 | 比较仍看顺序、长度和每个元素的相等性，保留原有哈希计算。 |
| [快捷键](../lib/application/settings/app_shortcuts.dart) | 用枚举的私有命名构造器表达同组默认值，共用按键类型筛选，去掉修复冲突时的重复判定 | 枚举名、顺序、平台默认键与作用域不变。保留重复事件、AltGr、系统保留键、Windows 全屏物理键及冲突修复顺序。 |
| [设置控制器](../lib/application/settings/settings_controller.dart) | 合并布尔偏好恢复及写入后通知的重复流程 | 各开关仍分别指定存储和默认值。实验项尊重已保存的关闭值，缺省值和读取失败各走原策略。 |

### 会话、终端和文件传输

| 位置 | 删除或合并的机制 | 保留的行为与边界 |
| --- | --- | --- |
| [会话控制器](../lib/application/session/session_controller.dart) | 统一多个全局工具的主机构造、空闲标签创建和激活 | 固定 ID 的工具继续复用已有标签，主机动态代理仍分配新 ID。保留标题、主机、标签种类和选中顺序。 |
| [热更新和重试](../lib/application/session/session_controller.dart) | 各用一处代码查找代理热更新能力、清除失败连接对应的主机密钥 | 仍检查会话类型、能力、失败原因和原指纹。区分网关和目标，保留 RDP 证书处理及各类型重试入口。 |
| [保存的主机](../lib/application/hosts/saved_host_connection.dart) | 合并连接结果构造，去掉与 `Future.any` 重复的迟到异常观察 | 已有标签和本次新建标签的所有权分开。等待中、握手完成、超时和密钥变化仍按原策略返回或清理，监听器在退出时解绑。 |
| [工作区](../lib/presentation/shell/widgets/workspace.dart) | 合并主机密钥遮罩、确认与按钮构造 | 保留审核时捕获的控制器和普通连接的查找时点。SFTP 在确认和失败时保留浏览器，日志审核仍可单独触发。 |
| [Rust 适配层](../lib/infrastructure/ssh/rust_ssh_engine.dart) | 合并 RDP/VNC 连接外壳及普通执行和查询的启动流程 | 仍由各协议生成参数、证书和纹理配置。已关闭会话的失败路径、命令 ID、输出事件和取消句柄保留。 |
| [SSH 引擎](../rust/src/api/ssh.rs) | 合并会话查找、锁内取句柄和状态采样输出处理 | 会话不存在和已关闭的错误保留。取出句柄后再等待 I/O，保留状态合并、版本和有效期。 |
| [服务状态](../lib/application/session/server_status_connection.dart) | 共用采样、能力检查和有超时的调用，删除多次实现的关闭判定 | 各功能仍有自己的超时、结果和权限。保留初始化未完成时关闭、Docker 权限重置与日志流的独立生命周期。 |
| [本地终端](../rust/src/api/local_terminal.rs)、[Mosh](../rust/src/api/local_terminal/mosh_session.rs)、[Telnet](../rust/src/api/local_terminal/telnet_session.rs) | 去掉两套只包装会话的客户端、重复中断通道和网络会话的虚拟 PTY 状态，共用渲染器等待 | 保留 15 秒等待、取消、缓冲上限、确认机制和 Unix 初始尺寸。Mosh 的并发关闭与 Telnet 的 EOF 刷新分开执行。 |
| [上传](../rust/src/api/ssh.rs)、[中继](../rust/src/api/sftp_relay.rs)、[续传](../rust/src/api/sftp_resume.rs)、[复制](../rust/src/api/sftp_copy.rs) | 合并写入队列、读取和超时选择，去掉两条各自推进数据块的循环 | 保留分块大小、短读、未知长度 EOF、范围验证和错误上下文。上传按已发送进度，中继按已确认进度。仅上传按原方式排空并关句柄，失效通道只在文件操作前重试一次。 |
| [端口表](../rust/src/api/port_table.rs)、[进程表](../rust/src/api/processes.rs)、[RowQuery](../rust/src/api/operation_rows.rs) | 共享查询的预处理和字段匹配，去掉两份分词及大小写转换 | 字段范围、数字的精确判断、无属主、非 ASCII 文本、分页上限和排序由各表按原规则处理。 |

### 远程桌面

| 位置 | 删除或合并的机制 | 保留的行为与边界 |
| --- | --- | --- |
| [子进程入口](../rust/src/desktop_worker/entry.rs) | 合并 RDP/VNC 的首包读取、版本检查、应答与失败退出 | 应答使用原请求 ID，保留首包即关闭、版本不符和非法消息的处理。协议会话和剪贴板租约仍独立。 |
| [帧缓冲](../rust/src/desktop_worker/frame_buffer.rs)、[模块](../rust/src/desktop_worker/mod.rs)、[Unix](../rust/src/desktop_worker/unix_handles.rs)、[Windows](../rust/src/desktop_worker/windows_handles.rs) | 把分散在两个平台的帧读写、映射共享、序号与长度校验合为一份 | 平台继续负责创建、传递和释放句柄。保留固定容量、原子发布与读取顺序、空帧和超限错误及原错误文案。 |
| [帧更新](../rust/src/desktop_frame.rs) | 合并区域打包、暂存缓冲与整帧回退的重复处理 | 保留磁贴边界、行跨度、更新序号、光标和目标容量检查。 |
| [H.264](../rust/src/desktop_h264.rs) | 合并原生解码前的样本准备和参数集处理 | 保留 AVC 格式、SPS/PPS、关键帧恢复和软件解码回退。 |

### 后台服务、代理和转发

| 位置 | 删除或合并的机制 | 保留的行为与边界 |
| --- | --- | --- |
| [主机密钥应答](../lib/application/daemon/daemon_host_key.dart)、[端口](../lib/application/forward/global_port_forward_controller.dart)、[X11](../lib/application/forward/x11_forwarding_controller.dart)、[项目](../lib/application/projects/code_projects_controller.dart)、[代理](../lib/application/proxy/global_dynamic_proxy_controller.dart) | 统一审核载荷解码、决策映射和后台答复 | 保留命令 ID、取消及已失效的请求处理。首次信任写入和提醒条件仍由调用方决定。 |
| [SSH 审核](../rust/src/daemon/ssh_connect.rs)、[后台状态](../rust/src/daemon/state.rs)、[项目](../rust/src/daemon/projects.rs) | 合并主机密钥载荷、提示、已知主机记录和 SSH 策略及连接链读取 | 保留目标与跳板标识、原指纹、密钥冲突处理、重试顺序和项目策略。 |
| [IPC 参数](../rust/src/daemon/ipc_server.rs) | 共用可选参数的反序列化和错误转换 | 缺省、显式空值和类型错误仍按接口区分。必填字段不变，代理专有别名仍限代理使用。 |
| [配置快照](../rust/src/daemon/state.rs) | 让多种同步结构复用自身默认值，去掉与字段默认值重复的反序列化标注 | 保留原字段名、必填 ID、网关缺省开启值和错误类型拒绝行为。 |
| [端口转发](../rust/src/daemon/forward.rs) | 合并关闭和失败分支，移除重复的变化标记。按当前启动代次一次性取出待断开会话 | 握手尚未完成时不提前取得所有权。旧连接回调不能覆盖新状态，监听失败、端口错误和停止仍按原顺序清理。 |
| [X11](../rust/src/daemon/x11.rs) | 删除移除隧道后无人读取的停止标记、重复的代次判断和状态字符串分配，合并显示器探测 | 保留后台快照的字符串值、显示器可用但没有详情与完全不可用的差别。失效回调被过滤，断开次序不变。 |
| [代理引擎](../rust/src/proxy.rs)、[代理 API](../rust/src/api/proxy.rs) | 单网关和多网关共用路由构建。删除规则中间列表和无用的网关 ID 复制 | 保留规则数量与大小阈值、双重绑定的错误优先级、单网关失败和空网关集合的监控差异。重用存活运行时，保留上游和 TUN 绑定要求。 |
| [同步规则与 TUN](../rust/src/daemon/proxy_tun.rs)、[后台代理](../rust/src/daemon/proxy.rs) | 两份代理规则结构合为一份，合并 IP 与网段解析、网关链定位和地址去重 | 序列化字段不变。TUN 单独执行严格命名、保留地址及顺序要求。跳板超限、环和缺失节点的回退保留。 |
| [代理运行状态](../rust/src/daemon/proxy.rs) | 删除重复的初始状态填充、监视任务取消、租约清理、阶段同步及停止路径 | 手动停止与启动失败回滚仍有各自的提前返回或继续清理策略。保留还原失败、残留租约和网关释放的状态。 |
| [代理启动和更新](../rust/src/daemon/proxy.rs) | 复用主机准备、引擎参数构造、系统代理启用与换链流程，统一错误转换 | 保留预览与首次授权差异、更新取消、失败回滚和显式清空上游与继承上游的区别。 |
| [代理快照和托盘](../rust/src/daemon/proxy.rs) | 用已有映射查找目标，删除临时 ID 集合及整份摘要的二次计算 | 读取后台全局状态前先释放内部锁。保留网关选择、TUN 状态、顺序、显示上限和溢出数量。 |
| [Flutter 代理控制器](../lib/application/proxy/global_dynamic_proxy_controller.dart) | 合并启用系统代理与换链、后台开关同步和配置回滚，减少同一状态的重复判断 | 保留串行化、首次预览、失败后的重新同步、未知阶段与动作的原回退。流量采样仍与结构变更分开通知。 |
| [上游解码](../lib/domain/proxy/upstream_proxy_decoder.dart)、[系统代理](../lib/infrastructure/proxy/desktop_system_proxy.dart) | 共用代理地址、类型与端口解码 | 系统配置的严格整数与别名规则、后台快照数值转整型的兼容行为分开配置。 |
| [进程执行](../lib/infrastructure/proxy/proxy_command.dart)、[代理查询](../lib/infrastructure/proxy/desktop_system_proxy_lookup.dart)、[Linux 写入](../lib/infrastructure/proxy/linux_system_proxy.dart) | 合并启动子进程、读取输出和超时终止 | 保留查询 5 秒、修改 15 秒，继续消费输出与错误流并维持调用方的失败策略。 |
| [托盘控制器](../lib/application/tray/system_tray_controller.dart)、[后台菜单](../rust/src/daemon/tray_menu.rs) | 合并可见项截取、代理功能状态、语言选择和多个停止项的组装 | 保留常规 10 条、会话 12 条上限及溢出提示。端口摘要截断后仍检查后续远程转发，X11 去重并保留还原与错误优先级。 |

### MCP、项目和 AI

| 位置 | 删除或合并的机制 | 保留的行为与边界 |
| --- | --- | --- |
| [命令解析](../rust/src/daemon/ops_parsers.rs) | 改用字符串匹配迭代器，移除单词位置列表及多套前缀、参数、管道和选项匹配 | 保留 ASCII 词边界与混合 Unicode 文本、`mkfs.`、管道首命令、分隔符、敏感内容的子串判定和 UTF-16 长度语义。 |
| [共用定义](../rust/src/daemon/mcp/mod.rs)、[运维工具](../rust/src/daemon/mcp_ops_schema.rs)、[项目协议](../rust/src/daemon/project_protocol.rs) | 删除重复的对象和数组描述、属性中间向量、编码、查找及读取范围定义 | 保留不同接口的大小写、必填项、空数组约束、`session_id`、`oldText`、12 与 32 的不同上限，以及按能力显示的工具。 |
| [后台工具分发](../rust/src/daemon/mcp_ops.rs) | 工具执行统一返回目标和结果，合并审计出口、错误及文本响应，去掉非 UI 路径的多余参数克隆 | 只记录一次审计。保留 UI 和后台的分派、显式会话参数、拒绝与失败状态、取消注销后的策略与代次复查、按操作失效的缓存。 |
| [后台主机和会话](../rust/src/daemon/mcp_ops.rs) | 去掉连接目标列表复制、会话选择和标签格式的重复实现 | 只克隆选中的主机。保留 UI 优先级、未指定会话时零个或多个候选的错误、空白 ID、UI 缺省端口和后台实际用户名。 |
| [后台采样和取消](../rust/src/daemon/mcp_ops.rs) | 合并取消登记、采样等待与错误映射，移除不含异步操作的异步包装 | 保留 20 秒采样超时、取消清理、端口和 Docker 标识、SFTP 分页与响应字段。 |
| [项目工具](../rust/src/daemon/project_protocol.rs)、[远程代码输出](../rust/src/daemon/mcp_ops_remote_code.rs) | 从工具名取得操作名，合并 UTF-16 偏移与分页，减少日志切片复制 | 保留握手、锁定、任务授权和审核顺序，拒绝切开代理对的偏移，构建日志越界仍按原语义返回。 |
| [Flutter MCP 执行器](../lib/application/mcp/mcp_tool_executor.dart)、[AI 工具](../lib/application/ai/agent_tools.dart) | 合并两种打开服务的流程，删除等待中与已就绪的重复响应组装 | `connect_host` 仍只接受 SSH，`open_service` 保留通用协议。响应字段、审计次数与就绪条件保持原样，只有就绪后才附加会话。 |
| [模型接口](../lib/application/ai/agent_api.dart)、[AI 控制器](../lib/application/ai/agent_controller.dart) | 合并模型上限与详情更新，收拢在途请求和所属范围 | 缺失上限时保留原回退。切换上下文后，迟到的旧请求不能清理新请求的状态。 |
| [AI 面板](../lib/presentation/ai/agent_panel.dart) | 用一次打开操作的对象身份取代五个分散字段及版本管理 | 保留新建与复用中的监听，区分连接 Future 结束和会话真正就绪。旧连接完成时不能清除新的等待状态。 |
| [会话输入](../lib/presentation/ai/agent_session_input.dart)、[AI 工作区](../lib/presentation/ai/agent_workspace.dart) | 共用标签、重名计数和面板显示后的动作 | 搜索和拖放仍使用原会话 ID 与次序。保留同 ID 对象替换、面板不可见以及恢复焦点的行为。 |

### 桌面交互、密钥和运维界面

| 位置 | 删除或合并的机制 | 保留的行为与边界 |
| --- | --- | --- |
| [选择状态](../lib/presentation/components/indexed_selection_state.dart)、[普通列表](../lib/presentation/components/app_indexed_selection.dart)、[终端历史](../lib/presentation/terminal/terminal_history_panel.dart) | 合并监听器安装、替换与释放，移除历史列表的额外选择组件 | 普通列表仍夹紧索引，历史列表允许未选中。更换监听源时解绑旧源，只更新前后选中行。 |
| [历史行](../lib/presentation/terminal/terminal_history_panel.dart) | 行状态直接维护悬浮通知，以可空操作回调替代重复的可运行、可保存标记 | 保留移出时重置、本次命令内容、菜单禁用与隐藏的区别。 |
| [指令表单](../lib/presentation/components/quick_command_fields.dart)、[历史保存](../lib/presentation/terminal/terminal_history_save_dialog.dart)、[指令设置](../lib/presentation/settings/quick_commands_settings_section.dart) | 合并输入框、校验、弹窗、编辑按钮和拖放文本构造 | 保留控件键、不同的自动聚焦、禁用智能标点、尾部空白、重复提交保护与分组拖放。 |
| [主机卡片](../lib/presentation/shell/widgets/host_card_panel.dart)、[端口](../lib/presentation/forward/port_forward_center_panel.dart)、[X11](../lib/presentation/forward/x11_forward_center_panel.dart)、[代理](../lib/presentation/proxy/dynamic_proxy_center_panel.dart) | 合并三套搜索、拖放、弹出菜单、卡片定位与跳板显示 | 保留键、锚点、动画时长和曲线、焦点与清空动作、冲突徽标、端口草稿保护和代理观察者。 |
| [规则预览](../lib/presentation/proxy/proxy_rule_preview_dialog.dart)、[侧栏](../lib/presentation/shell/widgets/sidebar.dart) | 分别合并规则单元格和文件夹菜单的重复结构 | 保留每列内容、三类目录动作。仅在所需控制器都存在时提供原部署入口。 |
| [终端面板布局](../lib/presentation/terminal/terminal_panel_layout.dart)、[底部](../lib/presentation/terminal/terminal_bottom_panel.dart)、[侧边](../lib/presentation/terminal/terminal_side_panel.dart) | 合并展开控制器、拖拽调整、焦点和语义处理 | 保留各方向尺寸约束、停靠布局、展开动画和键盘可达性。 |
| [指纹详情](../lib/presentation/components/host_key_details.dart)、[SSH](../lib/presentation/ssh/host_key_confirmation.dart)、[RDP](../lib/presentation/rdp/rdp_certificate_prompt.dart) | 共用可复制字段和布局，移除不可达的 RDP 文案分支 | 控件键前缀、展示内容、首次信任、变更确认及取消结果由协议分别决定。 |
| [生成密钥](../lib/presentation/identities/key_generation_state.dart)、[生成弹窗](../lib/presentation/identities/ssh_key_generate_dialog.dart)、[部署弹窗](../lib/presentation/identities/public_key_deploy_dialog.dart) | 合并算法、注释、校验、提交中状态和错误显示 | 保留各入口的默认设置、校验、脱敏错误、重复操作限制和完成后的动作。 |
| [部署中心](../lib/presentation/identities/public_key_deploy_center_panel.dart)、[部署阶段](../lib/application/identities/public_key_deploy_models.dart) | 合并本地请求与身份信息，简化远程选择的等待状态，从完成与成功状态推导运行状态 | 保留上次选择和当前活动项的优先级，过期回调不得重写新请求。待执行、失败、已取消和各成功状态仍逐一可区分。 |
| [运维卡片](../lib/presentation/terminal/operation_card.dart)、[Docker](../lib/presentation/terminal/docker_manager_panel.dart)、[进程](../lib/presentation/terminal/process_manager_panel.dart)、[端口](../lib/presentation/terminal/network_ports_panel.dart)、[防火墙](../lib/presentation/terminal/firewall_panel.dart) | 合并标题、按钮、边距、提示与弱化样式 | 保留各面板独立的忙碌、终止和修改权限。Compose 与容器分别授权，保留已死亡或移除中容器的操作限制。 |
| [详情加载](../lib/presentation/terminal/operation_details_state.dart)、[容器详情](../lib/presentation/terminal/docker_details_view.dart)、[进程详情](../lib/presentation/terminal/process_details_view.dart) | 复用异步加载、失败和重试，移除页面里的重复等待状态 | 保留首次展示回退、各自的查询条件、刷新和失败信息。 |
| [格式化](../lib/domain/ssh/operation_format.dart)、[Docker 解析](../lib/infrastructure/ssh/docker_parser.dart)、[服务状态](../lib/presentation/terminal/server_status_panel.dart)、[端口终止](../lib/presentation/terminal/network_port_termination_dialog.dart) | 共用二进制字节单位和进程显示名 | 保留单位切换、精度、空名称和路径末尾斜杠的回退。端口终止仍按原 PID 分组和核对。 |
| [操作弹窗](../lib/presentation/terminal/operation_dialog.dart)、[容器](../lib/presentation/terminal/docker_container_dialog.dart)、[镜像](../lib/presentation/terminal/docker_image_dialog.dart)、[Compose](../lib/presentation/terminal/docker_compose_dialog.dart) | 合并确认、忙碌锁、返回拦截、异步失败显示和关闭逻辑 | 高风险操作的专用提示、选项与实际执行函数仍由具体弹窗提供，失败后可重试。 |
| [防火墙确认](../lib/presentation/terminal/firewall_confirm_dialog.dart)、[规则编辑](../lib/presentation/terminal/firewall_rule_dialog.dart)、[防火墙控制器](../lib/application/session/firewall_controller.dart) | 共用操作弹窗和变更入口，去掉每种操作的重复包装 | 保留每种变更的校验、确认条件、编辑上限、组合上限、权限和后台命令。 |

## 保留的相似代码与原因

- 对 [Host.copyWith](../lib/domain/entities/host.dart) 做过通用可空字段合并尝试。新写法在已有显式替换值时也提前读取了旧 getter，遇到子类覆写会改变行为。已撤回这项改写，保留[回归测试](../test/domain/host_test.dart)覆盖显式清空、类型错误和惰性读取。
- [终端核心帧](../rust/src/terminal/frame.rs)与 [Flutter 桥接帧](../rust/src/api/terminal.rs) 有相似字段。后者携带确认用序号，桥接类型参与代码生成。直接互换会改变传输边界。
- [RDP](../rust/src/rdp.rs) 与 [Page 网关](../rust/src/page.rs) 都向 rustls 委托握手验签。两者对服务器证书的处理分别涉及系统信任结果和固定指纹，保留独立的验证器。
- SSH 的两组终端用例有相似的本地测试服务器准备流程。它们分别验证终端输入输出和关闭时等待最后一帧的确认，未从测试中删掉这些独立断言。
- 各协议的握手、密码处理、主机密钥信任、TUN 与系统代理恢复、权限校验和取消顺序没有按表面相似性统一。未删除生成接口、平台宿主、依赖或测试来增加减量。

## 怎么验证

### 接口与差分核对

下列差分核对使用临时脚本，对基线快照和当前文件分别执行。基线中纳入计量的 984 个实现和测试文件均核对过 Git 对象内容。样本未发现差异，不能由此推断所有输入都等价。

| 核对范围 | 结果 | 限制 |
| --- | --- | --- |
| Dart 分析器 | 原有 517 个文件、483 个库中解析出的 14,174 个公开元素无增删或签名差异 | 对比原有路径。新建的 14 个内部辅助文件单独计入行数。快捷键枚举的私有构造写法有变，另比对运行值。 |
| Rust 语法树 | 比较出的 545 个公开声明无签名差异 | 覆盖手写源码的公开声明，未把内部可见项计为外部接口。未执行跨平台 ABI 证明。 |
| MCP 协议 | 4 种只读及远程代码配置共 70 份工具定义、120 种项目操作与能力组合、资源及提示结果一致 | 逐份比对生成内容，4 种配置间有相同工具。实际权限和撤权另用打包应用验证。 |
| 主机导入 | 16 种指定来源 22,660 例，自动识别 5,380 例，OpenSSH 3,000 例，共 31,040 例。另有 128,000 次辅助函数对照 | 含编码、错位字节、CSV、注册表、INI、主机、端口、列表及私钥字段，未使用真实凭据。 |
| 快捷键 | 6 个平台枚举值，258 组默认项，1,832,832 组按键匹配和 4,500 组覆盖修复比较一致 | 平台枚举模拟不代表已在各平台实机运行。 |
| 命令风险与合法性 | 495,600 对输入判定一致 | 只对比分类器，不执行这些命令。 |

### 回归和构建

| 执行内容 | 结果 |
| --- | --- |
| 默认 `flutter test --no-pub` | 2,501 项通过，69 项跳过。与下列启用原生库的测试有重叠，结果分开报告。 |
| Flutter 全量测试，载入本次构建的 Rust 库，启用 PagaCode、真实端口与大文件中继 | 2,566 项通过，5 项跳过。包括回环 SSH、IPv4/IPv6、TCP/UDP、186 MiB 加 77 字节断线续传与内容校验。 |
| 单独执行打包 MCP 和本机采样 | 全量测试中跳过的 5 项里，2 项已补跑通过。打包 MCP 用隔离目录、内存数据库和临时 SSH 项目验证授权、撤权、取消、应用与回滚、日志脱敏、轮转及重启恢复。macOS 实际状态采样验证了两次采集。其余 3 项只适用于 Windows。 |
| Rust 工作区默认与发布配置 | `cargo test --workspace --locked` 和追加 `--release` 的两轮分别通过 628 项。两轮各默认忽略的 25 项里，23 项单独执行通过，另 2 项由 Flutter 测试启动并核对退出状态。 |
| Rust 可选集成 | 从忽略项中另跑 9 项，全部通过。包括本机 PagaGateway 的 TLS 与明文中继、SSH/SFTP、RDP 证书审核、HTTP、SOCKS5、UDP、一次性本地身份、PagaCode、VideoToolbox 和 Docker CLI。Docker 服务端用回环模拟。 |
| Mosh | 在临时目录使用原版 `mosh-server 1.4.0`，5 项通过。覆盖 IPv4/IPv6 漫游与调整大小、粘贴去重、单向丢包恢复、远端退出及启动中取消。仅使用本机回环。 |
| RDP 与路由 | 单独执行 2 项。RDP 探针连接本机模拟端的 TLS、NLA 两种模式，核对协商结果和断开前未发送登录数据。用只读路由快照在内存重放全局转规则，检查 131,072 个规则外样本，未改动系统路由。 |
| 发布配置的专项检查 | 单独执行 7 项并通过。包括 SFTP 续传、大小文件中继、回环 SSH 与模拟时延、MCP 主机目录和默认音频设备消费静音数据。 |
| 由 Flutter 启动的 2 个 Rust 测试服务 | [项目 SSH](../test/support/project_ssh_server.dart) 和 [SFTP 复制](../test/infrastructure/rust_transfer_native_test.dart) 由 Flutter 用例拉起，均核对了退出状态。 |
| macOS 宿主集成 | 11 项通过，覆盖会话进程、VNC、RDP 纹理、本地终端、终端连接、设置布局、后台断开和关闭到托盘。 |
| 静态检查 | `flutter analyze --no-pub` 无问题。本轮修改的 107 个 Dart 文件格式无需调整。Rust 两个工作区包的格式及 `cargo clippy --workspace --locked --all-targets -- -D warnings` 通过。英文、繁体中文各检查 3,318 条翻译。 |
| macOS 发布构建 | `flutter build macos --release` 成功。主程序包含 arm64 和 x86_64。构建工具提示 Rust 插件尚未支持 Swift Package Manager，测试宿主有前台激活警告。 |
| 其余平台 | Windows 帧映射和句柄模块在临时最小工程中通过 `x86_64-pc-windows-gnu` 类型检查。Windows、Linux 的完整构建和桌面实机验收未做。 |

未用真实远端账户登录 RDP，未在系统钥匙串或需要接管本机网络的 TUN 环境执行验收。未运行的用例不记入通过数。

### 传输与目录回归

在同一台 arm64 Mac 上用独立构建目录编译基线和当前版本。两版均使用项目的 Rust 发布配置，依次运行原版、当前、当前、原版、原版、当前。每轮串行执行[续传检查](../rust/src/api/sftp_transfer_tests.rs)、[中继检查](../rust/src/api/sftp_copy_tests.rs)和[目录检查](../rust/src/daemon/mcp_ops/catalog_bench.rs)。下表按每版三轮取中位数。续传每轮每个方向执行三次，合并九次取中位数。目录每轮预热两次，测 21 次，取各轮 P50 的中位数。

| 场景与单位 | 基线 | 当前 |
| --- | ---: | ---: |
| 16 MiB 续传校验，上传 / 下载，毫秒 | 211.032 / 187.158 | 209.295 / 187.152 |
| 186 MiB 内存中继，每次请求的读写延迟依次为 0/0、2/2、1/5 毫秒，耗时秒 | 0.749 / 2.247 / 4.922 | 0.748 / 2.247 / 4.919 |
| 64 MiB 回环 SSH，读写端附加 RTT 依次为 80/80、30/160、160/30 毫秒，耗时秒 | 1.024 / 1.856 / 1.855 | 1.026 / 1.851 / 1.859 |
| 186 MiB 中继，上述三档 RTT，模拟时钟秒 | 1.52 / 2.91 / 2.91 | 1.52 / 2.91 / 2.91 |
| 60 个 16 KiB 文件，40 毫秒 RTT，逐个新建 / 复用通道，模拟时钟秒 | 24 / 14.4 | 24 / 14.4 |
| 32 / 512 / 4,096 台主机的快照应用，微秒 | 4.792 / 81.625 / 652.167 | 4.750 / 81.333 / 651.250 |
| 同规模 MCP 主机列表序列化，微秒 | 5.417 / 92.125 / 789.334 | 5.541 / 91.166 / 791.166 |
| 同规模单次 SSH 连接准备，纳秒 | 326 / 382 / 421 | 329 / 393 / 425 |

回环 SSH 三组耗时变化均在 0.25% 以内。模拟时钟用例只反映调度步骤和延迟，目录测量不含 HTTP 或远端连接。上述本机样本有增有减，不能据此推断实际广域网、跨平台吞吐或长期尾延迟。
