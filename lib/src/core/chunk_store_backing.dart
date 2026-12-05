import 'dart:typed_data';

import 'package:cellar/src/core/write_options.dart';

/// Atomic record steps a backend can offer the chunk layer, read by
/// `ChunkedBackend` from the backing's `capabilities.chunkStore`.
///
/// Offering it is optional. Over a backing without it, the chunk layer keeps
/// the same promise (a reader sees the old object or the new one, never a
/// mix) in more steps: chunks, then the manifest that names them, then the
/// removal of the previous generation. It leaves more garbage when a step
/// fails, and it cannot hold a commit to the manifest it was decided from.
/// Offer it only when the backing can do each member below as one step that
/// either happens completely or not at all.
///
/// A chunk store gives every record a version (`ObjectInfo.version` of the
/// record, new on every put and every metadata change) and answers
/// `capabilities.conditions` true: the chunk layer makes the version of the
/// manifest record the version of the object, and `ChunkedBackend` throws an
/// [ArgumentError] for a backing that offers a chunk store without conditions.
///
/// A backend offers it by returning itself as
/// `BackendCapabilities.chunkStore`. A wrapper never offers it unless it
/// forwards each call to a backing that does, since the chunk layer would
/// then rely on a guarantee the wrapper cannot keep.
abstract interface class ChunkStoreBacking {
  /// The record keys that begin with [prefix], as a raw string prefix, in
  /// code-unit order, with no values read.
  ///
  /// With neither argument the list is complete. [after] leaves out every key
  /// up to and including it, and [limit] keeps at most that many of the
  /// rest, so a walk reads one bounded page at a time. [after] need not be a
  /// key that exists, and a [limit] below 1 throws [ArgumentError].
  Future<List<String>> listKeys(String prefix, {String? after, int? limit});

  /// Applies every put and every exact-key delete in one step: afterwards
  /// either all of them are visible or none, and a failure leaves every
  /// record as it was. A delete of a key that has no record is not an error.
  ///
  /// A put replaces the record's bytes, content type and metadata.
  ///
  /// Two optional preconditions are checked inside the same step, before
  /// anything of it becomes visible. [absent] lists record keys that must have
  /// no record (the manifests of a key's ancestors), and [noManifestUnder] is
  /// a record-key prefix under which no manifest record (a key ending in
  /// `ChunkedBackend.manifestSuffix`) may exist. When one is violated the
  /// whole step fails with a `KeyConflictError` whose `conflictsWith` is the
  /// key of the object that stands in the way (the manifest's key without
  /// the suffix), and no record changes. The error's `key`
  /// is the first record of [puts]: the layer above names the keys the caller
  /// used. A backing that also hosts database files counts one as an object.
  ///
  /// [unlessExists] is the manifest record of the object the step writes. When
  /// it exists, the two preconditions are waived: replacing an object creates
  /// no conflict, and a store written by an earlier version may hold an object
  /// and one below it. Only an object waives it: a database file the backing
  /// hosts at the same key is another kind of thing, and the step would create
  /// an object where there is none. The record is looked up only when a
  /// precondition is violated, inside the same step, so a step with no
  /// violation makes no request for it.
  ///
  /// [unchanged] maps record keys to the version each must have when the step
  /// runs; a null value means the key must have no record. It is checked
  /// inside the same step, before anything of it is visible and before the
  /// preconditions above, so a step that lost a race reports that and never a
  /// key conflict decided from a stale view. A record that differs fails the
  /// whole step with a `PreconditionFailedError` whose `key` is that record
  /// key, `expected` the version asked for and `actual` the version the
  /// record has, or null when it has none; no record changes.
  ///
  /// [present] lists record keys that must have a record when the step runs
  /// (the chunks a streamed write put before it commits). It is checked in
  /// the same step as [unchanged], after it and before the preconditions
  /// above and before anything of the step is visible. A listed key with no
  /// record fails the whole step with a `FileNotFoundError` whose `key` is that
  /// record key, and no record changes.
  ///
  /// [writtenAt] maps a key among [puts] to the time its record is stored as
  /// written, in place of the time of the step. It is for a record that carries
  /// an object's manifest from another key (a move), so the object keeps the
  /// time it was written; a record with no entry is stamped with the time of
  /// the step. A key that is not among [puts] is an [ArgumentError], thrown
  /// before anything changes.
  Future<void> applyAtomically({
    required Map<String, ({Uint8List bytes, WriteOptions options})> puts,
    required List<String> deletes,
    List<String> absent = const [],
    String? noManifestUnder,
    String? unlessExists,
    Map<String, DateTime> writtenAt = const {},
    Map<String, String?> unchanged = const {},
    List<String> present = const [],
  });

  /// Replaces [key]'s content type and metadata with what [change] returns
  /// from the current ones, in one step, keeping its written time and its
  /// bytes, and gives the record a new version. Throws `FileNotFoundError`
  /// when [key] has no record and [ifMatch] is null.
  ///
  /// With [ifMatch] the record must have that version, checked inside the
  /// step: another version, or no record, throws `PreconditionFailedError`
  /// and changes nothing.
  ///
  /// [change] is synchronous and runs once, inside the step.
  Future<void> changeMetadata(
    String key,
    ({String? contentType, Map<String, String> metadata}) Function(
      String? contentType,
      Map<String, String> metadata,
    )
    change, {
    String? ifMatch,
  });
}
