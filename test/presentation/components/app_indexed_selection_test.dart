import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/presentation/components/app_indexed_selection.dart';

class _Selection extends ValueNotifier<int> {
  _Selection(super.value);
  bool get listening => hasListeners;
}

void main() {
  testWidgets('限定下标，只重建选中状态变化的行，替换数据源和销毁时解绑', (tester) async {
    final first = _Selection(-1);
    final next = _Selection(1);
    addTearDown(first.dispose);
    addTearDown(next.dispose);
    final builds = <int>[];
    final selected = <int, bool>{};
    Widget rows(_Selection source, List<int> order) => Directionality(
      textDirection: TextDirection.ltr,
      child: Row(
        children: [
          for (final index in order)
            AppIndexedSelection(
              selection: source,
              index: index,
              itemCount: order.length,
              builder: (_, active) {
                builds.add(index);
                selected[index] = active;
                return const SizedBox.shrink();
              },
            ),
        ],
      ),
    );

    await tester.pumpWidget(rows(first, [0, 1, 2]));
    expect(selected, {0: true, 1: false, 2: false});
    builds.clear();
    first.value = 8;
    await tester.pump();
    expect(builds, unorderedEquals([0, 2]));
    expect(selected, {0: false, 1: false, 2: true});
    builds.clear();
    first.value = 2;
    await tester.pump();
    expect(builds, isEmpty);

    await tester.pumpWidget(rows(next, [1, 2, 0]));
    expect(first.listening, isFalse);
    expect(next.listening, isTrue);
    expect(selected, {0: false, 1: true, 2: false});
    await tester.pumpWidget(rows(next, [0]));
    expect(selected[0], isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(next.listening, isFalse);
  });
}
