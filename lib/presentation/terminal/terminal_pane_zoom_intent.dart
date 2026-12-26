import 'package:flutter/widgets.dart';

import '../../application/settings/app_shortcuts.dart';

class TerminalPaneZoomIntent extends Intent {
  const TerminalPaneZoomIntent();
}

class TerminalPaneCycleIntent extends Intent {
  const TerminalPaneCycleIntent(this.direction);

  final int direction;
}

class TerminalToolIntent extends Intent {
  const TerminalToolIntent(this.command, {this.ensureOpen = false});

  final AppShortcut command;
  final bool ensureOpen;
}
