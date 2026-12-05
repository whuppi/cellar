import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/cellar/eviction_marks.dart';

/// What the runner saves about a bucket in the record under
/// `StorageScope.stateKey`: the marks, the bytes evicted since the last turn,
/// and the size and object count the runner last had. It is a hint, never a
/// total: the runner loads the size as an estimate only.
class BucketState {
  /// A record of the given parts. A bucket without marks has [bits] 0 and two
  /// empty sets.
  BucketState({
    required this.bits,
    required this.current,
    required this.previous,
    required this.turnBytes,
    required this.estimate,
    required this.objects,
  });

  /// The version of the record's shape.
  static const int version = 1;

  /// Bits in each set: a size [EvictionMarks.isValidBits] accepts, or 0.
  final int bits;

  /// The marks of the current turn, [bits] bits.
  final Uint8List current;

  /// The marks of the turn before, [bits] bits.
  final Uint8List previous;

  /// Stored bytes evicted for size since the marks last turned.
  final int turnBytes;

  /// The bucket's stored bytes as the runner last estimated them, or null.
  final int? estimate;

  /// The objects the runner's last walk met, or null before a walk.
  final int? objects;

  /// The record as the bytes to store.
  Uint8List toBytes() => Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'v': version,
        'bits': bits,
        'current': base64Encode(current),
        'previous': base64Encode(previous),
        'turnBytes': turnBytes,
        'estimate': estimate,
        'objects': objects,
      }),
    ),
  );

  /// The record in [bytes], or null when they do not parse, hold another
  /// version, or give sets that are not [bits] bits long.
  static BucketState? parse(Uint8List bytes) {
    try {
      final json = jsonDecode(utf8.decode(bytes));
      if (json is! Map<String, dynamic> || json['v'] != version) return null;
      final bits = json['bits'];
      final turnBytes = json['turnBytes'];
      final estimate = json['estimate'];
      final objects = json['objects'];
      final current = json['current'];
      final previous = json['previous'];
      if (bits is! int ||
          (bits != 0 && !EvictionMarks.isValidBits(bits)) ||
          turnBytes is! int ||
          turnBytes < 0 ||
          (estimate != null && (estimate is! int || estimate < 0)) ||
          (objects != null && (objects is! int || objects < 0)) ||
          current is! String ||
          previous is! String) {
        return null;
      }
      final currentBytes = base64Decode(current);
      final previousBytes = base64Decode(previous);
      if (currentBytes.length != bits >> 3 ||
          previousBytes.length != bits >> 3) {
        return null;
      }
      return BucketState(
        bits: bits,
        current: currentBytes,
        previous: previousBytes,
        turnBytes: turnBytes,
        estimate: estimate as int?,
        objects: objects as int?,
      );
    } on FormatException {
      return null;
    }
  }
}
