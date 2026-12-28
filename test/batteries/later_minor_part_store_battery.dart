/// The later-minor battery over the part-store owner: the injection is written
/// straight into a [ForwardingPartStore]'s records, as a later minor would write
/// them, and the shared part (later_minor_shared.dart) runs the seeds. Runs in
/// the native suite and in the web suite, since the store is platform-free.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/part_store/part_store_backend.dart'
    show partStoreFormatMarkKey;
import 'package:test/test.dart';

import '../harness/timeouts.dart';
import 'later_minor_shared.dart';
import '../harness/forwarding_part_store.dart';

/// The reserved record of the later minor's stranger, beside the mark's own
/// name in the record space.
const String _strangerKey = '.cellar/later';

/// The part-store medium of one seed: a memory store the engine reopens over.
final class PartStoreLaterMinor implements LaterMinorOwner {
  final ForwardingPartStore _store = ForwardingPartStore.memory(
    maxValueBytes: 64 * 1024,
  );

  @override
  String get label => 'part_store';

  @override
  StorageBackend engine(Durability? durability) =>
      PartStoreBackend(store: _store, partSize: 1024);

  Future<Map<String, Object?>?> _json(String key) async {
    final record = await _store.readRecord(key);
    if (record == null) return null;
    return (jsonDecode(utf8.decode(record.value)) as Map)
        .cast<String, Object?>();
  }

  Future<void> _putJson(String key, Map<String, Object?> json) async {
    await _store.writeRecord(
      key,
      Uint8List.fromList(utf8.encode(jsonEncode(json))),
    );
  }

  @override
  Future<List<String>> objectKeys() async => [
    for (final key in _store.recordKeys)
      if (!key.startsWith('.')) key,
  ];

  @override
  Future<void> inject() async {
    for (final key in await objectKeys()) {
      final json = (await _json(key))!;
      json[laterMinorField] = laterMinorFieldValue;
      await _putJson(key, json);
    }
    final mark = (await _json(partStoreFormatMarkKey))!;
    mark['minor'] = laterMinorMinor;
    mark[laterMinorMarkField] = laterMinorMarkValue;
    await _putJson(partStoreFormatMarkKey, mark);
    await _store.writeRecord(_strangerKey, laterMinorStrangerBytes);
  }

  @override
  Future<bool> holdsField(String key) async =>
      (await _json(key))!.containsKey(laterMinorField);

  @override
  Future<void> expectWhole(String label) async {}

  @override
  Future<void> expectReservedKept(String label) async {
    final mark = (await _json(partStoreFormatMarkKey))!;
    expect(
      mark['minor'],
      laterMinorMinor,
      reason: '$label: the mark lost its higher minor',
    );
    expect(
      mark[laterMinorMarkField],
      laterMinorMarkValue,
      reason: '$label: the mark lost its field',
    );
    expect(
      (await _store.readRecord(_strangerKey))?.value,
      laterMinorStrangerBytes,
      reason: '$label: a stranger record changed',
    );
  }

  @override
  Future<void> expectAfterClear(String label) async {
    expect(
      await _store.readRecord(_strangerKey),
      isNull,
      reason: '$label: a clear kept a stranger record, S4 says it goes',
    );
    final mark = (await _json(partStoreFormatMarkKey))!;
    expect(
      mark['minor'],
      laterMinorMinor,
      reason: '$label: the clear lowered the minor',
    );
    expect(
      mark[laterMinorMarkField],
      laterMinorMarkValue,
      reason: '$label: the clear dropped the mark\'s field',
    );
  }
}

/// Registers the part-store seeds: both stacks. The store has no durability
/// level; its conditional writes are fixed by the store itself.
void registerLaterMinorPartStoreTests() => registerLaterMinorOwner(
  'part_store',
  PartStoreLaterMinor.new,
  durabilities: const [null],
  seeds: laterMinorSeeds,
  timeout: t(60),
);
