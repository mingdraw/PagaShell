part of 'agent_controller.dart';

const _missingSshTarget =
    'No selected ready SSH session. Specify session_id from CURRENT_CONTEXT when multiple sessions are referenced. Nothing executed.';

bool _readySshTarget(Session? target) => isReadySshSession(target);

extension _AgentInspectionOperations on AgentController {
  Future<String> _inspectSsh(
    OpsTool tool,
    Map<String, dynamic> arguments,
    Session target,
  ) async {
    final outcome = await runSshInspectionTool(
      tool,
      arguments,
      target,
      resolveLiveSession: () => _boundSession(target),
      missingTargetMessage: _missingSshTarget,
    );
    return outcome.error ?? outcome.json!;
  }
}
