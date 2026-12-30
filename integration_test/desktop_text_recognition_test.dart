import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pagashell/application/rdp/desktop_text.dart';
import 'package:pagashell/infrastructure/rdp/local_desktop_text.dart';

Future<Uint8List> _screen(String line, {String? suffix}) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawColor(const ui.Color(0xfffafafa), ui.BlendMode.src);
  void write(String text, double y) {
    final label =
        (ui.ParagraphBuilder(
                ui.ParagraphStyle(fontFamily: 'Helvetica', fontSize: 28),
              )
              ..pushStyle(ui.TextStyle(color: const ui.Color(0xff18202b)))
              ..addText(text))
            .build();
    label.layout(const ui.ParagraphConstraints(width: 580));
    canvas.drawParagraph(label, ui.Offset(24, y));
    label.dispose();
  }

  write(line, 28);
  if (suffix != null) write(suffix, 64);
  final picture = recorder.endRecording();
  try {
    final image = await picture.toImage(640, 160);
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      return Uint8List.sublistView(data!);
    } finally {
      image.dispose();
    }
  } finally {
    picture.dispose();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('系统文字识别复核原图、局部与末尾换行，不访问真实桌面', (tester) async {
    Future<DesktopText> read(
      String value, {
      String? suffix,
      bool detail = false,
    }) async => DesktopText.read(
      const LocalDesktopText(),
      await _screen(value, suffix: suffix),
      width: 640,
      height: 160,
      detail: detail,
      active: () => true,
    );
    const code = 'MODEL1234-XY';
    final overview = await read('Drive $code');
    expect(overview.matches, [code]);
    expect(overview.conflictWith('Drive MODEL1234-XV')?.observed, code);
    final detail = await read('Drive $code', detail: true);
    expect(detail.matches.join(' '), contains(code));
    final box = (await const LocalDesktopText().detect(
      await _screen('477 GB'),
      width: 640,
      height: 160,
      detail: true,
    )).firstWhere((l) => l.text.contains('477'));
    // The detection raster is larger than the crop. A second pass must
    // still sample from the original 640 × 160 image at (24, 28).
    expect(box.x, inInclusiveRange(16, 36));
    expect(box.y, inInclusiveRange(20, 46));
    expect(
      (await read('477 GB', detail: true)).measurements,
      contains('477 GB'),
    );
    expect((await read(code, suffix: '1')).matches, isEmpty);
    expect((await read('Password $code', detail: true)).fields, isEmpty);
  }, skip: !Platform.isMacOS);
}
