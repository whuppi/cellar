import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../harness/faulty_backend.dart';
import '../harness/in_memory_backend.dart';
import '../harness/no_etags_backend.dart';
import '../harness/part_stacks.dart';
import '../harness/forwarding_part_store.dart';

/// StorageScope key-prefixing — pure, runs on every platform.
void runScopeBattery() {
  _errorKeys();
  _moveWithoutMover();
  _forwardingBackend();
  group('StorageScope', () {
    late InMemoryBackend backend;

    setUp(() {
      backend = InMemoryBackend();
    });

    group('keyPrefix', () {
      test('null keyPrefix → keys reach the backend unchanged', () async {
        final scope = StorageScope(backend);
        await scope.write('photos/sunset', Uint8List.fromList([1]));
        expect(await backend.exists('photos/sunset'), isTrue);
      });

      test(
        'with keyPrefix → keys are prefixed before reaching backend',
        () async {
          final scope = StorageScope(backend, keyPrefix: 'user/u1');
          await scope.write('photos/sunset', Uint8List.fromList([1]));
          expect(await backend.exists('user/u1/photos/sunset'), isTrue);
          expect(await backend.exists('photos/sunset'), isFalse);
        },
      );

      test('two scopes with different prefixes are isolated', () async {
        final alice = StorageScope(backend, keyPrefix: 'user/alice');
        final bob = StorageScope(backend, keyPrefix: 'user/bob');
        await alice.write('notes/draft', Uint8List.fromList([1]));
        await bob.write('notes/draft', Uint8List.fromList([2]));

        expect(await alice.read('notes/draft'), Uint8List.fromList([1]));
        expect(await bob.read('notes/draft'), Uint8List.fromList([2]));
      });

      test('two scopes with the same prefix share data', () async {
        final a = StorageScope(backend, keyPrefix: 'shared');
        final b = StorageScope(backend, keyPrefix: 'shared');
        await a.write('item', Uint8List.fromList([42]));
        expect(await b.read('item'), Uint8List.fromList([42]));
      });

      test('key() / prefix() helpers expose the prefixed form', () {
        final scoped = StorageScope(backend, keyPrefix: 'user/u1');
        expect(scoped.backendKey('photos/sunset'), 'user/u1/photos/sunset');
        expect(scoped.backendPrefix('photos/'), 'user/u1/photos/');

        final bare = StorageScope(backend);
        expect(bare.backendKey('photos/sunset'), 'photos/sunset');
        expect(bare.backendPrefix('photos/'), 'photos/');
      });
    });

    group('write + read', () {
      late StorageScope scope;
      setUp(() {
        scope = StorageScope(backend, keyPrefix: 'test');
      });

      test('write then read returns same bytes', () async {
        final data = Uint8List.fromList([10, 20, 30, 40, 50]);
        await scope.write('file', data);
        expect(await scope.read('file'), data);
      });

      test('writeStream then read returns concatenated bytes', () async {
        final chunks = [
          Uint8List.fromList([1, 2]),
          Uint8List.fromList([3, 4]),
        ];
        await scope.writeStream('streamed', Stream.fromIterable(chunks));
        expect(await scope.read('streamed'), Uint8List.fromList([1, 2, 3, 4]));
      });

      test('readStream yields the data', () async {
        await scope.write('file', Uint8List.fromList([5, 6, 7]));
        final out = <int>[];
        await for (final chunk in scope.readStream('file')) {
          out.addAll(chunk);
        }
        expect(out, [5, 6, 7]);
      });

      test('readRange refuses a start below 0', () async {
        await expectLater(
          Future.sync(() => scope.readRange('data', start: -1, length: 4)),
          throwsRangeError,
        );
      });

      test('readRange returns the requested slice', () async {
        await scope.write(
          'data',
          Uint8List.fromList(List.generate(10, (i) => i)),
        );
        final slice = await scope.readRange('data', start: 3, length: 4);
        expect(slice, Uint8List.fromList([3, 4, 5, 6]));
      });

      test('write with WriteOptions passes contentType + metadata', () async {
        await scope.write(
          'doc',
          Uint8List.fromList([1]),
          const WriteOptions(
            contentType: 'text/plain',
            metadata: {'custom': 'value'},
          ),
        );
        final info = await scope.head('doc');
        expect(info, isNotNull);
        expect(info!.contentType, 'text/plain');
        expect(info.metadata['custom'], 'value');
      });
    });

    group('metadata + presence', () {
      late StorageScope scope;
      setUp(() {
        scope = StorageScope(backend, keyPrefix: 'test');
      });

      test('head returns null for missing', () async {
        expect(await scope.head('missing'), isNull);
      });

      test('exists tracks writes and deletes', () async {
        expect(await scope.exists('a'), isFalse);
        await scope.write('a', Uint8List.fromList([1]));
        expect(await scope.exists('a'), isTrue);
        await scope.delete('a');
        expect(await scope.exists('a'), isFalse);
      });
    });

    group('list + listKeys', () {
      late StorageScope scope;
      setUp(() async {
        scope = StorageScope(backend, keyPrefix: 'test');
        await scope.write('a', Uint8List.fromList([1]));
        await scope.write('b', Uint8List.fromList([2]));
        await scope.write('subdir/c', Uint8List.fromList([3]));
      });

      test('list returns ObjectInfo for matching keys', () async {
        final all = await scope.list('');
        expect(all.length, 3);
      });

      test('list filters by prefix and returns scope-relative keys', () async {
        final sub = await scope.list('subdir/');
        expect(sub.length, 1);
        expect(sub.first.key, 'subdir/c');
      });

      test('listKeys returns just the keys', () async {
        final keys = await scope.listKeys('');
        expect(keys.length, 3);
      });
    });

    group('copy + move', () {
      late StorageScope scope;
      setUp(() {
        scope = StorageScope(backend, keyPrefix: 'test');
      });

      test('copy duplicates bytes + metadata', () async {
        await scope.write(
          'a',
          Uint8List.fromList([1, 2, 3]),
          const WriteOptions(contentType: 'image/png'),
        );
        await scope.copy('a', 'b');
        expect(await scope.read('b'), Uint8List.fromList([1, 2, 3]));
        final info = await scope.head('b');
        expect(info!.contentType, 'image/png');
      });

      test('move copies then deletes source', () async {
        await scope.write('a', Uint8List.fromList([9]));
        await scope.move('a', 'b');
        expect(await scope.exists('a'), isFalse);
        expect(await scope.read('b'), Uint8List.fromList([9]));
      });

      test('move onto its own key keeps the object', () async {
        await scope.write(
          'a',
          Uint8List.fromList([9]),
          const WriteOptions(contentType: 'image/png', metadata: {'k': 'v'}),
        );
        await scope.move('a', 'a');
        expect(await scope.exists('a'), isTrue);
        expect(await backend.exists('test/a'), isTrue);
        expect(await scope.read('a'), Uint8List.fromList([9]));
        final info = await scope.head('a');
        expect(info!.contentType, 'image/png');
        expect(info.metadata['k'], 'v');
      });

      test('move of a missing key onto itself throws ObjectNotFoundError', () {
        expect(
          scope.move('missing', 'missing'),
          throwsA(isA<ObjectNotFoundError>()),
        );
      });

      test('move of a missing key throws ObjectNotFoundError', () {
        expect(
          scope.move('missing', 'other'),
          throwsA(isA<ObjectNotFoundError>()),
        );
      });
    });

    // A move gives one result whether the stack renames or copies: each
    // case runs over a stack of each kind and checks what the move stores
    // and what a read finds, not only what it returns.
    late ForwardingPartStore partStore;
    Future<void> restampInMemory(
      StorageBackend stack,
      String key,
      DateTime when,
    ) async {
      (stack as InMemoryBackend).setLastModified(key, when);
    }

    StorageBackend createPart() {
      partStore = ForwardingPartStore.memory(maxValueBytes: 64 * 1024);
      return partStoreBackend(partSize: 4, store: partStore);
    }

    Future<void> restampPart(StorageBackend stack, String key, DateTime when) =>
        restampPartObject(partStore, key, when);

    final moveStacks =
        <
          String,
          ({
            StorageBackend Function() create,
            Future<void> Function(StorageBackend, String, DateTime) restamp,
          })
        >{
          'InMemoryBackend': (
            create: InMemoryBackend.new,
            restamp: restampInMemory,
          ),
          'PartStoreBackend over MemoryPartStore': (
            create: createPart,
            restamp: restampPart,
          ),
        };
    for (final MapEntry(key: label, value: build) in moveStacks.entries) {
      group('move over $label', () {
        late StorageBackend stack;
        late StorageScope scope;
        setUp(() {
          stack = build.create();
          scope = StorageScope(stack, keyPrefix: 'test');
        });

        Future<void> seed(
          String key,
          List<int> data,
          String? contentType,
          Map<String, String> metadata,
        ) => scope.write(
          key,
          Uint8List.fromList(data),
          WriteOptions(contentType: contentType, metadata: metadata),
        );

        test('keeps the bytes, the content type and the metadata', () async {
          await seed('a', List.generate(11, (i) => i), 'image/png', {'k': 'v'});
          await scope.move('a', 'b');
          expect(await scope.read('b'), List.generate(11, (i) => i));
          final info = (await scope.head('b'))!;
          expect(info.contentType, 'image/png');
          expect(info.metadata, {'k': 'v'});
          expect(info.size, 11);
        });

        test('replaces the destination with the source whole', () async {
          await seed('a', [1, 2, 3], 'a/type', {'from': 'a'});
          await seed('b', [9, 9, 9, 9, 9], 'b/type', {'from': 'b', 'x': 'y'});
          await scope.move('a', 'b');
          expect(await scope.read('b'), [1, 2, 3]);
          final info = (await scope.head('b'))!;
          expect(info.contentType, 'a/type');
          expect(info.metadata, {'from': 'a'});
        });

        test('replaces a destination that has metadata with a source that '
            'has none', () async {
          await seed('a', [1], null, const {});
          await seed('b', [2, 2], 'b/type', {'from': 'b'});
          await scope.move('a', 'b');
          expect(await scope.read('b'), [1]);
          final info = (await scope.head('b'))!;
          expect(info.contentType, isNull);
          expect(info.metadata, isEmpty);
        });

        test('keeps the time the object was written, where the stack '
            'renames', () async {
          if (stack.capabilities.mover == null) {
            markTestSkipped('this stack offers no mover: a copy is stamped');
            return;
          }
          await seed('a', [1, 2], 'c/t', {'k': 'v'});
          final old = DateTime.utc(2020, 1, 1);
          await build.restamp(stack, 'test/a', old);
          final written = (await scope.head('a'))!.lastModified;
          expect(written, old);
          await scope.move('a', 'b');
          expect((await scope.head('b'))!.lastModified, written);
        });

        test('leaves nothing of the source in any read', () async {
          await seed('a', [1, 2], 'c/t', {'k': 'v'});
          await seed('other', [3], null, const {});
          await scope.move('a', 'b');
          expect(await scope.exists('a'), isFalse);
          expect(await scope.head('a'), isNull);
          expect(await scope.listKeys(''), unorderedEquals(['b', 'other']));
          final page = await scope.listPage('', limit: 10);
          expect(
            page.entries.map((e) => e.key),
            unorderedEquals(['b', 'other']),
          );
          await expectLater(
            scope.read('a'),
            throwsA(isA<ObjectNotFoundError>()),
          );
        });

        test('a refused destination leaves the source whole', () async {
          await seed('a', [1, 2], 'c/t', {'k': 'v'});
          await seed('dir/x', [3], null, const {});
          await expectLater(
            scope.move('a', 'dir'),
            throwsA(isA<KeyConflictError>()),
          );
          await expectLater(
            scope.move('a', 'dir/x/y'),
            throwsA(isA<KeyConflictError>()),
          );
          expect(await scope.read('a'), [1, 2]);
          final info = (await scope.head('a'))!;
          expect(info.contentType, 'c/t');
          expect(info.metadata, {'k': 'v'});
          expect(await scope.read('dir/x'), [3]);
        });

        test(
          'a destination below the source leaves the source whole',
          () async {
            await seed('a', [1, 2], 'c/t', {'k': 'v'});
            await expectLater(
              scope.move('a', 'a/x'),
              throwsA(isA<KeyConflictError>()),
            );
            expect(await scope.read('a'), [1, 2]);
            final info = (await scope.head('a'))!;
            expect(info.contentType, 'c/t');
            expect(info.metadata, {'k': 'v'});
            expect(await scope.exists('a/x'), isFalse);
            expect(await scope.listKeys(''), ['a']);
          },
        );

        test('a destination that is the folder of the source leaves the '
            'source whole', () async {
          await seed('a/x', [1, 2], 'c/t', {'k': 'v'});
          await expectLater(
            scope.move('a/x', 'a'),
            throwsA(isA<KeyConflictError>()),
          );
          expect(await scope.read('a/x'), [1, 2]);
          final info = (await scope.head('a/x'))!;
          expect(info.contentType, 'c/t');
          expect(info.metadata, {'k': 'v'});
          expect(await scope.exists('a'), isFalse);
          expect(await scope.listKeys(''), ['a/x']);
        });
      });
    }

    group('patchMetadata', () {
      late StorageScope scope;
      setUp(() async {
        scope = StorageScope(backend, keyPrefix: 'test');
        await scope.write(
          'a',
          Uint8List.fromList([1, 2, 3]),
          const WriteOptions(
            contentType: 'image/png',
            metadata: {'keep': '1', 'drop': '2', 'change': '3'},
          ),
        );
      });

      test('removes, then sets; content type and bytes stay', () async {
        await scope.patchMetadata(
          'a',
          set: {'change': '30', 'new': '4'},
          remove: ['drop'],
        );
        final info = (await scope.head('a'))!;
        expect(info.metadata, {'keep': '1', 'change': '30', 'new': '4'});
        expect(info.contentType, 'image/png');
        expect(await scope.read('a'), Uint8List.fromList([1, 2, 3]));
      });

      test('a key in both set and remove is set', () async {
        await scope.patchMetadata('a', set: {'drop': 'back'}, remove: ['drop']);
        expect((await scope.head('a'))!.metadata['drop'], 'back');
      });

      test('removing a key that is not there changes nothing', () async {
        await scope.patchMetadata('a', remove: ['absent']);
        expect((await scope.head('a'))!.metadata, {
          'keep': '1',
          'drop': '2',
          'change': '3',
        });
      });

      test('a missing object throws ObjectNotFoundError', () async {
        await expectLater(
          scope.patchMetadata('missing', set: {'k': 'v'}),
          throwsA(isA<ObjectNotFoundError>()),
        );
        expect(await scope.exists('missing'), isFalse);
      });

      test('refuses a name cellar keeps, and changes nothing', () async {
        await expectLater(
          scope.patchMetadata('a', set: {'cellar.x': '1'}, remove: ['drop']),
          throwsA(isA<ArgumentError>()),
        );
        expect((await scope.head('a'))!.metadata, {
          'keep': '1',
          'drop': '2',
          'change': '3',
        });
      });

      test(
        'takes the bare encrypted name as the caller\'s, and keeps it',
        () async {
          await scope.patchMetadata(
            'a',
            set: {'encrypted': '1'},
            remove: ['drop'],
          );
          expect((await scope.head('a'))!.metadata, {
            'keep': '1',
            'change': '3',
            'encrypted': '1',
          });
        },
      );
    });

    group('utilities', () {
      late StorageScope scope;
      setUp(() {
        scope = StorageScope(backend, keyPrefix: 'test');
      });

      test('storedBytes with a prefix sums the sizes under it', () async {
        await scope.write('a', Uint8List(10));
        await scope.write('b', Uint8List(20));
        await scope.write('other/c', Uint8List(30));
        expect(await scope.storedBytesUnder(''), 60);
        expect(await scope.storedBytesUnder('other/'), 30);
      });

      test('head(...)?.size returns the size of one file', () async {
        await scope.write('x', Uint8List(42));
        expect((await scope.head('x'))?.size, 42);
      });

      test('head(...)?.size is null for a missing key', () async {
        expect((await scope.head('missing'))?.size, isNull);
      });

      test(
        'storedBytes with a prefix walks listPage pages and never calls list',
        () async {
          final noList = _NoWholeList(backend);
          final paged = StorageScope(noList, keyPrefix: 'test');
          for (var i = 0; i < 600; i++) {
            await paged.write('k${i.toString().padLeft(3, '0')}', Uint8List(2));
          }
          expect(await paged.storedBytesUnder(''), 1200);
          expect(await paged.storedBytesUnder('k00'), 20);
          expect(noList.pages, greaterThan(2));
        },
      );
    });

    group('key validation', () {
      test('write rejects an invalid key', () async {
        final scope = StorageScope(backend);
        expect(
          () => scope.write('/leading-slash', Uint8List(0)),
          throwsA(isA<InvalidKeyError>()),
        );
      });

      test('read rejects an invalid key', () async {
        final scope = StorageScope(backend);
        expect(
          () => scope.read('../traverse'),
          throwsA(isA<InvalidKeyError>()),
        );
      });
    });
  });
  group('StorageScope result keys are scope-relative', () {
    test('listed keys round-trip into read unchanged', () async {
      final backend = InMemoryBackend();
      final scope = StorageScope(backend, keyPrefix: 'user/alice');
      await scope.write('photos/cat', Uint8List.fromList([1, 2, 3]));

      final listed = await scope.list('');
      expect(
        listed.single.key,
        'photos/cat',
        reason: 'the tenant prefix must not leak into results',
      );
      expect(await scope.read(listed.single.key), [1, 2, 3]);

      final keys = await scope.listKeys('');
      expect(keys, ['photos/cat']);

      final info = await scope.head('photos/cat');
      expect(info!.key, 'photos/cat');
    });

    test('unscoped scope passes keys through untouched', () async {
      final backend = InMemoryBackend();
      final scope = StorageScope(backend);
      await scope.write('a/b', Uint8List.fromList([9]));
      expect((await scope.list('')).single.key, 'a/b');
    });
  });
}

/// A backend that fails every read with the same error, which names a key
/// that no scope prefix covers.
class _ForeignKeyBackend extends ForwardingBackend {
  _ForeignKeyBackend(super.inner, this.error);

  final StorageError error;

  @override
  Future<Uint8List> read(String key) => Future.error(error);
}

/// A forwarding backend that keeps every key under one prefix of its inner
/// store, as a decorator that namespaces its keys does. It lists nothing: the
/// tests that use it never list.
final class _PrefixedBackend extends ForwardingBackend {
  _PrefixedBackend(super.inner, this._prefix);

  final String _prefix;

  String _key(String key) => '$_prefix/$key';

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) => super.write(_key(key), bytes, options);

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) => super.writeStream(_key(key), byteStream, options);

  @override
  Stream<List<int>> readStream(String key) => super.readStream(_key(key));

  @override
  Future<Uint8List> read(String key) => super.read(_key(key));

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) => super.readRange(_key(key), start: start, length: length);

  @override
  Future<ObjectInfo?> head(String key) => super.head(_key(key));

  @override
  Future<bool> exists(String key) => super.exists(_key(key));

  @override
  Future<void> delete(String key, {String? ifMatch}) =>
      super.delete(_key(key), ifMatch: ifMatch);

  @override
  Future<void> deletePrefix(String prefix) => super.deletePrefix(_key(prefix));

  @override
  Future<void> copy(String sourceKey, String destKey) =>
      super.copy(_key(sourceKey), _key(destKey));

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) => super.replaceMetadata(
    _key(key),
    contentType: contentType,
    metadata: metadata,
    ifMatch: ifMatch,
  );

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) =>
      throw UnsupportedError('a prefixing test backend does not list');

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) => throw UnsupportedError('a prefixing test backend does not list');
}

/// A move with no mover copies, then deletes the source on the etag it copied.
/// A write of the source that lands inside that delete must survive it.
void _moveWithoutMover() {
  group('move without a mover', () {
    for (final (what, change) in <(String, Future<void> Function(StorageScope))>[
      // Another length: a write of the same one in the same millisecond is not
      // told apart without etags.
      ('write', (scope) => scope.write('a', Uint8List.fromList([2, 2]))),
      (
        'change of the metadata',
        (scope) => scope.replaceMetadata('a', metadata: {'n': '2'}),
      ),
    ]) {
      test('over a store with no etags, a $what of the source after the copy '
          'survives, and the move ends with PreconditionFailedError', () async {
        final store = InMemoryBackend();
        final backend = NoEtagsBackend(store, moves: false);
        final scope = StorageScope(backend, keyPrefix: 'test');
        final other = StorageScope(store, keyPrefix: 'test');
        await scope.write('a', Uint8List.fromList([1]));
        backend.afterWrite = () => change(other);
        await expectLater(
          scope.move('a', 'b'),
          throwsA(
            isA<PreconditionFailedError>().having((e) => e.key, 'key', 'a'),
          ),
        );
        expect(await scope.exists('a'), isTrue);
        expect(await scope.read('b'), Uint8List.fromList([1]));

        final now = (await scope.head('a'))!;
        final bytes = await scope.read('a');
        await scope.move('a', 'b');
        expect(await scope.exists('a'), isFalse);
        expect(await scope.read('b'), bytes);
        expect((await scope.head('b'))!.metadata, now.metadata);
      });
    }

    test('a write that lands on the source during the delete survives it, and '
        'the move ends with PreconditionFailedError', () async {
      final backend = FaultyBackend(InMemoryBackend());
      final scope = StorageScope(backend, keyPrefix: 'test');
      await scope.write('a', Uint8List.fromList([1]));

      final hold = backend.holdNextDelete((key) => key == 'test/a');
      final moving = scope.move('a', 'b');
      await hold.reached;
      await scope.write('a', Uint8List.fromList([2]));
      hold.release();

      await expectLater(moving, throwsA(isA<PreconditionFailedError>()));
      expect(await scope.read('a'), Uint8List.fromList([2]));
      expect(await scope.read('b'), Uint8List.fromList([1]));
    });
  });
}

/// A forwarding backend offers no clearer and no age stamper of its own:
/// the store under it may hold strangers and its clear would take them.
void _forwardingBackend() {
  group('ForwardingBackend capabilities', () {
    test('offers no clearer and no age stamper of its inner backend', () {
      final wrapper = ForwardingBackend(InMemoryBackend());
      expect(wrapper.capabilities.clearer, isNull);
      expect(wrapper.capabilities.ageStamps, isNull);
    });

    test('clearBucket through a prefixing wrapper leaves a stranger of the '
        'shared store', () async {
      final inner = partStoreBackend();
      final cellar = Cellar.withBackends({
        'main': _PrefixedBackend(inner, 'wrapped'),
      }, defaultBucket: 'main');
      await cellar.open();
      addTearDown(cellar.dispose);
      await cellar.write('k', Uint8List.fromList([1]));
      await inner.write('stranger', Uint8List.fromList([2]));

      await cellar.clearBucket('main');

      expect(await inner.exists('stranger'), isTrue);
      expect(await inner.exists('wrapped/k'), isFalse);
    });
  });
}

/// An error that leaves a scope names the key the caller used: the tenant
/// prefix is how a scope stores keys, and nothing the caller sees.
void _errorKeys() {
  group('StorageScope errors name the caller\'s key', () {
    late FaultyBackend faulty;
    late StorageScope scope;
    late StorageScope other;
    final one = Uint8List.fromList([1]);

    setUp(() {
      faulty = FaultyBackend(InMemoryBackend());
      scope = StorageScope(faulty, keyPrefix: 'user/u1');
      other = StorageScope(faulty, keyPrefix: 'tenant/t2');
    });

    Matcher named<T extends StorageError>(String key, {Object? cause}) =>
        isA<T>()
            .having((e) => e.key, 'key', key)
            .having(
              (e) => switch (e) {
                ReadError() => e.cause,
                WriteError() => e.cause,
                _ => null,
              },
              'cause',
              cause ?? anything,
            );

    group('a missing key', () {
      test('read, readStream and readRange', () async {
        await expectLater(
          scope.read('missing'),
          throwsA(named<ObjectNotFoundError>('missing')),
        );
        await expectLater(
          scope.readStream('missing').toList(),
          throwsA(named<ObjectNotFoundError>('missing')),
        );
        await expectLater(
          scope.readRange('missing', start: 0, length: 1),
          throwsA(named<ObjectNotFoundError>('missing')),
        );
      });

      test('materialize', () async {
        await expectLater(
          scope.materialize('missing'),
          throwsA(named<ObjectNotFoundError>('missing')),
        );
        await expectLater(
          scope.materialize('missing', privateCopy: true),
          throwsA(named<ObjectNotFoundError>('missing')),
        );
      });

      test('copy, move and move onto itself', () async {
        await expectLater(
          scope.copy('missing', 'dst'),
          throwsA(named<ObjectNotFoundError>('missing')),
        );
        await expectLater(
          scope.move('missing', 'dst'),
          throwsA(named<ObjectNotFoundError>('missing')),
        );
        await expectLater(
          scope.move('missing', 'missing'),
          throwsA(named<ObjectNotFoundError>('missing')),
        );
      });

      test('replaceMetadata and patchMetadata', () async {
        await expectLater(
          scope.replaceMetadata('missing', metadata: {'a': 'b'}),
          throwsA(named<ObjectNotFoundError>('missing')),
        );
        await expectLater(
          scope.patchMetadata('missing', set: {'a': 'b'}),
          throwsA(named<ObjectNotFoundError>('missing')),
        );
      });

      test(
        'a caller key that begins like the prefix is not stripped twice',
        () async {
          final scope = StorageScope(faulty, keyPrefix: 'user');
          await expectLater(
            scope.read('user/x'),
            throwsA(named<ObjectNotFoundError>('user/x')),
          );
        },
      );
    });

    group('a refused key', () {
      test('a reserved segment and the grammar', () async {
        await expectLater(
          () => scope.write('x.meta.json', one),
          throwsA(named<InvalidKeyError>('x.meta.json')),
        );
        await expectLater(
          () => scope.read('../x'),
          throwsA(named<InvalidKeyError>('../x')),
        );
      });

      test('a key below an object names both keys', () async {
        await scope.write('a', one);
        await expectLater(
          scope.write('a/x', one),
          throwsA(
            isA<KeyConflictError>()
                .having((e) => e.key, 'key', 'a/x')
                .having((e) => e.conflictsWith, 'conflictsWith', 'a'),
          ),
        );
      });
    });

    group('a failure of the store', () {
      test(
        'list, listPage, listKeys and storedBytesUnder name the prefix',
        () async {
          for (final call in <Future<Object?> Function()>[
            () => scope.list('p/'),
            () => scope.listPage('p/', limit: 5),
            () => scope.listKeys('p/'),
            () => scope.storedBytesUnder('p/'),
          ]) {
            faulty.failListAt(1);
            await expectLater(
              call(),
              throwsA(named<ReadError>('p/', cause: 'injected')),
            );
          }
        },
      );

      test('a read, a write, a streamed write and a delete', () async {
        await scope.write('present', one);
        faulty.failReadAt(1);
        await expectLater(
          scope.read('present'),
          throwsA(named<ReadError>('present', cause: 'injected')),
        );
        faulty.failWriteAt(1);
        await expectLater(
          scope.write('k', one),
          throwsA(named<WriteError>('k', cause: 'injected')),
        );
        faulty.failWriteAt(1);
        await expectLater(
          scope.writeStream('k', Stream.value(one)),
          throwsA(named<WriteError>('k', cause: 'injected')),
        );
        faulty.failDeleteAt(1);
        await expectLater(
          scope.delete('present'),
          throwsA(named<WriteError>('present', cause: 'injected')),
        );
      });

      test('a materialize that fails on the copy', () async {
        await scope.write('present', one);
        faulty.failMaterialize();
        await expectLater(
          scope.materialize('present', privateCopy: true),
          throwsA(named<WriteError>('present', cause: 'injected')),
        );
      });

      test('deletePrefix names the prefix', () async {
        faulty.failDeleteAt(1);
        await expectLater(
          scope.deletePrefix('p/'),
          throwsA(named<WriteError>('p/', cause: 'injected')),
        );
        faulty.failDeleteAt(1);
        await expectLater(
          scope.deletePrefix(''),
          throwsA(named<WriteError>('', cause: 'injected')),
        );
      });
    });

    group('a call across scopes', () {
      test('names a source key by the source scope', () async {
        await expectLater(
          scope.copyToScope('missing', other, 'dst'),
          throwsA(named<ObjectNotFoundError>('missing')),
        );
      });

      test('names a destination key by the destination scope', () async {
        await scope.write('present', one);
        faulty.failWriteAt(1);
        await expectLater(
          scope.copyToScope('present', other, 'dst'),
          throwsA(named<WriteError>('dst', cause: 'injected')),
        );
        await other.write('o', one);
        await expectLater(
          scope.copyToScope('present', other, 'o/x'),
          throwsA(
            isA<KeyConflictError>()
                .having((e) => e.key, 'key', 'o/x')
                .having((e) => e.conflictsWith, 'conflictsWith', 'o'),
          ),
        );
      });
    });

    group('an error that is not under the prefix', () {
      test('passes through as the same object', () async {
        const error = ReadError('elsewhere/x', cause: 'c');
        final scope = StorageScope(
          _ForeignKeyBackend(InMemoryBackend(), error),
          keyPrefix: 'user/u1',
        );
        Object? caught;
        try {
          await scope.read('k');
        } catch (e) {
          caught = e;
        }
        expect(caught, same(error));
      });

      test('passes through when the scope has no prefix', () async {
        const error = ReadError('user/u1/k', cause: 'c');
        final scope = StorageScope(
          _ForeignKeyBackend(InMemoryBackend(), error),
        );
        Object? caught;
        try {
          await scope.read('k');
        } catch (e) {
          caught = e;
        }
        expect(caught, same(error));
      });
    });

    group('Cellar with a keyPrefix', () {
      late Cellar cellar;
      setUp(() async {
        cellar = Cellar.withBackends(
          {'main': faulty, 'other': FaultyBackend(InMemoryBackend())},
          defaultBucket: 'main',
          keyPrefix: 'user/u1',
        );
        await cellar.open();
      });

      test('a missing key and a failed listing', () async {
        await expectLater(
          cellar.read('missing'),
          throwsA(named<ObjectNotFoundError>('missing')),
        );
        await expectLater(
          cellar.move('missing', 'dst'),
          throwsA(named<ObjectNotFoundError>('missing')),
        );
        faulty.failListAt(1);
        await expectLater(
          cellar.list('p/'),
          throwsA(named<ReadError>('p/', cause: 'injected')),
        );
      });

      test('a copy across buckets that fails', () async {
        await cellar.write('present', one);
        await expectLater(
          cellar.copy('missing', 'dst', bucket: 'main', toBucket: 'other'),
          throwsA(named<ObjectNotFoundError>('missing')),
        );
        await cellar.write('a', one, bucket: 'other');
        await expectLater(
          cellar.copy('present', 'a/x', bucket: 'main', toBucket: 'other'),
          throwsA(
            isA<KeyConflictError>()
                .having((e) => e.key, 'key', 'a/x')
                .having((e) => e.conflictsWith, 'conflictsWith', 'a'),
          ),
        );
      });
    });
  });
}

/// A store whose whole-prefix `list` fails, and that counts the pages it hands
/// out, so a caller that walks `listPage` is told from one that lists.
class _NoWholeList extends ForwardingBackend {
  _NoWholeList(super.inner);

  /// How many `listPage` calls arrived.
  int pages = 0;

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) {
    pages++;
    return super.listPage(
      prefix,
      cursor: cursor,
      limit: limit,
      withInfo: withInfo,
    );
  }
}
