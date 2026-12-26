import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/testing/kit/contract_check.dart';
import 'package:cellar/src/testing/same_key/same_key_conformance.dart';
import 'package:cellar/src/testing/same_key/same_key_fixture.dart';
import 'package:cellar/src/testing/same_key/streamed_write.dart';
import 'package:test/test.dart';

import '../harness/hold.dart';
import '../harness/kit_time.dart';
import '../harness/step_log.dart';
import '../harness/timeouts.dart';
import '../harness/forwarding_part_store.dart';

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
  /// released. `secondArrival` completes when a second `writeStream` call has
  /// arrived since.
  ({Hold hold, Future<void> secondArrival}) Function()? holdNextWriteStreamEnd,

  /// Holds the next `readRange` that reaches the stack's inner backend.
  Hold Function()? holdNextRangeRead,

  /// Holds the next prefix delete that reaches the part of the stack that
  /// does the removing, after the layer above has taken what it takes.
  Hold Function()? holdNextDeletePrefix,

  /// Completes when [count] calls wait in the backend's key queue behind a
  /// held call on [key]. Null when the stack offers no such event.
  Future<void> Function(String key, int count)? queued,
});

final Timeout _testTimeout = t(15);

/// The checks of `SameKeyConformance` as one test each, and the probes of
/// cellar's own layers: a call held open inside the stack, and the state a
/// layer keeps per key.
///
/// [serializesStreams] is true for a stack that holds a key from the start of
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
  required bool serializesStreams,
  bool reportsProgress = true,
  bool holdsStreamEnd = false,
  bool holdsRangeRead = false,
  bool holdsPrefixDelete = false,
  bool encrypts = false,
}) {
  group('same key at once: $label', () {
    const key = 'photos/one';
    // Three and four chunks of an encrypted stack, whose chunks are of 4,096
    // bytes, and one body that ends exactly where a chunk does.
    final older = patternBytes(9000, 3);
    final newer = patternBytes(13000, 11);
    final onTheEdge = patternBytes(8192, 7);

    final suite = SameKeyConformance(
      timeFactor: kitTimeFactor,
      create: (_) async {
        final built = await create();
        return SameKeyStack(
          backend: built.backend,
          checkResidue: built.checkResidue,
          dispose: null,
        );
      },
      serializesStreams: serializesStreams,
      reportsProgress: reportsProgress,
    );
    for (final check in suite.checks) {
      final bound = check.timeout;
      test(check.name, () async {
        final (outcome, reason) = await check.runWithReason();
        if (outcome == CheckOutcome.notApplicable) {
          fail('the check applies to every stack: $reason');
        }
      }, timeout: t((bound.inSeconds / kitTimeFactor).ceil()));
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

    Future<void> queuedBehind(String where) {
      final queued = stack.queued;
      if (queued == null) {
        fail('the stack offers no key queue event: $where');
      }
      return queued(key, 1).boundedStep(sameKeyBound, where);
    }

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
        await held.hold.reached.boundedStep(
          sameKeyBound,
          'the held call reaches its hold',
        );
        // A has stored its object and has not returned.
        final b = streamed(newer, 'b');
        final bEnded = b.finishLater();
        // A stack that does not hold the key lets B write now, and the wait
        // ends as soon as it has arrived; a stack that holds it never does.
        if (!serializesStreams) {
          await held.secondArrival.boundedStep(
            sameKeyBound,
            'the second writer reaches the backend',
          );
        }
        held.hold.release();
        expect(
          await aEnded.boundedStep(sameKeyBound, 'the call ends without error'),
          isNull,
        );
        expect(
          await bEnded.boundedStep(sameKeyBound, 'the call ends without error'),
          isNull,
        );
        await expectWriter(newer, 'b');
      }, timeout: _testTimeout);

      test('a buffered write asked for while a streamed write has stored its '
          'object and not returned commits after it, whole', () async {
        final held = stack.holdNextWriteStreamEnd!();
        final a = streamed(older, 'a');
        await a.feedFirstHalf();
        final aEnded = a.finishLater();
        await held.hold.reached.boundedStep(
          sameKeyBound,
          'the held call reaches its hold',
        );
        var bufferedDone = false;
        final buffered = writeWhole(
          newer,
          'b',
        ).then((_) => bufferedDone = true);
        await queuedBehind('the buffered write waits behind the streamed one');
        expect(
          bufferedDone,
          isFalse,
          reason: 'the buffered write waits for the streamed one',
        );
        held.hold.release();
        expect(
          await aEnded.boundedStep(sameKeyBound, 'the call ends without error'),
          isNull,
        );
        await buffered.boundedStep(sameKeyBound, 'the buffered write finishes');
        await expectWriter(newer, 'b');
      }, timeout: _testTimeout);

      test('a prefix delete after a streamed write stored its object leaves a '
          'write that completes and a key that does not exist', () async {
        final held = stack.holdNextWriteStreamEnd!();
        final a = streamed(older, 'a');
        await a.feedFirstHalf();
        final aEnded = a.finishLater();
        await held.hold.reached.boundedStep(
          sameKeyBound,
          'the held call reaches its hold',
        );
        await backend.deletePrefix('photos/');
        held.hold.release();
        expect(
          await aEnded.boundedStep(sameKeyBound, 'the call ends without error'),
          isNull,
        );
        expect(await backend.exists(key), isFalse);
      }, timeout: _testTimeout);
    }

    if (holdsRangeRead) {
      // From the first chunk to the last byte of the second.
      const start = 4000;
      const end = 8192;
      for (final (plaintext, first, which) in [
        for (final plaintext in [false, if (encrypts) true]) ...[
          (plaintext, older, ''),
          (plaintext, onTheEdge, ', one that ends where a chunk does,'),
        ],
      ]) {
        test(
          'a range read of ${plaintext ? 'a plaintext' : 'an'} object$which '
          'whose key is overwritten while it reads gives one whole range',
          () async {
            await backend.write(
              key,
              first,
              WriteOptions(
                contentType: 'type/a',
                metadata: const {'writer': 'a'},
                encrypt: plaintext ? false : null,
              ),
            );
            final held = stack.holdNextRangeRead!();
            final range = backend
                .readRange(key, start: start, length: end - start)
                .then<Object>((v) => v, onError: (Object e) => e);
            await held.reached.boundedStep(
              sameKeyBound,
              'the held call reaches its hold',
            );
            await writeWhole(newer, 'b');
            held.release();
            expect(
              await range.boundedStep(sameKeyBound, 'the ranged read finishes'),
              anyOf(
                equals(first.sublist(start, end)),
                equals(newer.sublist(start, end)),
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
        await held.reached.boundedStep(
          sameKeyBound,
          'the held call reaches its hold',
        );
        var written = false;
        final write = writeWhole(newer, 'b').then((_) => written = true);
        await queuedBehind('the write waits behind the prefix delete');
        expect(written, isFalse, reason: 'the write waits for the delete');
        held.release();
        await deleted.boundedStep(sameKeyBound, 'the prefix delete finishes');
        await write.boundedStep(sameKeyBound, 'the write finishes');
        await expectWriter(newer, 'b');
      }, timeout: _testTimeout);

      test('a streamed write that starts while a prefix delete is half done '
          'completes after it, whole', () async {
        await backend.write('photos/seed', older);
        final held = stack.holdNextDeletePrefix!();
        final deleted = backend.deletePrefix('photos/');
        await held.reached.boundedStep(
          sameKeyBound,
          'the held call reaches its hold',
        );
        final a = streamed(newer, 'b');
        var endedDone = false;
        final ended = a.finishLater().then<Object?>((value) {
          endedDone = true;
          return value;
        });
        await queuedBehind('the streamed write waits behind the prefix delete');
        expect(
          endedDone,
          isFalse,
          reason: 'the streamed write waits for the delete',
        );
        held.release();
        await deleted.boundedStep(sameKeyBound, 'the prefix delete finishes');
        expect(
          await ended.boundedStep(sameKeyBound, 'the call ends without error'),
          isNull,
        );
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
        await held.reached.boundedStep(
          sameKeyBound,
          'the held call reaches its hold',
        );
        var copiedDone = false;
        final copied = backend
            .copy('other/source', key)
            .then<Object?>(
              (_) {
                copiedDone = true;
                return null;
              },
              onError: (Object e) {
                copiedDone = true;
                return e;
              },
            );
        await queuedBehind('the copy waits behind the prefix delete');
        expect(copiedDone, isFalse, reason: 'the copy waits for the delete');
        held.release();
        await deleted.boundedStep(sameKeyBound, 'the prefix delete finishes');
        expect(
          await copied.boundedStep(sameKeyBound, 'the copy finishes'),
          isNull,
        );
        await expectWriter(older, 'a');
      }, timeout: _testTimeout);

      test('a streamed write that asks to commit while a prefix delete is '
          'half done is cancelled or lands whole after it', () async {
        final a = streamed(newer, 'b');
        await a.feedFirstHalf();
        final held = stack.holdNextDeletePrefix!();
        final deleted = backend.deletePrefix('photos/');
        await held.reached.boundedStep(
          sameKeyBound,
          'the held call reaches its hold',
        );
        var endedDone = false;
        final ended = a.finishLater().then<Object?>((value) {
          endedDone = true;
          return value;
        });
        await queuedBehind('the streamed commit waits behind the delete');
        expect(
          endedDone,
          isFalse,
          reason: 'the streamed commit waits for the delete',
        );
        held.release();
        await deleted.boundedStep(sameKeyBound, 'the prefix delete finishes');
        expect(
          await ended.boundedStep(sameKeyBound, 'the call ends without error'),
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

/// A [ForwardingPartStore] that holds the first read of part index 2 open.
final class _HoldingPartStore extends ForwardingPartStore {
  _HoldingPartStore() : super.memory(maxValueBytes: 64 * 1024);

  Hold? hold;
  bool held = false;

  @override
  Future<Uint8List?> readPart(
    String generation,
    int index, {
    int start = 0,
    int? length,
  }) async {
    if (index == 2 && !held && hold != null) {
      held = true;
      await hold!.arrive();
    }
    return super.readPart(generation, index, start: start, length: length);
  }
}

/// What a part-store backend does with a copy whose source is replaced while
/// the copy reads its parts: the copy reads one whole object and the sweep
/// leaves no part that no record names.
void runSameKeyChunkBattery(String label) {
  group('same key at once, copy of a replaced object: $label', () {
    test('a copy reads one whole object while the key is replaced', () async {
      final store = _HoldingPartStore();
      final backend = PartStoreBackend(store: store, partSize: 64);
      addTearDown(backend.dispose);
      final older = patternBytes(300, 3);
      final newer = patternBytes(500, 11);
      await backend.write('doc', older);
      final hold = Hold();
      store.hold = hold;
      final op = backend.copy('doc', 'dest');
      await hold.reached.boundedStep(
        sameKeyBound,
        'the copy reaches its held part read',
      );
      await backend.write('doc', newer);
      hold.release();
      await op.boundedStep(sameKeyBound, 'the copy finishes');
      expect(await backend.read('dest'), equals(older));
      expect(await backend.read('doc'), equals(newer));
      await backend.capabilities.leftovers!.sweep();
      expect(store.partGenerations, hasLength(2));
    }, timeout: _testTimeout);
  });
}
