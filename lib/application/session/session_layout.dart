/// 水平轴表示左右排列，垂直轴表示上下排列。
enum SessionSplitAxis { horizontal, vertical }

enum SessionSplitEdge {
  left,
  right,
  top,
  bottom;

  SessionSplitAxis get axis => this == left || this == right
      ? SessionSplitAxis.horizontal
      : SessionSplitAxis.vertical;

  bool get before => this == left || this == top;
}

/// 只记录布局和会话 ID，不持有连接或凭据。
sealed class SessionLayout {
  const SessionLayout();

  Iterable<String> get sessionIds;

  SessionLayout split(
    String target,
    String added,
    SessionSplitAxis axis, {
    bool before = false,
  });
  SessionLayout? remove(String sessionId);
}

class const SessionPane(final String sessionId) extends SessionLayout {
  @override
  Iterable<String> get sessionIds => [sessionId];

  @override
  SessionLayout split(
    String target,
    String added,
    SessionSplitAxis axis, {
    bool before = false,
  }) => sessionId == target
      ? SessionSplit(
          id: 'split-$added',
          axis: axis,
          first: before ? SessionPane(added) : this,
          second: before ? this : SessionPane(added),
        )
      : this;

  @override
  SessionLayout? remove(String id) => sessionId == id ? null : this;

  @override
  bool operator ==(Object other) =>
      other is SessionPane && other.sessionId == sessionId;

  @override
  int get hashCode => sessionId.hashCode;
}

class const SessionSplit({
  required final String id,
  required final SessionSplitAxis axis,
  required final SessionLayout first,
  required final SessionLayout second,
}) extends SessionLayout {
  @override
  Iterable<String> get sessionIds sync* {
    yield* first.sessionIds;
    yield* second.sessionIds;
  }

  @override
  SessionLayout split(
    String target,
    String added,
    SessionSplitAxis axis, {
    bool before = false,
  }) {
    final left = first.split(target, added, axis, before: before);
    final right = second.split(target, added, axis, before: before);
    if (identical(left, first) && identical(right, second)) return this;
    return SessionSplit(id: id, axis: this.axis, first: left, second: right);
  }

  @override
  SessionLayout? remove(String sessionId) {
    final left = first.remove(sessionId);
    final right = second.remove(sessionId);
    if (left == null) return right;
    if (right == null) return left;
    if (identical(left, first) && identical(right, second)) return this;
    return SessionSplit(id: id, axis: axis, first: left, second: right);
  }
}

/// 标签身份独立于其第一个窗格，关闭首个连接后仍保持原标签。
class SessionTab {
  const SessionTab({
    required this.id,
    required this.layout,
    required this.selectedSessionId,
  });

  SessionTab.single(String sessionId)
    : id = sessionId,
      layout = SessionPane(sessionId),
      selectedSessionId = sessionId;

  final String id;
  final SessionLayout layout;
  final String selectedSessionId;
  Iterable<String> get sessionIds => layout.sessionIds;
}
