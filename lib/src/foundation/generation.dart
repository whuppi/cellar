import 'dart:math';

final Random _secure = Random.secure();

/// A generation token for a write made at [now], after the epoch: 32
/// lower-case hex digits, the first 12 the write's time in milliseconds and the
/// last 20 random, drawn from [random] (the secure generator by default), so two
/// tokens of one instant differ.
String newGeneration(DateTime now, {Random? random}) {
  final source = random ?? _secure;
  final time = now.millisecondsSinceEpoch.toRadixString(16).padLeft(12, '0');
  final tail = [
    for (var i = 0; i < 10; i++)
      source.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
  return '$time$tail';
}

/// The instant a token from [newGeneration] was written, to the millisecond.
DateTime generationBorn(String token) => DateTime.fromMillisecondsSinceEpoch(
  int.parse(token.substring(0, 12), radix: 16),
  isUtc: true,
);
