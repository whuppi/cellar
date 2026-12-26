// vm-only: reads the sources of lib/src with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// The backend classes of the low-level library. The facade names none of
/// them: it asks for what a backend can do, from its capabilities.
const _backends = [
  'EncryptedBackend',
  'FileSystemBackend',
  'ForwardingBackend',
  'IndexedDbBackend',
  'PartStoreBackend',
];

final _platformFact = RegExp(
  r'Platform\.|\bkIsWeb\b|dart:io|dart:js'
  '_interop|package:'
  'web/',
);
final _conditionalImport = RegExp(r'if \(dart\.library\.');
final _backendTest = RegExp('\\bis\\s+(${_backends.join('|')})\\b');
final _classDeclaration = RegExp(
  r'^(?:abstract |final |base |sealed |interface )*class ([A-Z]\w*)',
);

/// The public classes declared under lib/src/backends: the substrates. A
/// facade builds none of them; its switch, the default backend, builds them.
List<String> substrateClasses() {
  final names = <String>{};
  for (final entity in Directory(
    'lib/src/backends',
  ).listSync(recursive: true)) {
    if (entity is! File || !entity.path.endsWith('.dart')) continue;
    for (final line in entity.readAsLinesSync()) {
      final match = _classDeclaration.firstMatch(line);
      if (match != null) names.add(match.group(1)!);
    }
  }
  return names.toList()..sort();
}

final _topLevelFunction = RegExp(r'^([A-Za-z][\w<>?, ]*?)\s+_?\w+\s*\(');
final _backendReturn = RegExp(r'\b(StorageBackend|IndexedDbBackend)\b');
const _notFunction = [
  'class ',
  'typedef ',
  'import ',
  'export ',
  'part ',
  'library ',
  'const ',
  'final ',
  'enum ',
  'mixin ',
  'extension ',
  'sealed ',
  'base ',
];

/// The switches of the foundation, each a seam of its own with one file per
/// platform: the buffer a chunk is gathered in, the turn of the event loop, and
/// the elapsed-time reading.
const _foundationSeams = [
  'lib/src/foundation/chunk_buffer/',
  'lib/src/foundation/event_loop/',
  'lib/src/foundation/monotonic/',
];

/// The layers every backend and the facade share.
const _sharedLayers = [
  'lib/src/foundation/',
  'lib/src/contract/',
  'lib/src/rules/',
];

const _backendFolder = 'lib/src/cellar/default_backend/';

/// Every code line under lib/src/cellar and the shared layers below it, as
/// `path:line: text`, that breaks one of the four facade rules. A comment
/// line is not code and is not read. The rules are the ones of
/// docs/ARCHITECTURE.md ("The walls", no platform in the facade).
List<String> facadeHits(Directory root) {
  final found = <String>[];
  final substrateNew = RegExp('\\b(${substrateClasses().join('|')})\\(');
  for (final entity in root.listSync(recursive: true)) {
    if (entity is! File || !entity.path.endsWith('.dart')) continue;
    final path = entity.path.replaceAll(r'\', '/');
    if (!path.startsWith('lib/src/cellar/') &&
        !_sharedLayers.any(path.startsWith)) {
      continue;
    }
    if (_foundationSeams.any(path.startsWith)) continue;
    final inSwitch = path.startsWith(_backendFolder);
    final lines = entity.readAsLinesSync();
    for (var i = 0; i < lines.length; i++) {
      final code = lines[i].trimLeft();
      if (code.startsWith('//')) continue;
      final hit = '$path:${i + 1}: $code';
      // Rule 1: no platform fact in the facade's code.
      if (_platformFact.hasMatch(code)) found.add(hit);
      // Rule 2: no conditional import outside the switch.
      if (!inSwitch && _conditionalImport.hasMatch(code)) found.add(hit);
      // Rule 4: no type test naming a backend class outside the switch.
      if (!inSwitch && _backendTest.hasMatch(code)) found.add(hit);
      // Rule 5: no construction of a substrate (a class under lib/src/backends)
      // outside the switch. A decorator that wraps a stack is legal.
      if (!inSwitch && substrateNew.hasMatch(code)) found.add(hit);
      // Rule 3: every top-level function of the switch returns a backend.
      if (inSwitch &&
          _isSwitchFunction(lines[i]) &&
          !_backendReturn.hasMatch(_returnType(lines[i]))) {
        found.add(hit);
      }
    }
  }
  found.sort();
  return found;
}

bool _isSwitchFunction(String line) {
  if (line.isEmpty || line[0] == ' ' || line[0] == '/') return false;
  if (_notFunction.any(line.startsWith) || line.startsWith('@')) return false;
  return _topLevelFunction.hasMatch(line);
}

String _returnType(String line) =>
    _topLevelFunction.firstMatch(line)?.group(1) ?? '';

/// The hits the tree has today, one per rule, in the order of
/// [facadeHits]. Stage 2 removes each line as its fix lands; a line is never
/// added here.
const _expected = <String>[];

void main() {
  test('the facade names no platform, takes no platform branch and builds '
      'no backend outside the switch', () {
    final found = facadeHits(Directory('lib'));
    expect(
      found,
      _expected,
      reason:
          'the facade hits must be exactly the expected list, which stage 2 '
          'empties:\n${found.join('\n')}',
    );
  });
}
