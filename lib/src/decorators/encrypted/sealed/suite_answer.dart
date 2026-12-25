/// The one rule for the length of what a cipher suite answers.
library;

import 'dart:typed_data';

import 'package:cellar/src/encryption/cipher_suite.dart';

/// [answer], what [suite] gave for a call whose result has [length] bytes.
///
/// Throws the [StateError] of a suite that does not work for any other length,
/// as its failed self-test does: the object is not at fault, and what a suite
/// sealed so could never be opened.
Uint8List checkSuiteAnswer(CipherSuite suite, Uint8List answer, int length) {
  if (answer.length == length) return answer;
  throw StateError(
    'cipher suite ${suite.id} does not work: it answered ${answer.length} '
    'bytes in the place of $length',
  );
}
