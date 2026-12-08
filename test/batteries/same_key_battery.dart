import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/testing/contract_check.dart';
import 'package:cellar/src/testing/same_key_conformance.dart';
import 'package:test/test.dart';

import '../harness/atomic_backend.dart';
import '../harness/faulty_backend.dart';
import '../harness/hold.dart';
import '../harness/in_memory_backend.dart';
import '../harness/timeouts.dart';

/// A stack under test, and what the battery needs to look behind it: the hooks
/// that hold a call open inside the stack describe cellar's own layers, so
/// they stay here and not in `SameKeyConformance`.
typedef InstrumentedSameKeyStack = ({
  StorageBackend backend,

  /// Run after each scenario, once every reader has finished: throws a test
  /// failure when the stack kept anything it should have released (chunk
  /// records no manifest names, a write temp, a per-key entry).
  Future<void> Function() checkResidue,

  /// Holds the next `writeStream` that reaches the stack's inner backend open
  /// after the inner backend has stored the object, until the hold is
  /// released. `arrivals` counts the `writeStream` calls made since, the held
  /// one included.
  ({Hold hold, int Function() arrivals}) Function()? holdNextWriteStreamEnd,

  /// Holds the next `readRange` that reaches the stack's inner backend.
  Hold Function()? holdNextRangeRead,

  /// Holds the next prefix delete that reaches the part of the stack that
  /// does the removing, after the layer above has taken what it takes.
  Hold Function()? holdNextDeletePrefix,
});

final Timeout _testTimeout = t(15);

/// The checks of `SameKeyConformance` as one test each, and the probes of
/// cellar's own layers: a call held open inside the stack, and the state a
/// layer keeps per key.
///
/// [serialisesStreams] is true for a stack that holds a key from the start of
/// a streamed write to its end (the encrypted layer), where a second streamed
/// write of the key waits for the first one's stream to finish: the scenarios
/// then never await the second writer before the first has finished, and the
/// writer started later wins. [reportsProgress] is false for a backend whose
/// `writeStream` does not call `onProgress`. [holdsStreamEnd],
/// [holdsRangeRead] and [holdsPrefixDelete] are true for a stack that offers
/// `InstrumentedSameKeyStack.holdNextWriteStreamEnd`, `holdNextRangeRead` and
/// `holdNextDeletePrefix`; [encrypts] is true for a stack whose objects are
/// encrypted by default, where a range read is also tried on a plaintext one.
void runSameKeyBattery(
  String label,
  FutureOr<InstrumentedSameKeyStack> Function() create, {
  required bool serialisesStreams,
  bool reportsProgress = true,
  bool holdsStreamEnd = false,
  bool holdsRangeRead = false,
  bool holdsPrefixDelete = false,
  bool encrypts = false,
}) {
  group('same key at once: $label', () {
    const key = 'photos/one';
    final older = patternBytes(300, 3);
    final newer = patternBytes(500, 11);

    final suite = SameKeyConformance(
      create: () async {
        final built = await create();
        return (
          stack: built.backend,
          checkResidue: built.checkResidue,
          dispose: null,
        );
      },
      serialisesStreams: serialisesStreams,
      reportsProgress: reportsProgress,
    );
    for (final check in suite.checks) {
      final bound = check.timeout;
      test(check.name, () async {
        final (outcome, reason) = await check.runWithReason();
        if (outcome == CheckOutcome.notApplicable) {
          fail('the check applies to every stack: $reason');
        }
      }, timeout: bound == null ? null : t(bound.inSeconds));
    }

    late InstrumentedSameKeyStack stack;
    late StorageBackend backend;

    setUp(() async {
      stack = await create();
      backend = stack.backend;
    });

    tearDown(() async {
      await stack.checkResidue();
    });

    StreamedWrite streamed(Uint8List bytes, String tag) => StreamedWrite(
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

    Future<void> expectWriter(Uint8List bytes, String tag) => expectObject(
      backend,
      key,
      bytes,
      type: 'type/$tag',
      metadata: {'writer': tag},
    );

    if (holdsStreamEnd) {
      test('two streamed writes of different lengths leave a size that is the '
          'length of what a read returns', () async {
        final held = stack.holdNextWriteStreamEnd!();
        final a = streamed(older, 'a');
        await a.feedFirstHalf();
        final aEnded = a.finishLater();
        await held.hold.reached.timeout(sameKeyBound);
        // A has stored its object and has not returned.
        final b = streamed(newer, 'b');
        final bEnded = b.finishLater();
        // A stack that does not hold the key lets B write now, and the wait
        // ends as soon as it has arrived; a stack that holds it never does,
        // and the wait runs out.
        for (var i = 0; i < 80 && held.arrivals() < 2; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
        held.hold.release();
        expect(await aEnded.timeout(sameKeyBound), isNull);
        expect(await bEnded.timeout(sameKeyBound), isNull);
        await expectWriter(newer, 'b');
      }, timeout: _testTimeout);

      test('a buffered write asked for while a streamed write has stored its '
          'object and not returned commits after it, whole', () async {
        final held = stack.holdNextWriteStreamEnd!();
        final a = streamed(older, 'a');
        await a.feedFirstHalf();
        final aEnded = a.finishLater();
        await held.hold.reached.timeout(sameKeyBound);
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
        expect(await aEnded.timeout(sameKeyBound), isNull);
        await buffered.timeout(sameKeyBound);
        await expectWriter(newer, 'b');
      }, timeout: _testTimeout);

      test('a prefix delete after a streamed write stored its object leaves a '
          'write that completes and a key that does not exist', () async {
        final held = stack.holdNextWriteStreamEnd!();
        final a = streamed(older, 'a');
        await a.feedFirstHalf();
        final aEnded = a.finishLater();
        await held.hold.reached.timeout(sameKeyBound);
        await backend.deletePrefix('photos/');
        held.hold.release();
        expect(await aEnded.timeout(sameKeyBound), isNull);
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
            await held.reached.timeout(sameKeyBound);
            await writeWhole(newer, 'b');
            held.release();
            expect(
              await range.timeout(sameKeyBound),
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
        await held.reached.timeout(sameKeyBound);
        var written = false;
        final write = writeWhole(newer, 'b').then((_) => written = true);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(written, isFalse, reason: 'the write waits for the delete');
        held.release();
        await deleted.timeout(sameKeyBound);
        await write.timeout(sameKeyBound);
        await expectWriter(newer, 'b');
      }, timeout: _testTimeout);

      test('a streamed write that starts while a prefix delete is half done '
          'completes after it, whole', () async {
        await backend.write('photos/seed', older);
        final held = stack.holdNextDeletePrefix!();
        final deleted = backend.deletePrefix('photos/');
        await held.reached.timeout(sameKeyBound);
        final a = streamed(newer, 'b');
        final ended = a.finishLater();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        held.release();
        await deleted.timeout(sameKeyBound);
        expect(await ended.timeout(sameKeyBound), isNull);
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
        await held.reached.timeout(sameKeyBound);
        final copied = backend
            .copy('other/source', key)
            .then<Object?>((_) => null, onError: (Object e) => e);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        held.release();
        await deleted.timeout(sameKeyBound);
        expect(await copied.timeout(sameKeyBound), isNull);
        await expectWriter(older, 'a');
      }, timeout: _testTimeout);

      test('a streamed write that asks to commit while a prefix delete is '
          'half done is cancelled or lands whole after it', () async {
        final a = streamed(newer, 'b');
        await a.feedFirstHalf();
        final held = stack.holdNextDeletePrefix!();
        final deleted = backend.deletePrefix('photos/');
        await held.reached.timeout(sameKeyBound);
        final ended = a.finishLater();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        held.release();
        await deleted.timeout(sameKeyBound);
        expect(
          await ended.timeout(sameKeyBound),
          anyOf(isNull, isA<WriteError>()),
        );
        if (await backend.head(key) == null) {
          await expectLater(
            backend.read(key),
            throwsA(isA<ObjectNotFoundError>()),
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
    final older = patternBytes(300, 3);
    final newer = patternBytes(500, 11);
    late FaultyBackend backing;
    late ChunkedBackend chunked;

    setUp(() {
      final memory = InMemoryBackend();
      backing = atomic ? AtomicBackend(memory) : FaultyBackend(memory);
      chunked = ChunkedBackend(inner: backing, chunkSize: 64);
    });

    test('copy of a key overwritten while its chunks are read gives the '
        'destination one whole object', () async {
      await chunked.write(key, older);
      final hold = backing.holdNextRead((record) => record.endsWith('__c2'));
      final op = chunked.copy(key, 'dest');
      await hold.reached.timeout(sameKeyBound);
      await chunked.write(key, newer);
      hold.release();
      await op.timeout(sameKeyBound);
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
          final move = chunked.capabilities.mover!.move(key, 'dest');
          await hold.reached.timeout(sameKeyBound);
          var written = false;
          final write = chunked.write(key, newer).then((_) => written = true);
          await Future<void>.delayed(const Duration(milliseconds: 100));
          expect(written, isFalse, reason: 'the move holds its source');
          hold.release();
          await move.timeout(sameKeyBound);
          await write.timeout(sameKeyBound);
          expect(await chunked.read('dest'), older);
          expect(await chunked.read(key), newer);
        },
        timeout: _testTimeout,
      );
    }
  });
}
