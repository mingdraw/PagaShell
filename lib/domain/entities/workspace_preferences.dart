import 'sidebar_state.dart';

enum WorkspaceMode { standard, ai }

/// AI 模式的分栏偏好独立于标准模式的服务栏和 Agent 面板。
/// 右侧工作区是否展开属于本次操作，进入 AI 模式时始终从对话开始。
class WorkspacePreferences {
  const WorkspacePreferences({
    this.mode = WorkspaceMode.standard,
    this.aiSidebarVisible = true,
    this.aiSidebarWidth = SidebarState.defaultWidth,
    this.aiWorkspaceWidth,
    this.lastConversationId,
  });

  final WorkspaceMode mode;
  final bool aiSidebarVisible;
  final double aiSidebarWidth;
  final double? aiWorkspaceWidth;
  final String? lastConversationId;

  WorkspacePreferences copyWith({
    WorkspaceMode? mode,
    bool? aiSidebarVisible,
    double? aiSidebarWidth,
    double? aiWorkspaceWidth,
    String? lastConversationId,
  }) => WorkspacePreferences(
    mode: mode ?? this.mode,
    aiSidebarVisible: aiSidebarVisible ?? this.aiSidebarVisible,
    aiSidebarWidth:
        aiSidebarWidth?.clamp(SidebarState.minWidth, SidebarState.maxWidth) ??
        this.aiSidebarWidth,
    aiWorkspaceWidth: aiWorkspaceWidth ?? this.aiWorkspaceWidth,
    lastConversationId: lastConversationId ?? this.lastConversationId,
  );

  factory WorkspacePreferences.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) return const WorkspacePreferences();
    double? size(Object? value) =>
        value is num && value.isFinite && value > 0 ? value.toDouble() : null;
    final lastId = json['lastConversationId'];
    return const WorkspacePreferences().copyWith(
      mode: json['mode'] == WorkspaceMode.ai.name
          ? WorkspaceMode.ai
          : WorkspaceMode.standard,
      aiSidebarVisible: json['aiSidebarVisible'] != false,
      aiSidebarWidth: size(json['aiSidebarWidth']),
      aiWorkspaceWidth: size(json['aiWorkspaceWidth']),
      lastConversationId:
          lastId is String && RegExp(r'^[a-f0-9]{32}$').hasMatch(lastId)
          ? lastId
          : null,
    );
  }

  Map<String, Object> toJson() => {
    'mode': mode.name,
    'aiSidebarVisible': aiSidebarVisible,
    'aiSidebarWidth': aiSidebarWidth,
    'aiWorkspaceWidth': ?aiWorkspaceWidth,
    'lastConversationId': ?lastConversationId,
  };
}
