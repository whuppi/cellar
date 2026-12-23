import 'dart:math';

final Random _secure = Random.secure();

/// Sixteen lower-case hex digits from a cryptographically secure generator.
///
/// A name made from it never repeats because of a clock or a counter: two
/// instances, or one instance after a restart, draw different digits.
String randomHex16() => [
  for (var i = 0; i < 8; i++)
    _secure.nextInt(256).toRadixString(16).padLeft(2, '0'),
].join();
