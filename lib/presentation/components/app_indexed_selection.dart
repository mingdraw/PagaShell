import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

import 'indexed_selection_state.dart';

/// Only rebuilds a mounted row when its own selection changes.
class const AppIndexedSelection({
  required final ValueListenable<int> selection,
  required final int index,
  required final int itemCount,
  required final Widget Function(BuildContext, bool) builder,
  super.key,
}) extends StatefulWidget {
  @override
  State<AppIndexedSelection> createState() => _AppIndexedSelectionState();
}

class _AppIndexedSelectionState
    extends IndexedSelectionState<AppIndexedSelection> {
  @override
  Listenable selectionOf(AppIndexedSelection row) => row.selection;

  @override
  bool get matchesSelection =>
      widget.index == widget.selection.value.clamp(0, widget.itemCount - 1);

  @override
  Widget build(BuildContext context) => widget.builder(context, selected);
}
