/// The one rule for the length of what a cipher answers.
library;

import 'dart:typed_data';

import 'package:cellar/src/encryption/seal_cipher.dart';

/// [answer], what [cipher] gave for a call whose result has [length] bytes.
///
/// Throws the [StateError] of a cipher that does not work for any other length,
/// as its failed self-test does: the object is not at fault, and what a cipher
/// sealed so could never be opened.
Uint8List checkCipherAnswer(SealCipher cipher, Uint8List answer, int length) {
  if (answer.length == length) return answer;
  throw StateError(
    'cipher ${cipher.id} does not work: it answered ${answer.length} '
    'bytes in the place of $length',
  );
}
