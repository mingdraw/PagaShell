import '../ai/ai_catalog.dart';
import '../mcp/mcp_server_transport.dart';

export '../ai/ai_catalog.dart' show DesktopTool;

extension DesktopToolContract on DesktopTool {
  bool get input => writes;
  bool get needsVision => input || spec.image;
  bool get acceptsFinding => spec.acceptsField('finding', '');
  bool get needsFrame =>
      (schema()['required'] as List<String>).contains('frame_id');
  // The shared executor only accepts action parameters. Agent-specific
  // annotations in the model declaration are consumed before dispatch.
  Map<String, Object> schema() => spec.schema(mcp: true);
  McpToolDefinition get mcp => spec.definition();
}
