import 'package:flutter/widgets.dart';

/// Keep row rebuilds local to the previous and current selection.
abstract class IndexedSelectionState<W extends StatefulWidget>
    extends State<W> {
  Listenable selectionOf(W row);
  bool get matchesSelection;
  late bool _selected;
  bool get selected => _selected;

  @override
  void initState() {
    super.initState();
    _selected = matchesSelection;
    selectionOf(widget).addListener(_onSelection);
  }

  @override
  void didUpdateWidget(covariant W oldWidget) {
    super.didUpdateWidget(oldWidget);
    final previous = selectionOf(oldWidget);
    final current = selectionOf(widget);
    if (previous != current) {
      previous.removeListener(_onSelection);
      current.addListener(_onSelection);
    }
    _selected = matchesSelection;
  }

  void _onSelection() {
    final selected = matchesSelection;
    if (_selected != selected) setState(() => _selected = selected);
  }

  @override
  void dispose() {
    selectionOf(widget).removeListener(_onSelection);
    super.dispose();
  }
}
