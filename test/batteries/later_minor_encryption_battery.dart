/// The later-minor battery over the encryption owner: a later 2.x build writes
/// a higher minor and an unknown field into the encryption mark, and a
/// `cellar.` name it does not know into an encrypted object's record. The
/// encrypted layer runs over a part store, whose records the proof writes
/// straight into the medium, and the shared part (later_minor_shared.dart) runs
/// the seeds. The layer has no mark of its own on a plain stack, so the owner
/// registers the encrypted stack only. Runs in the native suite and in the web
/// suite, since the store is platform-free.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/rules/key_validation.dart' show encryptedStateKey;
import 'package:cellar/testing.dart' show MemoryPartStore;
import 'package:test/test.dart';

import '../harness/timeouts.dart';
import 'later_minor_shared.dart';

/// The `cellar.` name a later build writes into an object's record. This build
/// does not know it: the layer hides it from callers and carries it.
const String _laterCellarField = 'cellar.later';

/// The stranger record the later build leaves in the reserved space.
const String _strangerKey = '.cellar/later';

Map<String, Object?> _jsonOf(Uint8List bytes) =>
    (jsonDecode(utf8.decode(bytes)) as Map).cast<String, Object?>();

/// The encryption medium of one seed: a part store the layer reopens over.
final class EncryptionLaterMinor implements LaterMinorOwner {
  final MemoryPartStore _store = MemoryPartStore(maxValueBytes: 64 * 1024);

  @override
  String get label => 'encryption';

  @override
  StorageBackend engine(Durability? durability) =>
      PartStoreBackend(store: _store, partSize: 1024);

  @override
  Future<List<String>> objectKeys() async {
    final entries = await engine(null).walk('').toList();
    return [
      for (final entry in entries)
        if (!entry.key.startsWith('.')) entry.key,
    ];
  }

  @override
  Future<void> inject() async {
    final inner = engine(null);
    for (final key in await objectKeys()) {
      final info = (await inner.head(key))!;
      await inner.replaceMetadata(
        key,
        contentType: info.contentType,
        metadata: {...info.metadata, _laterCellarField: laterMinorFieldValue},
      );
    }
    final mark = _jsonOf(await inner.read(encryptedStateKey));
    mark['minor'] = laterMinorMinor;
    mark[laterMinorMarkField] = laterMinorMarkValue;
    await inner.write(
      encryptedStateKey,
      Uint8List.fromList(utf8.encode(jsonEncode(mark))),
      const WriteOptions(encrypt: false),
    );
    await _store.writeRecord(_strangerKey, laterMinorStrangerBytes);
  }

  @override
  Future<bool> holdsField(String key) async =>
      (await engine(null).head(key))!.metadata.containsKey(_laterCellarField);

  @override
  Future<void> expectWhole(String label) async {}

  Future<Map<String, Object?>> _mark() async =>
      _jsonOf(await engine(null).read(encryptedStateKey));

  @override
  Future<void> expectReservedKept(String label) async {
    final mark = await _mark();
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
    final mark = await _mark();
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

/// Registers the encryption seeds: the encrypted stack, every seed.
void registerLaterMinorEncryptionTests() => registerLaterMinorOwner(
  'encryption',
  EncryptionLaterMinor.new,
  durabilities: const [null],
  seeds: laterMinorSeeds,
  timeout: t(60),
  stacks: const [Stack.encrypted],
);
