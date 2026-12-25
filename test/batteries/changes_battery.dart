/// `Cellar.changes`: every mutation announces itself, with the key the
/// caller spelled and the bucket it resolved to — pure, runs on every
/// platform.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../harness/faulty_backend.dart';
import '../harness/in_memory_backend.dart';
import '../harness/step_log.dart';
import '../harness/timeouts.dart';

void runChangesBattery() {
  _emissions();
  _scoping();
  _touches();
  _closing();
  _failedCalls();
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
  _Recorder(this._cellar) {
    _sub = _cellar.changes.listen(events.add);
  }

  static const _barrierKey = 'recorder-barrier';

  final Cellar _cellar;
  final List<CellarChange> events = [];
  late final StreamSubscription<CellarChange> _sub;

  /// The recorded events as `bucket key` / `bucket prefix*` strings.
  Future<List<String>> drain() async {
    final seen = Completer<void>();
    final barrier = _cellar.changes.listen((change) {
      if (change is KeyChanged &&
          change.key == _barrierKey &&
          !seen.isCompleted) {
        seen.complete();
      }
    });
    await _cellar.write(_barrierKey, Uint8List(0));
    await seen.future.boundedStep(
      const Duration(seconds: 5),
      'the marker event arrives',
    );
    await barrier.cancel();
    final out = <String>[];
    for (final e in events) {
      if (e is KeyChanged && e.key == _barrierKey) continue;
      out.add(switch (e) {
        KeyChanged(:final bucket, :final key) => '$bucket $key',
        PrefixChanged(:final bucket, :final prefix) => '$bucket $prefix*',
      });
    }
    return out;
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
        final seen = Completer<void>();
        final sub = cellar.changes.listen((_) {
          readBack = cellar.read('photos/sunset');
          if (!seen.isCompleted) seen.complete();
        });

        await cellar.write('photos/sunset', Uint8List.fromList([1, 2, 3]));
        await seen.future.boundedStep(
          const Duration(seconds: 5),
          'the change event arrives',
        );

        expect(await readBack, Uint8List.fromList([1, 2, 3]));
        await sub.cancel();
      },
    );

    test('write carries the resolved bucket and the caller key', () async {
      final cellar = await _build();
      final rec = _Recorder(cellar);

      await cellar.write('a/b', Uint8List.fromList([1]));

      expect(await rec.drain(), ['default a/b']);
      await rec.stop();
    });

    test('write to a named bucket carries that bucket', () async {
      final cellar = await _build(
        backends: {'main': InMemoryBackend(), 'cache': InMemoryBackend()},
        defaultBucket: 'main',
      );
      final rec = _Recorder(cellar);

      await cellar.write('k', Uint8List.fromList([1]), bucket: 'cache');

      expect(await rec.drain(), ['cache k']);
      await rec.stop();
    });

    test('events arrive in the order their calls returned', () async {
      final cellar = await _build();
      final heard = <String>[];
      final sub = cellar.changes.listen((change) {
        heard.add(switch (change) {
          KeyChanged(:final key) => 'key:$key',
          PrefixChanged(:final prefix) => 'prefix:$prefix',
        });
      });
      await cellar.write('a', Uint8List.fromList([1]));
      await cellar.write('b', Uint8List.fromList([2]));
      await cellar.delete('a');
      await cellar.write('c', Uint8List.fromList([3]));
      await cellar.deletePrefix('d/');
      final seen = Completer<void>();
      final barrier = cellar.changes.listen((change) {
        if (change is KeyChanged &&
            change.key == 'barrier' &&
            !seen.isCompleted) {
          seen.complete();
        }
      });
      await cellar.write('barrier', Uint8List(0));
      await seen.future;
      await barrier.cancel();
      await sub.cancel();
      expect(heard, [
        'key:a',
        'key:b',
        'key:a',
        'key:c',
        'prefix:d/',
        'key:barrier',
      ]);
    });

    test('writeStream announces the key', () async {
      final cellar = await _build();
      final rec = _Recorder(cellar);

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

    test('replaceMetadata announces the key', () async {
      final cellar = await _build();
      await cellar.write('k', Uint8List.fromList([1]));
      final rec = _Recorder(cellar);

      await cellar.replaceMetadata('k', metadata: {'tag': 'x'});

      expect(await rec.drain(), ['default k']);
      await rec.stop();
    });

    test('patchMetadata announces the key', () async {
      final cellar = await _build();
      await cellar.write('k', Uint8List.fromList([1]));
      final rec = _Recorder(cellar);

      await cellar.patchMetadata('k', set: {'tag': 'x'});

      expect(await rec.drain(), ['default k']);
      await rec.stop();
    });

    test('delete announces the key', () async {
      final cellar = await _build();
      await cellar.write('k', Uint8List.fromList([1]));
      final rec = _Recorder(cellar);

      await cellar.delete('k');

      expect(await rec.drain(), ['default k']);
      await rec.stop();
    });

    test('copy announces the target only', () async {
      final cellar = await _build();
      await cellar.write('from', Uint8List.fromList([1]));
      final rec = _Recorder(cellar);

      await cellar.copy('from', 'to');

      expect(await rec.drain(), ['default to']);
      await rec.stop();
    });

    test('move announces the source, then the target', () async {
      final cellar = await _build();
      await cellar.write('from', Uint8List.fromList([1]));
      final rec = _Recorder(cellar);

      await cellar.move('from', 'to');

      expect(await rec.drain(), ['default from', 'default to']);
      await rec.stop();
    });

    test('a move onto its own key announces nothing', () async {
      final cellar = await _build();
      await cellar.write('k', Uint8List.fromList([1]));
      final rec = _Recorder(cellar);

      await cellar.move('k', 'k');
      await cellar.move('k', 'k', bucket: 'default', toBucket: 'default');

      expect(await rec.drain(), isEmpty);
      await rec.stop();
    });

    test('deletePrefix announces the prefix', () async {
      final cellar = await _build();
      await cellar.write('photos/a', Uint8List.fromList([1]));
      await cellar.write('photos/b', Uint8List.fromList([2]));
      final rec = _Recorder(cellar);

      await cellar.deletePrefix('photos/');

      expect(await rec.drain(), ['default photos/*']);
      await rec.stop();
    });

    test(
      'copy with toBucket announces the target key in the target bucket',
      () async {
        final cellar = await _build(
          backends: {'main': InMemoryBackend(), 'cache': InMemoryBackend()},
          defaultBucket: 'main',
        );
        await cellar.write('src', Uint8List.fromList([1]));
        final rec = _Recorder(cellar);

        await cellar.copy('src', 'dst', bucket: 'main', toBucket: 'cache');

        expect(await rec.drain(), ['cache dst']);
        await rec.stop();
      },
    );

    test('copyPrefix announces one target prefix, not one per key', () async {
      final cellar = await _build(
        backends: {'main': InMemoryBackend(), 'cache': InMemoryBackend()},
        defaultBucket: 'main',
      );
      await cellar.write('in/a', Uint8List.fromList([1]));
      await cellar.write('in/b', Uint8List.fromList([2]));
      final rec = _Recorder(cellar);

      await cellar.copyPrefix('in/', 'out/', bucket: 'main', toBucket: 'cache');

      expect(await rec.drain(), ['cache out/*']);
      await rec.stop();
    });

    test('move with toBucket announces the source, then the target', () async {
      final cellar = await _build(
        backends: {'main': InMemoryBackend(), 'cache': InMemoryBackend()},
        defaultBucket: 'main',
      );
      await cellar.write('src', Uint8List.fromList([1]));
      final rec = _Recorder(cellar);

      await cellar.move('src', 'dst', bucket: 'main', toBucket: 'cache');

      expect(await rec.drain(), ['main src', 'cache dst']);
      await rec.stop();
    });

    test('clearBucket announces the whole bucket', () async {
      final cellar = await _build();
      await cellar.write('k', Uint8List.fromList([1]));
      final rec = _Recorder(cellar);

      await cellar.clearBucket('default');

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
      final rec = _Recorder(cellar);

      await cellar.moveBucket(fromBucket: 'main', toBucket: 'cache');

      expect(await rec.drain(), ['main *', 'cache *']);
      await rec.stop();
    });

    test('an eviction announces the victim, and only the victim', () async {
      final backend = InMemoryBackend();
      Cellar open0() => Cellar.withBackends(
        {'cache': backend},
        defaultBucket: 'cache',
        lifecycles: {'cache': const Lifecycle(maxAge: Duration(days: 7))},
      );
      // The first run saves the stamp; the second run's open pass ages against
      // it (P1), so its eviction is announced on the second cellar's stream.
      final first = open0();
      await first.open();
      await first.write('old', Uint8List.fromList([1]));
      await first.write('new', Uint8List.fromList([2]));
      await first.dispose();
      // Force one item past the cutoff, the other fresh.
      final now = DateTime.now().toUtc();
      backend.setLastModified('old', now.subtract(const Duration(days: 30)));
      backend.setLastModified('new', now);
      final cellar = open0();
      final rec = _Recorder(cellar);
      await cellar.open();
      await cellar.runLifecycle();

      expect(await rec.drain(), ['cache old']);
      expect(await cellar.exists('new'), isTrue);
      await rec.stop();
      await cellar.dispose();
    });

    test('a pass that evicts nothing announces nothing', () async {
      final cellar = Cellar.withBackends(
        {'cache': InMemoryBackend()},
        defaultBucket: 'cache',
        lifecycles: {'cache': const Lifecycle(maxAge: Duration(days: 7))},
      );
      await cellar.open();
      await cellar.write('fresh', Uint8List.fromList([1]));
      final rec = _Recorder(cellar);

      await cellar.runLifecycle();

      expect(await rec.drain(), isEmpty);
      await rec.stop();
    });

    test('an eviction under keyPrefix announces the unprefixed key', () async {
      final backend = InMemoryBackend();
      Cellar open0() => Cellar.withBackends(
        {'cache': backend},
        defaultBucket: 'cache',
        keyPrefix: 'user/u1',
        lifecycles: {'cache': const Lifecycle(maxAge: Duration(days: 7))},
      );
      // The first run saves the stamp; the second run ages against it (P1).
      final first = open0();
      await first.open();
      await first.write('notes/draft', Uint8List.fromList([1]));
      await first.dispose();
      backend.setLastModified(
        'user/u1/notes/draft',
        DateTime.now().toUtc().subtract(const Duration(days: 30)),
      );
      final cellar = open0();
      final rec = _Recorder(cellar);
      await cellar.open();
      await cellar.runLifecycle();

      expect(await rec.drain(), ['cache notes/draft']);
      await rec.stop();
      await cellar.dispose();
    });

    test('a read announces nothing', () async {
      final cellar = await _build();
      await cellar.write('k', Uint8List.fromList([1]));
      final rec = _Recorder(cellar);

      await cellar.read('k');
      await cellar.head('k');
      await cellar.exists('k');
      await cellar.list('');
      await cellar.listKeys('');
      await cellar.storedBytes(prefix: '');

      expect(await rec.drain(), isEmpty);
      await rec.stop();
    });
  });
}

void _scoping() {
  group('Cellar.changes under keyPrefix', () {
    test('the key is the one the caller spelled, not the stored one', () async {
      final cellar = await _build(keyPrefix: 'user/u1');
      final rec = _Recorder(cellar);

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
    test('dispose completes with a paused listener', () async {
      final cellar = await _build();
      final sub = cellar.changes.listen((_) {});
      addTearDown(sub.cancel);
      sub.pause();
      await cellar.dispose().boundedStep(
        const Duration(seconds: 2),
        'dispose ends',
      );
    }, timeout: t(10));

    test('the stream ends and nothing follows', () async {
      final cellar = await _build();
      final done = Completer<void>();
      final events = <CellarChange>[];
      final sub = cellar.changes.listen(events.add, onDone: done.complete);

      await cellar.write('k', Uint8List.fromList([1]));
      await cellar.dispose();
      await done.future.boundedStep(
        const Duration(seconds: 2),
        'the done event',
      );

      expect(events, hasLength(1));
      await sub.cancel();
    });
  });
}

void _failedCalls() {
  group('Cellar.changes after a call that fails', () {
    test(
      'a write that commits and then throws announces its key once',
      () async {
        final cellar = await _build(
          backends: {'default': _LosesReplyOn(InMemoryBackend(), 'lost')},
        );
        final recorder = _Recorder(cellar);
        await expectLater(
          cellar.write('lost', Uint8List.fromList([1])),
          throwsA(isA<WriteError>()),
        );
        expect(await recorder.drain(), ['default lost']);
        await recorder.stop();
        await cellar.dispose();
      },
    );

    test('a write whose condition fails announces nothing', () async {
      final cellar = await _build();
      final recorder = _Recorder(cellar);
      await expectLater(
        cellar.write('k', Uint8List.fromList([1]), ifMatch: 'no-such-etag'),
        throwsA(isA<PreconditionFailedError>()),
      );
      expect(await recorder.drain(), isEmpty);
      await recorder.stop();
      await cellar.dispose();
    });

    test(
      'a movePrefix that fails at its third key announces each side once',
      () async {
        final cellar = await _build(
          backends: {
            'one': InMemoryBackend(),
            'two': FaultyBackend(InMemoryBackend())..failWriteAt(3),
          },
          defaultBucket: 'one',
        );
        for (final key in ['p/a', 'p/b', 'p/c']) {
          await cellar.write(key, Uint8List.fromList([1]));
        }
        final recorder = _Recorder(cellar);
        await expectLater(
          cellar.movePrefix('p/', 'q/', bucket: 'one', toBucket: 'two'),
          throwsA(isA<WriteError>()),
        );
        expect(await recorder.drain(), ['one p/*', 'two q/*']);
        await recorder.stop();
        await cellar.dispose();
      },
    );
  });
}

/// A store that keeps every write of [_key], then fails its reply to the
/// caller, as a store whose connection drops after the commit does.
final class _LosesReplyOn extends ForwardingBackend {
  _LosesReplyOn(super.inner, this._key);

  final String _key;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    await inner.write(key, bytes, options);
    if (key == _key) throw WriteError(key);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    await inner.writeStream(key, byteStream, options);
    if (key == _key) throw WriteError(key);
  }
}
