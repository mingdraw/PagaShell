import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 仅在手动导出界面截图时启用，常规测试不读取系统字体或写入文件。
const widgetCaptureDir = String.fromEnvironment('PAGASHELL_CAPTURE_DIR');

const _shadcn = 'packages/shadcn_flutter';
const geistSans = (
  '$_shadcn/GeistSans',
  '$_shadcn/lib/fonts/Geist-Regular.otf',
);
const geistMono = (
  '$_shadcn/GeistMono',
  '$_shadcn/lib/fonts/GeistMono-Regular.otf',
);
const lucideIcons = (
  '$_shadcn/LucideIcons',
  '$_shadcn/lib/icons/LucideIcons.ttf',
);
const radixIcons = ('$_shadcn/RadixIcons', '$_shadcn/lib/icons/RadixIcons.otf');
const cascadiaMono = ('Cascadia Mono', 'assets/fonts/CascadiaMono-Regular.ttf');
const jetBrainsMono = (
  'JetBrains Mono',
  'assets/fonts/JetBrainsMono-Regular.ttf',
);

Future<void> loadCaptureFonts({
  String directory = widgetCaptureDir,
  List<(String, String)> fonts = const [geistSans, lucideIcons],
  bool cjk = true,
}) async {
  if (directory.isEmpty) return;
  for (final (family, asset) in fonts) {
    await (FontLoader(family)..addFont(rootBundle.load(asset))).load();
  }
  if (!cjk) return;
  final file = File('/System/Library/Fonts/STHeiti Light.ttc');
  if (file.existsSync()) {
    await (FontLoader(
      'PingFang SC',
    )..addFont(file.readAsBytes().then(ByteData.sublistView))).load();
  }
}

Future<void> captureWidget(
  WidgetTester tester,
  Key key,
  String name, {
  String directory = widgetCaptureDir,
  double pixelRatio = 1,
}) async {
  if (directory.isEmpty) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(key, skipOffstage: false),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: pixelRatio);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await Directory(directory).create(recursive: true);
      await File('$directory/$name.png')
          .writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}
