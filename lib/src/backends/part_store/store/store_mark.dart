import 'dart:async';

import 'package:cellar/src/backends/part_store/format/part_store_format.dart';
import 'package:cellar/src/backends/part_store/spec_checked_part_store.dart';
import 'package:cellar/src/contract/errors.dart';

/// The format mark of the store, read once and written with the first change.
final class StoreMark {
  /// Made once by the backend, after the parts it works with.
  StoreMark({required this._store, required this._conditional});
  final SpecCheckedPartStore _store;
  final bool _conditional;

  /// Whether the mark was read, or found absent, in this run.
  bool markKnown = false;

  /// Whether the store has a mark of this format.
  bool markWritten = false;

  // ── The format mark ─────────────────────────────────────────────────

  /// Reads the store's format mark once per instance. A mark of a version
  /// above this build refuses the store as newer; [create] writes the mark
  /// when it is absent.
  Future<void> check({required bool create}) async {
    if (markKnown && (!create || markWritten)) return;
    final rec = await _store.readRecord(partStoreFormatMarkKey);
    if (rec == null) {
      if (create) {
        try {
          await _store.writeRecord(
            partStoreFormatMarkKey,
            encodePartStoreFormatMark(born: partStoreFormatVersion),
            ifAbsent: _conditional,
          );
        } on PreconditionFailedError {
          // Another instance wrote the mark first; it is the same version.
        }
        markWritten = true;
      }
      markKnown = true;
      return;
    }
    decodePartStoreFormatMark(rec.value);
    markKnown = true;
    markWritten = true;
  }
}
