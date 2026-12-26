import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/cellar/lifecycle/eviction_marks.dart';
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/format/specs/cellar_state/format_1_0.dart'
    show cellarStateRecord1_0;
import 'package:cellar/src/foundation/instants.dart';
import 'package:cellar/src/foundation/stored_json.dart';

/// What the runner saves about a bucket in the record under
/// `stateKey`: the marks, the bytes evicted since the last turn,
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
    this.lastPassAt,
    this.witnessed = false,
    this.believed,
  });

  /// A record of a bucket that has none yet: no marks, no estimate.
  factory BucketState.fresh() => BucketState(
    bits: 0,
    current: Uint8List(0),
    previous: Uint8List(0),
    turnBytes: 0,
    estimate: null,
    objects: null,
  );

  /// The version of the record's shape. A field added since is optional in
  /// the record, so a record without it reads as the field's default.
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

  /// The time the bucket's last observation saved, or null before one or in a
  /// record that predates it. The first pass of the next run ages objects
  /// against the earlier of this and the clock (see `EvictionPass.run`).
  final DateTime? lastPassAt;

  /// Whether [lastPassAt] is a trusted answer saved as witnessed, rather than
  /// the device clock's reading. A record without it reads as false.
  final bool witnessed;

  /// The highest time any pass has used as `deletionNow` without a trusted
  /// source, which an object's write stamps its age from when that is later
  /// than the device's clock. Null in a record without one.
  final DateTime? believed;

  /// The record as the bytes to store.
  Uint8List toBytes() => Uint8List.fromList(
    utf8.encode(
      jsonEncode(
        buildRecord(cellarStateRecord1_0, {
          'v': version,
          'bits': bits,
          'current': base64Encode(current),
          'previous': base64Encode(previous),
          'turnBytes': turnBytes,
          // A record with a negative count is refused whole by [parse].
          'estimate': (estimate ?? 0) < 0 ? null : estimate,
          'objects': objects,
          'lastPassAt': lastPassAt?.toUtc().millisecondsSinceEpoch,
          'witnessed': witnessed,
          'believed': believed?.toUtc().microsecondsSinceEpoch,
        }).map,
      ),
    ),
  );

  /// Whether [bytes] is a record of a higher version than [version]: this build
  /// leaves such a record as it is.
  static bool isNewer(Uint8List bytes) {
    try {
      final json = decodeStoredJson(bytes);
      if (json is! Map<String, dynamic>) return false;
      final found = json['v'];
      return found is int && found > version;
    } on FormatException {
      return false;
    }
  }

  /// The record in [bytes], or null when they do not parse, hold another
  /// version, or give sets that are not [bits] bits long.
  static BucketState? parse(Uint8List bytes) {
    try {
      final json = decodeStoredJson(bytes);
      if (json is! Map<String, dynamic> || json['v'] != version) return null;
      final bits = json['bits'];
      final turnBytes = json['turnBytes'];
      final estimate = json['estimate'];
      final objects = json['objects'];
      final lastPassAt = json['lastPassAt'];
      final believed = json['believed'];
      final current = json['current'];
      final previous = json['previous'];
      if (bits is! int ||
          (bits != 0 && !EvictionMarks.isValidBits(bits)) ||
          turnBytes is! int ||
          turnBytes < 0 ||
          (estimate != null && (estimate is! int || estimate < 0)) ||
          (objects != null && (objects is! int || objects < 0)) ||
          (lastPassAt != null && lastPassAt is! int) ||
          (believed != null && believed is! int) ||
          current is! String ||
          previous is! String) {
        return null;
      }
      final passed = lastPassAt == null
          ? null
          : instantOfMillis(lastPassAt as int);
      final believes = believed == null
          ? null
          : instantOfMicros(believed as int);
      if ((lastPassAt != null && passed == null) ||
          (believed != null && believes == null)) {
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
        lastPassAt: passed,
        witnessed: json['witnessed'] == true,
        believed: believes,
      );
    } on FormatException {
      return null;
    }
  }
}
