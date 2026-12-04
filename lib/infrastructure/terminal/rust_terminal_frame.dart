import '../../domain/terminal/terminal_frame.dart';
import '../../src/rust/api/terminal.dart' as native;

TerminalFrame decodeTerminalFrame(native.TerminalFrame frame) => TerminalFrame(
  frameId: frame.frameId,
  columns: frame.columns,
  rows: frame.rows,
  alternate: frame.alternate,
  cursorX: frame.cursorX,
  cursorY: frame.cursorY,
  modes: frame.modes,
  cursorBlink: frame.cursorBlink,
  trimFront: frame.trimFront,
  keepRows: frame.keepRows,
  appendRows: frame.appendRows,
  lines: [
    for (final line in frame.lines)
      TerminalLine(
        id: line.id,
        wrapped: line.wrapped,
        cells: line.cells,
        clusters: line.clusters.isEmpty
            ? const {}
            : {
                for (final cluster in line.clusters)
                  cluster.column: cluster.text,
              },
      ),
  ],
  title: frame.title,
  bell: frame.bell,
);
