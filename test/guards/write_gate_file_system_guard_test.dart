// vm-only: reads the sources of lib/src/backends/file_system/store with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// The disk's mutating calls, as `ChangingOs` names them.
const _mutators = [
  'deleteFile',
  'renameOver',
  'renameFolder',
  'renameFolderInto',
  'renameOverPlain',
  'deleteFolder',
  'createFolder',
  'writeFile',
  'openWrite',
  'copyFile',
  'hardLink',
  'overwriteFile',
  'setModified',
  'sweepTombstones',
  'takeOverBackupExclusion',
  'removeOwnExclusion',
  'excludeFromBackup',
];

/// A mutating call made on the store's own disk, not through a token: the
/// context's disk, or a bare `os`. A call on `change.os`, `fill.os` or any
/// other token's `os` is the allowed form, and is not matched.
final _rawMutator = RegExp(
  '(?:_context\\.os|(?<![\\w.])os)\\.(?:${_mutators.join('|')})\\(',
);

/// The files of the store that may call the disk without a token: the view
/// itself, the owner file, and the handles that materialize a key.
const _allowedFiles = {'changing_os.dart', 'owners.dart', 'handles.dart'};

/// The folders whose files change a store: the store's own, and the format's
/// rungs and mark writer, which run under the store's token.
const _changingFolders = [
  'lib/src/backends/file_system/store',
  'lib/src/backends/file_system/format',
];

/// Every line of the changing folders' files, as `path:line: text`, that calls
/// a mutating member of the disk without a token.
List<String> rawMutatorCalls() {
  final found = <String>[];
  for (final folder in _changingFolders) {
    for (final entity in Directory(folder).listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final path = entity.path.replaceAll(r'\', '/');
      if (_allowedFiles.contains(path.split('/').last)) continue;
      final lines = entity.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final code = lines[i].trimLeft();
        if (code.startsWith('//')) continue;
        if (_rawMutator.hasMatch(code)) found.add('$path:${i + 1}: $code');
      }
    }
  }
  found.sort();
  return found;
}

/// The files under lib/ that name the file-system test token maker, outside
/// the one file that makes it.
List<String> testMakerUses() {
  final found = <String>[];
  for (final entity in Directory('lib').listSync(recursive: true)) {
    if (entity is! File || !entity.path.endsWith('.dart')) continue;
    final path = entity.path.replaceAll(r'\', '/');
    if (path.endsWith('store/commit_gate.dart')) continue;
    final lines = entity.readAsLinesSync();
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].contains('mayChangeForTesting')) {
        found.add('$path:${i + 1}: ${lines[i].trimLeft()}');
      }
    }
  }
  found.sort();
  return found;
}

void main() {
  test('only commit_gate.dart names the file-system test token maker', () {
    final found = testMakerUses();
    expect(
      found,
      isEmpty,
      reason:
          'the test token maker is for tests of a single disk, and no lib '
          'file may call it:\n${found.join('\n')}',
    );
  });

  test('the pattern tells a token-less call from a call on a token', () {
    expect(_rawMutator.hasMatch('await _context.os.deleteFile(path);'), isTrue);
    expect(_rawMutator.hasMatch('await os.renameOver(a, b);'), isTrue);
    expect(_rawMutator.hasMatch('await change.os.deleteFile(path);'), isFalse);
    expect(
      _rawMutator.hasMatch('await (await _gate.mayFill()).os.writeFile(t, b);'),
      isFalse,
    );
    expect(_rawMutator.hasMatch('final x = _context.os.readFile(p);'), isFalse);
  });

  test('a store change reaches the disk only through its token', () {
    final found = rawMutatorCalls();
    expect(
      found,
      isEmpty,
      reason:
          'a mutating call of the disk must go through a MayChange '
          '(change.os), so the epoch and the mark are checked first:\n'
          '${found.join('\n')}',
    );
  });
}
