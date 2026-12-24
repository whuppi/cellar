// vm-only: reads lib with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// The one file that begins and aborts a transaction of a connection.
const _connections = 'lib/src/backends/indexed_db/indexed_db_connections.dart';

final _rules = {
  'transactionOn': RegExp(r'\b_?db\s*\.transaction\('),
  'abortTransaction': RegExp(r'\b_?tx\s*\.abort\('),
};

void main() {
  final files = [
    for (final entry in Directory(
      'lib/src/backends/indexed_db',
    ).listSync(recursive: true))
      if (entry is File && entry.path.endsWith('.dart')) entry,
  ];

  // A connection is closed once its aborts are reported and is gone once its
  // transactions have ended, so each must know of every one.
  for (final MapEntry(key: call, value: raw) in _rules.entries) {
    test('every transaction goes through $call', () {
      final hits = [
        for (final file in files)
          if (raw.hasMatch(file.readAsStringSync()))
            file.path.replaceAll(r'\', '/'),
      ];
      expect(hits, [_connections]);
    });
  }
}
