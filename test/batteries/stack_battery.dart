import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/rules/key_validation.dart' show stateKey;
import 'package:cellar/src/rules/reserved_metadata.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../harness/capability_wrapper.dart';
import '../harness/in_memory_backend.dart';
import '../harness/part_stacks.dart';
import 'key_namespace_battery.dart';
import 'conflicting_pair_battery.dart';
import '../harness/forwarding_part_store.dart';
import '../harness/test_encryption.dart';

/// Decorator composition tests: Encrypted over PartStoreBackend,
/// PartStoreBackend over Encrypted, the Cellar facade over them, caller
/// metadata, reserved names, volumes and capabilities.
void runStackBattery() {
  _callerMetadata();
  _plantedCellarNames();
  _contendedMetadata();
  _patchValidatesSet();
  _reservedNames();
  _volumeClaims();
  _forwardingDisposal();
  _keyNamespace();
  _conflictingPairs();
  group('Decorator stacks', () {
    Uint8List seq(int n) =>
        Uint8List.fromList(List.generate(n, (i) => i % 256));

    group('Encrypted over PartStoreBackend', () {
      late ForwardingPartStore store;
      late StorageBackend stack;

      setUp(() {
        store = ForwardingPartStore.memory(maxValueBytes: 64 * 1024);
        stack = encryptedOver(partStoreBackend(store: store, partSize: 64));
      });

      test('round-trips bytes across boundary sizes', () async {
        for (final size in [0, 1, 63, 64, 65, 200, 1024]) {
          final plain = seq(size);
          await stack.write('size-$size', plain);
          expect(await stack.read('size-$size'), plain, reason: 'size=$size');
        }
      });

      test('inner backend stores parts (multiple of them)', () async {
        await stack.write('a', seq(200));
        expect(store.partCount, greaterThan(1));
      });
    });

    group('Cellar facade wraps the stack transparently', () {
      late ForwardingPartStore store;
      late Cellar cellar;

      setUp(() async {
        store = ForwardingPartStore.memory(maxValueBytes: 64 * 1024);
        final stack = encryptedOver(
          bucket: 'main',
          partStoreBackend(store: store, partSize: 64),
        );
        cellar = Cellar.withBackends(
          {'main': stack},
          defaultBucket: 'main',
          keyPrefix: 'user/alice',
        );
        await cellar.open();
      });

      test(
        'Cellar.write + Cellar.read round-trips through encrypt+parts',
        () async {
          final plain = seq(500);
          await cellar.write('photos/sunset', plain);
          expect(await cellar.read('photos/sunset'), plain);
        },
      );

      test('keyPrefix lands on the inner backend', () async {
        await cellar.write('a', seq(10));
        final keys = store.recordKeys
            .where((k) => !k.contains(stateKey) && !k.startsWith('.'))
            .toList();
        for (final k in keys) {
          expect(k, startsWith('user/alice/a'));
        }
      });
    });
  });
}

/// A store written by an older version that holds `a` and `a/x` keeps working,
/// over every stack that can hold such a store.
void _conflictingPairs() {
  final stacks = <String, ConflictingPairStack Function()>{
    'InMemory': () {
      final memory = InMemoryBackend();
      return (
        stack: memory,
        plant: (String key, Uint8List bytes) async => memory.plant(key, bytes),
        readable: true,
      );
    },
    'PartStoreBackend over MemoryPartStore': () {
      final store = ForwardingPartStore.memory(maxValueBytes: 64 * 1024);
      return (
        stack: partStoreBackend(store: store, partSize: 64),
        plant: (String key, Uint8List bytes) =>
            plantPartObject(store, key, bytes),
        readable: true,
      );
    },
    'Encrypted over InMemory': () {
      final memory = InMemoryBackend();
      return (
        stack: encryptedOver(memory),
        plant: (String key, Uint8List bytes) async => memory.plant(key, bytes),
        readable: false,
      );
    },
    'Encrypted over PartStoreBackend': () {
      final store = ForwardingPartStore.memory(maxValueBytes: 64 * 1024);
      return (
        stack: encryptedOver(partStoreBackend(store: store, partSize: 64)),
        plant: (String key, Uint8List bytes) =>
            plantPartObject(store, key, bytes),
        readable: false,
      );
    },
  };
  for (final entry in stacks.entries) {
    runConflictingPairBattery(entry.key, entry.value);
  }
}

/// The rules of the key namespace hold over every stack, whatever it is
/// built from.
void _keyNamespace() {
  final stacks = <String, StorageBackend Function(String bucket)>{
    ..._encryptedStacks,
    'InMemory': (_) => InMemoryBackend(),
    'PartStoreBackend over MemoryPartStore': (_) => partStoreBackend(),
  };
  for (final entry in stacks.entries) {
    runKeyNamespaceBattery(entry.key, entry.value);
  }
}

/// The base class for a decorator of one's own obeys the package's ownership
/// law: whoever built the inner backend disposes it, the wrapper never does.
void _forwardingDisposal() {
  group('ForwardingBackend disposal', () {
    final bytes = Uint8List.fromList([1, 2, 3]);
    late InMemoryBackend inner;
    late ForwardingBackend wrapper;

    setUp(() async {
      inner = InMemoryBackend();
      await inner.write('k', bytes);
      wrapper = ForwardingBackend(inner);
    });

    test('dispose leaves the inner backend working', () async {
      await wrapper.dispose();

      expect(await inner.read('k'), bytes);
      await inner.write('other', bytes);
      expect(await inner.exists('other'), isTrue);
    });

    test('dispose twice is safe', () async {
      await wrapper.dispose();
      await wrapper.dispose();

      expect(await inner.read('k'), bytes);
    });

    test('a disposed wrapper throws StateError from every member', () async {
      await wrapper.dispose();

      final calls = <String, Future<Object?> Function()>{
        'write': () => wrapper.write('k', bytes),
        'writeStream': () => wrapper.writeStream('k', Stream.value(bytes)),
        'readStream': () async => wrapper.readStream('k').toList(),
        'read': () => wrapper.read('k'),
        'readRange': () => wrapper.readRange('k', start: 0, length: 1),
        'head': () => wrapper.head('k'),
        'exists': () => wrapper.exists('k'),
        'delete': () => wrapper.delete('k'),
        'deletePrefix': () => wrapper.deletePrefix('k'),
        'list': () => wrapper.list(''),
        'copy': () => wrapper.copy('k', 'c'),
        'replaceMetadata': () => wrapper.replaceMetadata('k'),
      };
      for (final entry in calls.entries) {
        await expectLater(
          entry.value(),
          throwsA(isA<StateError>()),
          reason: entry.key,
        );
      }
      expect(await inner.read('k'), bytes, reason: 'the inner is untouched');
    });
  });
}

/// A decorator is not a volume host because it wraps a backend: over a
/// backend that cannot host one, it must not say it can.
void _volumeClaims() {
  group('A stack over a backend with no volumes', () {
    final stacks = <String, StorageBackend Function()>{
      'InMemory': InMemoryBackend.new,
      'PartStoreBackend over MemoryPartStore': partStoreBackend,
      'Encrypted over InMemory': () => encryptedOver(InMemoryBackend()),
      'Encrypted over PartStoreBackend': () =>
          encryptedOver(partStoreBackend()),
    };

    for (final entry in stacks.entries) {
      group(entry.key, () {
        test('is not a VolumeHost', () {
          expect(entry.value(), isNot(isA<VolumeHost>()));
        });

        test('offers no volumes', () {
          final capabilities = entry.value().capabilities;
          expect(capabilities.volumes, isNull);
        });

        test('refuses every volume call with a typed error, and its bulk '
            'operations work on its objects', () async {
          final scope = StorageScope(entry.value());
          final calls = <String, Future<Object?> Function()>{
            'create': () => scope.volumes.create('db'),
            'list': () => scope.volumes.listKeys(''),
            'size': () => scope.volumes.size('db'),
            'delete': () => scope.volumes.delete('db'),
            'copy': () => scope.volumes.copy('db', 'db2'),
            'move': () => scope.volumes.move('db', 'db2'),
          };
          for (final MapEntry(key: name, value: call) in calls.entries) {
            await expectLater(
              call(),
              throwsA(
                isA<CapabilityMissingError>().having(
                  (e) => e.capability,
                  'capability',
                  'volumes',
                ),
              ),
              reason: name,
            );
          }
          await scope.write('p/a', Uint8List.fromList([1]));
          await scope.write('q/b', Uint8List.fromList([2]));
          await scope.deletePrefix('p/');
          expect(await scope.listKeys(''), ['q/b']);
        });
      });
    }
  });

  group('The stored-bytes reporter', () {
    test('is offered by every backend and layer that changes objects, and '
        'by no forwarding wrapper that does not pass it on', () {
      final memory = InMemoryBackend();
      final engine = partStoreBackend();
      final encrypted = encryptedOver(engine);

      expect(memory.capabilities.storedBytes, isNotNull);
      expect(engine.capabilities.storedBytes, isNotNull);
      expect(encrypted.capabilities.storedBytes, isNotNull);
      expect(
        encrypted.capabilities.storedBytes,
        isNot(same(engine.capabilities.storedBytes)),
        reason: 'the encryption layer hides its own mark keys from reports',
      );
      expect(ForwardingBackend(memory).capabilities.storedBytes, isNull);
      expect(CapabilityWrapper(memory).capabilities.storedBytes, isNull);
      expect(
        CapabilityWrapper(memory, passesOn: true).capabilities.storedBytes,
        same(memory.capabilities.storedBytes),
      );
      expect(BackendCapabilities.none().storedBytes, isNull);
    });
  });

  group('The mover', () {
    /// Moves an object of several parts with the mover of [stack], and expects
    /// it whole at its new key: its bytes, its record and the time it was
    /// written, which [restamp] sets in the store.
    Future<void> expectMoves(
      StorageBackend stack,
      void Function(String key, DateTime when) restamp,
    ) async {
      final body = Uint8List.fromList(List.generate(9000, (i) => i % 251));
      await stack.write(
        'from',
        body,
        const WriteOptions(contentType: 'x/y', metadata: {'tag': '1'}),
      );
      // An object written again would carry a later time.
      final written = DateTime.utc(2026, 1, 2);
      restamp('from', written);
      final before = (await stack.head('from'))!;
      expect(before.lastModified, written);

      final mover = stack.capabilities.mover;
      expect(mover, isNotNull);
      await mover!.move('from', 'to');

      expect(await stack.exists('from'), isFalse);
      expect(await stack.read('to'), body);
      final after = (await stack.head('to'))!;
      expect(after.size, before.size);
      expect(after.contentType, 'x/y');
      expect(after.metadata, {'tag': '1'});
      expect(after.encrypted, before.encrypted);
      expect(after.lastModified, written);
    }

    test('of a backend that renames moves the object, and keeps what a move '
        'keeps', () {
      final memory = InMemoryBackend();
      return expectMoves(memory, memory.setLastModified);
    });

    for (final encrypted in [false, true]) {
      test('of the engine${encrypted ? ', under encryption,' : ''} moves two '
          'records and no part', () async {
        final store = ForwardingPartStore.memory();
        final engine = partStoreBackend(store: store, partSize: 1024);
        final StorageBackend stack = encrypted ? encryptedOver(engine) : engine;
        await stack.write('from', Uint8List(9000));
        final generations = store.partGenerations.toSet();
        final puts = store.partPuts;
        final deletes = store.partDeletes;

        await stack.capabilities.mover!.move('from', 'to');

        expect(store.partGenerations.toSet(), generations);
        expect(store.partPuts, puts);
        expect(store.partDeletes, deletes);
        await stack.delete('to');
        await expectMoves(stack, store.restampRecord);
      });
    }

    test('is offered by the encryption layer exactly when the store below '
        'offers one', () {
      for (final store in <StorageBackend>[
        InMemoryBackend(),
        partStoreBackend(),
      ]) {
        expect(store.capabilities.mover, isNotNull);
        expect(encryptedOver(store).capabilities.mover, isNotNull);
        final without = CapabilityWrapper(store);
        expect(without.capabilities.mover, isNull);
        expect(encryptedOver(without).capabilities.mover, isNull);
      }
    });

    test('is none for a ForwardingBackend until a subclass passes it on', () {
      final memory = InMemoryBackend();

      expect(ForwardingBackend(memory).capabilities.mover, isNull);
      expect(CapabilityWrapper(memory).capabilities.mover, isNull);
      expect(
        CapabilityWrapper(memory, passesOn: true).capabilities.mover,
        same(memory),
      );
    });
  });
}

/// A name cellar adds in a later version is hidden from the caller, and no
/// change of the caller's loses it. The name is written below the facade, the
/// way a later build would store it; the raw store is the stack's inner
/// backend, read without any layer above it.
void _plantedCellarNames() {
  const planted = 'cellar.later';
  final bytes = Uint8List.fromList(List.generate(64, (i) => i));
  StorageBackend encrypted(StorageBackend inner) =>
      encryptedOver(inner, bucket: 'main');
  final stacks =
      <String, ({StorageBackend stack, StorageBackend raw}) Function()>{
        'InMemory': () {
          final store = InMemoryBackend();
          return (stack: store, raw: store);
        },
        'PartStoreBackend over MemoryPartStore': () {
          final store = partStoreBackend();
          return (stack: store, raw: store);
        },
        'Encrypted over InMemory': () {
          final inner = InMemoryBackend();
          return (stack: encrypted(inner), raw: inner);
        },
        'Encrypted over PartStoreBackend': () {
          final inner = partStoreBackend();
          return (stack: encrypted(inner), raw: inner);
        },
      };

  group('A name cellar adds later is hidden from the caller and kept', () {
    for (final entry in stacks.entries) {
      group(entry.key, () {
        late StorageBackend stack;
        late StorageBackend raw;
        late Cellar cellar;
        setUp(() async {
          final built = entry.value();
          stack = built.stack;
          raw = built.raw;
          await stack.write(
            'a',
            bytes,
            WriteOptions(
              contentType: 'x/y',
              metadata: {'tag': '1', planted: 'later'},
            ),
          );
          cellar = Cellar.withBackends({'main': stack}, defaultBucket: 'main');
          await cellar.open();
        });

        test('head and list do not show it', () async {
          expect((await cellar.head('a'))!.metadata, {'tag': '1'});
          expect((await cellar.list('')).single.metadata, {'tag': '1'});
        });

        test('patchMetadata changes the caller names and keeps it', () async {
          await cellar.patchMetadata('a', set: {'new': '2'}, remove: ['tag']);
          expect((await cellar.head('a'))!.metadata, {'new': '2'});
          expect((await raw.head('a'))!.metadata[planted], 'later');
          expect(await cellar.read('a'), bytes);
        });

        test('replaceMetadata keeps it', () async {
          await cellar.replaceMetadata('a', metadata: {'new': '2'});
          expect((await cellar.head('a'))!.metadata, {'new': '2'});
          expect((await raw.head('a'))!.metadata[planted], 'later');
        });

        test('a stamp keeps it', () async {
          final stamper = stack.capabilities.ageStamps!;
          await stamper.stamp(
            'a',
            agedFrom: DateTime.utc(2025),
            ifMatch: (await raw.head('a'))!.etag!,
          );
          expect((await raw.head('a'))!.metadata[planted], 'later');
        });

        test('a move keeps it', () async {
          await cellar.move('a', 'b');
          expect((await cellar.head('b'))!.metadata, {'tag': '1'});
          expect((await raw.head('b'))!.metadata[planted], 'later');
        });

        test(
          'a copy keeps it, unless the copy encrypts the bytes again',
          () async {
            final encrypted = (await cellar.head('a'))!.encrypted;
            await cellar.copy('a', 'c');
            expect(
              (await raw.head('c'))!.metadata[planted],
              encrypted ? isNull : 'later',
            );
            expect((await cellar.head('c'))!.metadata, {'tag': '1'});
          },
        );

        test('a new write over the key starts with none of it', () async {
          await cellar.write('a', bytes, metadata: {'new': '1'});
          expect((await raw.head('a'))!.metadata[planted], isNull);
          expect((await cellar.head('a'))!.metadata, {'new': '1'});
        });
      });
    }
  });
}

/// A backend whose etag changes on every head, so a conditional change on what
/// a head showed always fails. The inner store is a plain [InMemoryBackend].
final class _ChurningBackend extends ForwardingBackend {
  _ChurningBackend(super.inner);

  int _heads = 0;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<ObjectInfo?> head(String key) async {
    final info = await inner.head(key);
    if (info == null) return null;
    return info.copyWith(etag: 'churn-${++_heads}');
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) {
    if (ifMatch != null) {
      throw PreconditionFailedError(
        key,
        expected: ifMatch,
        actual: 'churn-${_heads + 1}',
      );
    }
    return inner.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
    );
  }
}

/// A metadata change without a condition is never refused for contention: a
/// backend whose etag moves on every read still takes the change, with the
/// names of the record it read last.
void _contendedMetadata() {
  const planted = 'cellar.later';
  group('A metadata change under contention is never refused', () {
    test(
      'replaceMetadata writes after its attempts, keeping the names',
      () async {
        final inner = InMemoryBackend();
        await inner.write(
          'a',
          Uint8List.fromList([1, 2, 3]),
          const WriteOptions(metadata: {'tag': '1', planted: 'later'}),
        );
        final churning = _ChurningBackend(inner);
        final cellar = Cellar.withBackends({
          'main': churning,
        }, defaultBucket: 'main');
        await cellar.open();

        await cellar.replaceMetadata('a', metadata: {'new': '2'});

        expect((await inner.head('a'))!.metadata, {
          'new': '2',
          planted: 'later',
        });
      },
    );
  });
}

/// The names a caller cannot set and a patch must refuse before it writes: a
/// name cellar keeps in `set` throws, and nothing changes.
void _patchValidatesSet() {
  const planted = 'cellar.later';
  group('patchMetadata validates set before it writes', () {
    for (final name in [planted, 'cellar.encrypted']) {
      test('a $name in set throws ArgumentError and writes nothing', () async {
        final store = InMemoryBackend();
        await store.write(
          'a',
          Uint8List.fromList([1, 2, 3]),
          WriteOptions(metadata: {'tag': '1', planted: 'later'}),
        );
        final cellar = Cellar.withBackends({
          'main': store,
        }, defaultBucket: 'main');
        await cellar.open();

        await expectLater(
          cellar.patchMetadata('a', set: {name: 'x', 'other': '2'}),
          throwsA(isA<ArgumentError>()),
        );
        expect((await store.head('a'))!.metadata, {
          'tag': '1',
          planted: 'later',
        });
      });
    }
  });
}

/// Every stack that holds encrypted objects, built fresh each call for the
/// bucket it is given.
final Map<String, StorageBackend Function(String bucket)> _encryptedStacks = {
  'Encrypted over InMemory': (bucket) =>
      encryptedOver(InMemoryBackend(), bucket: bucket),
  'Encrypted over PartStoreBackend': (bucket) =>
      encryptedOver(partStoreBackend(), bucket: bucket),
};

/// What a caller reads back is what the caller wrote: a layer's own names
/// never reach the layer above, so reading metadata and writing it back
/// always works.
void _callerMetadata() {
  group('Caller metadata over every stack', () {
    final bytes = Uint8List.fromList(List.generate(200, (i) => i % 256));

    for (final entry in _encryptedStacks.entries) {
      group(entry.key, () {
        late StorageBackend stack;
        setUp(() => stack = entry.value('main'));

        test('head and list hold exactly what the caller wrote', () async {
          await stack.write(
            'a',
            bytes,
            const WriteOptions(contentType: 'x/y', metadata: {'tag': '1'}),
          );
          await stack.writeStream(
            's',
            Stream.value(bytes),
            const WriteOptions(metadata: {'tag': '2'}),
          );
          await stack.write(
            'p',
            bytes,
            const WriteOptions(encrypt: false, metadata: {'tag': '3'}),
          );

          expect((await stack.head('a'))!.metadata, {'tag': '1'});
          expect((await stack.head('s'))!.metadata, {'tag': '2'});
          expect((await stack.head('p'))!.metadata, {'tag': '3'});
          final listed = {
            for (final info in await stack.list('')) info.key: info.metadata,
          };
          expect(listed, {
            'a': {'tag': '1'},
            's': {'tag': '2'},
            'p': {'tag': '3'},
          });
        });

        test('head and list say the object is encrypted', () async {
          await stack.write('a', bytes);
          await stack.writeStream('s', Stream.value(bytes));

          expect((await stack.head('a'))!.encrypted, isTrue);
          expect((await stack.head('s'))!.encrypted, isTrue);
          expect(
            [for (final i in await stack.list('')) i.encrypted],
            [true, true],
          );
        });

        test('the facade carries encrypted through the scope', () async {
          final cellar = Cellar.withBackends(
            {'main': stack},
            defaultBucket: 'main',
            keyPrefix: 'user/a',
          );
          await cellar.open();
          await cellar.write('a', bytes);

          expect((await cellar.head('a'))!.encrypted, isTrue);
          expect((await cellar.list('')).single.encrypted, isTrue);
        });

        test('patchMetadata changes metadata only', () async {
          final cellar = Cellar.withBackends(
            {'main': stack},
            defaultBucket: 'main',
            keyPrefix: 'user/a',
          );
          await cellar.open();
          await cellar.write(
            'a',
            bytes,
            contentType: 'x/y',
            metadata: {'keep': '1', 'drop': '2'},
          );
          final before = (await cellar.head('a'))!;

          await cellar.patchMetadata('a', set: {'new': '3'}, remove: ['drop']);

          final after = (await cellar.head('a'))!;
          expect(after.metadata, {'keep': '1', 'new': '3'});
          expect(after.contentType, 'x/y');
          expect(after.size, before.size);
          expect(after.encrypted, before.encrypted);
          expect(after.lastModified, before.lastModified);
          expect(await cellar.read('a'), bytes);
          await expectLater(
            cellar.patchMetadata('missing', set: {'k': 'v'}),
            throwsA(isA<ObjectNotFoundError>()),
          );
        });

        test('what head returned can be written back', () async {
          await stack.write(
            'a',
            bytes,
            const WriteOptions(metadata: {'t': '1'}),
          );
          final info = (await stack.head('a'))!;

          await stack.write(
            'b',
            bytes,
            WriteOptions(
              contentType: info.contentType,
              metadata: info.metadata,
            ),
          );
          await stack.replaceMetadata(
            'a',
            contentType: info.contentType,
            metadata: info.metadata,
          );

          expect((await stack.head('b'))!.metadata, {'t': '1'});
          expect((await stack.head('a'))!.metadata, {'t': '1'});
          expect(await stack.read('a'), bytes);
          expect(await stack.read('b'), bytes);
        });

        test('copy keeps the caller metadata and nothing else', () async {
          await stack.write(
            'a',
            bytes,
            const WriteOptions(metadata: {'t': '1'}),
          );
          await stack.copy('a', 'b');
          expect((await stack.head('b'))!.metadata, {'t': '1'});
          expect(await stack.read('b'), bytes);
        });
      });
    }

    group('an object that is not encrypted says so', () {
      final plainStacks = <String, StorageBackend Function()>{
        'InMemory': InMemoryBackend.new,
        'PartStoreBackend over MemoryPartStore': partStoreBackend,
        'Encrypted over InMemory, plaintext by default': () =>
            encryptedOver(InMemoryBackend(), mode: EncryptionMode.onRequest),
        'Encrypted over PartStoreBackend, plaintext by default': () =>
            encryptedOver(partStoreBackend(), mode: EncryptionMode.onRequest),
      };
      for (final entry in plainStacks.entries) {
        test(entry.key, () async {
          final stack = entry.value();
          await stack.write('p', bytes);
          await stack.writeStream('q', Stream.value(bytes));

          expect((await stack.head('p'))!.encrypted, isFalse);
          expect((await stack.head('q'))!.encrypted, isFalse);
          expect(
            [for (final i in await stack.list('')) i.encrypted],
            [false, false],
          );
        });
      }

      test('while an explicit encrypt: true object says it is', () async {
        final stack = encryptedOver(
          InMemoryBackend(),
          mode: EncryptionMode.onRequest,
        );
        await stack.write('p', bytes);
        await stack.write('e', bytes, const WriteOptions(encrypt: true));

        expect((await stack.head('p'))!.encrypted, isFalse);
        expect((await stack.head('e'))!.encrypted, isTrue);
      });
    });

    group('across two encrypted buckets', () {
      for (final entry in _encryptedStacks.entries) {
        group(entry.key, () {
          late Cellar cellar;
          setUp(() async {
            cellar = Cellar.withBackends({
              'one': entry.value('one'),
              'two': entry.value('two'),
            }, defaultBucket: 'one');
            await cellar.open();
            await cellar.write(
              'a',
              bytes,
              contentType: 'x/y',
              metadata: {'tag': '1'},
            );
          });

          test('copy with toBucket keeps the metadata', () async {
            await cellar.copy('a', 'b', bucket: 'one', toBucket: 'two');
            final info = (await cellar.head('b', bucket: 'two'))!;
            expect(info.metadata, {'tag': '1'});
            expect(info.contentType, 'x/y');
            expect(await cellar.read('b', bucket: 'two'), bytes);
          });

          test('move with toBucket keeps the metadata', () async {
            await cellar.move('a', 'b', bucket: 'one', toBucket: 'two');
            final info = (await cellar.head('b', bucket: 'two'))!;
            expect(info.metadata, {'tag': '1'});
            expect(await cellar.exists('a', bucket: 'one'), isFalse);
            expect(await cellar.read('b', bucket: 'two'), bytes);
          });

          test('moveBucket keeps the metadata', () async {
            await cellar.moveBucket(fromBucket: 'one', toBucket: 'two');
            final info = (await cellar.head('a', bucket: 'two'))!;
            expect(info.metadata, {'tag': '1'});
            expect(await cellar.read('a', bucket: 'two'), bytes);
          });
        });
      }
    });
  });
}

/// The names cellar keeps in a stored record cannot be taken by the
/// application; the part-store engine keeps none of its own in a caller's
/// metadata map, so `generation`, `chunkCount` and `totalSize` are the
/// caller's again.
void _reservedNames() {
  final applicationRefused = [...encryptedMetadataNames, 'cellar.x'];
  final bytes = Uint8List.fromList(List.generate(200, (i) => i % 256));
  final stacks = <String, StorageBackend Function(String bucket)>{
    ..._encryptedStacks,
    'InMemory': (_) => InMemoryBackend(),
    'PartStoreBackend over MemoryPartStore': (_) => partStoreBackend(),
  };

  group('Reserved metadata names at the facade', () {
    for (final entry in stacks.entries) {
      group(entry.key, () {
        late Cellar cellar;
        setUp(() async {
          cellar = Cellar.withBackends({
            'main': entry.value('main'),
          }, defaultBucket: 'main');
          await cellar.open();
        });

        for (final name in applicationRefused) {
          test('$name is refused by write, writeStream, replaceMetadata and '
              'patchMetadata', () async {
            await expectLater(
              cellar.write('a', bytes, metadata: {name: 'x'}),
              throwsA(isA<ArgumentError>()),
            );
            await expectLater(
              cellar.writeStream(
                'a',
                Stream.value(bytes),
                metadata: {name: 'x'},
              ),
              throwsA(isA<ArgumentError>()),
            );
            expect(await cellar.exists('a'), isFalse);

            await cellar.write('b', bytes, metadata: {'tag': '1'});
            await expectLater(
              cellar.replaceMetadata('b', metadata: {name: 'x'}),
              throwsA(isA<ArgumentError>()),
            );
            await expectLater(
              cellar.patchMetadata('b', set: {name: 'x'}),
              throwsA(isA<ArgumentError>()),
            );
            expect((await cellar.head('b'))!.metadata, {'tag': '1'});
            expect(await cellar.read('b'), bytes);
          });
        }

        test('an ordinary name is accepted everywhere', () async {
          await cellar.write('a', bytes, metadata: {'generations': '1'});
          await cellar.writeStream(
            's',
            Stream.value(bytes),
            metadata: {'Encrypted': '2'},
          );
          await cellar.replaceMetadata('a', metadata: {'size': '3'});
          expect((await cellar.head('a'))!.metadata, {'size': '3'});
          expect((await cellar.head('s'))!.metadata, {'Encrypted': '2'});
          expect(await cellar.read('a'), bytes);
        });
      });
    }
  });

  group('Each layer keeps only its own names in a metadata map', () {
    late PartStoreBackend engine;
    late EncryptedBackend encrypted;
    setUp(() {
      engine = partStoreBackend();
      encrypted = encryptedOver(InMemoryBackend());
    });

    for (final name in ['generation', 'chunkCount', 'totalSize']) {
      test(
        '$name is the caller\'s on the engine and under encryption',
        () async {
          await engine.write('a', bytes, WriteOptions(metadata: {name: '7'}));
          expect((await engine.head('a'))!.metadata, {name: '7'});
          expect(await engine.read('a'), bytes);
          await encrypted.write(
            'a',
            bytes,
            WriteOptions(metadata: {name: '7'}),
          );
          expect((await encrypted.head('a'))!.metadata, {name: '7'});
          expect(await encrypted.read('a'), bytes);
        },
      );
    }

    for (final name in encryptedMetadataNames) {
      test(
        'EncryptedBackend refuses $name and names the key and itself',
        () async {
          final message = isA<ArgumentError>().having(
            (e) => e.toString(),
            'message',
            allOf(
              contains(name),
              contains('a/b'),
              contains('EncryptedBackend'),
            ),
          );
          for (final encrypt in [true, false]) {
            await expectLater(
              encrypted.write(
                'a/b',
                bytes,
                WriteOptions(encrypt: encrypt, metadata: {name: 'true'}),
              ),
              throwsA(message),
            );
            await expectLater(
              encrypted.writeStream(
                'a/b',
                Stream.value(bytes),
                WriteOptions(encrypt: encrypt, metadata: {name: 'true'}),
              ),
              throwsA(message),
            );
          }
          await encrypted.write('a/b', bytes);
          await expectLater(
            encrypted.replaceMetadata('a/b', metadata: {name: 'true'}),
            throwsA(message),
          );
          expect(await encrypted.read('a/b'), bytes);
        },
      );

      test('the engine stores and returns $name as the caller\'s', () async {
        await engine.write('a', bytes, WriteOptions(metadata: {name: '7'}));
        expect((await engine.head('a'))!.metadata, {name: '7'});
        expect(await engine.read('a'), bytes);
      });
    }

    test('a hand-built stack refuses the layer\'s names, and takes the bare '
        'names of 1.0.0 as the caller\'s', () async {
      final stack = encryptedOver(partStoreBackend());
      await stack.write(
        'a',
        bytes,
        const WriteOptions(metadata: {'generation': '1'}),
      );
      expect((await stack.head('a'))!.metadata, {'generation': '1'});
      await stack.delete('a');
      await stack.write(
        'a',
        bytes,
        const WriteOptions(metadata: {'encrypted': '1'}),
      );
      expect((await stack.head('a'))!.metadata, {'encrypted': '1'});
    });
  });
}
