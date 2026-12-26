// vm-only: reads the vector files with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:cellar/src/testing/cipher_suite/seal_vectors.dart';
import 'package:test/test.dart';

import '../vectors/seal_1.dart';

/// The testing library and the batteries read the vectors of the seal format from
/// Dart strings, since a browser and a phone cannot open a file. The JSON files
/// are for a program in another language. Both are written by one tool.
void main() {
  for (final (name, text) in [
    ('seal_1.json', sealVectorsJson),
    ('seal_1_refusals.json', sealRefusalsJson),
    ('seal_1_resumes.json', sealResumesJson),
  ]) {
    test('the string of $name is the file', () {
      final file = File('test/vectors/$name').readAsStringSync();
      expect(
        text == file.replaceAll('\r\n', '\n'),
        isTrue,
        reason: 'run tool/seal_vectors.py',
      );
    });
  }
}
