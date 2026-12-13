import 'dart:collection';

import '../../domain/entities/file_entry.dart';

/// Keep the source immutable. The browser applies its own sort order, so only
/// consumers requesting the controller's name order pay for that second sort.
class DirectoryListing<T extends DirectoryEntry> {
  DirectoryListing(Iterable<T> entries) : all = List.unmodifiable(entries);

  final List<T> all;
  late final List<T> visible = List.unmodifiable(all.where((e) => e.visible));
  late final List<T> sorted = UnmodifiableListView(
    List.of(all)..sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      return a.name.compareTo(b.name);
    }),
  );
}
