import 'dart:async';
import 'dart:js_interop';

import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_ranges.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_requests.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_transactions.dart';
import 'package:cellar/src/backends/indexed_db/whole_number.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/volume.dart';
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/format/specs/indexed_db/format_2_0.dart'
    show indexedDbTombstoneRow2_0, indexedDbVolumeRow2_0;
import 'package:web/web.dart' as web;

/// The row of a volume: its database or folder, its form, and the fields a later
/// build added.
@JS()
typedef VolumeRecord = ({String name, VolumeForm form, Carried carried});

extension type _VolumeIdbRecord._(JSObject _) implements JSObject {
  external JSAny? get databaseName;
  external JSAny? get form;
  external JSAny? get kind;
  external JSAny? get putAt;
}

/// The rows that name the volumes of a bucket and the databases to remove.
final class VolumeRegistry {
  /// Made once by the backend, after the parts it works with.
  VolumeRegistry({required this._connection, required this._transactions});
  final IdbConnection _connection;
  final IdbTransactions _transactions;

  // ── The older-objects host ──────────────────────────────────────────

  Future<web.IDBObjectStore> _readStoreNamed(String name, String key) async {
    final db = await _connection.toRead(key);
    return transactionOn(db, name.toJS, 'readonly').objectStore(name);
  }

  // ── Volume registry ─────────────────────────────────────────────────

  /// The reserved store's key of the volume at [key].
  String _volumeRowKey(String key) => '$indexedDbVolumesKind$key';

  /// The reserved store's key of the tombstone of the database [name].
  String _tombstoneRowKey(String name) =>
      '$indexedDbVolumesKind$indexedDbTombstonePrefix$name';

  /// What `IndexedDbStore.volumeCreate` does.
  Future<VolumeRecord> volumeCreate(
    String key,
    String Function() newName,
    VolumeForm form,
  ) async {
    VolumeRecord? made;
    final rowKey = _volumeRowKey(key);
    await _transactions.write<void>([indexedDbReservedStore], key, (tx) {
      final store = tx.store(indexedDbReservedStore);
      tx.read(store.get(rowKey.toJS), (current) {
        if (current != null) {
          made = _parseVolumeRecord(key, current);
          return;
        }
        final fresh = (name: newName(), form: form, carried: Carried.none);
        made = fresh;
        tx.put(
          indexedDbReservedStore,
          _volumeRecord(fresh.name, fresh.form),
          rowKey.toJS,
        );
      });
    });
    return made!;
  }

  /// What `IndexedDbStore.volumeName` does.
  Future<VolumeRecord?> volumeName(String key) => _transactions.read(
    key,
    () async {
      final store = await _readStoreNamed(indexedDbReservedStore, key);
      final result = await readRequest(store.get(_volumeRowKey(key).toJS), key);
      return result == null ? null : _parseVolumeRecord(key, result);
    },
  );

  /// What `IndexedDbStore.volumeKeys` does.
  Future<List<String>> volumeKeys(String prefix) =>
      _transactions.read(prefix, () async {
        final range = keysFrom(
          _volumeRowKey(prefix.isEmpty ? '0' : prefix),
          prefix: _volumeRowKey(prefix),
        );
        final store = await _readStoreNamed(indexedDbReservedStore, prefix);
        final keys = await readRequest(store.getAllKeys(range), prefix);
        return [
          for (final key in (keys! as JSArray<JSAny?>).toDart)
            (key! as JSString).toDart.substring(indexedDbVolumesKind.length),
        ];
      });

  /// What `IndexedDbStore.deleteVolume` does.
  Future<VolumeRecord?> deleteVolume(String key) async {
    VolumeRecord? deleted;
    final rowKey = _volumeRowKey(key);
    await _transactions.write<void>([indexedDbReservedStore], key, (tx) {
      final store = tx.store(indexedDbReservedStore);
      tx.read(store.get(rowKey.toJS), (current) {
        if (current == null) return;
        final found = _parseVolumeRecord(key, current);
        deleted = found;
        tx.delete(indexedDbReservedStore, rowKey.toJS);
        tx.put(
          indexedDbReservedStore,
          _tombstoneRecord(found.name, _deleteKind, found.form),
          _tombstoneRowKey(found.name).toJS,
        );
      });
    });
    return deleted;
  }

  /// What `IndexedDbStore.moveVolume` does.
  Future<void> moveVolume(String key, String destKey) =>
      _transactions.write<void>([indexedDbReservedStore], key, (tx) {
        final store = tx.store(indexedDbReservedStore);
        final rowKey = _volumeRowKey(key);
        final destRowKey = _volumeRowKey(destKey);
        tx.read(store.get(rowKey.toJS), (current) {
          if (current == null) {
            tx.fail(ObjectNotFoundError(key));
            return;
          }
          final found = _parseVolumeRecord(key, current);
          tx.read(store.count(destRowKey.toJS), (taken) {
            final present =
                wholeNumberOf(taken?.dartify()) ??
                (taken! as JSNumber).toDartInt;
            if (present > 0) {
              tx.fail(KeyConflictError(destKey, conflictsWith: destKey));
              return;
            }
            tx.delete(indexedDbReservedStore, rowKey.toJS);
            tx.put(
              indexedDbReservedStore,
              _volumeRecord(found.name, found.form, carried: found.carried),
              destRowKey.toJS,
            );
          });
        });
      });

  /// What `IndexedDbStore.putTombstone` does.
  Future<void> putTombstone(String name, String key, VolumeForm form) =>
      _transactions.write<void>([indexedDbReservedStore], key, (tx) {
        tx.put(
          indexedDbReservedStore,
          _tombstoneRecord(name, _copyKind, form),
          _tombstoneRowKey(name).toJS,
        );
      }, counts: false);

  /// What `IndexedDbStore.removeTombstone` does.
  Future<void> removeTombstone(String name) =>
      _transactions.write<void>([indexedDbReservedStore], name, (tx) {
        tx.delete(indexedDbReservedStore, _tombstoneRowKey(name).toJS);
      }, counts: false);

  /// What `IndexedDbStore.commitVolumeCopy` does.
  Future<void> commitVolumeCopy(
    String key,
    String name,
    VolumeForm form, {
    Carried carried = Carried.none,
  }) => _transactions.write<void>([indexedDbReservedStore], key, (tx) {
    final store = tx.store(indexedDbReservedStore);
    final rowKey = _volumeRowKey(key);
    final tombstoneKey = _tombstoneRowKey(name);
    tx.read(store.count(tombstoneKey.toJS), (present) {
      final tombstones =
          wholeNumberOf(present?.dartify()) ?? (present! as JSNumber).toDartInt;
      if (tombstones == 0) {
        tx.fail(
          WriteError(
            key,
            cause:
                'the copy was removed before it committed: its '
                'tombstone is gone',
          ),
        );
        return;
      }
      tx.read(store.count(rowKey.toJS), (taken) {
        final present =
            wholeNumberOf(taken?.dartify()) ?? (taken! as JSNumber).toDartInt;
        if (present > 0) {
          tx.fail(KeyConflictError(key, conflictsWith: key));
          return;
        }
        tx.put(
          indexedDbReservedStore,
          _volumeRecord(name, form, carried: carried),
          rowKey.toJS,
        );
        tx.delete(indexedDbReservedStore, tombstoneKey.toJS);
      });
    });
  });

  /// What `IndexedDbStore.tombstones` does.
  Future<List<({String name, bool copy, DateTime putAt, VolumeForm form})>>
  tombstones() => _transactions.read('', () async {
    final prefix = _tombstoneRowKey('');
    final range = keysUnder(prefix);
    final store = await _readStoreNamed(indexedDbReservedStore, '');
    final keys =
        (await readRequest(store.getAllKeys(range), ''))! as JSArray<JSAny?>;
    final values =
        (await readRequest(store.getAll(range), ''))! as JSArray<JSAny?>;
    final dartKeys = keys.toDart;
    final dartValues = values.toDart;
    final found =
        <({String name, bool copy, DateTime putAt, VolumeForm form})>[];
    for (var i = 0; i < dartKeys.length; i++) {
      final name = (dartKeys[i]! as JSString).toDart.substring(prefix.length);
      try {
        found.add(_parseTombstone(name, dartValues[i]!));
      } on CorruptedMetadataError {
        // A row of a form this build cannot read stays where it is: the sweep
        // goes on past it, and a clear removes it with the rest.
      }
    }
    return found;
  });

  /// What `IndexedDbStore.hasTombstone` does.
  Future<bool> hasTombstone(String name) => _transactions.read('', () async {
    final store = await _readStoreNamed(indexedDbReservedStore, '');
    final count =
        (await readRequest(store.count(_tombstoneRowKey(name).toJS), ''))!
            as JSNumber;
    return (wholeNumberOf(count.dartify()) ?? count.toDartInt) > 0;
  });

  ({String name, bool copy, DateTime putAt, VolumeForm form}) _parseTombstone(
    String name,
    JSAny record,
  ) {
    final entry = record as _VolumeIdbRecord;
    final kind = entry.kind;
    final putAt = entry.putAt;
    return (
      name: name,
      copy: kind.isA<JSString>() && (kind! as JSString).toDart == _copyKind,
      putAt: putAt.isA<JSNumber>()
          ? DateTime.fromMillisecondsSinceEpoch(
              wholeNumberOf(putAt.dartify()) ?? (putAt! as JSNumber).toDartInt,
              isUtc: true,
            )
          : DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      form: _formOf(name, entry.form),
    );
  }

  static const String _copyKind = 'copy';
  static const String _deleteKind = 'delete';

  JSObject _volumeRecord(
    String name,
    VolumeForm form, {
    Carried carried = Carried.none,
  }) =>
      buildRecord(indexedDbVolumeRow2_0, {
            'databaseName': name,
            if (form == VolumeForm.directory) 'form': _opfsForm,
          }, carried: carried).map.jsify()
          as JSObject;

  JSObject _tombstoneRecord(String name, String kind, VolumeForm form) =>
      buildRecord(indexedDbTombstoneRow2_0, {
            'databaseName': name,
            'kind': kind,
            'putAt': _connection.clock
                .now() // clock-ok: stamps a date
                .toUtc()
                .millisecondsSinceEpoch,
            if (form == VolumeForm.directory) 'form': _opfsForm,
          }).map.jsify()
          as JSObject;

  static VolumeForm _formOf(String key, JSAny? word) {
    if (word.isUndefinedOrNull) return VolumeForm.indexedDb;
    if (word!.isA<JSString>()) {
      final text = (word as JSString).toDart;
      if (text == _idbForm) return VolumeForm.indexedDb;
      if (text == _opfsForm) return VolumeForm.directory;
    }
    throw CorruptedMetadataError(
      key,
      cause: 'Volume registry record has an unknown form',
    );
  }

  VolumeRecord _parseVolumeRecord(String key, JSAny record) {
    final entry = record as _VolumeIdbRecord;
    final databaseName = entry.databaseName;
    if (!databaseName.isA<JSString>()) {
      throw CorruptedObjectError(
        key,
        cause: 'Volume registry record missing databaseName',
      );
    }
    final whole = record.dartify();
    final carried = whole is Map
        ? decodeRecord(indexedDbVolumeRow2_0, {
            for (final field in whole.entries)
              if (field.key is String)
                field.key as String: wholeNumberOf(field.value) ?? field.value,
          }).carried
        : Carried.none;
    return (
      name: (databaseName! as JSString).toDart,
      form: _formOf(key, entry.form),
      carried: carried,
    );
  }

  static const String _idbForm = 'idb';
  static const String _opfsForm = 'opfs';
}
