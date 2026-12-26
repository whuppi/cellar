/// What the engine of the older objects asks of the store it serves.
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:web/web.dart' as web;

/// The main path's side of the engine: the current layout's store, parts,
/// locks and record builder. No reader sees this interface.
abstract interface class OldObjectsHost {
  /// The open connection, opening it when closed; [key] names a failure.
  Future<web.IDBDatabase> rungDatabase(String key);

  /// Whether a drain may move objects now: false, in silence, when the mark
  /// forbids a change.
  Future<bool> mayDrain();

  /// Runs [body] in one read-write transaction over [stores] and completes
  /// when it has committed; [key] names a failure.
  Future<T> rungWrite<T>(
    List<String> stores,
    String key,
    T Function(OldTx tx) body, {
    bool counts = false,
  });

  /// The connection count now, once the store is open: a write notes it before
  /// its first part.
  Future<int> noteConnection(String key);

  /// Runs [proceed] inside a commit's transaction, which holds the parts
  /// store, after counting the parts of [generation] there; fewer than
  /// [partCount] fails the transaction. [noted] is what [noteConnection]
  /// answered.
  void partsKept(
    OldTx tx,
    String key,
    String generation,
    int partCount,
    int noted,
    void Function() proceed,
  );

  /// A fresh random generation token.
  String newToken();

  /// The fixed size of one stored part in the current format.
  int get partSize;

  /// Whether the current store keeps a checksum of every object it commits.
  bool get keepsChecksums;

  /// Takes the exclusive lock of generation [token] when it is free and
  /// answers the release, or null when a token collision holds it.
  Future<Future<void> Function()?> lockGeneration(String token);

  /// Takes the exclusive lock of [lease] answering its release, or null when
  /// it is held: at once when not [wait], else after waiting for the holders
  /// to let go, and null when that wait runs out.
  Future<Future<void> Function()?> takeExclusive(
    String lease, {
    required bool wait,
  });

  /// Takes the shared lock of [lease] and answers the release.
  Future<Future<void> Function()> holdShared(String lease);

  /// Stores [pieces], [size] bytes in all, as part [index] of generation
  /// [token] of [key], one part per transaction.
  Future<void> putPart(
    String key,
    String token,
    int index,
    List<Uint8List> pieces,
    int size,
  );

  /// The size and the CRC-32 of the parts of generation [token] of [key], in
  /// order, read one part at a time; [onPart] is told the length of each part
  /// as it is read.
  Future<({int size, int crc})> readParts(
    String key,
    String token,
    int partCount,
    void Function(int length) onPart,
  );

  /// Deletes the parts of generation [generation] of [key] when its lock is
  /// free.
  Future<void> sweepGeneration(String key, String generation);

  /// The current format's record, with no rev when [rev] is null (its etag
  /// is then the one its written time gives).
  JSObject currentRecord({
    required int size,
    required String? contentType,
    required Map<String, String> metadata,
    required DateTime writtenAt,
    required DateTime? agedFrom,
    required String generation,
    required int partCount,
    required String? crc32,
    required String? rev,
  });

  /// Tells the application's notice once what the engine did.
  void notice(String message);
}
