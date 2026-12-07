import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/core/reserved_metadata.dart';

import '../harness/atomic_backend.dart';
import '../harness/capability_wrapper.dart';
import '../harness/fake_encryptor.dart';
import '../harness/in_memory_backend.dart';
import '../harness/planted_objects.dart';
import 'key_namespace_battery.dart';
import 'legacy_pair_battery.dart';

/// Decorator composition tests. These exercise:
///   - Encrypted-over-chunked
///   - Chunked-over-encrypted
///   - Both combinations stay byte-correct under various sizes
///   - The Cellar facade wraps these stacks transparently
/// Full decorator compositions — pure, runs on every platform.
void runStackBattery() {
  _callerMetadata();
  _reservedNames();
  _volumeClaims();
  _forwardingDisposal();
  _keyNamespace();
  _legacyPairs();
  group('Decorator stacks', () {
    Uint8List seq(int n) =>
        Uint8List.fromList(List.generate(n, (i) => i % 256));

    group('Encrypted over Chunked', () {
      late InMemoryBackend backing;
      late StorageBackend stack;

      setUp(() {
        backing = InMemoryBackend();
        stack = EncryptedBackend(
          inner: ChunkedBackend(backing: backing, chunkSize: 64),
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('test-key'),
          encryptByDefault: true,
        );
      });

      test('round-trips bytes across boundary sizes', () async {
        for (final size in [0, 1, 63, 64, 65, 200, 1024]) {
          final plain = seq(size);
          await stack.write('size-$size', plain);
          expect(await stack.read('size-$size'), plain, reason: 'size=$size');
        }
      });

      test(
        'inner backend stores chunked ciphertext (multiple records)',
        () async {
          await stack.write('a', seq(200));
          // 200 bytes plaintext → encrypted (slightly larger) → chunked into
          // 64-byte records. Expect more than one underlying record.
          expect(backing.objectCount, greaterThan(1));
        },
      );
    });

    group('Chunked over Encrypted', () {
      late InMemoryBackend backing;
      late StorageBackend stack;

      setUp(() {
        backing = InMemoryBackend();
        stack = ChunkedBackend(
          backing: EncryptedBackend(
            inner: backing,
            encryptor: FakeEncryptor(),
            keyResolver: const FixedKeyResolver('test-key'),
            encryptByDefault: true,
          ),
          chunkSize: 64,
        );
      });

      test('round-trips bytes across boundary sizes', () async {
        for (final size in [0, 1, 63, 64, 65, 200, 1024]) {
          final plain = seq(size);
          await stack.write('size-$size', plain);
          expect(await stack.read('size-$size'), plain, reason: 'size=$size');
        }
      });
    });

    group('Cellar facade wraps the stack transparently', () {
      late InMemoryBackend backing;
      late Cellar cellar;

      setUp(() async {
        backing = InMemoryBackend();
        final stack = EncryptedBackend(
          inner: ChunkedBackend(backing: backing, chunkSize: 64),
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('test-key'),
          encryptByDefault: true,
        );
        cellar = Cellar.withBackends(
          {'main': stack},
          defaultBucket: 'main',
          keyPrefix: 'user/alice',
        );
        await cellar.open();
      });

      test(
        'Cellar.write + Cellar.read round-trips through encrypt+chunk',
        () async {
          final plain = seq(500);
          await cellar.write('photos/sunset', plain);
          expect(await cellar.read('photos/sunset'), plain);
        },
      );

      test('keyPrefix lands on the inner backend (after encryption)', () async {
        await cellar.write('a', seq(10));
        // Backing has chunked records keyed under 'user/alice/a__manifest' etc.
        final keys = (await backing.list('')).map((i) => i.key).toList();
        for (final k in keys) {
          expect(k, startsWith('user/alice/a'));
        }
      });
    });
  });
}

/// A store written by an older version that holds `a` and `a/x` keeps working,
/// over every stack that can hold such a store.
void _legacyPairs() {
  final stacks = <String, LegacyStack Function()>{
    'InMemory': () {
      final memory = InMemoryBackend();
      return (
        stack: memory,
        plant: (String key, Uint8List bytes) async => memory.plant(key, bytes),
        readable: true,
      );
    },
    'Chunked over InMemory': () {
      final memory = InMemoryBackend();
      return (
        stack: ChunkedBackend(backing: memory, chunkSize: 64),
        plant: (String key, Uint8List bytes) =>
            plantChunkedObject(memory, key, bytes),
        readable: true,
      );
    },
    'Chunked over a chunk store': () {
      final store = AtomicBackend(InMemoryBackend());
      return (
        stack: ChunkedBackend(backing: store, chunkSize: 64),
        plant: (String key, Uint8List bytes) =>
            plantChunkedObject(store, key, bytes),
        readable: true,
      );
    },
    'Encrypted over InMemory': () {
      final memory = InMemoryBackend();
      return (
        stack: EncryptedBackend(
          inner: memory,
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('test-key'),
        ),
        plant: (String key, Uint8List bytes) async => memory.plant(key, bytes),
        readable: false,
      );
    },
    'Encrypted over Chunked': () {
      final memory = InMemoryBackend();
      return (
        stack: EncryptedBackend(
          inner: ChunkedBackend(backing: memory, chunkSize: 64),
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('test-key'),
        ),
        plant: (String key, Uint8List bytes) =>
            plantChunkedObject(memory, key, bytes),
        readable: false,
      );
    },
  };
  for (final entry in stacks.entries) {
    runLegacyPairBattery(entry.key, entry.value);
  }
}

/// The rules of the key namespace hold over every stack, whatever it is
/// built from.
void _keyNamespace() {
  final stacks = <String, StorageBackend Function()>{
    ..._encryptedStacks,
    'InMemory': InMemoryBackend.new,
    'Chunked over InMemory': () =>
        ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64),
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
        'updateMetadata': () => wrapper.updateMetadata('k'),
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
/// backend that cannot host one, it must not say it can. The stacks over a
/// host are pinned in the platform suites, since the hosts are platform
/// backends.
void _volumeClaims() {
  group('A stack over a backend with no volumes', () {
    final stacks = <String, StorageBackend Function()>{
      'InMemory': InMemoryBackend.new,
      'Chunked over InMemory': () =>
          ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64),
      'Encrypted over InMemory': () => EncryptedBackend(
        inner: InMemoryBackend(),
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('test-key'),
      ),
      'Encrypted over Chunked over InMemory': () => EncryptedBackend(
        inner: ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64),
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('test-key'),
      ),
    };

    for (final entry in stacks.entries) {
      group(entry.key, () {
        test('is not a VolumeHost', () {
          expect(entry.value(), isNot(isA<VolumeHost>()));
        });

        test('offers no capability', () {
          final capabilities = entry.value().capabilities;
          expect(capabilities.volumes, isNull);
          expect(capabilities.chunkStore, isNull);
        });

        test('refuses every volume call with a typed error, and its bulk '
            'operations work on its objects', () async {
          final scope = StorageScope(entry.value());
          final calls = <String, Future<Object?> Function()>{
            'at': () => scope.volumes.at('db'),
            'list': () => scope.volumes.list(),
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
      final atomic = AtomicBackend(InMemoryBackend());
      final chunked = ChunkedBackend(backing: atomic, chunkSize: 64);
      final encrypted = EncryptedBackend(
        inner: chunked,
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('stack'),
      );

      expect(memory.capabilities.storedBytes, isNotNull);
      expect(atomic.capabilities.storedBytes, isNull);
      expect(chunked.capabilities.storedBytes, isNotNull);
      expect(
        chunked.capabilities.storedBytes,
        isNot(same(atomic.capabilities.storedBytes)),
        reason: 'the layer reports objects, never its backing records',
      );
      expect(encrypted.capabilities.storedBytes, isNotNull);
      expect(
        EncryptedBackend(
          inner: atomic,
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('stack'),
        ).capabilities.storedBytes,
        isNull,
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
    test('is offered by a backend that renames and by no layer that '
        'rewrites records', () {
      final memory = InMemoryBackend();
      final atomic = AtomicBackend(InMemoryBackend());
      final chunked = ChunkedBackend(backing: memory, chunkSize: 64);

      expect(memory.capabilities.move, same(memory));
      expect(atomic.capabilities.move, isNull);
      // A chunk layer over a backing with no chunk store cannot keep the
      // time an object was written, so it offers none.
      expect(chunked.capabilities.move, isNull);
      expect(
        ChunkedBackend(
          backing: CapabilityWrapper(atomic),
          chunkSize: 64,
        ).capabilities.move,
        isNull,
      );
      expect(
        ChunkedBackend(backing: atomic, chunkSize: 64).capabilities.move,
        isNotNull,
      );
    });

    test('is not offered over a backing with no chunk store, and a move '
        'there takes the time of the copy', () async {
      final memory = InMemoryBackend();
      final scope = StorageScope(
        ChunkedBackend(backing: memory, chunkSize: 64),
      );
      await scope.write('a', Uint8List.fromList(List.generate(200, (i) => i)));
      memory.setLastModified(
        'a${ChunkedBackend.manifestSuffix}',
        DateTime.utc(2020),
      );

      await scope.move('a', 'b');

      expect((await scope.head('b'))!.lastModified.year, greaterThan(2020));
    });

    test('is none for a ForwardingBackend until a subclass passes it on', () {
      final memory = InMemoryBackend();

      expect(ForwardingBackend(memory).capabilities.move, isNull);
      expect(CapabilityWrapper(memory).capabilities.move, isNull);
      expect(
        CapabilityWrapper(memory, passesOn: true).capabilities.move,
        same(memory),
      );
    });
  });

  group('A chunk store', () {
    test('is offered by the backend that is one and by no layer above', () {
      final atomic = AtomicBackend(InMemoryBackend());
      final chunked = ChunkedBackend(backing: atomic, chunkSize: 64);
      final encrypted = EncryptedBackend(
        inner: atomic,
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('test-key'),
      );

      expect(atomic.capabilities.chunkStore, same(atomic));
      expect(chunked.capabilities.chunkStore, isNull);
      expect(encrypted.capabilities.chunkStore, isNull);
    });

    test('is hidden by a ForwardingBackend that does not pass it on', () async {
      final atomic = AtomicBackend(InMemoryBackend());
      final hidden = CapabilityWrapper(atomic);
      final chunked = ChunkedBackend(backing: hidden, chunkSize: 64);
      final bytes = Uint8List.fromList(List.generate(200, (i) => i % 256));

      expect(hidden.capabilities.chunkStore, isNull);
      expect(hidden.capabilities.volumes, isNull);

      await chunked.write('k', bytes);
      await chunked.write('k', bytes);

      expect(await chunked.read('k'), bytes);
      expect(atomic.applied, isEmpty, reason: 'ordered steps, not one step');
      expect(atomic.writes, isNotEmpty);
    });

    test(
      'reaches the chunk layer through a wrapper that passes it on',
      () async {
        final atomic = AtomicBackend(InMemoryBackend());
        final chunked = ChunkedBackend(
          backing: CapabilityWrapper(atomic, passesOn: true),
          chunkSize: 64,
        );
        final bytes = Uint8List.fromList(List.generate(200, (i) => i % 256));

        await chunked.write('k', bytes);
        await chunked.write('k', bytes);

        expect(await chunked.read('k'), bytes);
        expect(atomic.applied, hasLength(2));
        expect(atomic.writes, isEmpty);
      },
    );
  });
}

/// Every stack that holds encrypted objects, built fresh each call.
final Map<String, StorageBackend Function()> _encryptedStacks = {
  'Encrypted over InMemory': () => EncryptedBackend(
    inner: InMemoryBackend(),
    encryptor: FakeEncryptor(),
    keyResolver: const FixedKeyResolver('test-key'),
  ),
  'Encrypted over Chunked': () => EncryptedBackend(
    inner: ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64),
    encryptor: FakeEncryptor(),
    keyResolver: const FixedKeyResolver('test-key'),
  ),
  'Chunked over Encrypted': () => ChunkedBackend(
    backing: EncryptedBackend(
      inner: InMemoryBackend(),
      encryptor: FakeEncryptor(),
      keyResolver: const FixedKeyResolver('test-key'),
    ),
    chunkSize: 64,
  ),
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
        setUp(() => stack = entry.value());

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
            throwsA(isA<FileNotFoundError>()),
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
          await stack.updateMetadata(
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
        'Chunked over InMemory': () =>
            ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64),
        'Encrypted over InMemory, plaintext by default': () => EncryptedBackend(
          inner: InMemoryBackend(),
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('test-key'),
          encryptByDefault: false,
        ),
        'Encrypted over Chunked, plaintext by default': () => EncryptedBackend(
          inner: ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64),
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('test-key'),
          encryptByDefault: false,
        ),
        'Chunked over Encrypted, plaintext by default': () => ChunkedBackend(
          backing: EncryptedBackend(
            inner: InMemoryBackend(),
            encryptor: FakeEncryptor(),
            keyResolver: const FixedKeyResolver('test-key'),
            encryptByDefault: false,
          ),
          chunkSize: 64,
        ),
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
        final stack = EncryptedBackend(
          inner: InMemoryBackend(),
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('test-key'),
          encryptByDefault: false,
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
              'one': entry.value(),
              'two': entry.value(),
            }, defaultBucket: 'one');
            await cellar.open();
            await cellar.write(
              'a',
              bytes,
              contentType: 'x/y',
              metadata: {'tag': '1'},
            );
          });

          test('copyAcrossBuckets keeps the metadata', () async {
            await cellar.copyAcrossBuckets(
              fromBucket: 'one',
              fromKey: 'a',
              toBucket: 'two',
              toKey: 'b',
            );
            final info = (await cellar.head('b', bucket: 'two'))!;
            expect(info.metadata, {'tag': '1'});
            expect(info.contentType, 'x/y');
            expect(await cellar.read('b', bucket: 'two'), bytes);
          });

          test('moveAcrossBuckets keeps the metadata', () async {
            await cellar.moveAcrossBuckets(
              fromBucket: 'one',
              fromKey: 'a',
              toBucket: 'two',
              toKey: 'b',
            );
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

/// The names cellar keeps in a stored record (`generation`, `encrypted`,
/// …) cannot be taken by the application: the facade refuses them, and each
/// layer refuses its own when a stack is built by hand.
void _reservedNames() {
  final applicationRefused = [...reservedMetadataNames, 'cellar.x'];
  final bytes = Uint8List.fromList(List.generate(200, (i) => i % 256));
  final stacks = <String, StorageBackend Function()>{
    ..._encryptedStacks,
    'InMemory': InMemoryBackend.new,
    'Chunked over InMemory': () =>
        ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64),
  };

  group('Reserved metadata names at the facade', () {
    for (final entry in stacks.entries) {
      group(entry.key, () {
        late Cellar cellar;
        setUp(() async {
          cellar = Cellar.withBackends({
            'main': entry.value(),
          }, defaultBucket: 'main');
          await cellar.open();
        });

        for (final name in applicationRefused) {
          test('$name is refused by write, writeStream, updateMetadata and '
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
              cellar.updateMetadata('b', metadata: {name: 'x'}),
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
          await cellar.updateMetadata('a', metadata: {'size': '3'});
          expect((await cellar.head('a'))!.metadata, {'size': '3'});
          expect((await cellar.head('s'))!.metadata, {'Encrypted': '2'});
          expect(await cellar.read('a'), bytes);
        });
      });
    }
  });

  group('Each layer refuses only its own names', () {
    late ChunkedBackend chunked;
    late EncryptedBackend encrypted;
    setUp(() {
      chunked = ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64);
      encrypted = EncryptedBackend(
        inner: InMemoryBackend(),
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('test-key'),
      );
    });

    for (final name in chunkedMetadataNames) {
      test(
        'ChunkedBackend refuses $name and names the key and itself',
        () async {
          final message = isA<ArgumentError>().having(
            (e) => e.toString(),
            'message',
            allOf(contains(name), contains('a/b'), contains('ChunkedBackend')),
          );
          await expectLater(
            chunked.write('a/b', bytes, WriteOptions(metadata: {name: '7'})),
            throwsA(message),
          );
          await expectLater(
            chunked.writeStream(
              'a/b',
              Stream.value(bytes),
              WriteOptions(metadata: {name: '7'}),
            ),
            throwsA(message),
          );
          await chunked.write('a/b', bytes);
          await expectLater(
            chunked.updateMetadata('a/b', metadata: {name: '7'}),
            throwsA(message),
          );
          expect(await chunked.read('a/b'), bytes);
        },
      );

      test('EncryptedBackend accepts $name and returns it', () async {
        await encrypted.write('a', bytes, WriteOptions(metadata: {name: '7'}));
        expect((await encrypted.head('a'))!.metadata, {name: '7'});
        expect(await encrypted.read('a'), bytes);
      });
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
            encrypted.updateMetadata('a/b', metadata: {name: 'true'}),
            throwsA(message),
          );
          expect(await encrypted.read('a/b'), bytes);
        },
      );

      test('ChunkedBackend accepts $name and returns it', () async {
        await chunked.write('a', bytes, WriteOptions(metadata: {name: '7'}));
        expect((await chunked.head('a'))!.metadata, {name: '7'});
        expect(await chunked.read('a'), bytes);
      });
    }

    test('a hand-built stack refuses a name of any layer', () async {
      final stack = EncryptedBackend(
        inner: ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64),
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('test-key'),
      );
      await expectLater(
        stack.write(
          'a',
          bytes,
          const WriteOptions(metadata: {'generation': '1'}),
        ),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        stack.write(
          'a',
          bytes,
          const WriteOptions(metadata: {'encrypted': '1'}),
        ),
        throwsA(isA<ArgumentError>()),
      );
      expect(await stack.exists('a'), isFalse);
    });
  });
}
