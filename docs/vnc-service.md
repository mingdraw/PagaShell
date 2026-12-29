# VNC 远程桌面

[返回使用指南](user-guide.md#远程桌面) · [RDP 远程桌面](rdp-service.md)

## 配置与连接

1. 新建服务，类型选择 **VNC**，填写地址与端口（默认 `5900`）。
2. 填写密码，或绑定 VNC 类型凭证：
   - **连接 macOS 屏幕共享 / 远程管理**：在目标 Mac 打开「系统设置 → 通用 → 共享 → 屏幕共享」，填写可选的 **macOS 系统用户名**与密码（无需开启旧版 VNC 密码）；若留空用户名且目标 Mac 仅启用 macOS 账号认证，连接时会自动弹出登录框要求输入系统用户名与密码。
   - **连接标准 VNC（Linux / Windows / 旧版 macOS VNC 密码）**：用户名留空，仅填写 VNC 密码即可（密码留空时可在连接时输入）。
3. 可在高级选项中绑定 SSH / Page 网关；网关使用其自身凭据，目标 VNC 账号/密码单独认证。
4. 点击「保存并连接」，或双击已保存的服务。支持键盘、鼠标、滚轮、双向文本剪贴板同步、本机输入法/远端键盘切换、动态分辨率（服务端支持 `ExtendedDesktopSize` 时生效；macOS 屏幕共享等不支持动态调整的服务端自动静默保留原分辨率）、信号/延迟状态与自适应画质切换，以及工具栏的 Ctrl+Alt+Del；点击全屏按钮或按 `Ctrl+Alt+Enter` 切换全屏。连接 macOS 时自动将 `Option/Alt` 与 `Command/Win` 分别映射到远端 macOS 的 `Option (⌥)` 和 `Command (⌘)`，并保留原生 `Cmd+C/V` 快捷键。

显示默认按窗口缩放并保留宽高比（支持最高 5K/6K Retina 及 2400 万像素画面）。可在顶部工具栏或展开后的全屏固定栏在线切换「自动 / 高画质 / 均衡 / 流畅」。手动选择流畅档会请求 16 位 RGB565；使用逐次请求更新的服务端会降低刷新请求频率。自动模式同时考虑网络状况和画面更新速度。VNC 不提供 SFTP 或 SSH 端口转发入口。

macOS、Windows、Linux 默认使用原生纹理显示 VNC 画面。纹理不可用时会自动切回 Flutter 渲染，也可用 `PAGASHELL_RDP_TEXTURE=0` 启动 PagaShell 以手动切回。切走普通标签、最小化或隐藏该桌面后，未共享的会话暂停请求或订阅新画面，重新可见时显示期间合并的变更。已授权的 [Agent 或 MCP 桌面排障](ai-agent.md#rdp-和-vnc-桌面排障)可继续在后台查看画面、使用独立指针操作。仅观察、逐次批准输入和连续控制都不限时。仅观察时仍可手动操作。后两种模式会锁定本机键鼠对该桌面的输入，点击「停止控制」即可恢复。共享状态和停止按钮位于工具栏内，全屏时悬浮在右上角。

全屏时 VNC 在独立窗口中继续刷新，可与其他 RDP 或 VNC 桌面同时全屏。将鼠标移到顶部中央唤出工具栏，选择主页图标「返回 PagaShell 主窗口」继续操作其他标签。原标签显示「当前画面已全屏显示」，可「定位全屏窗口」或「移回当前标签」。「退出全屏」保留连接，关闭独立窗口或原标签只断开这一条连接。

内置 Agent 与运维 MCP 支持[桌面排障](ai-agent.md#rdp-和-vnc-桌面排障)。共享前请确认远端屏幕上没有敏感信息。VNC 文字输入经远端键盘事件发送，实际字符支持取决于服务端和目标应用。

支持 [Extended Clipboard](https://github.com/rfbproto/rfbproto/blob/master/rfbproto.rst#extended-clipboard-pseudo-encoding) 的服务端在复制时只通告有新文本，读取时才传输文本。对仅支持旧版剪贴板的服务端，请在远程画面内使用粘贴快捷键发送本机文本；对端仍可能在复制时主动推送文本。VNC 剪贴板只支持文字。

## 远端声音

「设置 → RDP → 接收远端声音」决定新连接的默认行为。点击当前 VNC 工具栏的扬声器，在「接收并播放」和「不接收」之间切换，无需断开。普通和全屏模式共用同一个状态，其他标签与保存的设置保持不变。

远端系统声音需要服务端提供 [QEMU 音频扩展](https://github.com/rfbproto/rfbproto/blob/master/rfbproto.rst#qemu-audio-pseudo-encoding)。标准 RFB 只提供 [Bell 响铃事件](https://www.rfc-editor.org/rfc/rfc6143.html#section-7.6.3)，Apple ARD 登录成功也不代表支持音频扩展。关闭接收同时关闭本机响铃提示。Linux 响铃使用可选的 `/usr/bin/canberra-gtk-play`。

如果 QEMU 虚拟机有画面但没有声音，请检查虚拟机内选用的输出设备。启动 QEMU 时若显式指定了 `-audiodev`，请确认虚拟声卡与 [VNC 的 `audiodev` 选项](https://www.qemu.org/docs/master/system/invocation.html) 使用同一个音频后端 ID。

## 支持范围

- 支持 [RFB 3.3 / 3.7 / 3.8](https://www.rfc-editor.org/rfc/rfc6143) 与 macOS 屏幕共享（`RFB 3.889`）。
- 支持 **Apple Remote Desktop（ARD，安全类型 30）** Diffie-Hellman + AES-128 账号密码认证、标准 VNC 密码认证（安全类型 2）和无认证模式（安全类型 1）。
- 支持 RFB `ExtendedDesktopSize (-308)` 动态分辨率协商、Extended Clipboard 和旧版 `ServerCutText` / `ClientCutText` 双向文本剪贴板（含 UTF-8 / Latin-1 兼容与回环抑制）、实时网络信号/延迟监测与自适应画质（动态 `SetPixelFormat` RGB565 和刷新节奏调节）。
- 标准 VNC 与 ARD 会话画面及输入本身不经 TLS 加密；公网或跨网段访问建议搭配 SSH 网关（核验主机密钥）或[Page 网关](page-gateway.md)（支持 TLS）。
- 支持 Tight（含 JPEG）、ZRLE、RFB Zlib、Hextile、CopyRect 和 Raw。使用何种编码由服务端根据协商列表选择。
- 暂不支持 VNC TLS / VeNCrypt 或文件剪贴板/文件传输。请确认服务端启用了兼容的 RFB 或 macOS 屏幕共享方式。

<details>
<summary>协议实现、配置迁移和开发验证</summary>

### 协议实现

- Rust 引擎基于本地补丁版 `vnc-rs 0.6.0`（见 `rust/vendor/vnc-rs`），经 flutter_rust_bridge 接入。
- 客户端通过 `-259` 探测音频能力。只有收到服务端确认且用户开启接收后，才会请求 48 kHz、16 位双声道 PCM 并启用传输。关闭时发送 Disable 并释放播放缓冲。音频数据直接送入会话播放队列，单独的音频能力确认不消耗画面请求。
- 兼容 `RFB 003.889` 握手并协商 `RFB 003.008`，实现 Apple ARD 安全类型 `30`（DH + MD5 + AES-128-ECB）、原生 32 位像素格式直通（含 LE BGRA / BE xRGB）、16 位 RGB565 动态切换（含光标解码）、`SetColorMapEntries` 忽略及 macOS `Option` / `Command` 键位映射。切换像素格式时会等待当前更新结束，再请求全量刷新。
- VNC 与 RDP 共享持久帧流。VNC 逐次请求时最多预取两次未交付的有效更新。支持 [ContinuousUpdates](https://github.com/rfbproto/rfbproto/blob/master/rfbproto.rst#enablecontinuousupdates) 的服务端确认能力后可主动推送。标签或窗口不可见且无后台授权、前端消费不及时或要切换像素格式时暂停推送，已在途的更新仍合并进帧缓冲。切换像素格式前等待推送停止的确认，并响应服务端的 [Fence](https://github.com/rfbproto/rfbproto/blob/master/rfbproto.rst#serverfence) 请求。
- 逐次请求时，高画质档对小范围更新缩短等待。窗口可见、显示端已准备好接收且仅有一次已完成的有效更新时，若累计变化不超过 16,384 个像素，下一次增量请求可提前 8 毫秒。空闲期最多保留两个刷新间隔的余量。可见且等待收帧时，高画质增量请求对最多 4 毫秒的唤醒延迟沿用原计划时间，避免延迟累积。积压、降档和连续推送沿用各自的节奏。持续小更新可能增加请求频率和带宽占用。
- 在高画质拉取模式下，键鼠输入成功发出后的 32 毫秒内，如果上一条含像素的更新已经交付、窗口可见且显示端正在请求下一帧，大范围更新也可按 8 毫秒间隔请求。按上一条请求的计划时间计算，同一帧的多次输入不会叠加提前量。空回复不触发加速。连续输入可能增加 CPU 与带宽占用。
- 高画质增量响应若只有一个至少 16,384 像素的图像矩形，收到并校验矩形头后，可在接收像素期间按原定时间发出下一条请求。要求窗口可见、已有底图、显示端正在等帧且没有更新积压。当前响应和预取共占两个位置，最多只有一个请求还没开始收到响应。切换像素格式前要等两条响应都完成。全量刷新、CopyRect、多矩形和连续推送不使用这项预取。见[分块传图实测](performance.md#desktop-payload-20261214)。
- macOS 和 Linux 已成功使用原生纹理后，`CopyRect` 上下移动整宽且超过半屏高的区域时，帧缓冲调整第一行的位置，只搬动需要保持原位的页眉和页脚。逻辑行跨过内存末尾时，分两段提交。切回 Flutter 前恢复常规行序。普通线性缓冲向下移动整宽区域时一次复制全部行，其余复制按重叠方向逐行处理。见[原生纹理与滚屏复测](performance.md#desktop-source-20261213)。
- ZRLE 使用 32 KiB 缓冲流解压，直接把瓦片写入可复用的矩形缓冲。调色板按每个输入字节展开 8、4 或 2 个像素，行尾只读取有效索引。RFB Zlib 使用独立的持续压缩流。Tight JPEG 回传的图像在 Rust 解码并按会话像素格式写入。
- ZRLE 真彩和调色板游程按行填充，允许跨行，超出当前瓦片时返回错误。32 位格式省略一个填充字节时，合并读取三个颜色字节和首个长度字节，跨缓冲区时补齐读取。参见[独立解码与多矩形回环实测](performance.md#desktop-zrle-20261213)。
- Tight 的紧凑 RGB 数据按最多 1,024 个像素一组从解压缓冲直接展开。Tight 和 ZRLE 共用调色板展开逻辑。32 位纯色矩形由 Tight、Hextile 或 ZRLE 直接传递颜色，遇到混合瓦片时补齐已经读取的纯色区域。只合并同帧内已经排队、颜色相同且整边相邻的填色事件。16 位及其他图像仍按协商格式展开。见 [4K 推送实测](performance.md#desktop-fills-20261213)。
- macOS 和 Linux 原生纹理借用完整帧缓冲，优先按实际变化的矩形上传。macOS 使用 BGRA 和最多四个可轮换的 IOSurface。正常行序下直接从当前帧补齐落后区域，跨界的局部补丁则从最近一次提交的纹理补齐。两段条带恰好覆盖整屏时，macOS 和 Linux 均可直接建立完整底图。Windows 子进程向原生纹理提交紧凑 BGRA 补丁。
- macOS 和 Linux 由帧请求方等待原生上传，期间协议循环仍可发送键鼠输入。绘图最多推迟约 8 毫秒，慢回调未完成时下一次写入会保留一份旧画面。上传失败、超时或纹理绑定变化时，重新获取完整 CPU 底图。见[慢回调和正常负载实测](performance.md#desktop-upload-20261214)。
- Flutter 回退和 RDP 共用 RGBA 图集。连续矩形和稀疏小块按需重绘一圈相邻像素，再加采样边框。单个矩形直接裁剪绘制，多块批量绘制。变化过密时保留 128 × 128 分块或整图，丢失基底或分辨率变化后重新发送整图。见 [4K 图集与离屏绘制实测](performance.md#desktop-atlas-20261213)。
- 常见 32 位格式在写入帧缓冲时一次完成通道排列和不透明度处理。光标保留独立的透明度。性能数据见 [4K 局部更新和整屏对照](performance.md#desktop-native-20261213)。
- [连续按键回显对照](performance.md#desktop-pulse-20261213)记录每秒 60 和 120 次输入时的画面积压、回显延迟和观察到的独立序号数。
- 键鼠输入通过 `vnc_input_batch` 批量传递并合并写入套接字。鼠标停止后首次移动立即入队，连续移动每 16 毫秒取最新位置。点击和滚动前先发送待处理的位置。支持「远端键盘」与「本机输入法」切换，失焦与关闭时释放已按键及鼠标按钮。
- 滚轮空闲后的整格输入立即入队，细小增量与后续连续滚动按 16 毫秒合并。VNC 每 120 单位对应一次滚轮按下和释放。每条输入最多传 8 格，避免在半格处拆包后重复向上取整。见 [滚轮回显实测](performance.md#desktop-wheel-20261213)。
- 实时采集内核 TCP RTT / 丢包、接收吞吐和交付帧率。VNC 自动模式也会在连续观测到有画面变化的慢更新且交付帧率不超过 10 FPS 时降级，低 RTT 时同样有效。已收到 Tight JPEG 的会话在降级时优先请求较低的 JPEG 质量。
- 识别到 Apple 屏幕共享时，自动档保留原生 32 位像素格式，按画质档依次在 ZRLE、Zlib、Hextile 等编码之间调整优先级；已收到 Tight JPEG 时也可优先选择它。当前排序是默认策略，最合适的顺序仍需在目标 Mac 上比较。
- 支持直连、SSH `direct-tcpip` 和 Page TCP 通道；每个桌面独立建立、取消和释放连接。
- Windows、macOS 和 Linux 上直连、SSH 网关与 Page 网关 VNC 会话均运行在独立子进程中（SSH 隧道通过进程私有管道桥接，不暴露本地 TCP 端口），子进程崩溃或无响应可限时关闭并在当前页签重连，回归见 `integration_test/session_worker_test.dart`。

### 凭证与升级

凭证区分 SSH / RDP / VNC，创建后协议固定，服务列表只显示匹配协议的凭证。SSH 可使用密码或私钥；RDP 使用用户名和密码；VNC 只保存密码。敏感内容仍通过 SecretStore 存储。

数据库升级至 schema 11 时，原凭证按服务及网关实际绑定分类；未使用项默认 SSH，同时用于 SSH/RDP 的项目拆分为两份并保留绑定。拆分项目初始共用密文引用，编辑时写入独立引用，删除一份时保留其他项目仍使用的密文。支持的导入版本见[配置迁移](configuration-transfer.md)。

### 验证边界

Rust 本机 RFB 测试覆盖握手、可选编码、连续更新的背压与可见性暂停、Fence 应答、在途帧与像素格式切换的顺序，以及键鼠和断开。Flutter 测试覆盖表单、凭证筛选、旧数据迁移、配置往返、桌面页签、重连与取消。原生桥接回路可执行：

```bash
flutter test integration_test/vnc_connection_test.dart -d macos
flutter test integration_test/vnc_connection_test.dart -d macos --dart-define=PAGASHELL_RDP_TEXTURE=0
```

该回路使用一次性的本机 RFB 服务，不读取用户保存的服务或凭据。真实 VNC 服务端、实际 SSH / Page 网关、跨平台运行与长时间连接仍需分别验收。

### 性能诊断

用 `PAGASHELL_RDP_TRACE_FRAMES=1` 从终端启动 Profile 或 Release 构建，查看 stderr 中的 `PagaShell VNC` 数值日志。日志不含图像、地址或凭据。

- `vnc_server_wait_ms`：从发出刷新请求到处理完对应更新，包含远端等待、网络接收和客户端解码；推送的更新没有对应的刷新请求。静止画面可长时间不返回增量更新。
- `vnc_frame_rects`、`vnc_rx_bytes`：每次更新的矩形和 RFB 字节数，按 Raw、ZRLE、CopyRect、Tight、Zlib 和 Hextile 统计，并单独列出 Tight JPEG 矩形数。
- `vnc_blit_ms` 累计图像写入、纯色填充和 `CopyRect` 的耗时。`vnc_snapshot_ms` 记录帧快照或纹理元数据准备耗时，`upload_ms` 记录原生纹理提交耗时。
- `present_interval_p95_ms`：Dart 收到画面的间隔 P95。暂停期间不计入统计。

在同一被控 Mac、分辨率、HiDPI 状态和网络下，各采集 10 秒的窗口拖拽、快速滚屏、静态光标移动和前后台切换。对比优化前后的帧间隔、传输字节、客户端 CPU 和内存峰值。

</details>
