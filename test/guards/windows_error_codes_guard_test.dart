// vm-only: reads the Windows port's sources with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// The Windows port: every file of it is read, and each exception it builds
/// must name the system's code.
const _portFolder = 'lib/src/backends/file_system/os/platform/windows';

/// The calls the port makes; each answers with a value or throws, never a bool.
const _callsFile = '$_portFolder/win32_calls.dart';

/// The statement that starts at [start] of [text], up to the `;` that ends it.
String _statementAt(String text, int start) {
  final end = text.indexOf(';', start);
  return end < 0 ? text.substring(start) : text.substring(start, end + 1);
}

void main() {
  test(
    'every FileSystemException and PathNotFoundException of the Windows port '
    'names an OSError with a code',
    () {
      final sites = <String>[];
      final sources = Directory(_portFolder)
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('.dart'));
      final constructed = RegExp(
        r'\b(FileSystemException|PathNotFoundException)\(',
      );
      for (final file in sources) {
        final text = file.readAsStringSync();
        for (final match in constructed.allMatches(text)) {
          if (_statementAt(text, match.start).contains('OSError(')) continue;
          final line =
              '\n'.allMatches(text.substring(0, match.start)).length + 1;
          sites.add('${file.path}:$line');
        }
      }
      expect(
        sites,
        isEmpty,
        reason: 'these sites name no system code:\n${sites.join('\n')}',
      );
    },
  );

  test(
    'the port\'s calls answer with a value or an exception, never a bool',
    () {
      final text = File(_callsFile).readAsStringSync();
      expect(
        text.contains('Future<bool>'),
        isFalse,
        reason: '$_callsFile still answers a bool where Windows refused',
      );
    },
  );
}
