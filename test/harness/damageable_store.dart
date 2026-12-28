/// A store whose test can damage the record of one object behind the backend.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';

import '../batteries/hostile_record_battery.dart';
import './forwarding_part_store.dart';
import './in_memory_backend.dart';
import './part_stacks.dart';
import './test_encryption.dart';

/// What the damage of a record leaves.
enum RecordDamage {
  /// Nothing of the record can be read.
  whole,

  /// A field the record needs is gone; its size, time and generation stay.
  partial,
}

/// A store under test, with a way past the backend to damage the record of a
/// key and to count the body parts the store holds.
typedef DamageableStore = ({
  StorageBackend backend,
  Future<void> Function(String key, RecordDamage how) damage,
  Future<int> Function() partsHeld,
});

final Expando<Future<void> Function(String key)> _damages = Expando();

/// Remembers how the object of a key of [backend] is damaged, for
/// [damageObject], and answers [backend].
T damageable<T extends StorageBackend>(
  T backend,
  Future<void> Function(String key) damage,
) {
  _damages[backend] = damage;
  return backend;
}

/// The `damageObject` of every conformance run in this tree. A backend that
/// nobody said how to damage is an error, never a skipped check.
Future<void> damageObject(StorageBackend backend, String key) async {
  if (backend is InMemoryBackend) return backend.damageObject(key);
  final damage = _damages[backend];
  if (damage == null) {
    throw StateError(
      'no way to damage ${backend.runtimeType}: build it with damageable()',
    );
  }
  await damage(key);
}

/// The backend of [store], known to [damageObject], its records damaged as
/// [how] says.
StorageBackend damageableBackend(
  DamageableStore store, [
  RecordDamage how = RecordDamage.whole,
]) => damageable(store.backend, (key) => store.damage(key, how));

/// An encryption layer over [inner], damaged where [inner] is.
/// It is built for [bucket].
EncryptedBackend damageableEncrypted(
  StorageBackend inner, {
  required String bucket,
}) => damageable(
  encryptedOver(inner, bucket: bucket),
  (key) => damageObject(inner, key),
);

/// A part store whose records a test can damage.
DamageableStore damageablePartStore({
  bool conditions = true,
  int partSize = 64,
  int maxValueBytes = 64 * 1024,
}) {
  final parts = ForwardingPartStore.memory(
    conditions: conditions,
    maxValueBytes: maxValueBytes,
  );
  return (
    backend: partStoreBackend(store: parts, partSize: partSize),
    damage: (key, how) => changePartRecord(
      parts,
      key,
      how == RecordDamage.whole
          ? (_) => 'not a record'
          : (record) => jsonEncode({...record}..remove('partCount')),
    ),
    partsHeld: () async => parts.memory.partCount,
  );
}

/// A part store whose records a test can rewrite field by field.
HostileStore hostilePartStore() {
  final parts = ForwardingPartStore.memory(maxValueBytes: 1024 * 1024);
  return (
    backend: partStoreBackend(store: parts, partSize: 64),
    change: (key, change) =>
        changePartRecord(parts, key, (record) => hostileJson(change(record))),
  );
}

/// [record] as JSON text. [hostileInfinity] is a number that is too large for a
/// double, and [hostileDeepList] its brackets.
String hostileJson(Map<String, Object?> record) =>
    jsonEncode(record, toEncodable: (value) => '<$value>')
        .replaceAll('"<$hostileInfinity>"', '1e999')
        .replaceAll(
          '"<$hostileDeepList>"',
          '[' * hostileDepth + ']' * hostileDepth,
        );

/// Replaces the record of [key] in [store] with the text [change] makes of it.
Future<void> changePartRecord(
  ForwardingPartStore store,
  String key,
  String Function(Map<String, Object?> record) change,
) async {
  final stored = (await store.memory.readRecord(key))!;
  final record = (jsonDecode(utf8.decode(stored.value)) as Map)
      .cast<String, Object?>();
  await store.memory.writeRecord(
    key,
    Uint8List.fromList(utf8.encode(change(record))),
  );
}
