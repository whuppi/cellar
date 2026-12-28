import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../harness/real_time.dart';
import '../harness/timeouts.dart';

/// `copyPrefix` and `movePrefix` over the stack [create] builds: both work
/// inside one bucket and across two, the source of a move is deleted with
/// `ifMatch` on the etag the copy read so a write that lands meanwhile is
/// never lost, and a move that fails partway leaves every object at its
/// source or at its destination, never in neither.
///
/// Platform-blind, so every runner calls it with the stacks it can build.
void runMovePrefixBattery(
  String label,
  StorageBackend Function(String bucket) create,
) {
  final hasMover = create('one').capabilities.mover != null;
  group('copyPrefix and movePrefix — $label', () {
    late List<StorageBackend> made;
    setUp(() => made = []);
    tearDown(() async {
      for (final backend in made.reversed) {
        await backend.dispose();
      }
    });
    StorageBackend build(String bucket) {
      final backend = create(bucket);
      made.add(backend);
      return backend;
    }

    test(
      'copyPrefix copies a prefix inside one bucket, metadata kept',
      () async {
        final cellar = Cellar.withBackends({
          'one': build('one'),
        }, defaultBucket: 'one');
        await cellar.open();
        try {
          await cellar.write(
            'in/a',
            Uint8List.fromList([1, 2]),
            contentType: 'c/t',
            metadata: {'i': 'a'},
          );
          await cellar.write('in/b', Uint8List.fromList([3]));

          await cellar.copyPrefix('in/', 'out/');

          expect(await cellar.listKeys(''), ['in/a', 'in/b', 'out/a', 'out/b']);
          expect(await cellar.read('out/a'), [1, 2]);
          final info = (await cellar.head('out/a'))!;
          expect(info.contentType, 'c/t');
          expect(info.metadata, {'i': 'a'});
          expect(await cellar.read('in/a'), [1, 2]);
        } finally {
          await cellar.dispose();
        }
      },
      timeout: t(40),
    );

    test('copyPrefix copies across buckets', () async {
      final cellar = Cellar.withBackends({
        'one': build('one'),
        'two': build('two'),
      }, defaultBucket: 'one');
      await cellar.open();
      try {
        await cellar.write('in/a', Uint8List.fromList([1, 2]));
        await cellar.write('other/z', Uint8List.fromList([9]));

        await cellar.copyPrefix('in/', 'out/', bucket: 'one', toBucket: 'two');

        expect(await cellar.listKeys('', bucket: 'two'), ['out/a']);
        expect(await cellar.read('out/a', bucket: 'two'), [1, 2]);
        expect(await cellar.exists('in/a', bucket: 'one'), isTrue);
      } finally {
        await cellar.dispose();
      }
    }, timeout: t(40));

    test(
      'movePrefix moves a prefix inside one bucket, metadata kept',
      () async {
        final cellar = Cellar.withBackends({
          'one': build('one'),
        }, defaultBucket: 'one');
        await cellar.open();
        try {
          await cellar.write(
            'in/a',
            Uint8List.fromList([1, 2]),
            contentType: 'c/t',
            metadata: {'i': 'a'},
          );
          await cellar.write('in/b', Uint8List.fromList([3]));

          await cellar.movePrefix('in/', 'out/');

          expect(await cellar.listKeys(''), ['out/a', 'out/b']);
          expect(await cellar.read('out/a'), [1, 2]);
          final info = (await cellar.head('out/a'))!;
          expect(info.contentType, 'c/t');
          expect(info.metadata, {'i': 'a'});
        } finally {
          await cellar.dispose();
        }
      },
      timeout: t(40),
    );

    test('movePrefix moves a prefix across buckets', () async {
      final cellar = Cellar.withBackends({
        'one': build('one'),
        'two': build('two'),
      }, defaultBucket: 'one');
      await cellar.open();
      try {
        await cellar.write('in/a', Uint8List.fromList([1, 2]));
        await cellar.write('in/b', Uint8List.fromList([3]));
        await cellar.write('keep/k', Uint8List.fromList([9]));

        await cellar.movePrefix('in/', 'out/', bucket: 'one', toBucket: 'two');

        expect(await cellar.listKeys('', bucket: 'one'), ['keep/k']);
        expect(await cellar.listKeys('', bucket: 'two'), ['out/a', 'out/b']);
        expect(await cellar.read('out/a', bucket: 'two'), [1, 2]);
        expect(await cellar.read('out/b', bucket: 'two'), [3]);
      } finally {
        await cellar.dispose();
      }
    }, timeout: t(40));

    test(
      'movePrefix across buckets deletes with ifMatch, so a write that lands '
      'meanwhile is never lost',
      () async {
        final old = Uint8List.fromList([1, 2]);
        final fresh = Uint8List.fromList([7, 8, 9]);
        final cellar = Cellar.withBackends({
          'one': _WriteOnDeleteBackend(build('one'), fresh),
          'two': build('two'),
        }, defaultBucket: 'one');
        await cellar.open();
        try {
          await cellar.write('in/a', old);

          await expectLater(
            cellar.movePrefix('in/', 'out/', bucket: 'one', toBucket: 'two'),
            throwsA(isA<PreconditionFailedError>()),
          );

          expect(await cellar.read('in/a', bucket: 'one'), fresh);
          expect(await cellar.read('out/a', bucket: 'two'), old);
        } finally {
          await cellar.dispose();
        }
      },
      timeout: t(40),
    );

    test(
      'movePrefix inside one bucket without a mover deletes with ifMatch too',
      () async {
        final old = Uint8List.fromList([1, 2]);
        final fresh = Uint8List.fromList([7, 8, 9]);
        final cellar = Cellar.withBackends({
          'one': _WriteOnDeleteBackend(build('one'), fresh),
        }, defaultBucket: 'one');
        await cellar.open();
        try {
          await cellar.write('in/a', old);

          await expectLater(
            cellar.movePrefix('in/', 'out/'),
            throwsA(isA<PreconditionFailedError>()),
          );

          expect(await cellar.read('in/a'), fresh);
          expect(await cellar.read('out/a'), old);
        } finally {
          await cellar.dispose();
        }
      },
      timeout: t(40),
    );

    test('a movePrefix that fails partway leaves every object at its source or '
        'at its destination, never in neither', () async {
      final cellar = Cellar.withBackends({
        'one': build('one'),
        'two': _FailNthWriteBackend(build('two'), failAt: 2),
      }, defaultBucket: 'one');
      await cellar.open();
      try {
        final bytesByKey = {
          'in/a': Uint8List.fromList([1]),
          'in/b': Uint8List.fromList([2, 2]),
          'in/c': Uint8List.fromList([3, 3, 3]),
        };
        for (final entry in bytesByKey.entries) {
          await cellar.write(entry.key, entry.value);
        }

        await expectLater(
          cellar.movePrefix('in/', 'out/', bucket: 'one', toBucket: 'two'),
          throwsA(isA<WriteError>()),
        );

        for (final entry in bytesByKey.entries) {
          final suffix = entry.key.substring('in/'.length);
          final atSource = await cellar.exists(entry.key, bucket: 'one');
          final atDest = await cellar.exists('out/$suffix', bucket: 'two');
          expect(
            atSource || atDest,
            isTrue,
            reason: '${entry.key} is neither at its source nor its target',
          );
          if (atSource) {
            expect(await cellar.read(entry.key, bucket: 'one'), entry.value);
          }
          if (atDest) {
            expect(
              await cellar.read('out/$suffix', bucket: 'two'),
              entry.value,
            );
          }
        }
      } finally {
        await cellar.dispose();
      }
    }, timeout: t(40));

    test('a cross-bucket copy whose source changes between the head and the '
        'body read never mixes two versions', () async {
      final old = Uint8List.fromList([1, 2]);
      final fresh = Uint8List.fromList([7, 8, 9]);
      final cellar = Cellar.withBackends({
        'one': _ReplaceOnListenBackend(
          build('one'),
          fresh,
          contentType: 'new/type',
          metadata: {'v': 'new'},
        ),
        'two': build('two'),
      }, defaultBucket: 'one');
      await cellar.open();
      try {
        await cellar.write(
          'src',
          old,
          contentType: 'old/type',
          metadata: {'v': 'old'},
        );

        await cellar.copy('src', 'dst', bucket: 'one', toBucket: 'two');

        final info = (await cellar.head('dst', bucket: 'two'))!;
        expect(await cellar.read('dst', bucket: 'two'), fresh);
        expect(info.contentType, 'new/type');
        expect(info.metadata, {'v': 'new'});
      } finally {
        await cellar.dispose();
      }
    }, timeout: t(40));

    test('a cross-bucket copy whose source keeps changing fails with '
        'PreconditionFailedError naming the key', () async {
      final cellar = Cellar.withBackends({
        'one': _ReplaceOnEveryListenBackend(build('one')),
        'two': build('two'),
      }, defaultBucket: 'one');
      await cellar.open();
      try {
        await cellar.write('src', Uint8List.fromList([1]));

        await expectLater(
          cellar.copy('src', 'dst', bucket: 'one', toBucket: 'two'),
          throwsA(
            isA<PreconditionFailedError>().having((e) => e.key, 'key', 'src'),
          ),
        );
      } finally {
        await cellar.dispose();
      }
    }, timeout: t(40));

    for (final mover in [if (hasMover) true, false]) {
      final store = mover ? 'with a mover' : 'without a mover';
      for (final (name, call, isMove) in [
        ('move', (Cellar c) => c.move('in/a', 'out/a'), true),
        (
          'move with ifAbsent',
          (Cellar c) => c.move('in/a', 'out/a', ifAbsent: true),
          true,
        ),
        (
          'move into another bucket',
          (Cellar c) => c.move('in/a', 'out/a', toBucket: 'two'),
          true,
        ),
        ('movePrefix', (Cellar c) => c.movePrefix('in/', 'out/'), true),
        (
          'movePrefix into another bucket',
          (Cellar c) => c.movePrefix('in/', 'out/', toBucket: 'two'),
          true,
        ),
        ('copy', (Cellar c) => c.copy('in/a', 'out/a'), false),
        ('copyPrefix', (Cellar c) => c.copyPrefix('in/', 'out/'), false),
        (
          'copyPrefix into another bucket',
          (Cellar c) => c.copyPrefix('in/', 'out/', toBucket: 'two'),
          false,
        ),
      ]) {
        test('$name on a store $store '
            '${isMove ? 'keeps the age' : 'starts a new age'}', () async {
          StorageBackend stack(String bucket) =>
              mover ? build(bucket) : _StampsWithoutMover(build(bucket));
          final cellar = Cellar.withBackends({
            'one': stack('one'),
            'two': stack('two'),
          }, defaultBucket: 'one');
          await cellar.open();
          try {
            await cellar.write('in/a', Uint8List.fromList([1]));
            final before = (await cellar.head('in/a'))!.agedFrom!;
            // Each bucket stamps by itself: only inside one is a second stamp
            // of the same clock step a later one.
            await clockReadsLaterThan(before);

            await call(cellar);

            final after =
                (await cellar.head('out/a') ??
                        await cellar.head('out/a', bucket: 'two'))!
                    .agedFrom!;
            expect(
              after,
              isMove
                  ? before
                  : predicate<DateTime>(
                      (t) => t.isAfter(before),
                      'is later than $before, the age of the source',
                    ),
            );
          } finally {
            await cellar.dispose();
          }
        }, timeout: t(40));
      }
    }

    if (hasMover) {
      test('movePrefix inside one bucket uses the mover, not a copy', () async {
        final spy = _MoverSpyBackend(build('one'));
        final cellar = Cellar.withBackends({'one': spy}, defaultBucket: 'one');
        await cellar.open();
        try {
          await cellar.write('in/a', Uint8List.fromList([1]));
          await cellar.write('in/b', Uint8List.fromList([2]));

          await cellar.movePrefix('in/', 'out/');

          expect(spy.moves, 2);
          expect(spy.copies, 0);
          expect(spy.deletes, 0);
          expect(await cellar.listKeys(''), ['out/a', 'out/b']);
        } finally {
          await cellar.dispose();
        }
      }, timeout: t(40));
    }
  });
}

/// A backend without a mover that keeps age stamps.
/// `copyPrefix` and `movePrefix` inside one bucket when a target key is also a
/// source key, over the stack [create] builds: refused with an `ArgumentError`
/// before anything changes, whatever order the store walks its keys in. A
/// prefix onto itself changes nothing and throws nothing.
void runBulkOverlapBattery(
  String label,
  StorageBackend Function(String bucket) create,
) {
  group('copyPrefix and movePrefix onto an overlapping prefix — $label', () {
    /// Runs [call] on a bucket that holds [keys], the i-th with the body `[i]`.
    /// Answers what it threw, the bodies left, and the changes announced.
    Future<(Object?, Map<String, int>, List<CellarChange>)> run(
      List<String> keys,
      Future<void> Function(Cellar cellar) call,
    ) async {
      final backend = create('one');
      final cellar = Cellar.withBackends({
        'one': backend,
      }, defaultBucket: 'one');
      await cellar.open();
      try {
        for (final (i, key) in keys.indexed) {
          await cellar.write(key, Uint8List.fromList([i]));
        }
        final changes = <CellarChange>[];
        final heard = cellar.changes.listen(changes.add);
        Object? thrown;
        try {
          await call(cellar);
        } catch (error) {
          thrown = error;
        }
        await heard.cancel();
        return (
          thrown,
          {
            for (final key in await cellar.listKeys(''))
              key: (await cellar.read(key)).single,
          },
          changes,
        );
      } finally {
        await cellar.dispose();
        await backend.dispose();
      }
    }

    for (final MapEntry(key: name, value: bulk)
        in <String, Future<void> Function(Cellar, String, String)>{
          'copyPrefix': (cellar, from, to) => cellar.copyPrefix(from, to),
          'movePrefix': (cellar, from, to) => cellar.movePrefix(from, to),
        }.entries) {
      for (final (from, to, keys) in [
        ('a/b/', 'a/', ['a/b/x', 'a/b/b/x']),
        ('a/', 'a/b/', ['a/x', 'a/b/x']),
        ('photo', 'photos/', ['photo1', 'photos/photo1', 'photos/1']),
        ('', 'a/', ['x', 'a/x']),
      ]) {
        test('$name("$from", "$to") is refused and changes nothing', () async {
          final (thrown, left, changes) = await run(
            keys,
            (cellar) => bulk(cellar, from, to),
          );
          expect(left, {for (final (i, key) in keys.indexed) key: i});
          expect(
            thrown,
            isA<ArgumentError>().having(
              (error) => '$error',
              'message',
              allOf(contains('"$from"'), contains(to)),
            ),
          );
          expect(changes, isEmpty);
        }, timeout: t(40));
      }

      test('$name of a prefix onto itself changes nothing', () async {
        final keys = ['a/x', 'a/b/x', 'c'];
        for (final prefix in ['a/', '']) {
          final (thrown, left, changes) = await run(
            keys,
            (cellar) => bulk(cellar, prefix, prefix),
          );
          expect(thrown, isNull, reason: 'prefix "$prefix"');
          expect(left, {for (final (i, key) in keys.indexed) key: i});
          expect(changes, isEmpty, reason: 'prefix "$prefix"');
        }
      }, timeout: t(40));

      test('$name to a prefix that begins with the other goes on where no '
          'target is a source', () async {
        final (thrown, left, _) = await run([
          'a/x',
          'a/y',
        ], (cellar) => bulk(cellar, 'a/', 'a/b/'));
        expect(thrown, isNull);
        expect(left, {
          if (name == 'copyPrefix') ...{'a/x': 0, 'a/y': 1},
          'a/b/x': 0,
          'a/b/y': 1,
        });
      }, timeout: t(40));
    }
  });
}

/// A backend without a mover over [inner], so that a move copies and deletes.
StorageBackend withoutMover(StorageBackend inner) => _StampsWithoutMover(inner);

class _StampsWithoutMover extends ForwardingBackend {
  _StampsWithoutMover(super.inner);

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: null,
    conditions: inner.capabilities.conditions,
    encryption: inner.capabilities.encryption,
    otherWriters: null,
    verifier: null,
    materializer: null,
    persistence: null,
    leftovers: null,
    ageStamps: inner.capabilities.ageStamps,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );
}

/// A backend without a mover that simulates a write to the key landing just
/// before the delete: the delete with `ifMatch` must then refuse.
class _WriteOnDeleteBackend extends ForwardingBackend {
  _WriteOnDeleteBackend(super.inner, this._replacement);

  final Uint8List _replacement;
  bool _done = false;

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    if (!_done) {
      _done = true;
      await inner.write(key, _replacement);
    }
    return inner.delete(key, ifMatch: ifMatch);
  }
}

/// A backend that fails its Nth write or streamed write, `failAt`.
class _FailNthWriteBackend extends ForwardingBackend {
  _FailNthWriteBackend(super.inner, {required this.failAt});

  final int failAt;
  int _writes = 0;

  void _count(String key) {
    _writes++;
    if (_writes == failAt) throw WriteError(key, cause: 'injected');
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) {
    _count(key);
    return super.write(key, bytes, options);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) {
    _count(key);
    return super.writeStream(key, byteStream, options);
  }
}

/// Replaces the object once, when the body stream is first listened to: the
/// write lands between the head that named the old version and the body read.
class _ReplaceOnListenBackend extends ForwardingBackend {
  _ReplaceOnListenBackend(
    super.inner,
    this._newBytes, {
    required this.contentType,
    required this.metadata,
  });

  final Uint8List _newBytes;
  final String contentType;
  final Map<String, String> metadata;
  bool _done = false;

  @override
  Stream<List<int>> readStream(String key) async* {
    if (!_done) {
      _done = true;
      await inner.write(
        key,
        _newBytes,
        WriteOptions(contentType: contentType, metadata: metadata),
      );
    }
    yield* inner.readStream(key);
  }
}

/// Replaces the object with a new version every time the body stream is
/// listened to, so the source keeps moving during a copy.
class _ReplaceOnEveryListenBackend extends ForwardingBackend {
  _ReplaceOnEveryListenBackend(super.inner);

  int _version = 0;

  @override
  Stream<List<int>> readStream(String key) async* {
    _version++;
    await inner.write(
      key,
      Uint8List.fromList([_version]),
      WriteOptions(metadata: {'v': '$_version'}),
    );
    yield* inner.readStream(key);
  }
}

/// Counts the calls movePrefix makes to a mover, a copy or a delete.
class _MoverSpyBackend extends ForwardingBackend {
  _MoverSpyBackend(super.inner);

  int moves = 0;
  int copies = 0;
  int deletes = 0;

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = _capabilitiesOf();

  BackendCapabilities _capabilitiesOf() {
    final innerCaps = inner.capabilities;
    final mover = innerCaps.mover;
    return BackendCapabilities(
      volumes: innerCaps.volumes,
      mover: mover == null ? null : _SpyMover(this, mover),
      storedBytes: innerCaps.storedBytes,
      conditions: innerCaps.conditions,
      encryption: innerCaps.encryption,
      otherWriters: innerCaps.otherWriters,
      verifier: innerCaps.verifier,
      materializer: innerCaps.materializer,
      persistence: innerCaps.persistence,
      leftovers: innerCaps.leftovers,
      ageStamps: innerCaps.ageStamps,
      clearer: null,
      keyLocks: null,
      storeAccess: null,
    );
  }

  @override
  Future<void> copy(String sourceKey, String destKey) {
    copies++;
    return super.copy(sourceKey, destKey);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) {
    deletes++;
    return super.delete(key, ifMatch: ifMatch);
  }
}

class _SpyMover implements ObjectMover {
  _SpyMover(this._owner, this._inner);

  final _MoverSpyBackend _owner;
  final ObjectMover _inner;

  @override
  Future<void> move(String sourceKey, String destKey) {
    _owner.moves++;
    return _inner.move(sourceKey, destKey);
  }
}
