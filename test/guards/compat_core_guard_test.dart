// vm-only: reads the compat core sources with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// The compat core is pure Dart, so a backend can compile it against any
/// release's `lib/`: it imports the three dart: libraries and its own files,
/// and nothing else.
const _coreFolder = 'tool/compat/core';
const _allowed = {'dart:core', 'dart:typed_data', 'dart:convert'};
final _importLine = RegExp(r"^import '([^']+)'", multiLine: true);

/// The imports of [source] outside the allowed set. A sibling file of the core
/// folder has no `:` or `/` in its name, so it is allowed.
List<String> forbiddenImports(String source) => [
  for (final match in _importLine.allMatches(source))
    if (!_allowed.contains(match.group(1)) && !_isSibling(match.group(1)!))
      match.group(1)!,
];

bool _isSibling(String uri) => !uri.contains(':') && !uri.contains('/');

void main() {
  test('every source of the compat core imports only dart: libraries and its '
      'own files', () {
    final sources = Directory(_coreFolder)
        .listSync()
        .whereType<File>()
        .where((file) => file.path.endsWith('.dart'));
    expect(sources, isNotEmpty);
    final problems = [
      for (final file in sources)
        for (final uri in forbiddenImports(file.readAsStringSync()))
          '${file.path} imports $uri',
    ];
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  group('red samples', () {
    test('a package import is refused', () {
      expect(forbiddenImports("import 'package:cellar/cellar.dart';\n"), [
        'package:cellar/cellar.dart',
      ]);
    });

    test('a file above the core folder is refused', () {
      expect(forbiddenImports("import '../compat_store.dart';\n"), [
        '../compat_store.dart',
      ]);
    });

    test('dart:io is refused, dart:typed_data is allowed', () {
      expect(
        forbiddenImports("import 'dart:io';\nimport 'dart:typed_data';\n"),
        ['dart:io'],
      );
    });
  });
}
