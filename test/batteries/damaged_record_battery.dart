/// An object whose record cannot be read harms nothing but itself, on the
/// stores whose record is the only source of an object's size and time. The
/// conformance kit holds what every backend promises about it; this file runs
/// those checks for each kind of damage, and holds what they cannot see: the
/// parts that go, what is reported, the layers above and a lifecycle pass.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_runner.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show chunkedBackendUpgradeDrained;
import 'package:cellar/src/testing/kit/contract_check.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/storage_backend_conformance.dart';
import 'package:test/test.dart';

import '../harness/damageable_store.dart';
import '../harness/fake_encryptor.dart';
import '../harness/forwarding_part_store.dart';
import '../harness/in_memory_backend.dart';
import '../harness/kit_time.dart';
import '../harness/part_stacks.dart';
import '../harness/timeouts.dart';
import 'chunk_drain_race_battery.dart' show keysOf, writeOldTwoChunks;

/// The time an entry shows when the store cannot tell it.
final DateTime _unknownTime = DateTime.utc(1970);

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

Matcher _damaged(String key) =>
    throwsA(isA<CorruptedObjectError>().having((e) => e.key, 'key', key));

/// Runs the kit's checks about a damaged object, and no other, over the backend
/// [create] builds, which the harness's `damageObject` can damage.
void runDamagedObjectChecks(FutureOr<StorageBackend> Function() create) {
  final suite = StorageBackendConformance(
    create: create,
    timeFactor: kitTimeFactor,
    damageObject: damageObject,
  );
  for (final check in suite.checks) {
    if (tagOf(check) != damagedObjectTag) continue;
    test('kit: ${check.name}', () async {
      final (outcome, reason) = await check.runWithReason();
      if (outcome != CheckOutcome.notApplicable) return;
      markTestSkipped(reason ?? 'not applicable');
    }, timeout: t(15));
  }
}

/// A part-store record of a later format version: this build cannot read it, and
/// must not touch it.
void runNewerPartRecordBattery() {
  group('a part-store record that a newer build wrote', () {
    late ForwardingPartStore parts;
    late PartStoreBackend backend;

    setUp(() async {
      parts = ForwardingPartStore.memory();
      backend = partStoreBackend(store: parts);
      addTearDown(backend.dispose);
      for (final key in ['a', 'b', 'c']) {
        await backend.write(key, _bytes('old-$key'));
      }
      await changePartRecord(
        parts,
        'b',
        (record) => jsonEncode({...record, 'v': 99}),
      );
    });

    final refused = throwsA(isA<IncompatibleStoreError>());

    test('keeps its entry in a listing with a null info, and head names the '
        'error', () async {
      for (final withInfo in [false, true]) {
        final page = await backend.listPage('', limit: 10, withInfo: withInfo);
        expect(page.entries.map((e) => e.key), ['a', 'b', 'c']);
        expect(page.entries[1].info, isNull);
        expect(page.entries[1].storedBytes, 5);
        expect(page.entries[2].info == null, !withInfo);
      }
      await expectLater(backend.head('b'), refused);
    }, timeout: t(15));

    test('is no damaged object: a write and a delete refuse it', () async {
      final before = (await parts.memory.readRecord('b'))!.value;
      await expectLater(backend.write('b', _bytes('x')), refused);
      await expectLater(backend.delete('b'), refused);
      expect((await parts.memory.readRecord('b'))!.value, before);
    }, timeout: t(15));

    test('is kept by a lifecycle pass, which reports it once and goes '
        'on', () async {
      final reported = <String?>[];
      final evicted = <String>[];
      final runner = LifecycleRunner(
        onEvictionError: (bucket, key, error) => reported.add(key),
        onEvicted: (bucket, entry, reason) => evicted.add(entry.key),
      );
      addTearDown(runner.dispose);
      runner.register(
        'cache',
        StorageScope(backend),
        const Lifecycle(maxBytes: 10),
      );
      await runner.evaluate('cache');
      expect(reported, ['b']);
      expect(evicted, ['a']);
      expect(await backend.exists('b'), isTrue);
    }, timeout: t(15));
  });
}

/// The kit's checks over [ChunkedBackendUpgrade], where the damaged object lies
/// in the current store or is still in the old layout, in a store of its own or
/// in the one both layouts share.
void runDamagedUpgradeBattery() {
  ChunkedBackendUpgrade build({
    required InMemoryBackend old,
    required InMemoryBackend current,
    required bool damageOld,
  }) {
    final up = ChunkedBackendUpgrade(oldStore: old, current: current);
    addTearDown(up.dispose);
    return damageable(up, (key) async {
      if (!damageOld) return current.damageObject(key);
      await current.delete(key);
      await writeOldTwoChunks(old, key, 0);
      old.damageObject('${key}__manifest');
    });
  }

  group('damaged object under ChunkedBackendUpgrade, in the current store', () {
    runDamagedObjectChecks(
      () => build(
        old: InMemoryBackend(),
        current: InMemoryBackend(),
        damageOld: false,
      ),
    );
  });
  group('an old object that cannot be read, beside ones that can', () {
    late InMemoryBackend raw;
    late InMemoryBackend current;
    late _UnreadableManifest old;

    Future<ChunkedBackendUpgrade> open(
      Object Function(String key) error, {
      List<String> keys = const ['a', 'b', 'c'],
    }) async {
      raw = InMemoryBackend();
      current = InMemoryBackend();
      old = _UnreadableManifest(raw, error);
      for (final key in keys) {
        await writeOldTwoChunks(raw, key, 0);
      }
      old.unreadable = '${keys.first}__manifest';
      final up = ChunkedBackendUpgrade(oldStore: old, current: current);
      addTearDown(up.dispose);
      return up;
    }

    final errors = <String, Object Function(String key)>{
      'damaged': (key) => CorruptedObjectError(key, cause: 'scripted'),
      'its read failed': (key) => ReadError(key, cause: 'scripted'),
    };
    for (final MapEntry(key: name, value: error) in errors.entries) {
      test('$name: the drain moves the others, and moves it once it can be '
          'read', () async {
        final up = await open(error);
        await chunkedBackendUpgradeDrained(up);
        expect(await keysOf(current), ['b', 'c']);
        expect((await up.listPage('', limit: 9)).entries, hasLength(3));

        old.unreadable = null;
        await up.capabilities.leftovers!.sweep();
        expect(await up.read('a'), [1, 2, 3, 4]);
        if (error('a') is ReadError) {
          expect(await keysOf(current), ['a', 'b', 'c']);
        }
      }, timeout: t(15));

      test('$name: at a key shaped like an old record, a write to a store of '
          'its own replaces it', () async {
        final up = await open(error, keys: ['x__g0__c0', 'b']);
        await up.write('x__g0__c0', _bytes('fresh'));
        expect(await up.read('x__g0__c0'), _bytes('fresh'));
      }, timeout: t(15));

      test('$name: under a current object, it stands in the way of no call on '
          'that object', () async {
        final up = await open(error);
        await current.write('a', _bytes('new'));
        await up.replaceMetadata('a', metadata: {'m': '1'});
        expect((await up.head('a'))!.metadata, {'m': '1'});
        expect(await up.read('a'), _bytes('new'));
        await up.copy('a', 'n');
        expect(await up.read('n'), _bytes('new'));
        await up.write('a', _bytes('newer'));
        expect(await up.read('a'), _bytes('newer'));
        await up.delete('a');
        expect(await up.exists('a'), isFalse);
      }, timeout: t(15));
    }

    test('a failed read inside its body names the key the caller '
        'used', () async {
      final up = await open((key) => ReadError(key, cause: 'scripted'));
      old.unreadable = 'a__g0__c1';
      await expectLater(
        up.read('a'),
        throwsA(isA<ReadError>().having((e) => e.key, 'key', 'a')),
      );
      await expectLater(
        up.readStream('a').drain<void>(),
        throwsA(isA<ReadError>().having((e) => e.key, 'key', 'a')),
      );
    }, timeout: t(15));
  });
  for (final shared in [false, true]) {
    group('damaged object under ChunkedBackendUpgrade, in the old layout, one '
        'store $shared', () {
      late InMemoryBackend old;
      late InMemoryBackend current;
      ChunkedBackendUpgrade fresh() {
        old = InMemoryBackend();
        current = shared ? old : InMemoryBackend();
        return build(old: old, current: current, damageOld: true);
      }

      runDamagedObjectChecks(fresh);

      for (final change in ['delete', 'write', 'writeStream', 'copy']) {
        test('$change leaves none of its old records, and head names the key '
            'before it', () async {
          final up = fresh();
          await up.write('a', _bytes('a'));
          await damageObject(up, 'b');
          await expectLater(up.head('b'), _damaged('b'));

          await switch (change) {
            'delete' => up.delete('b'),
            'write' => up.write('b', _bytes('fresh')),
            'writeStream' => up.writeStream('b', Stream.value(_bytes('fresh'))),
            _ => up.copy('a', 'b'),
          };

          expect([
            for (final key in await keysOf(old))
              if (key.startsWith('b__')) key,
          ], isEmpty);
          expect(await up.exists('b'), change != 'delete');
          expect(await up.read('a'), _bytes('a'));
        }, timeout: t(15));
      }
    });
  }
}

/// An old store whose record at [unreadable] cannot be read.
final class _UnreadableManifest extends ForwardingBackend {
  _UnreadableManifest(super.inner, this._error);

  final Object Function(String key) _error;
  String? unreadable;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  Future<void> _check(String key) async {
    if (key == unreadable && await inner.exists(key)) throw _error(key);
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    await _check(key);
    return super.head(key);
  }

  @override
  Future<Uint8List> read(String key) async {
    await _check(key);
    return super.read(key);
  }

  @override
  Stream<List<int>> readStream(String key) async* {
    await _check(key);
    yield* super.readStream(key);
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) => super
      .walk(prefix, withInfo: withInfo)
      .map(
        (entry) => entry.key == unreadable
            ? ObjectEntry(
                key: entry.key,
                storedBytes: entry.storedBytes,
                lastModified: entry.lastModified,
              )
            : entry,
      );
}

/// Runs the group over the store [create] builds, whose record is the only
/// source of an object's size and time.
void runDamagedRecordBattery(String label, DamageableStore Function() create) {
  group('damaged record: $label', () {
    late DamageableStore store;
    late StorageBackend backend;

    setUp(() {
      store = create();
      backend = store.backend;
      addTearDown(backend.dispose);
    });

    /// Three objects of five bytes, the middle one damaged.
    Future<void> plant(RecordDamage how) async {
      for (final key in ['a', 'b', 'c']) {
        await backend.write(key, _bytes('old-$key'));
      }
      await store.damage('b', how);
    }

    Future<void> sweep() async => backend.capabilities.leftovers?.sweep(
      deletionNow: DateTime.now().toUtc().add(const Duration(days: 2)),
    );

    for (final how in RecordDamage.values) {
      group('$how:', () {
        // What every backend promises is the kit's list, run here for each
        // damage. The tests below hold what the kit cannot see.
        runDamagedObjectChecks(() => damageableBackend(create(), how));

        test('its entry shows the size and the time its record still tells, '
            'and 0 and 1970 for what it does not', () async {
          await backend.write('b', _bytes('old-b'));
          final before = (await backend.head('b'))!;
          await store.damage('b', how);

          for (final withInfo in [false, true]) {
            final entry = (await backend.listPage(
              '',
              limit: 10,
              withInfo: withInfo,
            )).entries.single;
            final partial = how == RecordDamage.partial;
            expect(entry.storedBytes, partial ? before.storedBytes : 0);
            expect(
              entry.lastModified,
              partial ? before.lastModified : _unknownTime,
            );
            expect(entry.lastModified.isUtc, isTrue);
          }
          await expectLater(backend.head('b'), _damaged('b'));
        }, timeout: t(15));

        test('delete removes it, and its parts go', () async {
          await plant(how);
          final held = await store.partsHeld();

          await backend.delete('b');

          expect(await backend.exists('b'), isFalse);
          expect(await backend.head('b'), isNull);
          expect(await backend.read('a'), _bytes('old-a'));
          await sweep();
          expect(await store.partsHeld(), held - 1);
          expect(await backend.read('a'), _bytes('old-a'));
        }, timeout: t(15));

        test('delete with ifMatch cannot compare: it fails with the read\'s '
            'error and removes nothing', () async {
          if (!backend.capabilities.conditions) return;
          await plant(how);
          await expectLater(
            backend.delete('b', ifMatch: 'some-etag'),
            _damaged('b'),
          );
          expect(await backend.exists('b'), isTrue);
        }, timeout: t(15));

        test('deletePrefix removes it with the others', () async {
          await plant(how);
          await backend.deletePrefix('');
          expect((await backend.listPage('', limit: 10)).entries, isEmpty);
          await sweep();
          expect(await store.partsHeld(), 0);
        }, timeout: t(15));

        test('clear removes it with the others', () async {
          await plant(how);
          await backend.capabilities.clearer!.clear();
          expect((await backend.listPage('', limit: 10)).entries, isEmpty);
          await sweep();
          expect(await store.partsHeld(), 0);
        }, timeout: t(15));

        final writes =
            <String, Future<void> Function(StorageBackend, WriteOptions)>{
              'write': (b, o) => b.write('b', _bytes('fresh'), o),
              'writeStream': (b, o) =>
                  b.writeStream('b', Stream.value(_bytes('fresh')), o),
            };
        for (final MapEntry(key: name, value: write) in writes.entries) {
          test('$name with no condition replaces it, and its parts '
              'go', () async {
            await plant(how);
            final held = await store.partsHeld();

            await write(backend, const WriteOptions(contentType: 'c/t'));

            expect(await backend.read('b'), _bytes('fresh'));
            expect((await backend.head('b'))!.contentType, 'c/t');
            await sweep();
            expect(await store.partsHeld(), held);
            expect(await backend.read('b'), _bytes('fresh'));
            expect(await backend.read('a'), _bytes('old-a'));
          }, timeout: t(15));
        }

        Future<void> move(String from, String to) =>
            StorageScope(backend).move(from, to);

        test('copy and move onto it replace it', () async {
          await plant(how);
          await backend.copy('a', 'b');
          expect(await backend.read('b'), _bytes('old-a'));

          await store.damage('b', how);
          await move('c', 'b');
          expect(await backend.read('b'), _bytes('old-c'));
          expect(await backend.exists('c'), isFalse);
          await sweep();
          expect(await store.partsHeld(), 2);
          expect(await backend.read('b'), _bytes('old-c'));
        }, timeout: t(15));

        test('a move onto its own key leaves it as it is, through the mover '
            'as through a scope', () async {
          await plant(how);
          final held = await store.partsHeld();
          await backend.capabilities.mover!.move('b', 'b');
          await move('b', 'b');
          expect(await backend.exists('b'), isTrue);
          await expectLater(backend.head('b'), _damaged('b'));
          expect(await store.partsHeld(), held);
        }, timeout: t(15));

        test('it stands in the way of a key below it, as any object '
            'does', () async {
          await plant(how);
          await expectLater(
            backend.write('b/under', _bytes('x')),
            throwsA(
              isA<KeyConflictError>().having(
                (e) => e.conflictsWith,
                'conflictsWith',
                'b',
              ),
            ),
          );
        }, timeout: t(15));

        test('ChunkedBackendUpgrade and EncryptedBackend over it list it with '
            'a null info', () async {
          await plant(how);
          final layers = <StorageBackend>[
            ChunkedBackendUpgrade(
              oldStore: InMemoryBackend(),
              current: backend,
            ),
            EncryptedBackend(
              inner: backend,
              encryptor: FakeEncryptor(),
              keyResolver: const FixedKeyResolver('key'),
            ),
          ];
          for (final layer in layers) {
            for (final withInfo in [false, true]) {
              final entries = (await layer.listPage(
                '',
                limit: 10,
                withInfo: withInfo,
              )).entries;
              expect(
                entries.map((entry) => entry.key),
                unorderedEquals(['a', 'b', 'c']),
                reason: '${layer.runtimeType}',
              );
              for (final entry in entries) {
                expect(entry.info == null, !withInfo || entry.key == 'b');
              }
            }
            await layer.delete('b');
            expect(await layer.exists('b'), isFalse);
            await layer.write('b', _bytes('old-b'));
            await store.damage('b', how);
            await layer.write('b', _bytes('fresh'));
            expect(await layer.read('b'), _bytes('fresh'));
            await store.damage('b', how);
          }
        }, timeout: t(15));

        for (final asks in [false, true]) {
          test('a lifecycle pass keeps it, reports it once and evicts the '
              'others, canEvict $asks', () async {
            final reported = <String?>[];
            final evicted = <String>[];
            final asked = <String>[];
            final runner = LifecycleRunner(
              // Two candidates a walk, so the pass walks more than once.
              maxCandidates: 2,
              onEvictionError: (bucket, key, error) {
                expect(error, isA<CorruptedObjectError>());
                reported.add(key);
              },
              onEvicted: (bucket, entry, reason) => evicted.add(entry.key),
            );
            addTearDown(runner.dispose);
            for (final key in ['a', 'b', 'c', 'd', 'e', 'f']) {
              await backend.write(key, _bytes('old-$key'));
            }
            await store.damage('b', how);
            runner.register(
              'cache',
              StorageScope(backend),
              Lifecycle(
                maxBytes: 12,
                maxAge: const Duration(days: 7),
                runInterval: const Duration(days: 1),
                canEvict: asks
                    ? (entry) {
                        asked.add(entry.key);
                        return true;
                      }
                    : null,
              ),
            );

            // The first pass only learns the time, so the second is the first
            // whose age rule could take an entry dated 1970.
            for (var pass = 1; pass <= 3; pass++) {
              await runner.evaluate('cache');
              expect(reported, List.filled(pass, 'b'), reason: 'pass $pass');
            }

            expect(await backend.exists('b'), isTrue);
            expect(evicted, isNot(contains('b')));
            expect(asked, isNot(contains('b')));
            expect(evicted.toSet(), hasLength(evicted.length));
            // Through the scope, which hides the lifecycle's own record.
            final scope = StorageScope(backend);
            final entries = await scope.walk('').toList();
            final held = entries.fold(0, (sum, e) => sum + e.storedBytes);
            expect(held, lessThanOrEqualTo(12));
            expect(entries.length, greaterThan(1), reason: 'not over-evicted');
            expect(runner.estimatedBytes('cache'), held);

            // Its delete, and the write that heals it, keep the count true.
            await backend.write('b', _bytes('fresh'));
            await store.damage('b', how);
            await runner.evaluate('cache');
            await backend.delete('b');
            final left = (await scope.walk('').toList()).fold(
              0,
              (sum, e) => sum + e.storedBytes,
            );
            expect(runner.estimatedBytes('cache'), left);
          }, timeout: t(30));
        }

        test('the reports of its delete and its replacement never count below '
            'zero', () async {
          await plant(how);
          final listed = {
            for (final entry in (await backend.listPage('', limit: 10)).entries)
              entry.key: entry.storedBytes,
          };
          final changes = <StoredBytesChanged>[];
          final stop = backend.capabilities.storedBytes!.listen((report) {
            if (report is StoredBytesChanged) changes.add(report);
          });
          addTearDown(stop);

          await backend.write('b', _bytes('fresh'));
          await store.damage('b', how);
          await backend.delete('b');

          expect(changes, [
            StoredBytesChanged('b', before: listed['b']!, after: 5),
            StoredBytesChanged(
              'b',
              before: how == RecordDamage.whole ? 0 : 5,
              after: 0,
            ),
          ]);
        }, timeout: t(15));
      });
    }
  });
}
