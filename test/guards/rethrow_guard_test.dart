// vm-only: reads lib, test, example, tool and example_flutter sources with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// No `rethrow` in cellar's Dart: on dart2wasm (dart-lang/sdk#64892) an async
/// function that rethrows after a nested catch traps, and the microtask queue
/// stops for the whole program.
///
/// Use `Error.throwWithStackTrace(error, stack)` in `catch (error, stack)`
/// instead. Remove this guard when the SDK floor in pubspec.yaml carries the
/// fix.
final _rethrow = RegExp(r'\brethrow\b');

/// The folders the guard reads.
const _roots = ['lib', 'test', 'example', 'tool', 'example_flutter'];

/// This file names the pattern and holds its samples, so it is not scanned.
const _self = 'test/guards/rethrow_guard_test.dart';

/// Whether [line] is code that uses `rethrow`. A comment line is not code.
bool usesRethrow(String line) {
  final code = line.trimLeft();
  if (code.startsWith('//')) return false;
  return _rethrow.hasMatch(code);
}

/// Every line under [_roots] that uses `rethrow`, as `path:line: text`,
/// sorted by path then line.
List<String> rethrowSites() {
  final found = <(String, int, String)>[];
  for (final root in _roots) {
    final directory = Directory(root);
    if (!directory.existsSync()) continue;
    for (final entity in directory.listSync(recursive: true)) {
      if (entity is! File) continue;
      final path = entity.path.replaceAll(r'\', '/');
      if (!path.endsWith('.dart') || path == _self) continue;
      final lines = entity.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (usesRethrow(lines[i])) {
          found.add((path, i + 1, '$path:${i + 1}: ${lines[i].trim()}'));
        }
      }
    }
  }
  found.sort((a, b) {
    final byPath = a.$1.compareTo(b.$1);
    return byPath != 0 ? byPath : a.$2.compareTo(b.$2);
  });
  return [for (final (_, _, line) in found) line];
}

void main() {
  test('the pattern matches rethrow and skips a throw or a comment', () {
    expect(usesRethrow('rethrow;'), isTrue);
    expect(usesRethrow('      rethrow;'), isTrue);
    expect(usesRethrow('Error.throwWithStackTrace(e, s);'), isFalse);
    expect(usesRethrow('// rethrow;'), isFalse);
    expect(usesRethrow('/// rethrows the error'), isFalse);
  });

  test(
    'no Dart under lib, test, example, tool or example_flutter uses rethrow',
    () {
      final found = rethrowSites();
      expect(
        found,
        isEmpty,
        reason:
            'use Error.throwWithStackTrace(error, stack) instead of rethrow:\n'
            '${found.join('\n')}',
      );
    },
  );
}
