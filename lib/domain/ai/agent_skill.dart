part 'generated/agent_skills.g.dart';

/// 本地内置运维手册，由模型通过 read_skill 按需加载。
class const AgentSkill(
  final String id,
  final String title,
  final String description,
  final String instructions,
) {
  static const builtIn = _skills;

  static AgentSkill? named(Object? id) => _byId[id];
  static final _byId = {for (final skill in builtIn) skill.id: skill};
}
