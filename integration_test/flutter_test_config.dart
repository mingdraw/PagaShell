import 'dart:async';

import 'package:integration_test/integration_test.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  await AppTranslations.load();
  await testMain();
}
