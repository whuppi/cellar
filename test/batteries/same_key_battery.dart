import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

import '../harness/atomic_backend.dart';
import '../harness/faulty_backend.dart';
import '../harness/hold.dart';
import '../harness/in_memory_backend.dart';

/// A stack under test, and what the battery needs to look behind it.
typedef SameKeyStack = ({
  StorageBackend backend,

  /// Run after each scenario, once every reader has finished: throws a test
  /// failure when the stack kept anything it should have released (chunk
  /// records no manifest names, a write temp, a per-key entry).
  Future<void> Function() checkResidue,

  /// Holds the next `updateMetadata` that reaches the stack's inner backend
  /// until the hold is released. Only a stack whose streamed write ends with
  /// an `updateMetadata` offers it. `arrivals` counts the `updateMetadata`
  /// calls made since, the held one included.
  ({Hold hold, int Function() arrivals}) Function()? holdNextUpdateMetadata,

  /// Holds the next `readRange` that reaches the stack's inner backend.
  Hold Function()? holdNextRangeRead,

  /// Holds the next prefix delete that reaches the part of the stack that
  /// does the removing, after the layer above has taken what it takes.
  Hold Function()? holdNextDeletePrefix,
});

const _bound = Duration(seconds: 10);
const _testTimeout = Timeout(Duration(seconds: 30));

Uint8List _pattern(int length, int salt) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) (i * 7 + salt) % 251]);

/// A streamed write the test feeds by hand.
final class _Streamed {
  _Streamed(
    StorageBackend backend,
    String key,
    this.bytes, {
    required String type,
    required Map<String, String> metadata,
    required this.reportsProgress,
  }) {
    outcome = backend
        .writeStream(
          key,
          _controller.stream,
          WriteOptions(
            contentType: type,
            metadata: metadata,
            onProgress: (done, _) {
              _seen = done;
              final wake = _wake;
              if (wake != null && !wake.isCompleted) wake.complete();
            },
          ),
        )
        .then<Object?>((_) => null, onError: (Object error) => error);
  }

  final Uint8List bytes;
  final bool reportsProgress;
  final StreamController<List<int>> _controller = StreamController();
  late final Future<Object?> outcome;
  int _seen = 0;
  Completer<void>? _wake;

  int get _half => bytes.length ~/ 2;
  bool _firstHalfSent = false;

  /// Sends the first half and returns once the writer has taken it in.
  Future<void> feedFirstHalf() async {
    _firstHalfSent = true;
    _controller.add(bytes.sublist(0, _half));
    if (!reportsProgress) {
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      return;
    }
    while (_seen < _half) {
      _wake = Completer<void>();
      await _wake!.future.timeout(_bound);
    }
  }

  /// Sends what is left (all of it when no half was sent) and ends the
  /// stream. Returns the error the write ended with, or null.
  Future<Object?> finish() => finishLater().timeout(_bound);

  /// Sends what is left and ends the stream, and returns the future of the
  /// write's outcome: for a write that cannot end yet.
  Future<Object?> finishLater() {
    _controller.add(bytes.sublist(_firstHalfSent ? _half : 0));
    unawaited(_controller.close());
    return outcome;
  }
}

/// What a key reads as, in one piece.
Future<void> _expectObject(
  StorageBackend backend,
  String key,
  Uint8List bytes, {
  required String type,
  required Map<String, String> metadata,
}) async {
  final info = await backend.head(key);
  expect(info, isNotNull, reason: 'the key holds an object');
  expect(info!.size, bytes.length, reason: 'head names the size of the bytes');
  expect(info.contentType, type);
  expect(info.metadata, metadata);
  expect(await backend.read(key), bytes);
}

/// The reads of one key while it is overwritten, deleted or removed by a
/// prefix, the writes of one key while another write is filling, and the
/// state a layer keeps per key.
///
/// [serialisesStreams] is true for a stack that holds a key from the start of
/// a streamed write to its end (the encrypted layer), where a second streamed
/// write of the key waits for the first one's stream to finish: the scenarios
/// then never await the second writer before the first has finished, and the
/// writer started later wins. [reportsProgress] is false for a backend whose
/// `writeStream` does not call `onProgress`. [holdsMetadataStep],
/// [holdsRangeRead] and [holdsPrefixDelete] are true for a stack that offers
/// `SameKeyStack.holdNextUpdateMetadata`, `holdNextRangeRead` and
/// `holdNextDeletePrefix`; [encrypts] is true for a stack whose objects are
/// encrypted by default, where a range read is also tried on a plaintext one.
void runSameKeyBattery(
  String label,
  FutureOr<SameKeyStack> Function() create, {
  required bool serialisesStreams,
  bool reportsProgress = true,
  bool holdsMetadataStep = false,
  bool holdsRangeRead = false,
  bool holdsPrefixDelete = false,
  bool encrypts = false,
}) {
  group('same key at once: $label', () {
    const key = 'photos/one';
    final older = _pattern(300, 3);
    final newer = _pattern(500, 11);
    late SameKeyStack stack;
    late StorageBackend backend;

    setUp(() async {
      stack = await create();
      backend = stack.backend;
    });

    tearDown(() async {
      await stack.checkResidue();
    });

    _Streamed streamed(Uint8List bytes, String tag) => _Streamed(
      backend,
      key,
      bytes,
      type: 'type/$tag',
      metadata: {'writer': tag},
      reportsProgress: reportsProgress,
    );

    Future<void> writeWhole(Uint8List bytes, String tag) => backend.write(
      key,
      bytes,
      WriteOptions(contentType: 'type/$tag', metadata: {'writer': tag}),
    );

    Future<void> expectWriter(Uint8List bytes, String tag) => _expectObject(
      backend,
      key,
      bytes,
      type: 'type/$tag',
      metadata: {'writer': tag},
    );

    group('writes', () {
      test(
        'a streamed write that commits last wins whole over a buffered one',
        () async {
          final a = streamed(older, 'a');
          await a.feedFirstHalf();
          if (serialisesStreams) {
            // The buffered write asks for the key while A holds it: it
            // commits after A.
            final b = writeWhole(newer, 'b');
            expect(await a.finish(), isNull);
            await b.timeout(_bound);
            await expectWriter(newer, 'b');
          } else {
            await writeWhole(newer, 'b');
            expect(await a.finish(), isNull);
            await expectWriter(older, 'a');
          }
        },
        timeout: _testTimeout,
      );

      test(
        'a streamed write that commits last wins whole over a streamed one',
        () async {
          final a = streamed(older, 'a');
          final b = streamed(newer, 'b');
          await a.feedFirstHalf();
          if (serialisesStreams) {
            // B waits for A's stream to end, so B is fed only afterwards.
            expect(await a.finish(), isNull);
            await b.feedFirstHalf();
            expect(await b.finish(), isNull);
            await expectWriter(newer, 'b');
          } else {
            await b.feedFirstHalf();
            expect(await b.finish(), isNull);
            expect(await a.finish(), isNull);
            await expectWriter(older, 'a');
          }
        },
        timeout: _testTimeout,
      );

      test(
        'the streamed write that commits last wins, whoever started first',
        () async {
          final a = streamed(older, 'a');
          final b = streamed(newer, 'b');
          await a.feedFirstHalf();
          if (serialisesStreams) {
            expect(await a.finish(), isNull);
            expect(await b.finish(), isNull);
          } else {
            await b.feedFirstHalf();
            expect(await a.finish(), isNull);
            expect(await b.finish(), isNull);
          }
          await expectWriter(newer, 'b');
        },
        timeout: _testTimeout,
      );

      test('three writers in turn leave the one that commits last', () async {
        final a = streamed(older, 'a');
        final b = streamed(newer, 'b');
        final c = _pattern(200, 29);
        await a.feedFirstHalf();
        if (serialisesStreams) {
          final cDone = writeWhole(c, 'c');
          expect(await a.finish(), isNull);
          expect(await b.finish(), isNull);
          await cDone.timeout(_bound);
          await expectWriter(c, 'c');
        } else {
          await b.feedFirstHalf();
          await writeWhole(c, 'c');
          expect(await b.finish(), isNull);
          expect(await a.finish(), isNull);
          await expectWriter(older, 'a');
        }
      }, timeout: _testTimeout);

      test(
        'eight buffered writes started together leave one writer whole',
        () async {
          final random = Random(7);
          final sizes = [1, 63, 64, 65, 127, 128, 300, 410];
          for (var round = 0; round < 20; round++) {
            sizes.shuffle(random);
            final writes = [
              for (var i = 0; i < sizes.length; i++)
                (
                  bytes: _pattern(sizes[i], i * 5 + round),
                  type: 'type/$i',
                  metadata: {'writer': '$i', 'size': '${sizes[i]}'},
                ),
            ];
            await Future.wait([
              for (final w in writes)
                backend.write(
                  key,
                  w.bytes,
                  WriteOptions(contentType: w.type, metadata: w.metadata),
                ),
            ]).timeout(_bound);
            final info = (await backend.head(key))!;
            final winner = writes.singleWhere(
              (w) => w.type == info.contentType,
            );
            await _expectObject(
              backend,
              key,
              winner.bytes,
              type: winner.type,
              metadata: winner.metadata,
            );
          }
        },
        timeout: _testTimeout,
      );
    });

    group('reads', () {
      Future<
        ({
          Future<({Uint8List bytes, Object? error})> result,
          Future<void> paused,
          void Function() resume,
        })
      >
      pausedRead() async {
        final first = Completer<void>();
        final done = Completer<void>();
        final got = BytesBuilder();
        Object? error;
        late StreamSubscription<List<int>> sub;
        sub = backend
            .readStream(key)
            .listen(
              (chunk) {
                got.add(chunk);
                if (!first.isCompleted) {
                  sub.pause();
                  first.complete();
                }
              },
              onError: (Object e) => error = e,
              onDone: () {
                done.complete();
                unawaited(sub.cancel());
              },
            );
        return (
          result: done.future.then(
            (_) => (bytes: got.takeBytes(), error: error),
          ),
          paused: first.future,
          resume: sub.resume,
        );
      }

      test('a read that has started finishes on the object it started on when '
          'the key is overwritten', () async {
        await writeWhole(older, 'a');
        final read = await pausedRead();
        await read.paused.timeout(_bound);
        await writeWhole(newer, 'b');
        read.resume();
        final result = await read.result.timeout(_bound);
        expect(result.error, isNull);
        expect(result.bytes, older);
        await expectWriter(newer, 'b');
      }, timeout: _testTimeout);

      test('a read that has started finishes on the object it started on when '
          'the key is deleted', () async {
        await writeWhole(older, 'a');
        final read = await pausedRead();
        await read.paused.timeout(_bound);
        await backend.delete(key);
        read.resume();
        final result = await read.result.timeout(_bound);
        expect(result.error, isNull);
        expect(result.bytes, older);
        expect(await backend.exists(key), isFalse);
      }, timeout: _testTimeout);

      test('a read that has started never meets a missing chunk when a prefix '
          'that covers the key is deleted', () async {
        await writeWhole(older, 'a');
        final read = await pausedRead();
        await read.paused.timeout(_bound);
        await backend.deletePrefix('photos/');
        read.resume();
        final result = await read.result.timeout(_bound);
        if (result.error == null) {
          expect(result.bytes, older, reason: 'a whole object or an error');
        } else {
          expect(result.error, isA<FileNotFoundError>());
        }
        expect(await backend.exists(key), isFalse);
      }, timeout: _testTimeout);

      test('a read and a range read issued before an overwrite completes give '
          'one whole object', () async {
        await writeWhole(older, 'a');
        final whole = backend
            .read(key)
            .then<Object>((v) => v, onError: (Object e) => e);
        final range = backend
            .readRange(key, start: 10, length: 200)
            .then<Object>((v) => v, onError: (Object e) => e);
        await writeWhole(newer, 'b');
        expect(
          await whole.timeout(_bound),
          anyOf(equals(older), equals(newer)),
        );
        expect(
          await range.timeout(_bound),
          anyOf(equals(older.sublist(10, 210)), equals(newer.sublist(10, 210))),
        );
        await expectWriter(newer, 'b');
      }, timeout: _testTimeout);
    });

    group('deletes while a write is filling', () {
      test(
        'a delete that completes while a write fills leaves the write whole',
        () async {
          await writeWhole(older, 'a');
          final w = streamed(newer, 'b');
          await w.feedFirstHalf();
          if (serialisesStreams) {
            // The delete asks for the key while the write holds it: it runs
            // after the write.
            final deleted = backend.delete(key);
            expect(await w.finish(), isNull);
            await deleted.timeout(_bound);
            expect(await backend.exists(key), isFalse);
          } else {
            await backend.delete(key);
            expect(await w.finish(), isNull);
            await expectWriter(newer, 'b');
          }
        },
        timeout: _testTimeout,
      );

      test('a prefix delete that completes while a write fills leaves no '
          'object or a whole one', () async {
        final w = streamed(newer, 'b');
        await w.feedFirstHalf();
        await backend.deletePrefix('photos/');
        final error = await w.finish();
        expect(error, anyOf(isNull, isA<WriteError>()));
        if (await backend.head(key) == null) {
          await expectLater(
            backend.read(key),
            throwsA(isA<FileNotFoundError>()),
          );
        } else {
          await expectWriter(newer, 'b');
        }
        await backend.write(key, older, const WriteOptions());
        expect(await backend.read(key), older);
      }, timeout: _testTimeout);
    });

    if (holdsMetadataStep) {
      test('two streamed writes of different lengths leave a size that is the '
          'length of what a read returns', () async {
        final held = stack.holdNextUpdateMetadata!();
        final a = streamed(older, 'a');
        await a.feedFirstHalf();
        final aEnded = a.finishLater();
        await held.hold.reached.timeout(_bound);
        // A has stored its bytes and waits to record its size.
        final b = streamed(newer, 'b');
        final bEnded = b.finishLater();
        // A stack that does not hold the key lets B record its size now, and
        // the wait ends as soon as it has; a stack that holds it never does,
        // and the wait runs out.
        for (var i = 0; i < 80 && held.arrivals() < 2; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
        held.hold.release();
        expect(await aEnded.timeout(_bound), isNull);
        expect(await bEnded.timeout(_bound), isNull);
        await expectWriter(newer, 'b');
      }, timeout: _testTimeout);

      test('a buffered write asked for between the two steps of a streamed '
          'write commits after them, whole', () async {
        final held = stack.holdNextUpdateMetadata!();
        final a = streamed(older, 'a');
        await a.feedFirstHalf();
        final aEnded = a.finishLater();
        await held.hold.reached.timeout(_bound);
        var bufferedDone = false;
        final buffered = writeWhole(
          newer,
          'b',
        ).then((_) => bufferedDone = true);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(
          bufferedDone,
          isFalse,
          reason: 'the buffered write waits for the streamed one',
        );
        held.hold.release();
        expect(await aEnded.timeout(_bound), isNull);
        await buffered.timeout(_bound);
        await expectWriter(newer, 'b');
      }, timeout: _testTimeout);

      test('a prefix delete between the two steps of a streamed write leaves '
          'a write that completes and a key that does not exist', () async {
        final held = stack.holdNextUpdateMetadata!();
        final a = streamed(older, 'a');
        await a.feedFirstHalf();
        final aEnded = a.finishLater();
        await held.hold.reached.timeout(_bound);
        await backend.deletePrefix('photos/');
        held.hold.release();
        expect(await aEnded.timeout(_bound), isNull);
        expect(await backend.exists(key), isFalse);
      }, timeout: _testTimeout);
    }

    if (holdsRangeRead) {
      for (final plaintext in [false, if (encrypts) true]) {
        test(
          'a range read of ${plaintext ? 'a plaintext' : 'an'} object whose '
          'key is overwritten while it reads gives one whole range',
          () async {
            await backend.write(
              key,
              older,
              WriteOptions(
                contentType: 'type/a',
                metadata: const {'writer': 'a'},
                encrypt: plaintext ? false : null,
              ),
            );
            final held = stack.holdNextRangeRead!();
            final range = backend
                .readRange(key, start: 10, length: 200)
                .then<Object>((v) => v, onError: (Object e) => e);
            await held.reached.timeout(_bound);
            await writeWhole(newer, 'b');
            held.release();
            expect(
              await range.timeout(_bound),
              anyOf(
                equals(older.sublist(10, 210)),
                equals(newer.sublist(10, 210)),
              ),
              reason: 'one whole range, never an error and never a mix',
            );
          },
          timeout: _testTimeout,
        );
      }
    }

    if (holdsPrefixDelete) {
      test('a buffered write asked for while a prefix delete is half done '
          'commits after it, whole', () async {
        await writeWhole(older, 'a');
        final held = stack.holdNextDeletePrefix!();
        final deleted = backend.deletePrefix('photos/');
        await held.reached.timeout(_bound);
        var written = false;
        final write = writeWhole(newer, 'b').then((_) => written = true);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(written, isFalse, reason: 'the write waits for the delete');
        held.release();
        await deleted.timeout(_bound);
        await write.timeout(_bound);
        await expectWriter(newer, 'b');
      }, timeout: _testTimeout);

      test('a streamed write that starts while a prefix delete is half done '
          'completes after it, whole', () async {
        await backend.write('photos/seed', older);
        final held = stack.holdNextDeletePrefix!();
        final deleted = backend.deletePrefix('photos/');
        await held.reached.timeout(_bound);
        final a = streamed(newer, 'b');
        final ended = a.finishLater();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        held.release();
        await deleted.timeout(_bound);
        expect(await ended.timeout(_bound), isNull);
        await expectWriter(newer, 'b');
      }, timeout: _testTimeout);

      test('a copy onto a key under a prefix whose delete is half done '
          'completes after it, whole', () async {
        await backend.write(
          'other/source',
          older,
          const WriteOptions(contentType: 'type/a', metadata: {'writer': 'a'}),
        );
        await backend.write('photos/seed', older);
        final held = stack.holdNextDeletePrefix!();
        final deleted = backend.deletePrefix('photos/');
        await held.reached.timeout(_bound);
        final copied = backend
            .copy('other/source', key)
            .then<Object?>((_) => null, onError: (Object e) => e);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        held.release();
        await deleted.timeout(_bound);
        expect(await copied.timeout(_bound), isNull);
        await expectWriter(older, 'a');
      }, timeout: _testTimeout);

      test('a streamed write that asks to commit while a prefix delete is '
          'half done is cancelled or lands whole after it', () async {
        final a = streamed(newer, 'b');
        await a.feedFirstHalf();
        final held = stack.holdNextDeletePrefix!();
        final deleted = backend.deletePrefix('photos/');
        await held.reached.timeout(_bound);
        final ended = a.finishLater();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        held.release();
        await deleted.timeout(_bound);
        expect(await ended.timeout(_bound), anyOf(isNull, isA<WriteError>()));
        if (await backend.head(key) == null) {
          await expectLater(
            backend.read(key),
            throwsA(isA<FileNotFoundError>()),
          );
        } else {
          await expectWriter(newer, 'b');
        }
      }, timeout: _testTimeout);
    }
  });
}

/// The check a chunk stack runs after each scenario: the backing holds the
/// manifest of each object that exists and the chunks it names, and nothing
/// else, and the layer keeps no entry for a key.
Future<void> Function() chunkResidueCheck(
  ChunkedBackend chunked,
  Future<List<String>> Function() records,
) => () async {
  await chunked.settled();
  final expected = <String>{};
  for (final info in await chunked.list('')) {
    final manifest = (await chunked.manifestFor(info.key))!;
    expected.add('${info.key}${ChunkedBackend.manifestSuffix}');
    for (var i = 0; i < manifest.chunkCount; i++) {
      expected.add(chunked.chunkKeyFor(info.key, manifest.generation, i));
    }
  }
  expect(
    (await records()).toSet(),
    expected,
    reason: 'the backing holds what the manifests name and nothing else',
  );
  expect(chunked.keyStateIsEmpty, isTrue);
};

/// What the chunk layer does with a copy or a move whose source is
/// overwritten while the copy reads it.
void runSameKeyChunkBattery(String label, {required bool atomic}) {
  group('same key at once, copy and move: $label', () {
    const key = 'doc';
    final older = _pattern(300, 3);
    final newer = _pattern(500, 11);
    late FaultyBackend backing;
    late ChunkedBackend chunked;

    setUp(() {
      final memory = InMemoryBackend();
      backing = atomic ? AtomicBackend(memory) : FaultyBackend(memory);
      chunked = ChunkedBackend(backing: backing, chunkSize: 64);
    });

    test('copy of a key overwritten while its chunks are read gives the '
        'destination one whole object', () async {
      await chunked.write(key, older);
      final hold = backing.holdNextRead((record) => record.endsWith('__c2'));
      final op = chunked.copy(key, 'dest');
      await hold.reached.timeout(_bound);
      await chunked.write(key, newer);
      hold.release();
      await op.timeout(_bound);
      expect(
        await chunked.read('dest'),
        anyOf(equals(older), equals(newer)),
        reason: 'one whole object, never a mix or a corrupted one',
      );
    }, timeout: _testTimeout);

    if (atomic) {
      test(
        'a write of the source asked for while a move copies it commits after '
        'the move',
        () async {
          await chunked.write(key, older);
          final hold = backing.holdNextRead(
            (record) => record.endsWith('__c2'),
          );
          final move = chunked.capabilities.move!.move(key, 'dest');
          await hold.reached.timeout(_bound);
          var written = false;
          final write = chunked.write(key, newer).then((_) => written = true);
          await Future<void>.delayed(const Duration(milliseconds: 100));
          expect(written, isFalse, reason: 'the move holds its source');
          hold.release();
          await move.timeout(_bound);
          await write.timeout(_bound);
          expect(await chunked.read('dest'), older);
          expect(await chunked.read(key), newer);
        },
        timeout: _testTimeout,
      );
    }
  });
}
