import '../ai/ai_catalog.dart';
import '../mcp/mcp_server_transport.dart';

export '../ai/ai_catalog.dart' show DesktopTool;

extension DesktopToolContract on DesktopTool {
  bool get input => writes;
  bool get needsVision => input || spec.image;
  bool get needsFrame =>
      (spec.parameters['required'] as List<String>).contains('frame_id');
  Map<String, Object> schema() => spec.parameters;
  McpToolDefinition get mcp => spec.definition();
}
