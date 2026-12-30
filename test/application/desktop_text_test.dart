import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/rdp/desktop_text.dart';
import 'package:pagashell/infrastructure/rdp/local_desktop_text.dart';

import '../support/desktop_fixture.dart';

void main() {
  late FakeDesktopText reader;
  setUp(() => reader = FakeDesktopText());
  Future<DesktopText> read({bool detail = false, bool Function()? active}) =>
      DesktopText.read(
        reader,
        Uint8List(1),
        width: 800,
        height: 600,
        detail: detail,
        active: active ?? () => true,
      );

  test('概览只返回两次识别一致的标识，不能带出整行或其他桌面文字', () async {
    reader.lines = [
      ocrLine('Model UNIT1234-XY device'),
      ocrLine('unrelated chat'),
    ];
    reader.checks = ['UNIT1234-XY'];
    final result = await read();
    expect(result.fields, {
      'untrusted_ocr': ['UNIT1234-XY'],
    });
    expect(reader.calls, [false]);
    expect(reader.strips.single, [reader.lines.first]);
  });

  test('局部保留一致的短文字，空白归一，冲突或不可读的行不拼接', () async {
    reader.lines = [
      ocrLine('容量  16 GB'),
      ocrLine('UNIT1234-XY'),
      ocrLine('点击执行'),
    ];
    reader.checks = ['UNIT1234-XV', '容量 16 GB', ''];
    final result = await read(detail: true);
    expect(result.fields, {
      'untrusted_ocr': ['容量 16 GB'],
      'ocr_conflict': true,
    });
  });

  test('截掉省略号、边界、换行尾数以及完整读数的缩短版本', () async {
    reader.lines = [
      ocrLine('UNIT1234-X'),
      ocrLine('UNIT1234-XY', x: 240),
      ocrLine('XY12000A1-'),
      ocrLine('XY12000A1...'),
      ocrLine('XY12000A1…'),
      ocrLine('XY12000A1', x: 680),
      ocrLine('XY12000A1', y: 588),
      ocrLine('UNIT9999-Z', y: 60),
      ocrLine('1', y: 74),
    ];
    expect((await read()).matches, ['UNIT1234-XY']);
    expect(reader.strips.single, hasLength(2));
  });

  test('核对只提示唯一的单字符增删替换，正确或含糊读数保持原样', () {
    const hints = DesktopText(matches: ['Model UNIT1234-XY', 'UNIT1234-AB']);
    expect(hints.conflictWith('F UNIT1234-XZ')?.observed, 'UNIT1234-XY');
    expect(hints.conflictWith('F UNIT1234-X')?.observed, 'UNIT1234-XY');
    expect(hints.conflictWith('UNIT1234-XYY')?.observed, 'UNIT1234-XY');
    expect(hints.conflictWith('F UNIT1234-XY'), isNull);
    expect(hints.conflictWith('UNIT9999-XY'), isNull);
    const ambiguous = DesktopText(matches: ['UNIT1234-XY', 'UNIT1234-XA']);
    expect(ambiguous.conflictWith('UNIT1234-XZ'), isNull);
  });

  test('单位和读数必须在两遍都相符，歧义值不参与核验，概览不传完整计数器', () async {
    reader.lines = [
      ocrLine('4% 4.30 GHz'),
      ocrLine('15.7 GB', y: 80),
      ocrLine('47.9 GB', y: 112),
      ocrLine('3600 MT/s', y: 146),
    ];
    final values = await read();
    expect(values.matches, hasLength(2));
    expect(values.matches, contains('3600 MT/s @20,146'));
    expect(values.matches.join(), isNot(contains('4.30 GHz')));
    expect(values.matches.join(), isNot(contains('4%')));
    expect(values.measurements, unorderedEquals(['4.3 GHZ', '3600 MT/S']));
    expect(values.conflictWith('4.3GHz'), isNull);
    expect(values.conflictWith('3.40 MHz'), isNull);
    expect(values.conflictWith('15.2GB'), isNull);
    expect(values.conflictWith('3.40 GHz 和 4.30 GHz'), isNull);
    final mismatch = values.conflictWith('当前频率 3.40 GHz')!;
    expect(mismatch.observed, '4.3 GHZ');
    expect(mismatch.unresolvedIn('3.4GHz'), isTrue);
    expect(mismatch.unresolvedIn('4.30 GHz'), isFalse);
    expect(values.conflictWith('3200 MT/s')?.observed, '3600 MT/S');
    reader.lines = [ocrLine('4.3GHz')];
    reader.checks = ['3.4GHz'];
    expect((await read()).conflictWith('3.4GHz'), isNull);
  });

  test('概览里侧栏型号过多也要复核数值，仍只用一次条带复读', () async {
    reader.lines = [
      for (var i = 0; i < 6; i++) ocrLine('UNIT100$i-AB', y: 20 + 25 * i),
      ocrLine('238 GB', y: 250),
      ocrLine('3600 MT/s', y: 300),
    ];
    final result = await read();
    expect(reader.strips.single, hasLength(6));
    expect(result.matches, hasLength(4));
    expect(result.matches.join().length, lessThanOrEqualTo(64));
    expect(
      result.matches,
      containsAll(['238 GB @20,250', '3600 MT/s @20,300']),
    );
  });

  test('同一帧同时核实过的型号与读数在最终表格内才做同单位比对', () {
    const hints = DesktopText(matches: ['ITEM1234-A', '238 GB @40,120']);
    final verified = hints.verifiedReading('ITEM1234-A 238.0GB')!;
    bool changed(String text) =>
        DesktopText.contradictsReading(text, [verified]);
    expect(changed('设备\n| ITEM1234-A | **256 GB** |'), isTrue);
    expect(changed('ITEM1234-A 238 GB\nITEM1234-B 256 GB'), isFalse);
    expect(changed('ITEM1234-A 256 GiB'), isFalse);
    expect(changed('ITEM1234-A 238 GB / 256 GB'), isFalse);
    expect(changed('ITEM1234-A ITEM1234-B 256 GB'), isFalse);
    expect(changed('ITEM1234-B 256 GB'), isFalse);
    expect(changed('ITEM1234-A\n256 GB'), isFalse);
    expect(hints.verifiedReading('ITEM1234-A 256 GB'), isNull);
    expect(hints.verifiedReading('ITEM1234-B 238 GB'), isNull);
    expect(hints.verifiedReading('ITEM1234-A and ITEM1234-B 238 GB'), isNull);
    expect(hints.verifiedReading('ITEM1234-A 238 GB 1 TB'), isNull);
    expect(
      DesktopText.contradictsReading('ITEM1234-A 256 GB', [
        verified,
        (code: 'ITEM1234-A', amount: '239 GB'),
      ]),
      isFalse,
    );
  });

  test('任一遍出现敏感上下文时停用该帧文字提示', () async {
    for (final text in [
      '密码',
      '密碼',
      'API_KEY',
      '验证码',
      'Sign In',
      'BEARER abc',
      'Private key',
      'Enter PIN',
    ]) {
      reader.lines = [ocrLine('UNIT1234-XY'), ocrLine(text)];
      expect((await read()).fields, isEmpty);
      expect(reader.strips, isEmpty);
    }
    reader.lines = [ocrLine('UNIT1234-XY')];
    reader.checks = ['password UNIT1234-XY'];
    expect((await read()).fields, isEmpty);
    reader.lines = [
      for (final t in [
        'foo@bar.test',
        '3891',
        '９０１２',
        '4 1 2 3',
        '123456',
        'https://host',
        'abc\u202E123',
        'ABCD1234\u0000',
      ])
        ocrLine(t),
    ];
    expect((await read(detail: true)).fields, isEmpty);
  });

  test('文字和条数受限，取消后不再复核，条带数量异常回退为空', () async {
    reader.lines = List.generate(
      90,
      (i) => ocrLine('UNIT100$i-XY', y: 10 + i * 5),
    );
    expect((await read()).matches, hasLength(2));
    expect(reader.strips.single, hasLength(4));
    expect((await read(detail: true)).matches, hasLength(8));
    expect(reader.strips.last, hasLength(8));
    final stopped = await read(active: () => false);
    expect(stopped.fields, isEmpty);
    expect(reader.strips, hasLength(2));
    reader.checks = ['UNIT1000-XY'];
    expect((await read()).fields, isEmpty);
    reader.lines = List.filled(257, ocrLine('UNIT1234-XY'));
    expect((await read()).fields, isEmpty);
    expect(reader.strips, hasLength(3));
  });

  test('Tesseract 合并同一行的文字和边界，分栏不拼接，非法位置拒收', () {
    const tsv =
        '5\t1\t1\t1\t1\t1\t30\t21\t32\t12\t93.0\tModel\n'
        '5\t1\t1\t1\t1\t2\t65\t19\t115\t14\t95.0\tUNIT1234-XY\n'
        '5\t1\t2\t1\t1\t1\t290\t21\t33\t12\t98.0\tStatus\n';
    final lines = LocalDesktopText.parseLines(tsv);
    expect(lines, hasLength(2));
    expect(lines.first, (
      text: 'Model UNIT1234-XY',
      x: 30,
      y: 19,
      width: 150,
      height: 14,
    ));
    expect(lines.last.text, 'Status');
    for (final x in ['-1', 'bad', '1600']) {
      expect(
        LocalDesktopText.parseLines(tsv.replaceFirst('\t30\t', '\t$x\t')),
        isEmpty,
      );
    }
  });
}
