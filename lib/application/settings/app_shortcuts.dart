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

enum ShortcutScope { workspace, terminal, files, desktop }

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
  // Keep the original preference ID for existing custom shortcuts.
  closePaneOrTab('close-settings', '关闭当前窗格或标签', ShortcutGroup.tabs),
  paneZoom._pane('pane-zoom', '最大化或还原终端窗格'),
  previousPane._pane('previous-pane', '切换到上一个终端窗格'),
  nextPane._pane('next-pane', '切换到下一个终端窗格'),
  terminalSearch._terminal('terminal-search', '查找终端内容'),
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
  terminalCopy._terminal('terminal-copy', '复制终端选区'),
  terminalPaste._terminal('terminal-paste', '粘贴到终端'),
  terminalSelectAll._terminal('terminal-select-all', '全选终端内容'),
  fontIncrease._terminal('terminal-font-increase', '放大终端字号'),
  fontDecrease._terminal('terminal-font-decrease', '缩小终端字号'),
  fontReset._terminal('terminal-font-reset', '重置终端字号'),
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

  const AppShortcut._pane(String id, String label)
    : this(id, label, ShortcutGroup.tabs, ShortcutScope.terminal);

  const AppShortcut._terminal(String id, String label)
    : this(id, label, ShortcutGroup.terminal, ShortcutScope.terminal);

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
      (this != closePaneOrTab &&
          (tabIndex == null ||
              platform == TargetPlatform.windows ||
              platform == TargetPlatform.linux));
}

enum ShortcutIssueKind { unsupported, reserved, conflict }

class const ShortcutIssue(
  final ShortcutIssueKind kind, {
  final AppShortcut? conflict,
}) implements Exception;

const _ctrl = ShortcutChord.control;
const _alt = ShortcutChord.alt;
const _shift = ShortcutChord.shift;
const _meta = ShortcutChord.meta;

int keyboardShortcutModifiers(HardwareKeyboard keyboard) =>
    (keyboard.isControlPressed ? _ctrl : 0) |
    (keyboard.isAltPressed ? _alt : 0) |
    (keyboard.isShiftPressed ? _shift : 0) |
    (keyboard.isMetaPressed ? _meta : 0);

bool isShortcutModifier(LogicalKeyboardKey key) => const <LogicalKeyboardKey>[
  .control,
  .controlLeft,
  .controlRight,
  .alt,
  .altLeft,
  .altRight,
  .shift,
  .shiftLeft,
  .shiftRight,
  .meta,
  .metaLeft,
  .metaRight,
  .altGraph,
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
  final shiftPrimary = primary | _shift;
  return switch (command) {
    .palette => [_fromKey(.keyK, action)],
    .newService => [_fromKey(.keyN, action)],
    .localTerminal => [_fromKey(.keyT, action)],
    .settings => [_fromKey(.comma, primary)],
    .sidebarSearch => [_fromKey(.keyF, primary | (mac ? _shift : _alt))],
    .nextTab => [_fromKey(.tab, _ctrl)],
    .previousTab => [_fromKey(.tab, _ctrl | _shift)],
    .closePaneOrTab => [_fromKey(.keyW, _meta)],
    .paneZoom => [
      _fromKey(.enter, shiftPrimary),
      _fromKey(.numpadEnter, shiftPrimary),
    ],
    .previousPane => [_fromKey(.bracketLeft, primary | _alt)],
    .nextPane => [_fromKey(.bracketRight, primary | _alt)],
    .terminalSearch => [_fromKey(.keyF, action)],
    .terminalHistory => [_fromKey(.keyR, shiftPrimary)],
    .splitHorizontal => [
      mac ? _fromKey(.keyL, _meta | _alt) : _fromKey(.keyH, shiftPrimary),
    ],
    .splitVertical => [
      mac ? _fromKey(.keyT, _meta | _alt) : _fromKey(.keyJ, shiftPrimary),
    ],
    // Broadcasting input is intentionally opt-in.
    .inputSync => const [],
    .recording => [_fromKey(.keyM, shiftPrimary)],
    .fileTransfer => [_fromKey(.keyO, shiftPrimary)],
    .quickCommands => [_fromKey(.keyI, shiftPrimary)],
    .docker => [_fromKey(.keyD, shiftPrimary)],
    .processes => [_fromKey(.keyP, shiftPrimary)],
    .networkPorts => [_fromKey(.keyL, shiftPrimary)],
    .firewall => [_fromKey(.keyB, shiftPrimary)],
    .crontab => [_fromKey(.keyY, shiftPrimary)],
    .serverStatus => [_fromKey(.keyS, shiftPrimary)],
    .terminalCopy => [
      _fromKey(.keyC, action),
      if (usesInsert) _fromKey(.insert, _ctrl),
    ],
    .terminalPaste => [
      _fromKey(.keyV, action),
      if (usesInsert) _fromKey(.insert, _shift),
    ],
    .terminalSelectAll => [_fromKey(.keyA, action)],
    .fontIncrease => [
      for (final key in const <LogicalKeyboardKey>[.equal, .add, .numpadAdd])
        for (final mods in [primary, shiftPrimary]) _fromKey(key, mods),
    ],
    .fontDecrease => [
      for (final key in const <LogicalKeyboardKey>[.minus, .numpadSubtract])
        _fromKey(key, action),
      if (!mac) _fromKey(.underscore, action),
    ],
    .fontReset => [_fromKey(.digit0, primary), _fromKey(.numpad0, primary)],
    .filePath => [
      _fromKey(.keyL, primary),
      if (mac) _fromKey(.keyL, _ctrl) else _fromKey(.keyD, _alt),
    ],
    .fileSearch => [_fromKey(.keyF, primary), if (mac) _fromKey(.keyF, _ctrl)],
    .desktopFullscreen => [
      _fromKey(.enter, _ctrl | _alt, PhysicalKeyboardKey.enter),
      _fromKey(.numpadEnter, _ctrl | _alt, PhysicalKeyboardKey.numpadEnter),
    ],
    _ => [
      ShortcutChord(
        LogicalKeyboardKey.digit1.keyId + command.tabIndex!,
        primary,
      ),
    ],
  };
}

class const AppShortcutBindings(
  final TargetPlatform platform, [
  final Map<String, ShortcutChord> overrides = const {},
]) {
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
    if (!_acceptsEvent(event, repeats)) return null;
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

  bool _acceptsEvent(KeyEvent event, bool repeats) =>
      !event.synthesized &&
      (event is KeyDownEvent || (repeats && event is KeyRepeatEvent)) &&
      !isAltGrText(event);

  bool accepts(AppShortcut command, KeyEvent event, {bool repeats = false}) {
    if (!_acceptsEvent(event, repeats)) return false;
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
            .tab => '⇥',
            .enter => '↩',
            .numpadEnter => '⌤',
            .space => '␣',
            .backspace => '⌫',
            .delete => '⌦',
            .arrowLeft => '←',
            .arrowRight => '→',
            .arrowUp => '↑',
            .arrowDown => '↓',
            .home => '↖',
            .end => '↘',
            .pageUp => '⇞',
            .pageDown => '⇟',
            _ => key.keyLabel,
          };
      return '${chord.has(_ctrl) ? '⌃' : ''}${chord.has(_alt) ? '⌥' : ''}'
          '${chord.has(_shift) ? '⇧' : ''}${chord.has(_meta) ? '⌘' : ''}$glyph';
    }
    final label =
        keyLabel ??
        switch (key) {
          .enter => 'Enter',
          .numpadEnter => 'Num Enter',
          .space => 'Space',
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
    recheck:
    while (true) {
      for (final command in AppShortcut.values) {
        final chord = valid[command.id];
        if (chord == null) continue;
        final issue = bindings.issueFor(command, chord);
        if (issue == null) continue;
        // Keep existing bindings when a tool gains a new default. History's
        // default changed only on macOS.
        final conflict = issue.conflict;
        if (conflict != null &&
            conflict.isTool &&
            (conflict != AppShortcut.terminalHistory ||
                platform == TargetPlatform.macOS) &&
            !valid.containsKey(conflict.id)) {
          valid[conflict.id] = ShortcutChord.unbound;
        } else {
          valid.remove(command.id);
        }
        continue recheck;
      }
      return Map.unmodifiable(valid);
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
        const <LogicalKeyboardKey>[
          .capsLock,
          .numLock,
          .scrollLock,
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
    if (mac && chord.has(_meta)) {
      if (const <LogicalKeyboardKey>[.keyQ, .keyH, .space].contains(key)) {
        return true;
      }
      // Keep ⌘M for Minimize, but allow ⇧⌘M for recording.
      if (key == LogicalKeyboardKey.keyM && mods != (_meta | _shift)) {
        return true;
      }
      if (mods == (_meta | _ctrl) && key == LogicalKeyboardKey.keyF) {
        return true;
      }
      if ((mods == _meta || mods == (_meta | _shift)) &&
          const <LogicalKeyboardKey>[
            .keyA,
            .keyC,
            .keyE,
            .keyF,
            .keyG,
            .keyJ,
            .keyV,
            .keyX,
            .keyZ,
            .semicolon,
          ].contains(key)) {
        return true;
      }
    }
    if (mac &&
        mods == (_meta | _alt) &&
        const <LogicalKeyboardKey>[.keyF, .keyV].contains(key)) {
      return true;
    }
    if (command.scope == ShortcutScope.workspace &&
        (((mods == _ctrl || (mac && mods == _meta)) && enter) ||
            (mods == _ctrl &&
                const <LogicalKeyboardKey>[
                  .keyA,
                  .keyC,
                  .keyV,
                  .keyX,
                  .keyY,
                  .keyZ,
                ].contains(key)))) {
      return true;
    }
    if (_overlap(command.scope, ShortcutScope.files) &&
        (const <LogicalKeyboardKey>[.f2, .f5, .delete].contains(key) ||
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
