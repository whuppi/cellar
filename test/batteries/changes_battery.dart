/// `Cellar.changes`: every mutation announces itself, with the key the
/// caller spelled and the bucket it resolved to — pure, runs on every
/// platform.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';

void runChangesBattery() {
  _emissions();
  _scoping();
  _touches();
  _closing();
}

/// Test helper: construct + open an in-memory Cellar in one await.
Future<Cellar> _build({
  Map<String, StorageBackend>? backends,
  String defaultBucket = 'default',
  String? keyPrefix,
}) async {
  final cellar = Cellar.withBackends(
    backends ?? {'default': InMemoryBackend()},
    defaultBucket: defaultBucket,
    keyPrefix: keyPrefix,
  );
  await cellar.open();
  return cellar;
}

/// Records everything a cellar announces, in order.
class _Recorder {
  _Recorder(Stream<CellarChange> stream) {
    _sub = stream.listen(events.add);
  }

  final List<CellarChange> events = [];
  late final StreamSubscription<CellarChange> _sub;

  /// The recorded events as `bucket key` / `bucket prefix*` strings.
  Future<List<String>> drain() async {
    await pumpEventQueue();
    return [
      for (final e in events)
        switch (e) {
          KeyChanged(:final bucket, :final key) => '$bucket $key',
          PrefixChanged(:final bucket, :final prefix) => '$bucket $prefix*',
        },
    ];
  }

  Future<void> stop() => _sub.cancel();
}

void _emissions() {
  group('Cellar.changes', () {
    test(
      'write announces the key, and the bytes are there on arrival',
      () async {
        final cellar = await _build();
        Future<Uint8List>? readBack;
        final sub = cellar.changes.listen((_) {
          readBack = cellar.read('photos/sunset');
        });

        await cellar.write('photos/sunset', Uint8List.fromList([1, 2, 3]));
        await pumpEventQueue();

        expect(await readBack, Uint8List.fromList([1, 2, 3]));
        await sub.cancel();
      },
    );

    test('write carries the resolved bucket and the caller key', () async {
      final cellar = await _build();
      final rec = _Recorder(cellar.changes);

      await cellar.write('a/b', Uint8List.fromList([1]));

      expect(await rec.drain(), ['default a/b']);
      await rec.stop();
    });

    test('write to a named bucket carries that bucket', () async {
      final cellar = await _build(
        backends: {'main': InMemoryBackend(), 'cache': InMemoryBackend()},
        defaultBucket: 'main',
      );
      final rec = _Recorder(cellar.changes);

      await cellar.write('k', Uint8List.fromList([1]), bucket: 'cache');

      expect(await rec.drain(), ['cache k']);
      await rec.stop();
    });

    test('writeStream announces the key', () async {
      final cellar = await _build();
      final rec = _Recorder(cellar.changes);

      await cellar.writeStream(
        'big',
        Stream<List<int>>.fromIterable([
          [1, 2],
          [3],
        ]),
      );

      expect(await rec.drain(), ['default big']);
      await rec.stop();
    });

    test('updateMetadata announces the key', () async {
      final cellar = await _build();
      await cellar.write('k', Uint8List.fromList([1]));
      final rec = _Recorder(cellar.changes);

      await cellar.updateMetadata('k', metadata: {'tag': 'x'});

      expect(await rec.drain(), ['default k']);
      await rec.stop();
    });

    test('patchMetadata announces the key', () async {
      final cellar = await _build();
      await cellar.write('k', Uint8List.fromList([1]));
      final rec = _Recorder(cellar.changes);

      await cellar.patchMetadata('k', set: {'tag': 'x'});

      expect(await rec.drain(), ['default k']);
      await rec.stop();
    });

    test('delete announces the key', () async {
      final cellar = await _build();
      await cellar.write('k', Uint8List.fromList([1]));
      final rec = _Recorder(cellar.changes);

      await cellar.delete('k');

      expect(await rec.drain(), ['default k']);
      await rec.stop();
    });

    test('copy announces the target only', () async {
      final cellar = await _build();
      await cellar.write('from', Uint8List.fromList([1]));
      final rec = _Recorder(cellar.changes);

      await cellar.copy('from', 'to');

      expect(await rec.drain(), ['default to']);
      await rec.stop();
    });

    test('move announces the source, then the target', () async {
      final cellar = await _build();
      await cellar.write('from', Uint8List.fromList([1]));
      final rec = _Recorder(cellar.changes);

      await cellar.move('from', 'to');

      expect(await rec.drain(), ['default from', 'default to']);
      await rec.stop();
    });

    test('a move onto its own key announces nothing', () async {
      final cellar = await _build();
      await cellar.write('k', Uint8List.fromList([1]));
      final rec = _Recorder(cellar.changes);

      await cellar.move('k', 'k');
      await cellar.moveAcrossBuckets(
        fromBucket: 'default',
        fromKey: 'k',
        toBucket: 'default',
        toKey: 'k',
      );

      expect(await rec.drain(), isEmpty);
      await rec.stop();
    });

    test('deletePrefix announces the prefix', () async {
      final cellar = await _build();
      await cellar.write('photos/a', Uint8List.fromList([1]));
      await cellar.write('photos/b', Uint8List.fromList([2]));
      final rec = _Recorder(cellar.changes);

      await cellar.deletePrefix('photos/');

      expect(await rec.drain(), ['default photos/*']);
      await rec.stop();
    });

    test(
      'copyAcrossBuckets announces the target key in the target bucket',
      () async {
        final cellar = await _build(
          backends: {'main': InMemoryBackend(), 'cache': InMemoryBackend()},
          defaultBucket: 'main',
        );
        await cellar.write('src', Uint8List.fromList([1]));
        final rec = _Recorder(cellar.changes);

        await cellar.copyAcrossBuckets(
          fromBucket: 'main',
          fromKey: 'src',
          toBucket: 'cache',
          toKey: 'dst',
        );

        expect(await rec.drain(), ['cache dst']);
        await rec.stop();
      },
    );

    test(
      'copyPrefixAcrossBuckets announces one target prefix, not one per key',
      () async {
        final cellar = await _build(
          backends: {'main': InMemoryBackend(), 'cache': InMemoryBackend()},
          defaultBucket: 'main',
        );
        await cellar.write('in/a', Uint8List.fromList([1]));
        await cellar.write('in/b', Uint8List.fromList([2]));
        final rec = _Recorder(cellar.changes);

        await cellar.copyPrefixAcrossBuckets(
          fromBucket: 'main',
          fromPrefix: 'in/',
          toBucket: 'cache',
          toPrefix: 'out/',
        );

        expect(await rec.drain(), ['cache out/*']);
        await rec.stop();
      },
    );

    test('moveAcrossBuckets announces the source, then the target', () async {
      final cellar = await _build(
        backends: {'main': InMemoryBackend(), 'cache': InMemoryBackend()},
        defaultBucket: 'main',
      );
      await cellar.write('src', Uint8List.fromList([1]));
      final rec = _Recorder(cellar.changes);

      await cellar.moveAcrossBuckets(
        fromBucket: 'main',
        fromKey: 'src',
        toBucket: 'cache',
        toKey: 'dst',
      );

      expect(await rec.drain(), ['main src', 'cache dst']);
      await rec.stop();
    });

    test('wipeBucket announces the whole bucket', () async {
      final cellar = await _build();
      await cellar.write('k', Uint8List.fromList([1]));
      final rec = _Recorder(cellar.changes);

      await cellar.wipeBucket('default');

      expect(await rec.drain(), ['default *']);
      await rec.stop();
    });

    test('moveBucket announces both buckets once, not once per key', () async {
      final cellar = await _build(
        backends: {'main': InMemoryBackend(), 'cache': InMemoryBackend()},
        defaultBucket: 'main',
      );
      await cellar.write('a', Uint8List.fromList([1]));
      await cellar.write('b', Uint8List.fromList([2]));
      final rec = _Recorder(cellar.changes);

      await cellar.moveBucket(fromBucket: 'main', toBucket: 'cache');

      expect(await rec.drain(), ['main *', 'cache *']);
      await rec.stop();
    });

    test('an eviction announces the victim, and only the victim', () async {
      final backend = InMemoryBackend();
      final cellar = Cellar.withBackends(
        {'cache': backend},
        defaultBucket: 'cache',
        lifecycles: {'cache': const Lifecycle(maxAge: Duration(days: 7))},
      );
      await cellar.open();
      await cellar.write('old', Uint8List.fromList([1]));
      await cellar.write('new', Uint8List.fromList([2]));
      // Force one item past the cutoff, the other fresh.
      final now = DateTime.now().toUtc();
      backend.setLastModified('old', now.subtract(const Duration(days: 30)));
      backend.setLastModified('new', now);
      final rec = _Recorder(cellar.changes);

      await cellar.runLifecycleNow();

      expect(await rec.drain(), ['cache old']);
      expect(await cellar.exists('new'), isTrue);
      await rec.stop();
    });

    test('a pass that evicts nothing announces nothing', () async {
      final cellar = Cellar.withBackends(
        {'cache': InMemoryBackend()},
        defaultBucket: 'cache',
        lifecycles: {'cache': const Lifecycle(maxAge: Duration(days: 7))},
      );
      await cellar.open();
      await cellar.write('fresh', Uint8List.fromList([1]));
      final rec = _Recorder(cellar.changes);

      await cellar.runLifecycleNow();

      expect(await rec.drain(), isEmpty);
      await rec.stop();
    });

    test('an eviction under keyPrefix announces the unprefixed key', () async {
      final backend = InMemoryBackend();
      final cellar = Cellar.withBackends(
        {'cache': backend},
        defaultBucket: 'cache',
        keyPrefix: 'user/u1',
        lifecycles: {'cache': const Lifecycle(maxAge: Duration(days: 7))},
      );
      await cellar.open();
      await cellar.write('notes/draft', Uint8List.fromList([1]));
      backend.setLastModified(
        'user/u1/notes/draft',
        DateTime.now().toUtc().subtract(const Duration(days: 30)),
      );
      final rec = _Recorder(cellar.changes);

      await cellar.runLifecycleNow();

      expect(await rec.drain(), ['cache notes/draft']);
      await rec.stop();
    });

    test('a read announces nothing', () async {
      final cellar = await _build();
      await cellar.write('k', Uint8List.fromList([1]));
      final rec = _Recorder(cellar.changes);

      await cellar.read('k');
      await cellar.head('k');
      await cellar.exists('k');
      await cellar.list('');
      await cellar.listKeys('');
      await cellar.totalSize('');
      await cellar.objectSize('k');

      expect(await rec.drain(), isEmpty);
      await rec.stop();
    });
  });
}

void _scoping() {
  group('Cellar.changes under keyPrefix', () {
    test('the key is the one the caller spelled, not the stored one', () async {
      final cellar = await _build(keyPrefix: 'user/u1');
      final rec = _Recorder(cellar.changes);

      await cellar.write('notes/draft', Uint8List.fromList([1]));
      await cellar.deletePrefix('notes/');

      expect(await rec.drain(), ['default notes/draft', 'default notes/*']);
      await rec.stop();
    });
  });
}

void _touches() {
  group('CellarChange.touches', () {
    test('KeyChanged matches its exact key in its bucket', () {
      const change = KeyChanged('main', 'photos/a');
      expect(change.touches('photos/a', bucket: 'main'), isTrue);
      expect(change.touches('photos/a', bucket: 'cache'), isFalse);
      expect(change.touches('photos/b', bucket: 'main'), isFalse);
      expect(change.touches('photos/', bucket: 'main'), isFalse);
    });

    test('PrefixChanged matches every key under it in its bucket', () {
      const change = PrefixChanged('main', 'photos/');
      expect(change.touches('photos/a', bucket: 'main'), isTrue);
      expect(change.touches('photos/', bucket: 'main'), isTrue);
      expect(change.touches('photos/a', bucket: 'cache'), isFalse);
      expect(change.touches('notes/a', bucket: 'main'), isFalse);
    });

    test('the empty prefix matches every key in its bucket', () {
      const change = PrefixChanged('main', '');
      expect(change.touches('anything', bucket: 'main'), isTrue);
      expect(change.touches('anything', bucket: 'cache'), isFalse);
    });
  });
}

void _closing() {
  group('Cellar.changes at close', () {
    test('the stream ends and nothing follows', () async {
      final cellar = await _build();
      var done = false;
      final events = <CellarChange>[];
      final sub = cellar.changes.listen(events.add, onDone: () => done = true);

      await cellar.write('k', Uint8List.fromList([1]));
      await cellar.close();
      await pumpEventQueue();

      expect(done, isTrue);
      expect(events, hasLength(1));
      await sub.cancel();
    });
  });
}
