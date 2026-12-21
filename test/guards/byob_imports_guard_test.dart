// vm-only: reads the sources of test/byob_example with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// The package a bring-your-own backend is built in. It may import cellar's
/// public libraries only, never a file under `package:cellar/src/`: a backend
/// that imports the internals is not what an outside author gets.
const _root = 'test/byob_example';

final _internal = RegExp(r'''^\s*(import|export)\s+['"]package:cellar/src/''');

/// Every line under [root] that imports or exports `package:cellar/src/`, as
/// `path:line: text`. Generated tooling (`.dart_tool`) is not scanned.
List<String> internalImports(String root) {
  final found = <String>[];
  for (final entity in Directory(root).listSync(recursive: true)) {
    final path = entity.path.replaceAll(r'\', '/');
    if (entity is! File || !path.endsWith('.dart')) continue;
    if (path.contains('/.dart_tool/')) continue;
    final lines = entity.readAsLinesSync();
    for (var i = 0; i < lines.length; i++) {
      if (_internal.hasMatch(lines[i])) {
        found.add('$path:${i + 1}: ${lines[i].trim()}');
      }
    }
  }
  found.sort();
  return found;
}

void main() {
  test('no file of the outside example imports package:cellar/src/', () {
    final found = internalImports(_root);
    expect(
      found,
      isEmpty,
      reason:
          'use the public libraries (cellar.dart, backend.dart, '
          'testing.dart):\n${found.join('\n')}',
    );
  });
}
