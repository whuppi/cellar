import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';

import '../kit/contract_check.dart';
import '../kit/expect.dart';
import '../kit/report.dart';
import '../kit/suite.dart';

/// A stack built for [SameKeyConformance], with what the suite cannot reach
/// through the contract.
typedef SameKeyStack = ({
  StorageBackend stack,

  /// Run after each check, once every read and write of it has ended: throws
  /// when the stack kept anything it should have released (a write temp, a
  /// record no object names, an entry it keeps per key). Null when there is
  /// nothing to look behind; the check then proves only what a caller sees.
  Future<void> Function()? checkResidue,

  /// Disposes what the stack constructed, or null when disposing the stack is
  /// enough.
  Future<void> Function()? dispose,
});

/// Operations on one key at the same time, over a stack built by [create].
///
/// The suite covers the reads of one key while it is overwritten, deleted or
/// removed by a prefix, and the writes of one key while another write is
/// filling. A read that has started ends on one whole object, and the write
/// that commits last leaves one whole object, never a mix of two.
///
/// A suite asserts nothing: it builds a fresh stack for each check and leaves
/// the verdict to the caller. Each run of a check has its own variables, so
/// two checks may run at the same time when [create] gives each its own stack.
/// A check that a timeout gave up may still be using the stack [create] gave
/// it.
final class SameKeyConformance {
  /// A suite over the stacks [create] makes.
  const SameKeyConformance({
    required this.create,
    required this.serialisesStreams,
    this.reportsProgress = true,
    this.checkBound = defaultCheckBound,
    this.timeFactor = 1,
  });

  /// A fresh, empty stack for each check.
  final FutureOr<SameKeyStack> Function() create;

  /// How long one check may run before it fails naming itself, at a desk.
  final Duration checkBound;

  /// Multiplies [checkBound], for a machine slower than a desk.
  final double timeFactor;

  /// Whether the stack holds a key from the start of a streamed write to its
  /// end, so that a second write of the key waits for the first one's stream
  /// to finish (an encrypted layer does). The checks then never wait for the
  /// second writer before the first has finished, and the writer that was
  /// started later wins.
  ///
  /// Required, since no capability says it: a wrong value makes a check wait
  /// until its timeout.
  final bool serialisesStreams;

  /// Whether the stack's `writeStream` calls `onProgress`. False for a
  /// backend that does not; [StreamedWrite.feedFirstHalf] still returns once
  /// the writer has asked for the next chunk, without waiting for its report.
  final bool reportsProgress;

  /// Every check, in order.
  ///
  /// Each run of a check has its own variables, cleanups and expectations, so
  /// two checks may run at the same time when `create` gives each its own
  /// stack.
  List<ContractCheck> get checks => collectChecks(
    (suite) => sameKeyChecks(
      suite,
      create,
      serialisesStreams: serialisesStreams,
      reportsProgress: reportsProgress,
    ),
    bound: checkBound * timeFactor,
  );

  /// Runs every check and reports; asserts nothing.
  Future<ConformanceReport> run() => reportOf('same key', checks);
}

/// The longest a step of a check waits for the stack before the check fails.
const Duration sameKeyBound = Duration(seconds: 10);

/// [length] bytes of a pattern that [salt] shifts, so two objects differ.
Uint8List patternBytes(int length, int salt) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) (i * 7 + salt) % 251]);

/// A streamed write that a check feeds by hand.
///
/// The write starts when the object is made. [outcome] completes with the
/// error the write ended with, or null.
final class StreamedWrite {
  /// Starts a streamed write of [bytes] to [key] on [backend]; no byte
  /// reaches it before [feedFirstHalf] or [finish].
  StreamedWrite(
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
          _body(),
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

  /// What the write sends in all.
  final Uint8List bytes;

  /// Whether the backend reports progress; when not, [feedFirstHalf] returns
  /// once the writer has asked for more, without waiting for its report.
  final bool reportsProgress;

  /// Asked for a feed or a finish.
  final Completer<void> _begin = Completer<void>();

  /// Asked for the finish.
  final Completer<void> _rest = Completer<void>();

  /// The writer has asked for the chunk after the first half.
  final Completer<void> _askedForMore = Completer<void>();

  /// The error the write ended with, or null; completes when the write ends.
  late final Future<Object?> outcome;
  int _seen = 0;
  Completer<void>? _wake;

  int get _half => bytes.length ~/ 2;
  bool _halved = false;

  Stream<List<int>> _body() async* {
    await _begin.future;
    if (!_halved) {
      yield bytes;
      return;
    }
    yield bytes.sublist(0, _half);
    // Runs only once the writer wants the next chunk: a writer that holds its
    // subscription paused while it works keeps this generator at the yield.
    if (!_askedForMore.isCompleted) _askedForMore.complete();
    await _rest.future;
    yield bytes.sublist(_half);
  }

  /// Sends the first half and returns once the writer has been given it and
  /// has asked for more, or the write ended on the first half.
  Future<void> feedFirstHalf() async {
    _halved = true;
    _begin.complete();
    await Future.any<void>([_askedForMore.future, outcome.then<void>((_) {})])
        .timeout(sameKeyBound);
    if (!reportsProgress) return;
    while (_seen < _half) {
      _wake = Completer<void>();
      await _wake!.future.timeout(sameKeyBound);
    }
  }

  /// Sends what is left (all of it when no half was sent) and ends the
  /// stream. Returns the error the write ended with, or null.
  Future<Object?> finish() => finishLater().timeout(sameKeyBound);

  /// Sends what is left and ends the stream, and returns the future of the
  /// write's outcome: for a write that cannot end yet.
  Future<Object?> finishLater() {
    if (!_begin.isCompleted) _begin.complete();
    if (!_rest.isCompleted) _rest.complete();
    return outcome;
  }
}

/// Expects [key] on [backend] to hold [bytes] with [type] and [metadata], in
/// one piece: the size `head` names and the bytes a read returns agree.
Future<void> expectObject(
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

/// Declares every check of operations on one key at the same time on [s].
void sameKeyChecks(
  Suite s,
  FutureOr<SameKeyStack> Function() create, {
  required bool serialisesStreams,
  required bool reportsProgress,
}) {
  const key = 'photos/one';
  final older = patternBytes(300, 3);
  final newer = patternBytes(500, 11);
  late SameKeyStack built;
  late StorageBackend backend;

  s.setUp(() async {
    built = await create();
    backend = built.stack;
  });

  s.tearDown(() async {
    try {
      await built.checkResidue?.call();
    } finally {
      await (built.dispose ?? built.stack.dispose)();
    }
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

  s.group('writes', () {
    s.check(
      'a streamed write that commits last wins whole over a buffered one',
      () async {
        final a = streamed(older, 'a');
        await a.feedFirstHalf();
        if (serialisesStreams) {
          // The buffered write asks for the key while A holds it: it
          // commits after A.
          final b = writeWhole(newer, 'b');
          expect(await a.finish(), isNull);
          await b.timeout(sameKeyBound);
          await expectWriter(newer, 'b');
        } else {
          await writeWhole(newer, 'b');
          expect(await a.finish(), isNull);
          await expectWriter(older, 'a');
        }
      },
    );

    s.check(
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
    );

    s.check('the streamed write that commits last wins when the later start commits later', () async {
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
    });

    s.check('three writers in turn leave the one that commits last', () async {
      final a = streamed(older, 'a');
      final b = streamed(newer, 'b');
      final c = patternBytes(200, 29);
      await a.feedFirstHalf();
      if (serialisesStreams) {
        final cDone = writeWhole(c, 'c');
        expect(await a.finish(), isNull);
        expect(await b.finish(), isNull);
        await cDone.timeout(sameKeyBound);
        await expectWriter(c, 'c');
      } else {
        await b.feedFirstHalf();
        await writeWhole(c, 'c');
        expect(await b.finish(), isNull);
        expect(await a.finish(), isNull);
        await expectWriter(older, 'a');
      }
    });

    s.check(
      'eight buffered writes started together leave one writer whole',
      () async {
        final random = Random(7);
        final sizes = [1, 63, 64, 65, 127, 128, 300, 410];
        for (var round = 0; round < 20; round++) {
          sizes.shuffle(random);
          final writes = [
            for (var i = 0; i < sizes.length; i++)
              (
                bytes: patternBytes(sizes[i], i * 5 + round),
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
          ]).timeout(sameKeyBound);
          final info = (await backend.head(key))!;
          final winner = writes.singleWhere((w) => w.type == info.contentType);
          await expectObject(
            backend,
            key,
            winner.bytes,
            type: winner.type,
            metadata: winner.metadata,
          );
        }
      },
    );
  });

  s.group('reads', () {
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
        result: done.future.then((_) => (bytes: got.takeBytes(), error: error)),
        paused: first.future,
        resume: sub.resume,
      );
    }

    s.check('a read that has started finishes on the object it started on when '
        'the key is overwritten', () async {
      await writeWhole(older, 'a');
      final read = await pausedRead();
      await read.paused.timeout(sameKeyBound);
      await writeWhole(newer, 'b');
      read.resume();
      final result = await read.result.timeout(sameKeyBound);
      expect(result.error, isNull);
      expect(result.bytes, older);
      await expectWriter(newer, 'b');
    });

    s.check('a read that has started finishes on the object it started on when '
        'the key is deleted', () async {
      await writeWhole(older, 'a');
      final read = await pausedRead();
      await read.paused.timeout(sameKeyBound);
      await backend.delete(key);
      read.resume();
      final result = await read.result.timeout(sameKeyBound);
      expect(result.error, isNull);
      expect(result.bytes, older);
      expect(await backend.exists(key), isFalse);
    });

    s.check('a read that has started never meets a missing chunk when a prefix '
        'that covers the key is deleted', () async {
      await writeWhole(older, 'a');
      final read = await pausedRead();
      await read.paused.timeout(sameKeyBound);
      await backend.deletePrefix('photos/');
      read.resume();
      final result = await read.result.timeout(sameKeyBound);
      if (result.error == null) {
        expect(result.bytes, older, reason: 'a whole object or an error');
      } else {
        expect(result.error, isA<ObjectNotFoundError>());
      }
      expect(await backend.exists(key), isFalse);
    });

    s.check('a read and a range read issued before an overwrite completes give '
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
        await whole.timeout(sameKeyBound),
        anyOf([equals(older), equals(newer)]),
      );
      expect(
        await range.timeout(sameKeyBound),
        anyOf([equals(older.sublist(10, 210)), equals(newer.sublist(10, 210))]),
      );
      await expectWriter(newer, 'b');
    });
  });

  s.group('deletes while a write is filling', () {
    s.check(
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
          await deleted.timeout(sameKeyBound);
          expect(await backend.exists(key), isFalse);
        } else {
          await backend.delete(key);
          expect(await w.finish(), isNull);
          await expectWriter(newer, 'b');
        }
      },
    );

    s.check('a prefix delete that completes while a write fills leaves no '
        'object or a whole one', () async {
      final w = streamed(newer, 'b');
      await w.feedFirstHalf();
      await backend.deletePrefix('photos/');
      final error = await w.finish();
      expect(error, anyOf([isNull, isA<WriteError>()]));
      if (await backend.head(key) == null) {
        await expectLater(
          backend.read(key),
          throwsA(isA<ObjectNotFoundError>()),
        );
      } else {
        await expectWriter(newer, 'b');
      }
      await backend.write(key, older, const WriteOptions());
      expect(await backend.read(key), older);
    });
  });
}
