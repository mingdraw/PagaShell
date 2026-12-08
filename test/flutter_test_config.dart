import 'dart:async';
import 'dart:io';

import 'package:pagashell/presentation/localization/app_translations.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  // Keep the real loopback HTTP clients used by tests without a widget binding.
  await AppTranslations.load(readAsset: (path) => File(path).readAsString());
  await testMain();
}
