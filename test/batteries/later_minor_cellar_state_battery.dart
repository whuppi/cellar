/// The later minor's check of the bucket state record: a record of a higher
/// version than this build's, with a field this build does not know, is kept
/// byte for byte through an open, the runs and a dispose.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart' show Cellar, Lifecycle;
import 'package:cellar/src/rules/key_validation.dart' show stateKey;
import 'package:cellar/testing.dart' show MemoryPartStore;
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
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
void registerLaterMinorCellarStateTests() {
  registerLaterMinorOwner(
    'cellar_state',
    CellarStateLaterMinor.new,
    durabilities: const [null],
    seeds: laterMinorSeeds,
    timeout: t(60),
    clearApplies: false,
  );
  _registerFieldLaw();
}

/// The law for a field a later build adds: at `v: 1` this build drops it when
/// it saves the record, and a record of a higher `v` is neither used nor
/// changed.
void _registerFieldLaw() {
  group('a field a later build adds to the bucket\'s record', () {
    final believed = DateTime.utc(2100).microsecondsSinceEpoch;

    /// One run over a bucket that holds an old object and [record]: the saved
    /// time in it is what lets an age pass delete the object. Answers the
    /// record's text after the run and whether the object is still there.
    Future<({String text, bool oldIsThere})> run(String? record) async {
      final store = InMemoryBackend()..plant('old', Uint8List(5));
      store
        ..plant('fresh', Uint8List(7))
        ..setLastModified('old', DateTime.utc(2020));
      if (record != null) {
        await store.write(
          stateKey,
          Uint8List.fromList(utf8.encode(record)),
          const WriteOptions(encrypt: false),
        );
      }
      final cellar = Cellar.withBackends(
        {'main': store},
        defaultBucket: 'main',
        lifecycles: {'main': const Lifecycle(maxAge: Duration(days: 30))},
      );
      await cellar.open();
      await cellar.runLifecycle();
      await cellar.dispose();
      return (
        text: utf8.decode(await store.read(stateKey)),
        oldIsThere: await store.exists('old'),
      );
    }

    String recordOf(int version, DateTime savedAt) => jsonEncode({
      'v': version,
      'bits': 0,
      'current': '',
      'previous': '',
      'turnBytes': 0,
      'estimate': 1,
      'objects': 1,
      'lastPassAt': savedAt.millisecondsSinceEpoch,
      'witnessed': true,
      'believed': believed,
      laterMinorField: laterMinorFieldValue,
    });

    test('at v 1 it is gone after a save, and the known fields are used and '
        'right', () async {
      final savedAt = DateTime.now().toUtc().subtract(const Duration(days: 1));
      final after = await run(recordOf(1, savedAt));

      expect(after.oldIsThere, isFalse, reason: 'the saved time was not used');
      final record = (jsonDecode(after.text) as Map).cast<String, Object?>();
      expect(
        record.remove('lastPassAt'),
        greaterThan(savedAt.millisecondsSinceEpoch),
      );
      expect(record, {
        'v': 1,
        'bits': 0,
        'current': '',
        'previous': '',
        'turnBytes': 0,
        'estimate': 7,
        'objects': 1,
        'witnessed': false,
        'believed': believed,
      });
    }, timeout: t(20));

    test('at a higher v the record is left byte for byte, and the run is one '
        'with no record', () async {
      final record = recordOf(2, DateTime.now().toUtc());
      final after = await run(record);

      expect(after.text, record);
      expect(after.oldIsThere, isTrue);
      expect((await run(null)).oldIsThere, isTrue);
    }, timeout: t(20));
  });
}
