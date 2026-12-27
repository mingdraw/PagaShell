import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/ssh/ssh_engine.dart';
import '../localization/app_translations.dart';
import 'operations_details_scaffold.dart';

abstract class OperationDetailsState<W extends StatefulWidget, D extends Object>
    extends State<W> {
  late Future<D> _details;

  Future<D> readDetails();

  @override
  void initState() {
    super.initState();
    _details = readDetails();
  }

  Widget buildDetails({
    required String id,
    required String title,
    required String loadingLabel,
    required String fallbackError,
    required VoidCallback onBack,
    required Widget Function(D) content,
    List<Widget> Function(D?)? actions,
  }) => FutureBuilder<D>(
    future: _details,
    builder: (context, snapshot) {
      final loading = snapshot.connectionState != ConnectionState.done;
      final error = snapshot.error;
      return OperationsDetailsScaffold(
        title: title,
        onBack: onBack,
        backKey: ValueKey('$id-close'),
        refreshKey: ValueKey('$id-refresh'),
        hasError: snapshot.hasError,
        onRefresh: loading
            ? null
            : () => setState(() {
                _details = readDetails();
              }),
        actions: actions?.call(loading ? null : snapshot.data) ?? const [],
        child: loading
            ? Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const SizedBox.square(
                      dimension: 16,
                      child: shadcn.CircularProgressIndicator(),
                    ),
                    const SizedBox(width: 10),
                    Flexible(child: Text(loadingLabel)),
                  ],
                ),
              )
            : error != null
            ? Text(
                AppTranslations.error(
                  error is SshEngineException ? error.message : fallbackError,
                ),
                key: ValueKey('$id-error'),
                style: TextStyle(
                  color: shadcn.Theme.of(context).colorScheme.destructive,
                ),
              )
            : content(snapshot.requireData),
      );
    },
  );
}
