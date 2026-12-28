import 'dart:async';

import 'package:cellar/src/backends/part_store/format/part_store_format.dart';
import 'package:cellar/src/backends/part_store/spec_checked_part_store.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/format/mark_law.dart' show mayRead, mayWrite;

const String _owner = 'part_store';

/// The right to change one part store, made only by [StoreMark] after it has
/// read the format mark. Every change of the store takes one, and it names the
/// door it was made for, so it cannot change another store.
final class MayChange {
  const MayChange._(this.store);

  /// The door this right is for.
  final SpecCheckedPartStore store;
}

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

  int _writer = 0;
  int _reader = 0;

  /// Whether this build may use the store the mark describes.
  bool get readable => mayRead(_owner, _reader);

  /// Whether this build may change the store the mark describes.
  bool get writable => readable && mayWrite(_owner, _writer);

  /// Reads the store's format mark once per instance. A mark of a version
  /// above this build refuses the store as newer; [create] writes the mark
  /// when it is absent.
  Future<void> check({required bool create}) async {
    if (markKnown && (!create || markWritten)) return;
    final rec = await _store.readRecord(partStoreFormatMarkKey);
    if (rec == null) {
      _writer = 0;
      _reader = 0;
      if (create) {
        try {
          final leave = MayChange._(_store);
          await _store.writeRecord(
            leave,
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
    final mark = decodePartStoreFormatMark(rec.value);
    _writer = mark.writer;
    _reader = mark.reader;
    markKnown = true;
    markWritten = true;
  }

  /// [check], then refuses every read when this build may not read the store.
  Future<void> checkRead() async {
    await check(create: false);
    if (!readable) {
      throw refusePartStoreMinor(readable: false, requiredMinor: _reader);
    }
  }

  /// The right to change the store, after the mark is read. A refusal is an
  /// [IncompatibleStoreError]: `readable` is true when this build may still
  /// read the store, and false when it may not.
  Future<MayChange> mayChange({required bool create}) async {
    await check(create: create);
    if (!readable) {
      throw refusePartStoreMinor(readable: false, requiredMinor: _reader);
    }
    if (!writable) {
      throw refusePartStoreMinor(readable: true, requiredMinor: _writer);
    }
    return MayChange._(_store);
  }

  /// [mayChange], answering null for a refusal: background work returns in
  /// silence when the store may not be changed.
  Future<MayChange?> mayChangeOrNull({required bool create}) async {
    try {
      return await mayChange(create: create);
    } on IncompatibleStoreError {
      return null;
    }
  }
}
