part of 'remote_code_tools.dart';

const _maxBytes = 2 * 1024 * 1024;
const _readConcurrency = 3;
final _digest = RegExp(r'^[a-f0-9]{64}$');

/// A sparse line index keeps a file of tiny lines from consuming millions of
/// Dart objects. Seek at most 127 newlines before the requested range.
class _Document {
  _Document(this.file)
    : text = file.text
          .replaceFirst(RegExp(r'^\uFEFF'), '')
          .replaceAll('\r\n', '\n')
          .replaceAll('\r', '\n') {
    var start = 0;
    while (start < text.length) {
      if (lines % 128 == 0) _blocks.add(start);
      lines++;
      final end = text.indexOf('\n', start);
      if (end == -1) break;
      start = end + 1;
    }
  }
  final RemoteTextSnapshot file;
  final String text;
  final _blocks = <int>[];
  int lines = 0;
  int get cost =>
      (file.text.length + text.length) * 2 + _blocks.length * 16 + 256;

  int _lineOffset(int line) {
    if (line > lines) return text.length;
    final index = line - 1;
    var start = _blocks[index ~/ 128];
    for (var i = 0; i < index % 128; i++) {
      start = text.indexOf('\n', start) + 1;
    }
    return start;
  }

  CodeJson page(_Args range, int budget) {
    final start = min(range['start_line'] as int? ?? 1, lines + 1);
    final column = range['start_column'] as int? ?? 1;
    final last = min(lines + 1, start + (range['max_lines'] as int? ?? 120));
    final base = _lineOffset(start);
    final offset = base + column - 1;
    final bound = _lineOffset(last);
    if (offset > bound ||
        column > 1 &&
            (offset >= _lineOffset(start + 1) ||
                text.codeUnitAt(offset) & 0xfc00 == 0xdc00)) {
      throw const RemoteCodeFailure('invalid_start_column');
    }
    var content = prefixSafe(
      text.substring(offset, min(bound, offset + budget + 1)),
      budget,
    );
    // Also bound the wire representation for backslash-heavy generated code.
    while (jsonEncode(content).length > budget + 2) {
      content = prefixSafe(content, content.length * 3 ~/ 4);
    }
    if (offset + content.length < bound) {
      final newline = content.lastIndexOf('\n');
      if (newline >= 0) content = content.substring(0, newline + 1);
    }
    final breaks = '\n'.allMatches(content).length;
    final next = start + breaks;
    final partial =
        offset + content.length < text.length && !content.endsWith('\n');
    return {
      'start_line': start,
      'end_line': next - (content.isEmpty || content.endsWith('\n') ? 1 : 0),
      if (column > 1) 'start_column': column,
      'total_lines': lines,
      'content': content,
      if (offset + content.length < text.length) 'next_start_line': next,
      if (partial) 'next_column': column + content.length,
    };
  }
}

class RemoteCodeChange {
  RemoteCodeChange(
    this.path,
    this.purpose,
    this.encoding,
    this.original,
    this.content,
    this.parents,
    this.replacements,
  ) : diff = UnifiedDiff.between(original?.text ?? '', content);
  final String path, purpose, encoding, content;
  final RemoteTextSnapshot? original;
  final bool parents;
  final int replacements;
  final UnifiedDiff diff;
  bool get changed => original?.text != content;
}

extension _CodeFiles on RemoteCodeTools {
  Future<(_Document, bool)> _document(
    Session target,
    String path,
    String encoding,
    void Function() check, {
    required bool refresh,
    String? ifSha256,
  }) async {
    check();
    final source = target.engineSession;
    if (source is! RemoteFileOpsSource) {
      throw const RemoteCodeFailure('unsupported');
    }
    final key = 'file:$encoding:$path';
    final version = _revision;
    final cached = _lookup(target, key);
    final old = cached?.data as _Document?;
    if (!refresh &&
        old != null &&
        _elapsed.elapsed - cached!.at < RemoteCodeTools._fresh) {
      return (old, true);
    }
    // If revalidation reports a deletion or fails, the previous snapshot must
    // not be served by a following request within the freshness interval.
    if (cached != null) _cost -= _cache.remove((target.id, key))!.cost;
    final known = old?.file.sha256 ?? ifSha256;
    final result = await (source as RemoteFileOpsSource)
        .readRemoteText(
          path,
          useSudo: false,
          encoding: encoding,
          knownSha256: known,
        )
        .timeout(const Duration(seconds: 32));
    check();
    if (result.usedSudo || result.unchanged && known != result.sha256) {
      throw const RemoteCodeFailure('invalid_snapshot');
    }
    // A caller can revalidate a digest even after eviction. An unchanged
    // response has no body, so never cache it as an empty file.
    if (result.unchanged && old == null) return (_Document(result), false);
    if (!result.unchanged && containsSensitiveOutput(result.text)) {
      throw const RemoteCodeFailure('sensitive');
    }
    final doc = result.unchanged ? old! : _Document(result);
    _store(target, key, doc, doc.cost, version);
    return (doc, result.unchanged);
  }

  Future<CodeJson> _read(
    _Args args,
    Session target,
    void Function() check,
  ) async {
    final batch = args['files'] as List?;
    if ((batch == null) == (args['path'] == null)) {
      throw const RemoteCodeFailure('supply_path_or_files');
    }
    final ranges = batch == null
        ? [args]
        : [
            for (final file in batch.cast<_Args>())
              <String, dynamic>{...args, ...file},
          ];
    final requests = <(String, String), Future<(_Document, bool)>>{};
    final results = <CodeJson>[];
    final budget = 13000 ~/ ranges.length;
    if (ranges.fold<int>(0, (n, r) => n + jsonEncode(_path(r['path'])).length) >
        5400) {
      throw const RemoteCodeFailure('split_long_paths');
    }
    Future<CodeJson> read(_Args range) async {
      final path = _path(range['path']);
      final encoding = range['encoding'] as String? ?? 'utf-8';
      final known = range['if_sha256'] as String?;
      if (known != null && !_digest.hasMatch(known)) {
        return {'path': path, 'error': 'invalid_sha256'};
      }
      try {
        final (doc, cached) = await requests.putIfAbsent(
          (path, encoding),
          () => _document(
            target,
            path,
            encoding,
            check,
            ifSha256:
                known != null &&
                    ranges.every(
                      (r) => r['path'] != path || r['if_sha256'] == known,
                    )
                ? known
                : null,
            refresh:
                args['refresh'] == true ||
                ranges.any((r) => r['path'] == path && r['if_sha256'] != null),
          ),
        );
        return {
          'path': path,
          'encoding': encoding,
          'sha256': doc.file.sha256,
          if (!doc.file.unchanged) 'bytes': doc.file.sizeBytes,
          if (cached) 'cached': true,
          if (known == doc.file.sha256)
            'unchanged': true
          else
            ...doc.page(range, budget),
        };
      } on RemoteFileOpsException catch (error) {
        return {'path': path, 'error': error.error.name};
      } on RemoteCodeFailure catch (error) {
        return {'path': path, 'error': error.code};
      }
    }

    for (var i = 0; i < ranges.length; i += _readConcurrency) {
      check();
      results.addAll(
        await Future.wait(ranges.skip(i).take(_readConcurrency).map(read)),
      );
    }
    return batch == null
        ? results.single
        : {
            'files': results,
            if (results.any((r) => r.containsKey('error')))
              'error': 'some_files_unavailable',
          };
  }

  Future<CodeJson> _replace(
    _Args args,
    Session target,
    void Function() check,
    ReviewCodeWrite? review,
  ) async {
    final source = target.engineSession;
    if (source is! RemoteFileOpsSource) {
      throw const RemoteCodeFailure('unsupported');
    }
    final files = source as RemoteFileOpsSource;
    final dryRun = args['dry_run'] != false;
    final changes = <RemoteCodeChange>[];
    final items = (args['files'] as List).cast<_Args>();
    final paths = items.map((file) => _path(file['path'])).toSet();
    if (paths.length != items.length) {
      throw const RemoteCodeFailure('duplicate_path');
    }
    if (paths.fold<int>(0, (n, path) => n + jsonEncode(path).length) > 3600) {
      throw const RemoteCodeFailure('split_long_paths');
    }
    // Overlap independent SSH reads. Report the first failure in input order
    // and finish preflight for the whole batch before any approval or write.
    Future<({RemoteCodeChange? change, String? error})> prepare(
      _Args file,
    ) async {
      try {
        final change = await _prepareChange(args, file, target, check);
        if (change.changed) {
          await files.validateRemoteText(
            change.content,
            encoding: change.encoding,
          );
          check();
        }
        return (change: change, error: null);
      } on Object catch (failure) {
        final error = switch (failure) {
          RemoteCodeFailure e => e.code,
          RemoteFileOpsException e => e.error.name,
          TimeoutException() => 'timeout',
          _ => 'preflight_failed',
        };
        return (change: null, error: error);
      }
    }

    var total = 0;
    for (var i = 0; i < items.length; i += _readConcurrency) {
      check();
      final batch = await Future.wait(
        items.skip(i).take(_readConcurrency).map(prepare),
      );
      for (final (index, result) in batch.indexed) {
        final change = result.change;
        if (change == null) {
          return {
            'error': result.error,
            'path': items[i + index]['path'],
            'applied': 0,
          };
        }
        total += change.content.length + (change.original?.text.length ?? 0);
        if (total > 4 * _maxBytes) {
          return {
            'error': 'split_large_batch',
            'path': change.path,
            'applied': 0,
          };
        }
        changes.add(change);
      }
    }
    final results = <CodeJson>[];
    var applied = 0;
    for (final change in changes) {
      final path = change.path;
      final summary = <String, Object?>{
        'path': path,
        'changed': change.changed,
        'original_sha256': change.original?.sha256,
        'replacements': change.replacements,
        'added': change.diff.added,
        'removed': change.diff.removed,
      };
      if (!change.changed || dryRun) {
        if (dryRun && change.changed) {
          final diff = change.diff.toText(path, maxChars: 7000 ~/ items.length);
          summary['diff'] = prefixSafe(diff, 7000 ~/ items.length);
        }
        results.add(summary);
        continue;
      }
      Future<RemoteWriteResult> commit() async {
        check();
        invalidate();
        try {
          return await files
              .writeRemoteText(
                path,
                change.content,
                expectedSha256: change.original?.sha256,
                createIfMissing: change.original == null,
                createParentDirs: change.parents,
                backupSuffix: generateRemoteBackupSuffix(),
                useSudo: false,
                encoding: change.encoding,
              )
              .timeout(const Duration(seconds: 32));
        } finally {
          invalidate();
        }
      }

      try {
        check();
        final written = await (review == null
            ? commit()
            : review(change, commit));
        results.add({
          ...summary,
          'sha256': written.sha256,
          'backup_path': written.backupPath,
          'created': written.createdNew,
        });
        applied++;
      } on Object catch (error) {
        return {
          'error': switch (error) {
            RemoteCodeFailure e => e.code,
            RemoteFileOpsException e => e.error.name,
            _ => 'outcome_unknown',
          },
          'failed_path': path,
          'applied': applied,
          'files': results,
        };
      }
    }
    return {'dry_run': dryRun, 'applied': applied, 'files': results};
  }

  Future<RemoteCodeChange> _prepareChange(
    _Args args,
    _Args item,
    Session target,
    void Function() check,
  ) async {
    final path = _path(item['path']);
    final encoding = item['encoding'] as String? ?? 'utf-8';
    final create = item['create_if_missing'] == true;
    final parents = item['create_parent_dirs'] == true;
    final expected = item['expected_sha256'] as String?;
    final content = item['content'] as String?;
    final edits = (item['edits'] ?? args['edits']) as List?;
    if (isProtectedConfig(path) ||
        (content == null) == (edits == null) ||
        item['edits'] != null && args['edits'] != null ||
        parents && !create ||
        create && content == null ||
        expected != null && !_digest.hasMatch(expected)) {
      throw const RemoteCodeFailure('invalid_edit');
    }
    RemoteTextSnapshot? original;
    try {
      original = (await _document(
        target,
        path,
        encoding,
        check,
        refresh: true,
      )).$1.file;
    } on RemoteFileOpsException catch (error) {
      if (!create || error.error != RemoteFileError.notFound) rethrow;
    }
    if (expected != null && expected != original?.sha256) {
      throw const RemoteCodeFailure('conflict');
    }
    if (content != null &&
        original != null &&
        expected == null &&
        args['dry_run'] == false) {
      throw const RemoteCodeFailure(
        'expected_sha256_required_for_full_overwrite',
      );
    }
    final before = original?.text ?? '';
    final crlf =
        before.contains('\r\n') && !RegExp(r'(?<!\r)\n').hasMatch(before);
    String eol(String value) =>
        crlf ? value.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n') : value;
    final bom = before.startsWith('\uFEFF');
    var updated = content == null
        ? (bom ? before.substring(1) : before)
        : eol(content);
    var replacements = 0;
    for (final edit in (edits ?? const []).cast<_Args>()) {
      final from = eol(edit['oldText'] as String);
      final to = eol(edit['newText'] as String);
      final all = edit['replace_all'] == true;
      final first = updated.indexOf(from);
      if (first < 0) throw const RemoteCodeFailure('no_match');
      final count = all
          ? from.allMatches(updated).take(10001).length
          : updated.indexOf(from, first + 1) >= 0
          ? 2
          : 1;
      if (count > 10000 ||
          !all && count != 1 ||
          edit['expected_count'] != null && edit['expected_count'] != count) {
        throw const RemoteCodeFailure('unexpected_match_count');
      }
      if (updated.length + count * (to.length - from.length) > _maxBytes) {
        throw const RemoteCodeFailure('tooLarge');
      }
      updated = all
          ? updated.replaceAll(from, to)
          : updated.replaceRange(first, first + from.length, to);
      replacements += count;
    }
    if (bom && !updated.startsWith('\uFEFF')) updated = '\uFEFF$updated';
    if (exceedsUtf8Limit(updated, _maxBytes)) {
      throw const RemoteCodeFailure('tooLarge');
    }
    if (hasSshControlCharacters(updated.replaceAll('\r\n', '\n')) ||
        containsSensitiveOutput(updated)) {
      throw const RemoteCodeFailure('sensitive');
    }
    return RemoteCodeChange(
      path,
      scrubAgentOutput(args['purpose'] as String? ?? ''),
      encoding,
      original,
      updated,
      parents,
      replacements,
    );
  }
}
