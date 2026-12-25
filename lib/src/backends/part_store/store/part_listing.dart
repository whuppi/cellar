import 'dart:async';

import 'package:cellar/src/backends/part_store/part_store.dart';
import 'package:cellar/src/backends/part_store/spec_checked_part_store.dart';
import 'package:cellar/src/backends/part_store/store/part_records.dart';
import 'package:cellar/src/backends/part_store/store/store_mark.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/rules/error_rekeying.dart';
import 'package:cellar/src/rules/key_validation.dart';

/// Lists the objects.
final class PartListing {
  /// Made once by the backend, after the parts it works with.
  PartListing({
    required this._mark,
    required this._records,
    required this.checkNotDisposed,
    required this._store,
  });
  final StoreMark _mark;
  final PartRecords _records;

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;
  final SpecCheckedPartStore _store;

  /// What `PartStoreBackend.listPage` does.
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    checkNotDisposed();
    validatePageLimit(limit);
    await _mark.checkRead();
    final PartKeyPage page;
    try {
      page = await _store.listRecords(prefix, cursor: cursor, limit: limit);
    } on StorageError catch (error) {
      throw rekeyed(error, prefix);
    }
    final entries = <ObjectEntry>[];
    for (final key in page.keys) {
      if (isReservedRecordName(key)) continue;
      final standing = await _records.listed(key);
      if (standing == null) continue;
      final rec = standing.readable;
      entries.add(
        ObjectEntry(
          key: key,
          storedBytes: standing.size,
          lastModified: standing.writtenAt,
          info: withInfo && rec != null ? _records.info(key, rec) : null,
        ),
      );
    }
    return ListPage(entries: entries, cursor: page.cursor);
  }

  /// What `PartStoreBackend.walk` does.
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) async* {
    checkNotDisposed();
    await _mark.checkRead();
    String? cursor;
    do {
      final page = await listPage(
        prefix,
        cursor: cursor,
        limit: 256,
        withInfo: withInfo,
      );
      for (final entry in page.entries) {
        yield entry;
      }
      cursor = page.cursor;
    } while (cursor != null);
  }
}
