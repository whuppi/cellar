/// The IndexedDB door's checks: every write to an object store, and every store
/// created or cleared, passes one of these before it reaches the browser, so
/// cellar cannot create a row or a store whose name the IndexedDB spec does not
/// list. The writes are made by the transaction methods (`_WriteTx` and
/// `OldTx`), the only places with a raw store write.
///
/// A database is either the bucket's own, whose stores are checked by their bare
/// names, or a volume (the spec's `volumeDatabase` rule), an engine's whole
/// database whose stores are checked under `databases/<volume>/<store>`.
library;

import 'package:cellar/src/format/name_check.dart';
import 'package:cellar/src/format/record_check.dart' show FormatSpecViolation;
import 'package:cellar/src/format/specs.dart' show formatSpecs;

/// The spec of the IndexedDB store, the one a changing name must match.
final _spec = formatSpecs['indexed_db']!.last;

/// Whether [database] is a volume: a database the spec names as one.
bool isVolumeDatabase(String database) =>
    ruleFor(_spec, 'databases/$database')?.id == 'volumeDatabase';

/// The spec name of [store] inside [database], for a store of a volume:
/// `databases/<database>/<store>`; the bare [store] for the bucket's database.
String _storeNameIn(String database, String store) =>
    isVolumeDatabase(database) ? 'databases/$database/$store' : store;

/// The spec name of the row at [key] of [store]: `store/key`, and a part's
/// array key `[key, token, index]` joined by `/`. A number in an array key is
/// named by its integer text, so `0` and `0.0` name the same on every compiler;
/// a number that is not finite, not whole, or past 2^53 is refused, since no key
/// cellar writes has one.
String indexedDbNameOf(String store, Object? key) => switch (key) {
  String() => '$store/$key',
  List() => '$store/${[for (final part in key) _partNameOf(part)].join('/')}',
  _ => throw FormatSpecViolation('indexed_db names', [
    'a key of a store is neither text nor an array: ${key.runtimeType}',
  ]),
};

/// The name text of one part of an array key.
String _partNameOf(Object? part) {
  if (part is! num) return '$part';
  const exact = 9007199254740992;
  if (!part.isFinite || part.abs() > exact || part != part.truncate()) {
    throw FormatSpecViolation('indexed_db names', [
      'a key part is not a whole number within 2^53: $part',
    ]);
  }
  return part.truncate().toString();
}

/// Checks a write of the row at [key] of [store] in [database] against the
/// IndexedDB spec. [key] is the key the row will have: for a store whose keys
/// come from the value, the value's field at the store's key path.
void checkIndexedDbWrite(
  String database,
  String store,
  Object? key, {
  required String call,
}) {
  checkChangingName(
    _spec,
    _storeNameIn(database, indexedDbNameOf(store, key)),
    call: call,
  );
}

/// Checks that [store] may be created or cleared in [database]: the name is one
/// the spec lists there, a bare store name in the bucket's database, or a
/// store under the volume's name in a volume.
void checkIndexedDbStore(
  String database,
  String store, {
  required String call,
}) {
  final name = _storeNameIn(database, store);
  if (ruleFor(_spec, name) != null) return;
  throw FormatSpecViolation('indexed_db names', [
    '$call names the store $store in $database, which the IndexedDB spec does not list',
  ]);
}

/// Checks a delete of the rows under [prefix] of [store] in [database]. An empty
/// prefix is a clear of the store.
void checkIndexedDbPrefix(
  String database,
  String store,
  String prefix, {
  required String call,
}) {
  if (prefix.isEmpty) {
    checkIndexedDbStore(database, store, call: call);
    return;
  }
  checkChangingName(
    _spec,
    _storeNameIn(database, '$store/$prefix'),
    call: call,
  );
}
