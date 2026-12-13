import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/host_label_catalog.dart';

void main() {
  group('HostLabelCatalog', () {
    test('规范化不透明颜色、排除内置色板、去重标签并保持顺序', () {
      final catalog = HostLabelCatalog(
        customColors: [
          0x12DC2626, // 与内置默认红色规范化后相同，应排除
          0x3314B8A6, // 应归一化为 0xFF14B8A6
          0xFF14B8A6, // 重复，应去重
          0x80F43F5E,
        ],
        tags: const [
          HostTagMeta(name: ' prod\n ', colorValue: 0x00DC2626),
          HostTagMeta(name: '   '),
          HostTagMeta(name: 'prod', colorValue: 0xFF2563EB),
          HostTagMeta(name: 'gpu'),
        ],
      );

      expect(catalog.customColors, [0xFF14B8A6, 0xFFF43F5E]);
      expect(catalog.allColors, [
        ...defaultHostColorValues,
        0xFF14B8A6,
        0xFFF43F5E,
      ]);
      expect(catalog.tags, const [
        HostTagMeta(name: 'prod', colorValue: 0xFFDC2626),
        HostTagMeta(name: 'gpu'),
      ]);
      expect(catalog.tagColorOf(' prod '), 0xFFDC2626);
      expect(catalog.tagColorOf('gpu'), isNull);
      expect(catalog.tagColorOf('missing'), isNull);
    });

    test('支持新增、修改与删除自定义色标，并同步更新或清理标签淡色引用', () {
      var catalog = HostLabelCatalog(
        customColors: const [0xFF14B8A6],
        tags: const [
          HostTagMeta(name: 'prod', colorValue: 0xFF14B8A6),
          HostTagMeta(name: 'keep-default', colorValue: 0xFFDC2626),
        ],
      );

      // 内置默认色不可重复加入 customColors，修改也不生效
      expect(catalog.withCustomColorAdded(0xFFDC2626), catalog);
      expect(catalog.withCustomColorUpdated(0xFFDC2626, 0xFF000000), catalog);

      catalog = catalog.withCustomColorAdded(0xFFEC4899);
      expect(catalog.customColors, [0xFF14B8A6, 0xFFEC4899]);

      catalog = catalog.withCustomColorUpdated(0xFF14B8A6, 0xFF06B6D4);
      expect(catalog.customColors, [0xFF06B6D4, 0xFFEC4899]);
      expect(catalog.tagColorOf('prod'), 0xFF06B6D4);
      expect(catalog.tagColorOf('keep-default'), 0xFFDC2626);

      catalog = catalog.withCustomColorRemoved(0xFF06B6D4);
      expect(catalog.customColors, [0xFFEC4899]);
      expect(catalog.tagColorOf('prod'), isNull);
      expect(catalog.tagColorOf('keep-default'), 0xFFDC2626);
    });

    test('支持标签录入、选配淡色、重命名合并去重与删除', () {
      var catalog = const HostLabelCatalog.empty()
          .withTagsEnsured(const [' prod ', 'dev', 'prod', ''])
          .withTagColor('prod', 0xFFDC2626);

      expect(catalog.tags, const [
        HostTagMeta(name: 'prod', colorValue: 0xFFDC2626),
        HostTagMeta(name: 'dev'),
      ]);

      // 普通重命名保留淡色
      catalog = catalog.withTagRenamed('prod', 'production');
      expect(catalog.tags, const [
        HostTagMeta(name: 'production', colorValue: 0xFFDC2626),
        HostTagMeta(name: 'dev'),
      ]);

      // 重命名合并到已有标签：目标无色时继承源色；目标有色时保留目标色
      final mergedToNeutral = catalog.withTagRenamed('production', 'dev');
      expect(mergedToNeutral.tags, const [
        HostTagMeta(name: 'dev', colorValue: 0xFFDC2626),
      ]);

      final coloredTarget = catalog.withTagColor('dev', 0xFF2563EB);
      final mergedToColored = coloredTarget.withTagRenamed('production', 'dev');
      expect(mergedToColored.tags, const [
        HostTagMeta(name: 'dev', colorValue: 0xFF2563EB),
      ]);

      final removed = mergedToColored.withTagRemoved('dev');
      expect(removed.tags, isEmpty);
    });

    test('改名保留顺序，合并保留目标位置，原目录和已发布列表不被修改', () {
      final original = const HostLabelCatalog.empty()
          .withTagsEnsured([
            'first',
            ' prod\r\n\nweb ',
            'other',
            'target',
            'last',
          ])
          .withTagColor('prod web', 0x00123456);
      final renamed = original.withTagRenamed('prod web', 'temp');
      final merged = renamed.withTagRenamed('temp', 'target');
      expect(renamed.tags.map((t) => t.name), [
        'first',
        'temp',
        'other',
        'target',
        'last',
      ]);
      expect(merged.tags.map((t) => t.name), [
        'first',
        'other',
        'target',
        'last',
      ]);
      expect(merged.tagColorOf('target'), 0xFF123456);
      expect(original.tagColorOf('prod\rweb'), 0xFF123456);
      expect(original.tagColorOf('target'), isNull);
      expect(renamed.tagColorOf('temp'), 0xFF123456);
      expect(merged.withTagRenamed('unknown', 'target'), same(merged));
      expect(merged.withTagRenamed('unknown', 'new').tags.last.name, 'new');
      expect(merged.withTagsEnsured(['first', 'last']), same(merged));
      expect(merged.tags.clear, throwsUnsupportedError);
      expect(HostLabelCatalog.fromJson(merged.toJson()), merged);
    });

    test('替换成已有或内置色标不产生重复，淡色引用仍跟随变更', () {
      final original = HostLabelCatalog(
        customColors: const [0xFF123456, 0xFF654321],
        tags: const [HostTagMeta(name: 'prod', colorValue: 0xFF123456)],
      );
      final merged = original.withCustomColorUpdated(0x00123456, 0x00654321);
      expect(merged.customColors, [0xFF654321]);
      expect(merged.tagColorOf('prod'), 0xFF654321);
      final builtin = merged.withCustomColorUpdated(
        0xFF654321,
        defaultHostColorValues.first,
      );
      expect(builtin.customColors, isEmpty);
      expect(builtin.tagColorOf('prod'), defaultHostColorValues.first);
      expect(original.tagColorOf('prod'), 0xFF123456);
    });

    test('JSON 往返序列化与异常输入容错', () {
      final original = HostLabelCatalog(
        customColors: const [0xFF14B8A6],
        tags: const [
          HostTagMeta(name: 'prod', colorValue: 0xFFDC2626),
          HostTagMeta(name: 'aliyun'),
        ],
      );
      final decoded = HostLabelCatalog.fromJson(original.toJson());
      expect(decoded, original);

      expect(
        HostLabelCatalog.fromJson('not-a-map'),
        const HostLabelCatalog.empty(),
      );
      final partial = HostLabelCatalog.fromJson({
        'customColors': ['bad', 0x11223344],
        'tags': [
          42,
          {'name': ''},
          {'name': 'ok', 'colorValue': 'bad'},
          {'name': 'tinted', 'colorValue': 0x44AABBCC},
        ],
      });
      expect(partial.customColors, [0xFF223344]);
      expect(partial.tags, const [
        HostTagMeta(name: 'ok'),
        HostTagMeta(name: 'tinted', colorValue: 0xFFAABBCC),
      ]);
    });
  });
}
