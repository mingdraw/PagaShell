# RDP 远程桌面

RDP 用于连接 Windows 桌面。请先在目标机器启用远程桌面，并确认账号具有远程登录权限。连接成功后，桌面会在独立标签中打开。

[返回使用指南](user-guide.md#远程桌面) · [VNC 远程桌面](vnc-service.md)

## 配置与连接

1. 新建服务，将「服务类型」切换为 RDP。默认端口自动从 22 改为 3389，默认用户名从 root 改为 administrator；已经填写的自定义端口和用户名保持不变。
2. 填写 Windows 地址、用户名和密码，按需在「高级选项」填写 Windows 域。也可绑定 RDP 密码凭证；新建 RDP 凭证同样默认使用 administrator，并支持可选 Windows 域。连接优先使用凭证填写的域，凭证未填写时沿用服务的域。SSH 私钥不能用于 RDP；切换服务类型后需重新选择协议一致的凭证。
3. 点「保存并连接」，或保存后双击服务。若弹出证书确认，详情默认折叠；可点「显示证书」查看并复制指纹。核对后点「继续连接」才会提交 Windows 登录凭据。点击「取消」会停止连接。

PagaShell 会检查证书链、有效期和连接地址。首次连接、证书变更或验证失败可能需要核对证书。验证失败或证书变更时的继续连接仅对当次有效；首次确认有效证书后会保存指纹。

## 磁盘映射

1. 编辑 RDP 服务，在「高级选项 → 磁盘映射」中逐个添加本机文件夹，每个服务最多添加 16 个。每项显示远端映射名称和本地路径，可以单独更换或移除。保存后新建连接，或在当前标签上选择「重新连接」。
2. 在远程 Windows 的资源管理器中打开「此电脑」里的重定向驱动器，也可在地址栏输入对应的路径，例如 `\\tsclient\交换文件`。每一项都可以与远程 Windows 双向复制文件。

映射名使用本地文件夹名。不同路径的同名文件夹依次加上 (2)、(3)，移除其他映射不会改变已有名称。旧配置会自动移除应用添加的 `Paga-` 前缀并保留现有编号；使用旧映射路径的快捷方式需更新。

映射默认关闭。远程 Windows 有权读写选中的文件夹，建议选择专门用来交换文件的目录。更换或移除映射后，在下次连接时生效。映射仅保存在本机；复制服务或在另一台设备导入后需重新选择文件夹。直连和两种网关均支持映射，远程 Windows 须允许驱动器重定向。

## 显示、全屏和键盘

| 控件 | 用途 |
|---|---|
| 网络状态与画质 | 在标签标题、RDP 顶部工具栏及展开的全屏固定栏实时显示四格信号图标与延迟（ms）；悬停查看实时速率、丢包与当前画质档位。默认「自动」策略会在高延迟、低带宽或丢包时自动降级到「均衡 / 流畅」以稳定帧率，网络恢复后平滑回升；也可点击手动锁定画质。 |
| 分辨率 | 默认请求 `1280×800` 建立连接，再按窗口调整。窗口尺寸太小或远端未接受自适应时，在当前连接里保留或切回初始分辨率，并在工具栏提示。远端无法切回时保留实际尺寸。 |
| 全屏 | 点击全屏图标或按 `Ctrl+Alt+Enter` 切换。顶部工具栏会自动收起，将鼠标移到顶部中央的小条上可重新显示，支持固定。选择「退出全屏」可保留连接；点击右侧「关闭当前标签」会退出全屏并关闭当前远程桌面标签。 |
| 键盘模式 | 「远端键盘」由 Windows 远端处理扫描码；「本机输入法」在本机选词，再把提交的文字发给远端。 |
| Ctrl+Alt+Del | 点击工具栏中的同名按钮，将组合键发给远端。 |

单击画面后可以使用键盘、鼠标和滚轮。`Esc` 会发给远端；切换标签或窗口失焦时，应用释放已按下的按键。

画面卡顿时可在「设置 → RDP」开启「RDP 性能模式」，然后重新连接。该选项请求远端关闭壁纸、主题特效、光标阴影和菜单动画，并在拖动时仅显示窗口轮廓。

## 网关与会话

在 RDP 服务的「高级选项 → 网关」中，可选择 SSH 网关或 [Page 网关](page-gateway.md)：

- SSH 网关先独立确认主机密钥并认证，再以 `direct-tcpip` 承载目标 RDP 连接。
- Page 网关由内网 Client 连接目标地址和端口，目标须在 Client 的访问范围内。
- 目标 RDP 服务始终独立核验证书并使用自己的 Windows 凭据。网关失败时拒绝连接，不回退直连。

旧 RDP 网关配置已停用。若原有绑定提示不可用，可改选 SSH 或 Page 网关；目标能直连时也可取消绑定。

每个远程桌面标签持有独立目标连接；关闭标签会取消在途认证并释放连接及网关资源。断线后标签显示失败，可点击重试。Windows 对同一账号的并发会话策略可能使旧会话断开。

所有 RDP 服务使用同一套图形协商，默认按窗口调整分辨率。远端报告图形错误并结束连接时，标签会保留错误码供排查。

macOS、Windows、Linux 上都会为每个 RDP（直连、SSH 网关、Page 网关）和 VNC 会话启动独立子进程。会话进程崩溃或长期无响应时，可以在该页签重连；结束一个会话不会终止其他会话。SSH 网关隧道通过父进程与桌面子进程之间的私有管道桥接。

密码沿用本机 SecretStore 存储，不进入 SQLite 或日志。RDP 与 SSH 的可信记录按协议隔离。RDP 服务不显示 SSH 文件传输和端口转发入口。

## 证书确认后仍无法连接

「继续连接」只允许本次证书例外，之后仍需完成 Windows 认证与 RDP 会话初始化。直连与网关均区分这两个失败阶段：

- 「RDP NLA 认证失败」保留 Windows 返回的 NTSTATUS、SSPI 状态名和十六进制代码。例如 `STATUS_LOGON_FAILURE / 0xC000006D` 表示 Windows 拒绝登录，单凭该代码不能断定是密码错误；权限、账号锁定或密码过期会按服务器给出的具体状态提示。
- 「RDP 会话初始化失败」表示 RDP 协议、许可或桌面能力协商阶段失败；已选择 NLA 时，此阶段发生在 NLA 通过后。普通 TLS 模式在此阶段提交 Windows 登录信息。
- 邮箱用户名、域留空是受支持的格式，不会自动改写账号或补充域。排查时保留 Windows App 中能成功连接的账号配置，并提供完整失败提示中的阶段及状态码，不需要提供密码。
- 认证成功后的断开会保留后台会话原因，包括数据接收、图形/会话处理、响应发送以及 Windows 主动结束会话的原因；取帧和输入失败使用同一个终止原因，避免只显示通用断开提示。原生任务异常退出会唤醒等待中的取帧，不将异常载荷暴露到界面。

诊断只输出固定原因与类型化状态码，不输出 SSPI 错误中的自由文本、凭据或报文内容。状态码定义见 [Microsoft NTSTATUS](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-erref/596a1078-e883-4972-9bbc-49e60bebca55)。

## 双向复制粘贴

RDP 会话通过 CLIPRDR 虚拟通道同步 Unicode 文字、多个文件和目录，无需在 Windows 安装配套程序。Windows/Linux 使用 Ctrl+C、Ctrl+X、Ctrl+V；macOS 在远程画面内也支持 Command+C、Command+X、Command+V，自动转换为 Windows 的 Ctrl 组合键，其他 Command 组合仍按原有键盘映射发送。

- 文字和文件可双向复制粘贴。在远端复制或剪切文件时，PagaShell 只记录可粘贴的格式。切到本机应用后才准备文件清单，本机应用请求剪贴板文件时才开始下载。在远端自己的目录间粘贴不会触发这条下载路径。向远端发送粘贴快捷键前会等本机最新格式列表发出，避免使用上一次的内容。
- 将 Windows 文件或目录粘贴到 Finder、资源管理器或 Linux 文件管理器时，客户端按需分块接收到临时缓存，再提供完整文件。传输时显示进度，可以取消，桌面会话继续使用。如果大文件超过目标应用的粘贴等待时间，等接收完成后再粘贴一次。跨机器文件操作始终按复制处理。
- 只对当前选中的 RDP 页签启用剪贴板通道。Windows 监听系统剪贴板变更，订阅失败或其他平台继续轮询。切到本机其他应用时暂停本机剪贴板读取和发布，继续接收尚未返回的远端文字和文件；窗口被遮挡或最小化时也保留远端接收；切换页签、应用挂起或断开后停用通道。恢复前台和粘贴前会重新读取本机内容。新的本机复制优先，系统剪贴板版本检查防止旧响应覆盖新复制的内容。剪贴板错误单独提示，不结束远程桌面。
- 文字上限为 16 MiB；每次最多 4096 个文件/目录条目，远端文件总量最多 16 GiB。文件名必须兼容 Windows，不导出符号链接、特殊文件或不安全路径。文件传输按约 1 MiB 分块处理，不把完整文件搬入 Flutter 内存。失败或取消会清理不完整缓存；已完成缓存保留供断开后粘贴，24 小时前的缓存在下次激活剪贴板时清理。
- 目标 Windows 必须允许剪贴板重定向及文件剪贴板能力；组策略或远程桌面服务器禁用时无法绕过。剪贴板通道迟迟未完成协商会单独提示检查 Windows 重定向设置或重新连接，不把超时直接归因为网关过滤或组策略。直连、SSH 网关和 Page 网关共用同一 CLIPRDR 实现。剪贴板当前不支持图片或富文本。

## 支持范围

- 支持 TLS 和 NLA/CredSSP 的密码认证。暂不支持仅 Kerberos、智能卡或需要额外桌面交互的认证，也不启用旧式标准 RDP 安全模式。
- 目前未接入音频播放或多显示器。Windows 安全桌面的保留快捷键仍由本机系统处理。

<details>
<summary>协议、渲染与开发验证</summary>

### Windows 会话隔离

- 安装目录中的 PagaShell 可执行文件以子进程模式运行 Rust，在创建 Flutter 引擎之前进入会话处理。主窗口保留证书确认和渲染，用户确认后才经私有管道传递目标与凭据；命令行不携带目标或凭据。子进程负责直连、SSH 网关及 Page 网关的 RDP/VNC 协议、解码、键鼠和 RDP 剪贴板。
- SSH 网关隧道由主进程保持 SSH 会话，经单实例、仅限本机的匿名命名管道（`DuplicateHandle` 移交未绑定 IOCP 的客户端句柄）桥接到子进程，不监听本地 TCP 端口。
- 控制和像素分开传输。启用外部纹理且走 GPU 直通路径时，子进程通过管道仅传递 DXGI 共享纹理句柄和代际号，跳过共享内存像素拷贝；CPU 合成路径和 VNC 使用按需扩容的匿名共享内存，帧内容不经管道序列化。
- 健康检查由 RDP/VNC 会话循环应答，静止画面不会触发超时。关闭会话时先尝试正常断开，1.2 秒内没有应答就终止该子进程。主进程异常退出后由 Windows Job Object 回收子进程。
- 跨平台原生回归：`flutter test -d macos integration_test/session_worker_test.dart` 或 `flutter test -d windows integration_test/session_worker_test.dart`。覆盖 RDP 和 VNC 握手无应答限时关闭、子进程终止唤醒等待，以及并行会话互不影响。Linux 使用相同用例，需在图形会话中运行。

### macOS 与 Linux 会话隔离

- 两个平台在原生 runner 创建 Flutter 引擎之前识别 worker 参数，直接进入 Rust 会话入口。控制消息通过标准输入输出传递，Unix 网关隧道通过私有 Unix socket pair 桥接，桌面帧使用仅由父子进程持有的共享内存文件描述符。
- Unix worker 不使用 Windows DXGI 共享句柄，主进程继续负责原生纹理呈现和 Flutter 回退路径。worker 的退出、RPC 超时和关闭流程与 Windows 保持相同的会话级隔离语义。
- macOS 已在 `integration_test/session_worker_test.dart` 完成实机回归。Linux 需要在 Linux 图形会话中运行同一用例后再记录实机结果。

### 剪贴板验证

```bash
flutter test test/application/rdp_clipboard_controller_test.dart test/infrastructure/system_clipboard_test.dart test/rdp_clipboard_test.dart
cargo test --manifest-path rust/Cargo.toml --locked desktop_clipboard
```

协议测试使用固定版本 IronRDP 的 CLIPRDR 编解码及 ActiveStage，覆盖复制时只确认格式、按需请求文件清单、分块下载、锁定/未锁定文件快照、超时与取消清理；组件测试覆盖三平台快捷键、远端操作期间不读取文件、切至本机、剪贴板版本冲突、进度取消和视口尺寸保持。这些本地测试不代表真实 Windows、系统文件管理器或 Windows/Linux 原生宿主已经完成端到端验收。

2026-10-29：66 项 Flutter 相关回归、70 项 Rust 回归通过（4 项环境测试跳过），静态分析、Rust 格式检查和严格 Clippy 通过，macOS Debug 完整重建并启动。该构建直连真实 Windows，验证了双向中文、换行和 emoji 文本；在 Finder 与 Windows 文件资源管理器之间往返复制包含中文文件名与嵌套目录的测试文件夹，41 字节 UTF-8 文件及 2,097,408 字节二进制文件回传后的 SHA-256 均与源文件一致。测试文件由本机生成，仅在双方临时目录中传输和保存。自动化按键注入未向 Flutter 传递修饰键，因此实机复制使用系统菜单；Command/Ctrl 组合键由组件回归覆盖，仍需真实物理键盘验收。Windows/Linux 原生宿主、远端策略禁止、大文件长时间传输与跨网关剪贴板尚未实机验证。

经网关复制回本机的延迟回归：通过组件测试复现原实现切换本机应用后取消远端响应，以及发布失败后无法用相同内容再次粘贴的问题；修复后 71 项 Flutter 相关回归、12 项 Rust 剪贴板回归通过，静态分析、Rust 格式检查和严格 Clippy 通过。macOS Debug 已完整重建，并核对应用内嵌的 Rust framework 含本次通道协商超时处理。延迟文字/文件、窗口失焦/隐藏、恢复、较新本机复制保护及原内容重试均有回归；这些结果不能单独证明实际公司网关的策略或协商状态。

### 键盘输入

- 「远端键盘」沿用远端系统处理物理扫描码。需要用本机中文输入法时，在桌面工具栏选择「本机输入法」：预编辑留在本机，选词确认后发送 Unicode；未在组词时，功能键和快捷键仍发扫描码。切换标签或失焦会关闭本机输入连接。
- Windows 连接时读取宿主键盘布局，远程视口获焦时同步 Caps Lock、Num Lock 和 Scroll Lock。使用「远端键盘」且全屏视口获焦时，Windows 临时关闭本机 IME 并捕获组合键；`Ctrl+Alt+Enter` 留给本机退出全屏。切换标签、打开菜单、切换输入模式、隐藏窗口、失焦或结束会话都会释放捕获。

### 显示与协议实现

- 握手初始桌面为 1280×800，收到首帧后默认按窗口可用区域的逻辑像素调整。窗口连续调整后等待 350 毫秒再发送，调整期间合并后续变化。固定模式只在用户选择时调整远端。动态分辨率遵循 [MS-RDPEDISP 显示布局规范](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpedisp/ea2de591-9203-42cd-9908-be7a55237d1c)，客户端像素上限为 16,777,216。
- 首条布局请求至少等到收到 Display Control 能力后的 500 毫秒再发送；先发送已排队的图形帧确认，切换期间及时确认新收到的帧，并暂缓恢复重绘。Windows 图形重置或编码错误（`0x112E` / `0x112F`）会保留错误码供界面处理。
- 自动降档和手动画质切换只调整帧确认节奏和本地显示，保持连接时协商的 EGFX 编码能力，降低弱网下因图形通道重新协商而断开的风险。
- IronRDP 声明 TLS 与 NLA/CredSSP，按服务端选择建立加密连接；NLA 使用 NTLM 密码认证。协议声明见[微软 RDP 协商规范](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpbcgr/902b090b-9cb3-4efc-92bf-ee13373371e3)。
- Rust 按显示端需求累计画面变化。传统 RDP 的 Fast-Path 和 Slow-Path 位图更新保留同一条消息中的分散矩形，将连续同行或同列的相邻块合并。每条位图更新最多输出 1,024 个区域，超出部分并入末项的包围框。原生纹理可以按实际区域提交。Flutter 回退通过 FRB DCO 传递 RGBA，优先打包连续矩形和稀疏小块，过于零散或打包收益不足时使用 128 × 128 分块或整图。RDP 画布在写入时保持不透明，光标与窗口表面保留各自的透明度。Windows 会话期间使用 1 毫秒定时器粒度。
- RDP6 压缩位图逐行解开颜色平面，传统位图、GDI 缓存和 EGFX 直接生成不透明 RGBA。按源位图的行宽处理填充列，按目标矩形裁剪，保留各路径的行方向。实测区分[实时编码与预编码回放](performance.md#desktop-planar-20261213)。
- 传统 RDP6 位图校验完所有颜色平面后，可直接反向逐行写入 RGBA 桌面。软件光标覆盖画面或目标为其他像素格式时保留中间缓冲。同一平面内，只有整行压缩字节与已验证的零差分行完全一致时，才复制上一行。见[单次位图与连续按键实测](performance.md#desktop-pitch-20261213)。
- EGFX 软件合成时，同一画布内的单目标滚动按覆盖方向移动，跨画布按源行宽读取实际可见的像素。同一画布有多个目标位置时保留源快照，以免前一次复制破坏后续输入。纯色矩形按行填充。见 [4K 滚动与填色实测](performance.md#desktop-paint-20261213)。
- RDP 建连后等待有效图形。EGFX 重置后丢弃旧画面排队的重绘请求，等有像素内容的 `EndFrame` 再替换画面。ClearCodec 保留未覆盖的底图像素。传统位图丢弃、可检测的 EGFX 解码丢弃和图形缓存缺失会按服务器能力触发限流重绘。
- 鼠标形状与桌面像素分开，本地显示指针。键鼠事件成批发送，保留按下、释放及剪贴板同步顺序。TLS 读取、FastPath 输入发送和图形解码各有独立任务；读取使用有界队列移交原协议包。连接串行写入，分辨率重激活期间暂停用户输入发送。断开时补发已发送按键和按钮的释放。
- Flutter 依次绘制底图和不透明补丁。整屏和单个矩形直接绘制，多个矩形用 `drawRawAtlas` 批量绘制。精确补丁同时重绘变化区域相邻的一圈像素，外加一像素取样边框，供[双线性采样](https://api.flutter.dev/flutter/dart-ui/FilterQuality.html)使用。新补丁完整覆盖旧批次时释放旧图。超过 16 张或三屏像素时压实成单张图，期间额外生成一张完整图像。后台标签或应用暂停时停止请求和上传。见 [4K 图集与离屏绘制实测](performance.md#desktop-atlas-20261213)。
- 桌面协商 32 位位图、RemoteFX、64 KB bulk compression、EGFX V10 和 AVC444/v2，并支持标准大小的 EGFX 位图缓存。AVC420 和 AVC444 的软件转换共用一个最多保留 72 MiB 的 RGBA 缓冲。AVC444 按列合并主辅图像的色度，先还原偶数行的色度，再逐行转换颜色。参见 [4K AVC444 软件解码实测](performance.md#desktop-avc444-20261213)。Progressive 像素及 ClearCodec 补丁复用缓冲，Progressive 只跳过解码失败的块。多数 EndFrame 直接从合成表面写入桌面画布，批次里需要保留中间画面时仍使用像素快照。逆 DWT 和 YUV 转换可使用宿主支持的 SIMD。
- 帧确认保持 EndFrame 顺序，优先在显示端请求下一帧时发出，达到画质档位的等待上限或积压阈值也会发送。队列深度沿用 [EGFX 字节定义](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpegfx/0241e258-77ef-4a58-b426-5039ed6296ce)，按当前处理批次报告尚未解码的图形字节，不用画质档位估算。
- 收到服务器图形断开码时，「复制错误信息」附带 `[RDP-GFX …]`：协商版本、当前布局收到的编码、尺寸、最近布局/重绘/重置的相对时刻、图形更新丢弃计数和是否使用 UDP。网络延迟和丢包率可从工具栏的网络状态查看。诊断字段只在当前会话内保留。
- 性能验收使用 Profile 或 Release 构建。`--dart-define=PAGASHELL_RDP_PERFORMANCE=true` 可设置性能模式的初始值。实际帧率由编码、网络、远端负载和显示端消费共同决定。原生库与桥接接口变更后必须退出应用并完整重建。
- 回归覆盖服务类型、默认端口、密码凭证保留、复制与持久化、证书门禁、标签取消/关闭/重试、缩放坐标、键鼠顺序、分块像素合成与图集压实、独立光标和后台暂停；Rust 使用本地生成的 H.264 压缩帧验证 EGFX 能力协商、解码像素和帧确认。初始与 EGFX 重置画面共用 16,777,216 像素上限。
- 已在 macOS Debug 直连 Windows 验证桌面显示和上述画面变化；本次未测量真实帧率、操作时延或与 Windows App 的性能差距，长期稳定性、网关穿透和断网重连仍需实际部署环境验证。

### Windows Progressive 解码兼容性

2026-10-20 实机诊断在认证成功后捕获到 `Srl(MissingTerminator)`，发生于 EGFX `WireToSurface2` 的 RemoteFX Progressive 细化解码。Windows 会省略 SRL 数据末尾的零字节和零位，旧解码器将其视为缺失终止符并结束会话。

当前固定 IronRDP [85e88c2](https://github.com/Devolutions/IronRDP/commit/85e88c2424d8c36407f81540cc1f3cf8d3436a7d)，保留[上游 SRL 兼容修复](https://github.com/Devolutions/IronRDP/pull/2134)。解码器按所需系数数量处理尾部零位，仍拒绝非法幅值位数。会话内诊断只截取 EGFX 解码错误字段，最多 1024 字符，不采集报文、图像或凭据，也不安装全局日志订阅器。

本地回归覆盖省略尾零的 SRL、空 SRL 的有限零系数输出、非法幅值位数及实际 Progressive 系数细化；现有 H.264 像素与帧确认回归同时通过。Rust 测试 55 项通过、1 项需手动设置目标地址的握手探测跳过，`cargo fmt --check` 与 `cargo clippy --locked --all-targets -- -D warnings` 通过。macOS Debug 与 Release 构建通过；Debug 实机连接同一台 Windows 后已显示真实桌面，窗口最小化、恢复及普通按键输入、取消输入后的画面均能更新，本次验证未复现该解码断开。

### 分辨率与全屏回归

```bash
flutter test test/rdp_display_controls_test.dart test/rdp_service_test.dart test/window_header_test.dart
flutter test integration_test/rdp_display_controls_test.dart -d macos
```

2026-10-21：上述 22 项组件/单元测试和 1 项 macOS 原生窗口集成测试通过。组件测试覆盖三平台窗口指令、进出全屏时组件与画面保活、悬浮退出、快捷键和按键释放、原生退出事件、失败重试、标签关闭/失活/断开自动退出、分辨率确认/拒绝/超时、防抖及英文小窗口。原生集成测试使用内存会话和合成像素，验证真实 macOS 窗口全屏、悬浮退出和快捷键，并检查截图；不访问保存的服务、密码或真实 Windows。

Rust 回归 54 项通过、1 项环境握手探测跳过，`cargo fmt --check` 和严格 Clippy 通过。分辨率测试覆盖服务端 caps、编码与尺寸上限、等待期间输入不阻塞、断开和异常唤醒。不代表真实 Windows 已接受动态分辨率调整；Windows/Linux 原生全屏和真实 Windows 分辨率切换仍需对应运行环境验证。

### 本地渲染基准

`integration_test/rdp_rendering_performance_test.dart` 在原生 Flutter 引擎比较旧的局部更新后整屏合成与当前渲染路径。固定桌面 1280×800，覆盖局部、滚动、整屏、稀疏、缩小滚动和轮换分块更新；每种路径预热 4 次后分 4 轮交错测量共 80 次。两种路径都包含最终离屏绘制。日志记录每帧耗时的 P50 / P95、像素字节数和触发图集压实的帧耗时。

```bash
flutter test integration_test/rdp_rendering_performance_test.dart -d macos
```

该命令运行 Debug 引擎，使用本地合成像素，不包含 Windows 编码、网络或 RDP 解码耗时，结果不代表真实远程桌面 FPS。

2026-11-25 本机 macOS arm64 的合成基准中，当前路径的整屏 P95 为 782 µs、缩小滚动为 400 µs，轮换分块触发压实 5 次，压实帧最慢 566 µs。单独测量 Rust 整帧快照，在 1080p / 1440p 下把复制和补 alpha 合成一遍后，P50 分别从 477 / 692 µs 降到 166 / 216 µs。以上均为本机数据，不含 Windows 网络、解码或 GPU 呈现耗时。

2026-10-20 本机 macOS arm64 的一次测量（UTC 13:58:35.827118 至 13:58:36.206647）：

| 场景 | 旧路径总耗时 / 80 次 | 新路径总耗时 / 80 次 | 耗时变化 | 每次像素字节：旧 → 新 |
| --- | ---: | ---: | ---: | ---: |
| 128×128 局部更新 | 36,969 µs | 28,551 µs | 降低 22.8% | 65,536 → 67,600 |
| 1024×512 滚动区域 | 42,815 µs | 44,135 µs | 增加 3.1% | 2,097,152 → 2,163,200 |
| 1280×800 整屏更新 | 51,184 µs | 53,060 µs | 增加 3.7% | 4,096,000 → 4,096,000 |
| 两处相距较远的小更新 | 54,857 µs | 23,164 µs | 降低 57.8% | 3,511,724 → 135,200 |

耗时变化为 `(新路径总耗时 / 旧路径总耗时 - 1) × 100%`；该稀疏更新示例的像素量减少 96.1%。测试保留了滚动和整屏场景的少量额外开销，没有将局部更新收益推广到所有场景。GPU 工作可能异步排队，离屏图像完成时间不能直接作为屏幕呈现时间；H.264 解码收益和真实 Windows App 对比仍需远端实测。

### RDP 设置与图形加速

打开「设置 → RDP」（在「终端」之后），可以独立选择「RDP 性能模式」和「硬件加速」。设置保存后在下次连接时生效。性能模式减少远端视觉特效；硬件加速尝试启用 GPU 端 EGFX 合成和 H.264 硬件解码。两者默认关闭。

没有保存的选择时，仍接受 `--dart-define=PAGASHELL_RDP_PERFORMANCE=true` 作为性能模式初始值，接受 `PAGASHELL_RDP_GPU=1`（或 `--dart-define=PAGASHELL_RDP_GPU=true`）或 `PAGASHELL_RDP_HWDEC=1` 作为硬件加速初始值；保存值优先于启动参数。排查驱动兼容问题时，可通过 `PAGASHELL_RDP_GPU=0` 或 `PAGASHELL_RDP_HWDEC=0` 单独关闭 GPU 合成或 H.264 硬解。旧版两项硬件设置中任一开启会映射到新的「硬件加速」。

- **默认呈现**：Windows、macOS 和 Linux 都尝试使用原生外部纹理。CPU 解码的像素由 Rust 提交给宿主，Flutter 只接收画面尺寸、纹理 ID 和光标；设置 `PAGASHELL_RDP_TEXTURE=0` 可回退 Flutter 图集。
- **帧交付** 每个页签使用一条持久流，消费当前帧后发下一帧许可。隐藏或最小化时暂缓申请。原生纹理优先提交精确矩形，最多记录 1,024 个。重叠过多时回到瓦片，首帧、改尺寸和序列失步时重建完整底图。Flutter 回退保持 128 × 128 瓦片与一像素采样边框。
- **进程内 CPU 上传** macOS 和 Linux 可从不透明 RGBA 解码图像中直接读取变化区域，省去 Rust 组装中间图集或复制整屏的步骤。显示端持有图像时，协议循环最多推迟约 8 毫秒再处理会写入画面的数据，期间仍能发送帧确认。若回调仍在读旧图，下一次写入会复制一份独立图像。上传超时仍为 500 毫秒，失败或纹理已解绑时重新取完整 CPU 画面。见[原生纹理与滚屏复测](performance.md#desktop-source-20261213)。
- **Windows** 工作进程使用二进制帧头和共享内存。CPU 上传时，每个可复用的 D3D11 纹理只从上一次提交补回它错过的矩形包围盒。新补丁完全覆盖该范围时跳过复制。仍以 fence、发布代数和外部引用约束槽位复用。硬件合成通过 DXGI 共享表面传给主进程，主进程在 GPU 上拷贝到呈现纹理，并在读完前保留工作进程槽位。
- **macOS** CPU 路径轮换使用最多五个 IOSurface，只写未被占用的槽位。最近八次更新用来补齐落后的局部像素。历史失效时从最新底图恢复，外部 GPU 帧会清空旧的 CPU 历史。硬件模式的 Metal 合成器仍允许三个命令批次在途。
- **AVC420 软件解码** OpenH264 完整解码每个参考画面。存在稀疏矩形时，按原始行跨度只将覆盖区域向外对齐至 2 × 2 色度采样后转成 RGBA。区域缺失、超过 128 个或累计覆盖达到半屏时转换整图。AVC444 和原生硬件解码沿用既有路径。
- **Linux**：优先通过 `FlTextureGL` 用 `glTexSubImage2D` 上传脏块；不可用时尝试 `FlPixelBufferTexture`。GL 名字在所属上下文删除，关闭引擎也会释放剩余资源。
- **硬解与回退**：远端使用 H.264 时，Windows 探测 Media Foundation/DXVA 与 NV12 支持，macOS 尝试 VideoToolbox，Linux 尝试 FFmpeg VA-API。硬解中断时请求重绘并尝试用 OpenH264 恢复。GPU 合成或提交失败时，优先回到 CPU 解码与外部纹理；外部纹理也失败时才使用 Flutter 图集。

### GDI 缓存和传输选项

- 非 EGFX 服务端默认启用传统 MS-RDPEGDI 绘图指令与客户端缓存：协商 `Order`、`BitmapCacheRev2`（32 MiB 上限）、`GlyphCache` + 片段缓存（8 MiB 上限）与 `OffscreenBitmapCache`（7.5 MiB / 100 项声明，16 MiB 上限），支持 `DstBlt` / `PatBlt` / `ScrBlt` / `OpaqueRect` / `MultiOpaqueRect` / `MemBlt` / `FastIndex` / `FastGlyph` / `GlyphIndex` / `SwitchSurface` / `CreateOffscreenBitmap`，重激活时自动清空缓存。如需排查兼容问题，可设置 `PAGASHELL_RDP_GDI_CACHE=0` 关闭声明。
- `ScrBlt` 按重叠方向处理扫描行，同一行内允许水平重叠。`MemBlt` 读取缓存时共享像素，源和目标为同一离屏位图时保留写入前的内容。与 VNC 共用的帧编码器会合并互相包含的区域及整边对齐的连续条带。见[滚屏、拖窗与离屏缓存实测](performance.md#desktop-scroll-20261213)。
- 直连默认协商可靠 UDP Multitransport，探测限时 1.8 秒，辅助通道须使用与 TCP 相同的已核验证书。协商失败或迁移前掉线时继续走 TCP；[Soft-Sync 迁移](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpedyc/b64bcbe9-569f-4cec-906d-b02659aee043)后若通道关闭或连续重传无响应，应用提示重新连接。空闲连接仍由协议保活判定。SSH 和 Page 网关走 TCP；可用 `PAGASHELL_RDP_UDP=0` 强制直连走 TCP。
- Windows 默认启用原生光标，创建失败时使用 Flutter 位图，可用 `PAGASHELL_RDP_NATIVE_CURSOR=0` 关闭。鼠标停止后首次移动立即入队，连续移动每 8 毫秒取最新位置。点击和滚动前先发送待处理的位置。
- 滚轮空闲后，水平和垂直累计量都是整格（每格 120 单位）时立即入队。细小增量与后续连续滚动按 16 毫秒合并，保留舍入余量。RDP 每个滚轮事件最多携带 255 单位。见 [滚轮回显实测](performance.md#desktop-wheel-20261213)。
- EGFX 图形消息默认在每个会话的单个解码任务中依序处理。读取和输入独立推进，解码积压时限制网络读入量；分辨率重激活前会处理完旧图形消息。`PAGASHELL_RDP_ASYNC_DECODE=0` 可切回会话循环内解码。
- 显式设置 `PAGASHELL_RDP_BITMAP_CACHE=1` 后，CPU 合成路径可在重连时向支持 EGFX 持久缓存的远端提供位图索引。缓存以 AES-GCM 写入应用缓存目录 `rdp_bitmap_cache`，密钥由系统安全存储保护。按地址、端口、证书和账户隔离，同一地址和端口最多 32 MiB，总计最多 128 MiB。密钥或磁盘不可用时跳过缓存；关闭应用后可删除该目录。
- 本地 IronRDP 补丁（含 ClearCodec 覆盖率修复、EGFX GPU 合成挂钩、原生解码与 GPU 合成器、传统 GDI 缓存与绘图指令、UDP 固定证书配置）均基于上游 `85e88c2` 整理并导出为统一补丁文件，见 [`rust/vendor/README.md`](../rust/vendor/README.md) 与 `rust/vendor/patches/`。

### 性能对照与现场验收

- 2026-12-13 的 [4K 纹理和解码对照](performance.md#desktop-native-20261213)分别测量 CPU 脏区提交与 AVC420 解码。原先同步复制整张旧缓冲的 Metal 测试只代表旧实现。
- 在同一客户端、远端和分辨率下使用 Profile 或 Release。保持目标页签可见，逐项比较默认路径与 `PAGASHELL_RDP_TEXTURE=0`、硬件加速开关和 `PAGASHELL_RDP_UDP=0`。每次更改设置后重连。
- 设置 `PAGASHELL_RDP_TRACE_FRAMES=1` 并采集应用的 stderr，可查看 `decode_ms`、`upload_ms` 和每 120 个交付间隔的 `present_interval_p95_ms`。后者测量 Flutter 收到帧元数据的间隔；实际屏幕帧率与输入到呈现延迟需结合系统工具测量。记录主进程和 Windows 工作进程的 CPU、GPU、内存与 `DesktopNetworkStats.fps`。
- 场景覆盖静态桌面光标闪烁、窗口拖拽、快速滚屏、1080p/60 视频、调整分辨率、锁屏重连及 50 ms RTT/1% 丢包。Windows 在 125%/150% 缩放、Intel/AMD/NVIDIA 和虚拟机上核验光标热点、焦点恢复和黑块；Linux 核验 GL 增量上传、关闭和重连。加密缓存需用同一账户二次连接确认导入与命中。这些现场场景与自动回归分开记录。

### 仅探测握手

在仓库根目录执行以下命令可查看 RDP 安全协议协商、TLS 或证书解析阶段的错误，不发送登录凭据，也不创建 Windows 登录会话：

```bash
PAGASHELL_RDP_PROBE_HOST=windows.example.com cargo test --manifest-path rust/Cargo.toml --locked desktop_handshake_probe -- --ignored --nocapture
```

自定义端口可额外设置 `PAGASHELL_RDP_PROBE_PORT`。该测试默认跳过，需显式指定 `--ignored` 并设置环境变量。

</details>
