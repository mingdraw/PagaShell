import 'package:flutter/widgets.dart';

import '../../application/settings/app_shortcuts.dart';

class TerminalPaneZoomIntent extends Intent {
  const TerminalPaneZoomIntent();
}

class const TerminalPaneCycleIntent(final int direction) extends Intent;

class const TerminalToolIntent(
  final AppShortcut command, {
  final bool ensureOpen = false,
}) extends Intent;
