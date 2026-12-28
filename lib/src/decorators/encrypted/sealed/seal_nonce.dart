/// The nonce of a chunk and of the end mark.
library;

import 'dart:typed_data';

/// Zero bytes up to the last 12, then [counter] in 11 bytes, most significant
/// first, then 1 when [last] and else 0.
///
/// Throws [ArgumentError] for a [nonceLength] other than 12 or 24, and for a
/// negative [counter].
Uint8List sealNonce(int nonceLength, int counter, {required bool last}) {
  if (nonceLength != 12 && nonceLength != 24) {
    throw ArgumentError.value(nonceLength, 'nonceLength', 'is not 12 or 24');
  }
  if (counter < 0) {
    throw ArgumentError.value(counter, 'counter', 'is negative');
  }
  final nonce = Uint8List(nonceLength);
  nonce[nonceLength - 1] = last ? 1 : 0;
  // By division: a shift works on 32 bits once compiled to JavaScript.
  var rest = counter;
  for (var i = nonceLength - 2; rest > 0; i--) {
    nonce[i] = rest % 256;
    rest = rest ~/ 256;
  }
  return nonce;
}
