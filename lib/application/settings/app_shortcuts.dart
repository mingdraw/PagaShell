import 'package:flutter/services.dart';

import '../../domain/entities/shortcut_chord.dart';
import '../rdp/rdp_scan_codes.dart';

enum ShortcutGroup {
  window('窗口与导航'),
  tabs('标签与分屏'),
  terminal('终端操作'),
  sshTools('SSH 工具'),
  files('文件传输'),
  desktop('远程桌面');

  const ShortcutGroup(this.label);
  final String label;
}

enum ShortcutScope { workspace, settings, terminal, files, desktop }

/// IDs in this table are stored in user preferences.
enum AppShortcut {
  palette('palette', '命令面板', ShortcutGroup.window),
  newService('new-service', '新建服务', ShortcutGroup.window),
  localTerminal('local-terminal', '打开本地终端', ShortcutGroup.window),
  settings('settings', '打开设置', ShortcutGroup.window),
  sidebarSearch('sidebar-search', '聚焦侧栏搜索', ShortcutGroup.window),
  nextTab('next-tab', '切换到下一个标签', ShortcutGroup.tabs),
  previousTab('previous-tab', '切换到上一个标签', ShortcutGroup.tabs),
  tab1.numbered('tab-1', 0),
  tab2.numbered('tab-2', 1),
  tab3.numbered('tab-3', 2),
  tab4.numbered('tab-4', 3),
  tab5.numbered('tab-5', 4),
  tab6.numbered('tab-6', 5),
  tab7.numbered('tab-7', 6),
  tab8.numbered('tab-8', 7),
  tab9.numbered('tab-9', 8),
  closeSettings(
    'close-settings',
    '关闭设置标签或 AI 模式下的工具标签',
    ShortcutGroup.tabs,
    ShortcutScope.settings,
  ),
  paneZoom(
    'pane-zoom',
    '最大化或还原终端窗格',
    ShortcutGroup.tabs,
    ShortcutScope.terminal,
  ),
  previousPane(
    'previous-pane',
    '切换到上一个终端窗格',
    ShortcutGroup.tabs,
    ShortcutScope.terminal,
  ),
  nextPane(
    'next-pane',
    '切换到下一个终端窗格',
    ShortcutGroup.tabs,
    ShortcutScope.terminal,
  ),
  terminalSearch(
    'terminal-search',
    '查找终端内容',
    ShortcutGroup.terminal,
    ShortcutScope.terminal,
  ),
  splitHorizontal.tool('terminal-split-horizontal', '左右分屏'),
  splitVertical.tool('terminal-split-vertical', '上下分屏'),
  inputSync.tool('terminal-input-sync', '切换同步输入'),
  recording.tool('terminal-recording', '开始或停止录制'),
  fileTransfer.tool('terminal-file-transfer', '打开 SFTP 文件传输'),
  quickCommands.tool('terminal-quick-commands', '常用指令'),
  terminalHistory.tool('terminal-history', '切换命令历史'),
  docker.tool('terminal-docker', 'Docker 管理'),
  processes.tool('terminal-processes', '进程管理'),
  networkPorts.tool('terminal-network-ports', '网络端口'),
  firewall.tool('terminal-firewall', '防火墙'),
  crontab.tool('terminal-crontab', '定时任务'),
  serverStatus.tool('terminal-server-status', '服务状态'),
  terminalCopy(
    'terminal-copy',
    '复制终端选区',
    ShortcutGroup.terminal,
    ShortcutScope.terminal,
  ),
  terminalPaste(
    'terminal-paste',
    '粘贴到终端',
    ShortcutGroup.terminal,
    ShortcutScope.terminal,
  ),
  terminalSelectAll(
    'terminal-select-all',
    '全选终端内容',
    ShortcutGroup.terminal,
    ShortcutScope.terminal,
  ),
  fontIncrease(
    'terminal-font-increase',
    '放大终端字号',
    ShortcutGroup.terminal,
    ShortcutScope.terminal,
  ),
  fontDecrease(
    'terminal-font-decrease',
    '缩小终端字号',
    ShortcutGroup.terminal,
    ShortcutScope.terminal,
  ),
  fontReset(
    'terminal-font-reset',
    '重置终端字号',
    ShortcutGroup.terminal,
    ShortcutScope.terminal,
  ),
  filePath('sftp-path', '编辑文件路径', ShortcutGroup.files, ShortcutScope.files),
  fileSearch('sftp-search', '搜索当前目录', ShortcutGroup.files, ShortcutScope.files),
  desktopFullscreen(
    'desktop-fullscreen',
    '切换远程桌面全屏',
    ShortcutGroup.desktop,
    ShortcutScope.desktop,
  );

  const AppShortcut(
    this.id,
    this.label,
    this.group, [
    this.scope = ShortcutScope.workspace,
  ]) : tabIndex = null;

  const AppShortcut.numbered(this.id, int this.tabIndex)
    : label = '切换到第 @number 个标签',
      group = ShortcutGroup.tabs,
      scope = ShortcutScope.workspace;

  const AppShortcut.tool(this.id, this.label)
    : group = ShortcutGroup.sshTools,
      scope = ShortcutScope.terminal,
      tabIndex = null;

  bool get isTool => group == ShortcutGroup.sshTools;

  final String id;
  final String label;
  final ShortcutGroup group;
  final ShortcutScope scope;
  final int? tabIndex;

  bool availableOn(TargetPlatform platform) =>
      platform == TargetPlatform.macOS ||
      (this != closeSettings &&
          (tabIndex == null ||
              platform == TargetPlatform.windows ||
              platform == TargetPlatform.linux));
}

enum ShortcutIssueKind { unsupported, reserved, conflict }

class ShortcutIssue implements Exception {
  const ShortcutIssue(this.kind, {this.conflict});

  final ShortcutIssueKind kind;
  final AppShortcut? conflict;
}

const _ctrl = ShortcutChord.control;
const _alt = ShortcutChord.alt;
const _shift = ShortcutChord.shift;
const _meta = ShortcutChord.meta;

int keyboardShortcutModifiers(HardwareKeyboard keyboard) =>
    (keyboard.isControlPressed ? _ctrl : 0) |
    (keyboard.isAltPressed ? _alt : 0) |
    (keyboard.isShiftPressed ? _shift : 0) |
    (keyboard.isMetaPressed ? _meta : 0);

bool isShortcutModifier(LogicalKeyboardKey key) => const [
  LogicalKeyboardKey.control,
  LogicalKeyboardKey.controlLeft,
  LogicalKeyboardKey.controlRight,
  LogicalKeyboardKey.alt,
  LogicalKeyboardKey.altLeft,
  LogicalKeyboardKey.altRight,
  LogicalKeyboardKey.shift,
  LogicalKeyboardKey.shiftLeft,
  LogicalKeyboardKey.shiftRight,
  LogicalKeyboardKey.meta,
  LogicalKeyboardKey.metaLeft,
  LogicalKeyboardKey.metaRight,
  LogicalKeyboardKey.altGraph,
].contains(key);

ShortcutChord _fromKey(
  LogicalKeyboardKey key,
  int modifiers, [
  PhysicalKeyboardKey? physical,
]) => ShortcutChord(key.keyId, modifiers, physicalKey: physical?.usbHidUsage);

List<ShortcutChord> _defaults(AppShortcut command, TargetPlatform platform) {
  if (!command.availableOn(platform)) return const [];
  final mac = platform == TargetPlatform.macOS;
  final usesInsert =
      platform == TargetPlatform.windows || platform == TargetPlatform.linux;
  final primary = mac ? _meta : _ctrl;
  final action = primary | (mac ? 0 : _shift);
  final tool = primary | _shift;
  return switch (command) {
    AppShortcut.palette => [_fromKey(LogicalKeyboardKey.keyK, action)],
    AppShortcut.newService => [_fromKey(LogicalKeyboardKey.keyN, action)],
    AppShortcut.localTerminal => [_fromKey(LogicalKeyboardKey.keyT, action)],
    AppShortcut.settings => [_fromKey(LogicalKeyboardKey.comma, primary)],
    AppShortcut.sidebarSearch => [
      _fromKey(LogicalKeyboardKey.keyF, primary | (mac ? _shift : _alt)),
    ],
    AppShortcut.nextTab => [_fromKey(LogicalKeyboardKey.tab, _ctrl)],
    AppShortcut.previousTab => [
      _fromKey(LogicalKeyboardKey.tab, _ctrl | _shift),
    ],
    AppShortcut.closeSettings => [_fromKey(LogicalKeyboardKey.keyW, _meta)],
    AppShortcut.paneZoom => [
      _fromKey(LogicalKeyboardKey.enter, primary | _shift),
      _fromKey(LogicalKeyboardKey.numpadEnter, primary | _shift),
    ],
    AppShortcut.previousPane => [
      _fromKey(LogicalKeyboardKey.bracketLeft, primary | _alt),
    ],
    AppShortcut.nextPane => [
      _fromKey(LogicalKeyboardKey.bracketRight, primary | _alt),
    ],
    AppShortcut.terminalSearch => [_fromKey(LogicalKeyboardKey.keyF, action)],
    AppShortcut.terminalHistory => [_fromKey(LogicalKeyboardKey.keyR, tool)],
    AppShortcut.splitHorizontal => [
      mac
          ? _fromKey(LogicalKeyboardKey.keyL, _meta | _alt)
          : _fromKey(LogicalKeyboardKey.keyH, tool),
    ],
    AppShortcut.splitVertical => [
      mac
          ? _fromKey(LogicalKeyboardKey.keyT, _meta | _alt)
          : _fromKey(LogicalKeyboardKey.keyJ, tool),
    ],
    // Broadcasting input is intentionally opt-in.
    AppShortcut.inputSync => const [],
    AppShortcut.recording => [_fromKey(LogicalKeyboardKey.keyM, tool)],
    AppShortcut.fileTransfer => [_fromKey(LogicalKeyboardKey.keyO, tool)],
    AppShortcut.quickCommands => [_fromKey(LogicalKeyboardKey.keyI, tool)],
    AppShortcut.docker => [_fromKey(LogicalKeyboardKey.keyD, tool)],
    AppShortcut.processes => [_fromKey(LogicalKeyboardKey.keyP, tool)],
    AppShortcut.networkPorts => [_fromKey(LogicalKeyboardKey.keyL, tool)],
    AppShortcut.firewall => [_fromKey(LogicalKeyboardKey.keyB, tool)],
    AppShortcut.crontab => [_fromKey(LogicalKeyboardKey.keyY, tool)],
    AppShortcut.serverStatus => [_fromKey(LogicalKeyboardKey.keyS, tool)],
    AppShortcut.terminalCopy => [
      _fromKey(LogicalKeyboardKey.keyC, action),
      if (usesInsert) _fromKey(LogicalKeyboardKey.insert, _ctrl),
    ],
    AppShortcut.terminalPaste => [
      _fromKey(LogicalKeyboardKey.keyV, action),
      if (usesInsert) _fromKey(LogicalKeyboardKey.insert, _shift),
    ],
    AppShortcut.terminalSelectAll => [
      _fromKey(LogicalKeyboardKey.keyA, action),
    ],
    AppShortcut.fontIncrease => [
      for (final key in [
        LogicalKeyboardKey.equal,
        LogicalKeyboardKey.add,
        LogicalKeyboardKey.numpadAdd,
      ])
        for (final mods in [primary, primary | _shift]) _fromKey(key, mods),
    ],
    AppShortcut.fontDecrease => [
      for (final key in [
        LogicalKeyboardKey.minus,
        LogicalKeyboardKey.numpadSubtract,
      ])
        _fromKey(key, primary | (mac ? 0 : _shift)),
      if (!mac) _fromKey(LogicalKeyboardKey.underscore, primary | _shift),
    ],
    AppShortcut.fontReset => [
      _fromKey(LogicalKeyboardKey.digit0, primary),
      _fromKey(LogicalKeyboardKey.numpad0, primary),
    ],
    AppShortcut.filePath => [
      _fromKey(LogicalKeyboardKey.keyL, primary),
      if (mac)
        _fromKey(LogicalKeyboardKey.keyL, _ctrl)
      else
        _fromKey(LogicalKeyboardKey.keyD, _alt),
    ],
    AppShortcut.fileSearch => [
      _fromKey(LogicalKeyboardKey.keyF, primary),
      if (mac) _fromKey(LogicalKeyboardKey.keyF, _ctrl),
    ],
    AppShortcut.desktopFullscreen => [
      _fromKey(
        LogicalKeyboardKey.enter,
        _ctrl | _alt,
        PhysicalKeyboardKey.enter,
      ),
      _fromKey(
        LogicalKeyboardKey.numpadEnter,
        _ctrl | _alt,
        PhysicalKeyboardKey.numpadEnter,
      ),
    ],
    _ => [
      ShortcutChord(
        LogicalKeyboardKey.digit1.keyId + command.tabIndex!,
        primary,
      ),
    ],
  };
}

class AppShortcutBindings {
  const AppShortcutBindings(this.platform, [this.overrides = const {}]);

  static final _platformDefaults = {
    for (final platform in TargetPlatform.values)
      platform: {
        for (final command in AppShortcut.values)
          command: List<ShortcutChord>.unmodifiable(
            _defaults(command, platform),
          ),
      },
  };
  static final _commandsById = {
    for (final command in AppShortcut.values) command.id: command,
  };
  static final _defaultIndex = {
    for (final platform in TargetPlatform.values)
      platform: {
        for (final entry in _platformDefaults[platform]!.entries)
          for (final chord in entry.value)
            (entry.key.scope, chord.keyId, chord.modifiers): entry.key,
      },
  };

  final TargetPlatform platform;
  final Map<String, ShortcutChord> overrides;

  List<ShortcutChord> defaults(AppShortcut command) =>
      _platformDefaults[platform]![command]!;

  List<ShortcutChord> effective(AppShortcut command) {
    if (!command.availableOn(platform)) return const [];
    final custom = overrides[command.id];
    if (custom == null) return defaults(command);
    return custom.isUnbound ? const [] : [custom];
  }

  /// Logical-key dispatch for the shell and terminal. Desktop full screen
  /// keeps its separate Windows physical-key handling in [accepts].
  AppShortcut? match(
    KeyEvent event,
    ShortcutScope scope, {
    bool includeWorkspace = false,
    bool repeats = false,
  }) {
    if (event.synthesized ||
        (event is! KeyDownEvent && !(repeats && event is KeyRepeatEvent))) {
      return null;
    }
    if (isAltGrText(event)) return null;
    final key = event.logicalKey.keyId;
    final modifiers = keyboardShortcutModifiers(HardwareKeyboard.instance);
    if (modifiers == 0 && (overrides.isEmpty || !_functionKey(key))) {
      return null;
    }
    for (final entry in overrides.entries) {
      if (entry.value.keyId != key || entry.value.modifiers != modifiers) {
        continue;
      }
      final command = _commandsById[entry.key];
      if (command != null &&
          command.availableOn(platform) &&
          (command.scope == scope ||
              (includeWorkspace && command.scope == ShortcutScope.workspace))) {
        return command;
      }
    }
    final index = _defaultIndex[platform]!;
    final command = index[(scope, key, modifiers)];
    if (command != null && !overrides.containsKey(command.id)) return command;
    if (!includeWorkspace) return null;
    final global = index[(ShortcutScope.workspace, key, modifiers)];
    return global != null && !overrides.containsKey(global.id) ? global : null;
  }

  ShortcutChord capture(AppShortcut command, KeyEvent event) => _fromKey(
    event.logicalKey,
    keyboardShortcutModifiers(HardwareKeyboard.instance),
    command == AppShortcut.desktopFullscreen &&
            platform == TargetPlatform.windows
        ? event.physicalKey
        : null,
  );

  bool accepts(AppShortcut command, KeyEvent event, {bool repeats = false}) {
    if (event.synthesized ||
        (event is! KeyDownEvent && !(repeats && event is KeyRepeatEvent))) {
      return false;
    }
    if (isAltGrText(event)) return false;
    final pressed = capture(command, event);
    return effective(command).any((chord) {
      if (chord.modifiers != pressed.modifiers) return false;
      return pressed.physicalKey == null
          ? chord.keyId == pressed.keyId
          : chord.physicalKey == pressed.physicalKey;
    });
  }

  bool isAltGrText(KeyEvent event) {
    if (platform != TargetPlatform.windows) return false;
    final character = event.character;
    if (character == null || character.isEmpty) return false;
    final codeUnit = character.codeUnitAt(0);
    if (codeUnit < 0x20 || codeUnit == 0x7f) return false;
    final pressed = HardwareKeyboard.instance.logicalKeysPressed;
    final altGrCombo =
        pressed.contains(LogicalKeyboardKey.controlLeft) &&
        pressed.contains(LogicalKeyboardKey.altRight) &&
        !pressed.contains(LogicalKeyboardKey.controlRight) &&
        !pressed.contains(LogicalKeyboardKey.altLeft);
    return altGrCombo || pressed.contains(LogicalKeyboardKey.altGraph);
  }

  bool acceptsWindowsFullscreenScan(int scan, int modifiers) =>
      effective(AppShortcut.desktopFullscreen).any((chord) {
        final physical = chord.physicalKey;
        return physical != null &&
            chord.modifiers == modifiers &&
            rdpScanCode(PhysicalKeyboardKey(physical)) == scan;
      });

  String label(AppShortcut command, {bool symbols = true}) {
    final keys = effective(command);
    if (keys.isEmpty) return '';
    return format(
      keys.first,
      symbols: symbols,
      keyLabel:
          command == AppShortcut.fontIncrease &&
              !overrides.containsKey(command.id)
          ? '+'
          : null,
    );
  }

  String format(ShortcutChord chord, {String? keyLabel, bool symbols = true}) {
    final key = LogicalKeyboardKey(chord.keyId);
    final mac = platform == TargetPlatform.macOS;
    if (mac && symbols) {
      final glyph =
          keyLabel ??
          switch (key) {
            LogicalKeyboardKey.tab => '⇥',
            LogicalKeyboardKey.enter => '↩',
            LogicalKeyboardKey.numpadEnter => '⌤',
            LogicalKeyboardKey.space => '␣',
            LogicalKeyboardKey.backspace => '⌫',
            LogicalKeyboardKey.delete => '⌦',
            LogicalKeyboardKey.arrowLeft => '←',
            LogicalKeyboardKey.arrowRight => '→',
            LogicalKeyboardKey.arrowUp => '↑',
            LogicalKeyboardKey.arrowDown => '↓',
            LogicalKeyboardKey.home => '↖',
            LogicalKeyboardKey.end => '↘',
            LogicalKeyboardKey.pageUp => '⇞',
            LogicalKeyboardKey.pageDown => '⇟',
            _ => key.keyLabel,
          };
      return '${chord.has(_ctrl) ? '⌃' : ''}${chord.has(_alt) ? '⌥' : ''}'
          '${chord.has(_shift) ? '⇧' : ''}${chord.has(_meta) ? '⌘' : ''}$glyph';
    }
    final label =
        keyLabel ??
        switch (key) {
          LogicalKeyboardKey.enter => 'Enter',
          LogicalKeyboardKey.numpadEnter => 'Num Enter',
          LogicalKeyboardKey.space => 'Space',
          _ => key.keyLabel,
        };
    return [
      if (chord.has(_ctrl)) 'Ctrl',
      if (chord.has(_alt)) mac ? 'Option' : 'Alt',
      if (chord.has(_shift)) 'Shift',
      if (chord.has(_meta)) mac ? 'Cmd' : 'Meta',
      label,
    ].join(' + ');
  }

  ShortcutIssue? issueFor(AppShortcut command, ShortcutChord? custom) {
    if (custom?.isUnbound == true && command.isTool) return null;
    if (!command.availableOn(platform) ||
        (custom != null && !_supported(command, custom))) {
      return const ShortcutIssue(ShortcutIssueKind.unsupported);
    }
    if (custom != null &&
        !defaults(command).any(custom.sameTrigger) &&
        _reserved(command, custom)) {
      return const ShortcutIssue(ShortcutIssueKind.reserved);
    }
    final wanted = custom == null ? defaults(command) : [custom];
    for (final other in AppShortcut.values) {
      if (other == command || !_overlap(command.scope, other.scope)) continue;
      if (effective(other).any((chord) => wanted.any(chord.sameTrigger))) {
        return ShortcutIssue(ShortcutIssueKind.conflict, conflict: other);
      }
    }
    return null;
  }

  Map<String, ShortcutChord> validOverrides() {
    final valid = <String, ShortcutChord>{
      for (final command in AppShortcut.values)
        if (command.availableOn(platform) && overrides[command.id] != null)
          command.id: overrides[command.id]!,
    };
    // One invalid override can expose its default, which may conflict with
    // another override. Recheck after each removal; valid swaps are retained.
    final bindings = AppShortcutBindings(platform, valid);
    while (true) {
      final invalid = AppShortcut.values.where((command) {
        final chord = valid[command.id];
        return chord != null && bindings.issueFor(command, chord) != null;
      }).firstOrNull;
      if (invalid == null) return Map.unmodifiable(valid);
      final conflict = bindings.issueFor(invalid, valid[invalid.id])?.conflict;
      // Keep existing bindings when a tool gains a new default. History's
      // default changed only on macOS.
      if (conflict != null &&
          conflict.isTool &&
          (conflict != AppShortcut.terminalHistory ||
              platform == TargetPlatform.macOS) &&
          !valid.containsKey(conflict.id)) {
        valid[conflict.id] = ShortcutChord.unbound;
      } else {
        valid.remove(invalid.id);
      }
    }
  }

  static bool _functionKey(int id) =>
      id >= LogicalKeyboardKey.f1.keyId && id <= LogicalKeyboardKey.f12.keyId;

  bool _supported(AppShortcut command, ShortcutChord chord) {
    final key = LogicalKeyboardKey.findKeyByKeyId(chord.keyId);
    if ((chord.modifiers & ~(_ctrl | _alt | _shift | _meta)) != 0 ||
        key == null ||
        key == LogicalKeyboardKey.escape ||
        isShortcutModifier(key) ||
        const [
          LogicalKeyboardKey.capsLock,
          LogicalKeyboardKey.numLock,
          LogicalKeyboardKey.scrollLock,
        ].contains(key)) {
      return false;
    }
    final shiftInsert =
        (platform == TargetPlatform.windows ||
            platform == TargetPlatform.linux) &&
        key == LogicalKeyboardKey.insert &&
        chord.modifiers == _shift;
    if (!_functionKey(key.keyId) &&
        !shiftInsert &&
        (chord.modifiers & (_ctrl | _alt | _meta)) == 0) {
      return false;
    }
    if (command == AppShortcut.desktopFullscreen &&
        platform == TargetPlatform.windows) {
      final physical = chord.physicalKey;
      return physical != null &&
          rdpScanCode(PhysicalKeyboardKey(physical)) != null;
    }
    return true;
  }

  static bool _overlap(ShortcutScope a, ShortcutScope b) =>
      a == b || a == ShortcutScope.workspace || b == ShortcutScope.workspace;

  bool _reserved(AppShortcut command, ShortcutChord chord) {
    final key = LogicalKeyboardKey(chord.keyId);
    final mods = chord.modifiers;
    final mac = platform == TargetPlatform.macOS;
    final enter =
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter;
    if (command.isTool &&
        command != AppShortcut.terminalHistory &&
        mods == _ctrl &&
        key.keyId >= LogicalKeyboardKey.keyA.keyId &&
        key.keyId <= LogicalKeyboardKey.keyZ.keyId) {
      return true;
    }
    if ((mac &&
            mods == (_meta | _shift) &&
            key.keyId >= LogicalKeyboardKey.digit3.keyId &&
            key.keyId <= LogicalKeyboardKey.digit6.keyId) ||
        (platform == TargetPlatform.linux &&
            mods == (_ctrl | _shift) &&
            key == LogicalKeyboardKey.keyU)) {
      return true;
    }
    if ((key == LogicalKeyboardKey.tab &&
            (mac ? chord.has(_meta) : chord.has(_alt))) ||
        (key == LogicalKeyboardKey.delete &&
            chord.has(_alt) &&
            chord.has(_ctrl)) ||
        (!mac &&
            (chord.has(_meta) ||
                (chord.has(_alt) &&
                    (key == LogicalKeyboardKey.f4 ||
                        key == LogicalKeyboardKey.space))))) {
      return true;
    }
    // OS menu equivalents and text editing / Agent submission take precedence.
    if (mac &&
        chord.has(_meta) &&
        ((const [
              LogicalKeyboardKey.keyQ,
              LogicalKeyboardKey.keyH,
              LogicalKeyboardKey.space,
            ].contains(key)) ||
            // Keep ⌘M for Minimize, but allow ⇧⌘M for recording.
            (key == LogicalKeyboardKey.keyM && mods != (_meta | _shift)) ||
            (mods == (_meta | _ctrl) && key == LogicalKeyboardKey.keyF) ||
            ((mods == _meta || mods == (_meta | _shift)) &&
                const [
                  LogicalKeyboardKey.keyA,
                  LogicalKeyboardKey.keyC,
                  LogicalKeyboardKey.keyE,
                  LogicalKeyboardKey.keyF,
                  LogicalKeyboardKey.keyG,
                  LogicalKeyboardKey.keyJ,
                  LogicalKeyboardKey.keyV,
                  LogicalKeyboardKey.keyX,
                  LogicalKeyboardKey.keyZ,
                  LogicalKeyboardKey.semicolon,
                ].contains(key)))) {
      return true;
    }
    if (mac &&
        mods == (_meta | _alt) &&
        (key == LogicalKeyboardKey.keyF || key == LogicalKeyboardKey.keyV)) {
      return true;
    }
    if (_overlap(command.scope, ShortcutScope.settings) &&
        (((mods == _ctrl || (mac && mods == _meta)) && enter) ||
            (mods == _ctrl &&
                const [
                  LogicalKeyboardKey.keyA,
                  LogicalKeyboardKey.keyC,
                  LogicalKeyboardKey.keyV,
                  LogicalKeyboardKey.keyX,
                  LogicalKeyboardKey.keyY,
                  LogicalKeyboardKey.keyZ,
                ].contains(key)))) {
      return true;
    }
    if (_overlap(command.scope, ShortcutScope.files) &&
        (const [
              LogicalKeyboardKey.f2,
              LogicalKeyboardKey.f5,
              LogicalKeyboardKey.delete,
            ].contains(key) ||
            ((chord.has(_ctrl) || chord.has(_meta)) &&
                (key == LogicalKeyboardKey.keyA ||
                    key == LogicalKeyboardKey.keyR)) ||
            (chord.has(_meta) && key == LogicalKeyboardKey.backspace) ||
            (mac
                ? mods == (_meta | _shift) && key == LogicalKeyboardKey.period
                : mods == _ctrl && key == LogicalKeyboardKey.keyH))) {
      return true;
    }
    return _overlap(command.scope, ShortcutScope.terminal) &&
        mods == _ctrl &&
        key == LogicalKeyboardKey.keyC;
  }
}
