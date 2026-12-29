import '../../domain/ai/ai_catalog.dart';

export '../../domain/ai/ai_catalog.dart' show RemoteCodeTool;

/// Validate nested input even for calls that skip discovery.
extension RemoteCodeInput on RemoteCodeTool {
  Map<String, Object> schema({bool mcp = false}) => spec.schema(mcp: mcp);

  bool accepts(Map<String, dynamic> arguments, {required bool mcp}) =>
      spec.acceptsFields(arguments, mcp: mcp) &&
      spec.acceptsCombination(arguments);
}
