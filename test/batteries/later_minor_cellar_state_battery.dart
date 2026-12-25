/// The later minor's check of the bucket state record: a record of a higher
/// version than this build's, with a field this build does not know, is kept
/// byte for byte through an open, the runs and a dispose.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/rules/key_validation.dart' show stateKey;
import 'package:cellar/testing.dart' show MemoryPartStore;
import 'package:test/test.dart';

import '../harness/timeouts.dart';
import 'later_minor_shared.dart';

/// The bucket state record of one seed. A later minor adds a field to it and
/// raises its `v`. The owner adds no field to objects, so it has no object
/// records to check. Its clear check does not apply: the record is bucket
/// content, and a clear removes it.
final class CellarStateLaterMinor implements LaterMinorOwner {
  /// The medium of the seed: every engine reopens over this one store.
  final MemoryPartStore _store = MemoryPartStore(maxValueBytes: 64 * 1024);
  Uint8List? _injected;

  @override
  String get label => 'cellar_state';

  @override
  StorageBackend engine(Durability? durability) =>
      PartStoreBackend(store: _store, partSize: 1024);

  @override
  Future<List<String>> objectKeys() async => const [];

  @override
  Future<void> inject() async {
    final record = jsonEncode({
      'v': 2,
      'bits': 0,
      'current': '',
      'previous': '',
      'turnBytes': 0,
      'estimate': null,
      'objects': null,
      'lastPassAt': null,
      'witnessed': false,
      'believed': null,
      laterMinorField: laterMinorFieldValue,
    });
    _injected = Uint8List.fromList(utf8.encode(record));
    await engine(null).write(stateKey, _injected!, const WriteOptions());
  }

  @override
  Future<bool> holdsField(String key) async => false;

  @override
  Future<void> expectReservedKept(String label) async {
    expect(
      await engine(null).read(stateKey),
      _injected,
      reason: '$label: the state record changed',
    );
  }

  @override
  Future<void> expectAfterClear(String label) {
    throw StateError(
      'the clear check does not apply to the cellar_state owner',
    );
  }

  @override
  Future<void> expectWhole(String label) async {
    expect(
      await engine(null).exists(stateKey),
      isTrue,
      reason: '$label: the state record is gone before a clear',
    );
  }
}

/// Registers the state-record seeds: the plain and the encrypted stack, one
/// level, every seed. The clear check does not run for this owner (see
/// [CellarStateLaterMinor]).
void registerLaterMinorCellarStateTests() => registerLaterMinorOwner(
  'cellar_state',
  CellarStateLaterMinor.new,
  durabilities: const [null],
  seeds: laterMinorSeeds,
  timeout: t(60),
  clearApplies: false,
);
