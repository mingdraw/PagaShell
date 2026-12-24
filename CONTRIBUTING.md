# 参与贡献 Contributing

感谢你对 PagaShell 的关注！

## 开发环境

- Flutter stable ≥ 3.47 / Dart ≥ 3.13（`flutter --version`）；shadcn_flutter 组件需要此工具链
- Rust stable（`cargo --version`）；cargokit 随 Flutter 构建编译 SSH 引擎
- 平台工具链包括 Windows 的 Visual Studio C++ 工作负载、macOS 的 Xcode 和 Linux 的 `ninja-build libgtk-3-dev libasound2-dev`。
- 桌面构建使用 Rust（Cargo）与 Flutter 内置 Dart SDK 编译打包虚拟网卡组件（`rust/virtual_adapter/`）

```bash
flutter pub get
./scripts/build_and_run.sh  # macOS Debug，保留 Flutter 的 r / R 交互
# Windows / Linux：flutter run -d windows / flutter run -d linux
```

Release 使用 `pub.dev` 和仓库中的 `pubspec.lock`。更新并提交依赖锁文件时，请先将 `PUB_HOSTED_URL` 设为 `https://pub.dev`；可用 `flutter pub get --enforce-lockfile` 检查锁文件能否用于发布。

### 本地使用 Pub 镜像

需要通过 `pub.flutter-io.cn` 安装依赖时，在仓库根目录运行以下命令（Windows 使用 Git Bash）：

```bash
bash scripts/setup_pub_mirror.sh
export PUB_HOSTED_URL=https://pub.flutter-io.cn
flutter pub get --enforce-lockfile
```

脚本只在当前克隆配置 `pubspec.lock` 的 Git 过滤器：工作区使用镜像地址，暂存时转回 `pub.dev`。可以重复运行，已有的版本和 SHA256 改动会保留，并继续显示在 `git diff -- pubspec.lock` 中。严格安装会校验锁定的版本和 SHA256，镜像缺少匹配的包时直接报错。

### macOS 调试连接与热重载

启动脚本合并 `no_proxy` 和 `NO_PROXY`，补齐 `localhost`、`127.0.0.1` 和 IPv6 本机地址，避免 VM Service / DDS 的 WebSocket 被 HTTP 代理转发；外部代理和已有绕过项仍保留。它会先结束当前检出目录的旧 Debug 应用，再交给 `flutter run` 构建和启动。请先结束旧 Debug 应用中需要保留的连接。

- 出现 `Flutter run key commands` 后，按 `r` 热重载、按 `R` 热重启（会清空 Dart 会话状态）、按 `q` 退出。连接 VM Service 的等待阶段尚未监听这些按键；卡在这里时先按 `Ctrl+C`，若应用仍在运行，再关闭该 Debug 窗口。
- Flutter 参数直接透传，例如 `./scripts/build_and_run.sh --verbose`。使用特定 SDK 时可设置 `FLUTTER_BIN=/path/to/flutter`。
- 若直接运行 `flutter run -d macos`，请确保终端的 `no_proxy` 和 `NO_PROXY` 都包含本机地址；小写变量优先，不能只补大写。把绕过项设为终端启动时自动导出，不要只放在尚未执行的代理开关函数里。修改 `~/.zshrc` 后，已经打开的终端需要先执行 `source ~/.zshrc`，或新开一个终端标签页。
- Swift 或 Rust 原生代码、FFI 接口发生变化时，需要完整退出并重建；原生代码不能通过 Dart 热重载更新。修改 FFI 接口仍须按下面的版本生成桥接代码。
- `Failed to foreground app; open returned 1` 是 Flutter 调用 macOS 前台化失败的提示；需结合后续 VM Service 是否连接成功判断，不能单凭这一行认定应用崩溃。

从仓库根目录运行以下命令，验证调试启动和 Pub 镜像设置。

```bash
python3 -m unittest discover -s scripts/test -p '*_test.py'
```

实际调试验收仍需启动 Debug 应用，确认 VM Service 连接以及 `r` / `R` 的执行结果。

## 代码生成与检查

修改数据库表后，在仓库根目录重新生成 Drift 代码：

```bash
dart run build_runner build
```

修改 Rust FFI 接口后，使用与依赖一致的生成器版本，禁止手工修改桥接产物：

```bash
cargo install flutter_rust_bridge_codegen --version 2.13.0 --locked
flutter_rust_bridge_codegen generate
```

确保 Cargo 的可执行目录已加入 `PATH`。在 `rust/` 目录执行 `cargo fmt -p rust_lib_pagashell -p pagashell-tun-helper --check`、`cargo clippy --workspace -- -D warnings` 和 `cargo test --workspace`。Rust 测试仅在本机回环地址启动临时服务，无需真实服务器或凭据。

自研 Mosh 客户端位于 `rust/src/mosh/`。普通 Rust 测试覆盖协议编解码、包认证、乱序重组、输入确认和画面恢复。另有五项默认跳过的互操作测试，可在 macOS 或 Linux 的 `rust/` 目录运行。测试以官方 `mosh-server` 1.4.0 为对端，验证 IPv4 和 IPv6 回环连接、握手时取消、窗口缩放、UDP 断网与换端口、丢包和乱序下的长粘贴、持续刷屏时的单向中断，以及双方主动退出。若服务端程序已在 `PATH` 中，可以省略环境变量。测试无需本机 `mosh-client` 或系统 SSH 服务。

```bash
PAGASHELL_TEST_MOSH_SERVER=/path/to/mosh-server cargo test --locked -p rust_lib_pagashell embedded_mosh_ -- --ignored
```

## 翻译贡献 Translations

词表位于 [`assets/locales/`](assets/locales/)，每种翻译语言一个 UTF-8 JSON 文件，目前有英文 [`en_US.json`](assets/locales/en_US.json) 和繁体中文 [`zh_TW.json`](assets/locales/zh_TW.json)。协作者只需修改右侧的译文，保留左侧简体中文原文和 `@name`、`@count` 等参数名；简体中文直接显示原文，无需重复维护词表。

Edit the JSON values and keep the original keys and placeholders. For a new language, copy `en_US.json` to a file named for the target locale, such as `ja_JP.json`, then translate the values. A maintainer can register the locale and add it to the language picker. Missing entries fall back to the original Chinese text.

提交译文前可用 Dart SDK 检查 JSON、重复键和参数。Flutter SDK 已自带 Dart。

```bash
dart scripts/check_locales.dart
```

## 提交约定

- 提交信息遵循 [Conventional Commits](https://www.conventionalcommits.org/)：`feat: ...` / `fix: ...` / `docs: ...` / `refactor: ...` / `test: ...` / `chore: ...`
- 一个 PR 只做一件事，保持 diff 聚焦
- 提交前本地跑通：`flutter analyze && flutter test`

## 架构约束

请先阅读 [docs/DESIGN.md](docs/DESIGN.md)。核心规则：

1. 分层单向依赖：`presentation → application → domain ← infrastructure`，`domain` 层禁止依赖 Flutter
2. 凭据（密码/私钥）只能进加密 Vault，禁止出现在普通存储、日志或错误信息中
3. 不引入任何遥测、云服务依赖

## 报告问题

- Bug / 功能建议请走 [Issues](../../issues)
