import 'package:flutter/widgets.dart';

/// Keep the original panel mounted while displaying an in-panel detail view.
class const AppPanelDrillDown({
  required final Widget panel,
  final Widget? details,
  super.key,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      Offstage(
        offstage: details != null,
        child: ExcludeFocus(
          excluding: details != null,
          child: ExcludeSemantics(excluding: details != null, child: panel),
        ),
      ),
      ?details,
    ],
  );
}
