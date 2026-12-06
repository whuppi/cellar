import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/decorators/chunked/chunk_coordination.dart';
import 'package:test/test.dart';

import '../harness/atomic_backend.dart';
import '../harness/faulty_backend.dart';
import '../harness/hold.dart';
import '../harness/in_memory_backend.dart';
import 'chunked_swap_battery.dart';
import '../harness/timeouts.dart';

/// Two chunk layers on one store that know of each other's readers and
/// writers, as two tabs do.
typedef TwoInstanceStack = ({
  ChunkedBackend a,
  ChunkedBackend b,

  /// The record keys the store holds.
  Future<Set<String>> Function() records,

  /// Puts a chunk record straight into the store, as a writer that died left
  /// it.
  Future<void> Function(String recordKey) plant,

  /// Disposes both layers and what they were built over.
  Future<void> Function() close,
});

/// [stack] as the two instances it holds.
TwoInstanceStack twoInstancesOf(SwapStack stack) => (
  a: stack.a,
  b: stack.b,
  records: stack.records,
  plant: stack.plant,
  close: stack.close,
);

const Duration _bound = Duration(seconds: 20);

/// A generation of 15 digits, the largest the layer reads, that no writer
/// holds.
const int _deadGeneration = 999999999999999;

Uint8List _bytes(int length, int salt) =>
    Uint8List.fromList(List.generate(length, (i) => (i * 7 + salt) % 256));

/// Polls until [condition] holds, for at most [_bound].
Future<void> _until(Future<bool> Function() condition, String what) async {
  final stop = DateTime.now().add(_bound);
  while (!await condition()) {
    if (DateTime.now().isAfter(stop)) fail('timed out waiting until $what');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

final RegExp _chunkRecord = RegExp(r'__g[0-9]+__c[0-9]+$');

int _chunkRecordsIn(Set<String> records) =>
    records.where(_chunkRecord.hasMatch).length;

/// A source of random numbers that answers the numbers it was given, in
/// order, whatever bound it is asked for.
final class _Scripted implements Random {
  _Scripted(Iterable<int> values) : _values = Queue.of(values);

  final Queue<int> _values;

  @override
  int nextInt(int max) => _values.removeFirst();

  @override
  bool nextBool() => throw UnimplementedError();

  @override
  double nextDouble() => throw UnimplementedError();
}

/// The in-memory coordination, counting the calls the sweep makes.
final class _CountingCoordination implements ChunkCoordination {
  final MemoryChunkCoordination _inner = MemoryChunkCoordination();

  int alones = 0;
  int fillQuestions = 0;

  void reset() {
    alones = 0;
    fillQuestions = 0;
  }

  @override
  bool get acrossInstances => _inner.acrossInstances;

  @override
  Future<void Function()> holdRead(String key) => _inner.holdRead(key);

  @override
  Future<void Function()?> holdFill(String key, int generation) =>
      _inner.holdFill(key, generation);

  @override
  Future<bool> isFilling(String key, int generation) {
    fillQuestions++;
    return _inner.isFilling(key, generation);
  }

  @override
  Future<T> alone<T>(String key, Future<T> Function(bool alone) body) {
    alones++;
    return _inner.alone(key, body);
  }
}

/// The in-memory coordination that can hold the next question of whether a key
/// is alone before it is looked at, as a browser does while it finishes
/// releasing the locks of this instance.
final class _GatedCoordination implements ChunkCoordination {
  final MemoryChunkCoordination _inner = MemoryChunkCoordination();
  Hold? _next;

  /// Holds the next question; `reached` completes when it waits.
  Hold holdNextAlone() => _next = Hold();

  @override
  bool get acrossInstances => _inner.acrossInstances;

  @override
  Future<void Function()> holdRead(String key) => _inner.holdRead(key);

  @override
  Future<void Function()?> holdFill(String key, int generation) =>
      _inner.holdFill(key, generation);

  @override
  Future<bool> isFilling(String key, int generation) =>
      _inner.isFilling(key, generation);

  @override
  Future<T> alone<T>(String key, Future<T> Function(bool alone) body) async {
    final hold = _next;
    if (hold != null) {
      _next = null;
      await hold.arrive();
    }
    return _inner.alone(key, body);
  }
}

/// A streamed write the test feeds one piece at a time.
final class _Streamed {
  _Streamed(ChunkedBackend layer, String key) {
    outcome = layer
        .writeStream(key, _pieces.stream)
        .then<Object?>((_) => null, onError: (Object error) => error);
  }

  final StreamController<List<int>> _pieces = StreamController();

  /// Completes, once the stream has ended, with null or the error the write
  /// failed with.
  late final Future<Object?> outcome;

  void add(Uint8List bytes) => _pieces.add(bytes);

  Future<Object?> finish() async {
    await _pieces.close();
    return outcome.timeout(_bound);
  }
}

/// What two layers do to one key when each streams to it, reads it or fills
/// it while the other changes it: the cases of two tabs on one store.
void runTwoInstanceStreamCases(
  Map<String, TwoInstanceStack Function()> stacks,
) {
  group('two instances on one store', () {
    for (final MapEntry(key: name, value: create) in stacks.entries) {
      group(name, () {
        late TwoInstanceStack stack;
        late ChunkedBackend a;
        late ChunkedBackend b;

        setUp(() {
          stack = create();
          a = stack.a;
          b = stack.b;
        });

        tearDown(() => stack.close());

        Future<Set<String>> records() => stack.records();

        Future<Set<String>> recordsOf(String key, int chunkCount) async {
          final generation = (await a.manifestFor(key))!.generation;
          return {
            '$key${ChunkedBackend.manifestSuffix}',
            for (var i = 0; i < chunkCount; i++)
              a.chunkKeyFor(key, generation, i),
          };
        }

        /// Waits until no lock of [key] is held. A browser releases a lock a
        /// moment after the function that let it go returned, and a commit
        /// that asks in between is told the key is not its alone: it then
        /// removes nothing, as it must.
        Future<void> untilFree(String key) => _until(
          () => a.coordination.alone(key, (alone) async => alone),
          'no lock of $key is held',
        );

        Future<void> chunkRecordsAre(int count) => _until(
          () async => _chunkRecordsIn(await records()) == count,
          '$count chunk records are stored',
        );

        test('two streams to one key, interleaved chunk by chunk, leave the '
            'last to commit whole and no chunk of the other', () async {
          final first = _bytes(200, 1);
          final second = _bytes(300, 2);
          final one = _Streamed(a, 'k');
          final two = _Streamed(b, 'k');

          for (var i = 0; i < 3; i++) {
            one.add(first.sublist(i * 64, i * 64 + 64));
            await chunkRecordsAre(2 * i + 1);
            two.add(second.sublist(i * 64, i * 64 + 64));
            await chunkRecordsAre(2 * i + 2);
          }
          one.add(first.sublist(192));
          two.add(second.sublist(192));

          expect(await one.finish(), isNull);
          await untilFree('k');
          expect(await two.finish(), isNull);
          expect(await a.read('k'), second);
          expect(await b.read('k'), second);
          expect(await records(), await recordsOf('k', 5));
        });

        test('a read that is running finishes on the object it started on '
            'while the other instance overwrites it, and the next commit '
            'removes the old chunks', () async {
          final first = _bytes(200, 1);
          await a.write('k', first);
          final reading = StreamIterator(b.readStream('k'));
          expect(await reading.moveNext(), isTrue);
          final seen = BytesBuilder()..add(reading.current);

          await a.write('k', _bytes(130, 2)).timeout(_bound);

          expect(
            _chunkRecordsIn(await records()),
            4 + 3,
            reason: 'the commit removed nothing while the other instance read',
          );
          while (await reading.moveNext()) {
            seen.add(reading.current);
          }
          expect(seen.takeBytes(), first);

          await untilFree('k');
          await a.write('k', _bytes(100, 3)).timeout(_bound);
          expect(await records(), await recordsOf('k', 2));
        });

        test('a read that is running finishes on the object it started on '
            'while the other instance deletes it, and the next delete removes '
            'the old chunks', () async {
          final first = _bytes(200, 1);
          await a.write('k', first);
          final reading = StreamIterator(b.readStream('k'));
          expect(await reading.moveNext(), isTrue);
          final seen = BytesBuilder()..add(reading.current);

          await a.delete('k').timeout(_bound);

          expect(await a.head('k'), isNull);
          expect(_chunkRecordsIn(await records()), 4);
          while (await reading.moveNext()) {
            seen.add(reading.current);
          }
          expect(seen.takeBytes(), first);

          await untilFree('k');
          await a.delete('k').timeout(_bound);
          expect(await records(), isEmpty);
        });

        test('a write that is filling keeps its chunks while the other '
            'instance commits the key, and lands whole', () async {
          final bytes = _bytes(200, 1);
          final filling = _Streamed(a, 'k');
          filling.add(bytes.sublist(0, 64));
          filling.add(bytes.sublist(64, 128));
          await chunkRecordsAre(2);

          await b.write('k', _bytes(70, 3)).timeout(_bound);

          expect(
            _chunkRecordsIn(await records()),
            2 + 2,
            reason: 'the chunks being filled stay beside the committed ones',
          );
          filling.add(bytes.sublist(128));
          expect(await filling.finish(), isNull);
          expect(await b.read('k'), bytes);
          expect(await records(), await recordsOf('k', 4));
        });

        test('a prefix delete that crosses a write that is filling fails the '
            'write and leaves no manifest and no chunk', () async {
          final bytes = _bytes(200, 1);
          final filling = _Streamed(a, 'p/k');
          filling.add(bytes.sublist(0, 64));
          filling.add(bytes.sublist(64, 128));
          await chunkRecordsAre(2);

          await b.deletePrefix('p/').timeout(_bound);
          filling.add(bytes.sublist(128));

          expect(await filling.finish(), isA<WriteError>());
          expect(await a.head('p/k'), isNull);
          expect(await records(), isEmpty);
        });

        test('the chunks that readers of the other instance kept are removed '
            'by later commits of other keys, with no sweep', () async {
          await a.write('k', _bytes(200, 1));
          await a.write('d', _bytes(200, 1));
          final readingK = StreamIterator(b.readStream('k'));
          expect(await readingK.moveNext(), isTrue);
          final readingD = StreamIterator(b.readStream('d'));
          expect(await readingD.moveNext(), isTrue);

          await a.write('k', _bytes(130, 2)).timeout(_bound);
          await a.delete('d').timeout(_bound);
          expect(
            _chunkRecordsIn(await records()),
            4 + 3 + 4,
            reason: 'both commits left the chunks the reads still needed',
          );
          while (await readingK.moveNext()) {}
          while (await readingD.moveNext()) {}
          await untilFree('k');
          await untilFree('d');

          await a.write('x', _bytes(10, 5)).timeout(_bound);
          await a.write('y', _bytes(10, 6)).timeout(_bound);
          final wanted = {
            ...await recordsOf('k', 3),
            ...await recordsOf('x', 1),
            ...await recordsOf('y', 1),
          };
          await _until(() async {
            final have = await records();
            return have.length == wanted.length && have.containsAll(wanted);
          }, 'the old records of k and d are removed');
        });
      });
    }
  });
}

/// What the coordination does for two layers that share it, on the VM stacks:
/// the waits, the dead writer, the sweep, and a store the layers do not share
/// a coordination over.
void runChunkCoordinationBattery() {
  runTwoInstanceStreamCases({
    'over a chunk store': () => twoInstancesOf(atomicSwapStack()),
    'over a store with conditions and no chunk store': () =>
        twoInstancesOf(conditionalSwapStack()),
  });

  final stacks = <String, SwapStack Function({bool separate})>{
    'over a chunk store': atomicSwapStack,
    'over a store with conditions and no chunk store': conditionalSwapStack,
  };
  group('chunk coordination', () {
    for (final MapEntry(key: name, value: create) in stacks.entries) {
      group(name, () {
        late SwapStack stack;
        late ChunkedBackend a;
        late ChunkedBackend b;

        setUp(() {
          stack = create(separate: false);
          a = stack.a;
          b = stack.b;
        });

        tearDown(() => stack.close());

        Future<Set<String>> records() => stack.records();

        Future<Set<String>> recordsOf(String key, int chunkCount) async {
          final generation = (await a.manifestFor(key))!.generation;
          return {
            '$key${ChunkedBackend.manifestSuffix}',
            for (var i = 0; i < chunkCount; i++)
              a.chunkKeyFor(key, generation, i),
          };
        }

        test(
          'chunk records no writer holds are removed by the next commit '
          'of the key, and stay while a writer holds their generation',
          () async {
            await a.write('k', _bytes(100, 1));
            final dead = [
              a.chunkKeyFor('k', _deadGeneration, 0),
              a.chunkKeyFor('k', _deadGeneration, 1),
            ];
            for (final record in dead) {
              await stack.plant(record);
            }

            final release = await a.coordination.holdFill('k', _deadGeneration);
            await b.write('k', _bytes(70, 2));
            expect(await records(), containsAll(dead));

            release!();
            await b.write('k', _bytes(70, 3));
            expect(await records(), await recordsOf('k', 2));
          },
        );

        test('the sweep removes the chunk records of a key that is never '
            'written again, unless a writer holds their generation', () async {
          await a.write('o', _bytes(100, 1));
          final dead = [
            a.chunkKeyFor('orphan', _deadGeneration, 0),
            a.chunkKeyFor('orphan', _deadGeneration, 1),
          ];
          for (final record in dead) {
            await stack.plant(record);
          }

          final release = await a.coordination.holdFill(
            'orphan',
            _deadGeneration,
          );
          await b.sweep();
          expect(await records(), containsAll(dead));

          release!();
          await b.sweep();
          expect(await records(), await recordsOf('o', 2));
          expect(await a.read('o'), _bytes(100, 1));
        });

        test('a reader that arrives while a commit holds the key waits for '
            'it, then reads the new object', () async {
          await a.write('k', _bytes(100, 1));
          final inside = Completer<bool>();
          final leave = Completer<void>();
          final holding = a.coordination.alone('k', (alone) async {
            inside.complete(alone);
            await leave.future;
          });
          expect(await inside.future.timeout(_bound), isTrue);

          var read = false;
          final reading = b.read('k').then((bytes) {
            read = true;
            return bytes;
          });
          await a.write('k', _bytes(70, 2)).timeout(_bound);
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(read, isFalse, reason: 'the reader waits for the hold');

          leave.complete();
          await holding.timeout(_bound);
          expect(await reading.timeout(_bound), _bytes(70, 2));
        });

        test('readers never wait for each other, and a commit never waits '
            'for a reader', () async {
          await a.write('k', _bytes(100, 1));
          final first = await a.coordination.holdRead('k').timeout(_bound);
          final second = await b.coordination.holdRead('k').timeout(_bound);

          await a.write('k', _bytes(70, 2)).timeout(_bound);
          await b.delete('k').timeout(_bound);

          first();
          second();
        });

        test(
          'the sweep removes the garbage of 200 of 2,000 objects and '
          'nothing else, and a write that fills meanwhile commits whole',
          () async {
            for (var i = 0; i < 2000; i++) {
              await a.write('o$i', _bytes(80, i));
            }
            final garbage = <String>{
              for (var i = 0; i < 2000; i += 10)
                a.chunkKeyFor('o$i', _deadGeneration, 0),
            };
            for (final record in garbage) {
              await stack.plant(record);
            }
            final live = _Streamed(a, 'live');
            final liveBytes = _bytes(100, 9);
            live.add(liveBytes.sublist(0, 64));
            await _until(
              () async =>
                  _chunkRecordsIn(await records()) == 2000 * 2 + 200 + 1,
              'the first chunk of the live write is stored',
            );

            await b.sweep();

            final swept = await records();
            expect(swept.intersection(garbage), isEmpty);
            expect(swept, hasLength(2000 * 3 + 1));
            live.add(liveBytes.sublist(64));
            expect(await live.finish(), isNull);
            expect(await a.read('live'), liveBytes);
            for (var i = 0; i < 2000; i++) {
              expect(await b.read('o$i'), _bytes(80, i), reason: 'object $i');
            }
          },
          timeout: t(10),
        );
      });
    }
  });

  group('chunk coordination over a chunk store', () {
    test('the sweep reads the manifest once for a key with no garbage, and '
        'asks for a key alone only when the page holds a candidate', () async {
      final memory = InMemoryBackend();
      final atomic = AtomicBackend(memory);
      final counting = _CountingCoordination();
      final layer = ChunkedBackend(
        backing: atomic,
        chunkSize: 64,
        coordination: counting,
      );
      addTearDown(layer.dispose);
      for (var i = 0; i < 300; i++) {
        await layer.write('o$i', _bytes(80, i));
      }
      final dead = layer.chunkKeyFor('o7', _deadGeneration, 0);
      await memory.write(dead, _bytes(8, 5));
      counting.reset();
      atomic.heads.clear();

      await layer.sweep();

      expect(await memory.exists(dead), isFalse);
      expect(counting.alones, 1, reason: 'only the key with garbage');
      expect(counting.fillQuestions, 1, reason: 'only its one generation');
      expect(
        atomic.heads.where((key) => key.endsWith('__manifest')),
        hasLength(300 + 1),
        reason: 'one read for each key, and a second for the one with garbage',
      );
    });

    test(
      'a cleanup that readers left owed is not lost when a new reader of '
      'the key arrives while the cleanup asks whether the key is alone',
      () async {
        final memory = InMemoryBackend();
        final gated = _GatedCoordination();
        final layer = ChunkedBackend(
          backing: AtomicBackend(memory),
          chunkSize: 64,
          coordination: gated,
        );
        addTearDown(layer.dispose);
        await layer.write('k', _bytes(200, 1));
        final first = StreamIterator(layer.readStream('k'));
        expect(await first.moveNext().timeout(_bound), isTrue);
        await layer.write('k', _bytes(130, 2)).timeout(_bound);

        final question = gated.holdNextAlone();
        await first.cancel().timeout(_bound);
        await question.reached.timeout(_bound);
        final second = StreamIterator(layer.readStream('k'));
        expect(await second.moveNext().timeout(_bound), isTrue);
        question.release();
        await layer.settled().timeout(_bound);
        await second.cancel().timeout(_bound);
        await layer.settled().timeout(_bound);

        final generation = (await layer.manifestFor('k'))!.generation;
        expect(
          {for (final info in await memory.list('')) info.key},
          {
            'k${ChunkedBackend.manifestSuffix}',
            for (var i = 0; i < 3; i++) layer.chunkKeyFor('k', generation, i),
          },
        );
      },
    );

    test('a commit on a store with nothing owed asks the coordination for one '
        'hold of its key and nothing else', () async {
      final counting = _CountingCoordination();
      final layer = ChunkedBackend(
        backing: AtomicBackend(InMemoryBackend()),
        chunkSize: 64,
        coordination: counting,
      );
      addTearDown(layer.dispose);
      await layer.write('k', _bytes(200, 1));
      counting.reset();

      await layer.write('k', _bytes(130, 2));
      await layer.write('j', _bytes(130, 3));
      await layer.delete('k');
      await layer.settled();

      expect(counting.alones, 3, reason: 'one hold for each commit');
      expect(
        counting.fillQuestions,
        0,
        reason: 'the chunks a commit replaces are named by the manifest',
      );
    });

    test('a commit asks about no generation before its step, however much '
        'garbage the key holds', () async {
      final atomic = AtomicBackend(InMemoryBackend());
      final counting = _CountingCoordination();
      ChunkedBackend layerOf() => ChunkedBackend(
        backing: atomic,
        chunkSize: 64,
        coordination: counting,
      );
      final a = layerOf();
      final b = layerOf();
      addTearDown(a.dispose);
      addTearDown(b.dispose);
      await a.write('k', _bytes(200, 1));
      // A reader of a third instance: every commit meanwhile leaves the
      // generation it replaces.
      final leave = await counting.holdRead('k');
      for (var salt = 2; salt < 12; salt++) {
        await a.write('k', _bytes(200, salt));
      }
      await a.settled();
      leave();
      final version = (await a.head('k'))!.version;
      counting.reset();

      final held = atomic.holdNextApply();
      final write = a
          .write('k', _bytes(130, 20), WriteOptions(ifMatch: version))
          .then<Object?>((_) => null, onError: (Object error) => error);
      await held.reached.timeout(_bound);
      expect(counting.fillQuestions, 0);

      await b.write('k', _bytes(70, 30)).timeout(_bound);
      held.release();
      expect(await write.timeout(_bound), isA<PreconditionFailedError>());
      expect(await a.read('k'), _bytes(70, 30));
    });

    test('the sweep stops between pages when the layer is disposed, and '
        'dispose waits for the page in flight', () async {
      final stack = atomicSwapStack();
      addTearDown(stack.close);
      final a = stack.a;
      for (var i = 0; i < 1200; i++) {
        await a.write('o$i', _bytes(10, i));
      }
      final early = a.chunkKeyFor('aaa', _deadGeneration, 0);
      final late = a.chunkKeyFor('zzz', _deadGeneration, 0);
      await stack.plant(early);
      await stack.plant(late);

      final Hold held = stack.holdNextWrite();
      final sweeping = a.sweep();
      await held.reached.timeout(_bound);
      final disposing = a.dispose();
      held.release();
      await disposing.timeout(_bound);
      await sweeping.timeout(_bound);

      final left = await stack.records();
      expect(left, isNot(contains(early)), reason: 'the page in flight ended');
      expect(left, contains(late), reason: 'the walk stopped before the end');
    });
  });

  group('a buffered write over a store with no chunk store', () {
    late FaultyBackend faulty;
    late ChunkedBackend a;
    late ChunkedBackend b;

    setUp(() {
      final memory = InMemoryBackend();
      faulty = FaultyBackend(memory);
      final shared = MemoryChunkCoordination();
      a = ChunkedBackend(backing: faulty, chunkSize: 64, coordination: shared);
      b = ChunkedBackend(backing: memory, chunkSize: 64, coordination: shared);
    });

    tearDown(() async {
      await a.dispose();
      await b.dispose();
    });

    int chunkWrites() => faulty.writtenKeys.where(_chunkRecord.hasMatch).length;

    test('puts its chunks outside the hold of the key: a reader that arrives '
        'meanwhile does not wait', () async {
      await a.write('k', _bytes(100, 1));
      final held = faulty.holdNextWrite((key) => key.endsWith('__c1'));
      final writing = a.write('k', _bytes(200, 2));
      await held.reached.timeout(_bound);

      expect(await b.read('k').timeout(_bound), _bytes(100, 1));

      held.release();
      await writing.timeout(_bound);
      expect(await b.read('k'), _bytes(200, 2));
    });

    test(
      'puts its chunks once when it loses a round to another instance',
      () async {
        await a.write('k', _bytes(100, 1));
        faulty.writtenKeys.clear();
        final held = faulty.holdNextWrite(
          (key) => key.endsWith(ChunkedBackend.manifestSuffix),
        );
        final writing = a.write('k', _bytes(200, 2));
        await held.reached.timeout(_bound);

        await b.write('k', _bytes(70, 3));
        held.release();
        await writing.timeout(_bound);

        expect(await b.read('k'), _bytes(200, 2));
        expect(chunkWrites(), 4, reason: 'four chunks of 64 bytes, put once');
      },
    );
  });

  group('a generation another writer holds', () {
    Future<void> withDrawn(List<int> draws) async {
      final saved = ChunkedBackend.random;
      ChunkedBackend.random = _Scripted(draws);
      addTearDown(() => ChunkedBackend.random = saved);
    }

    // The generation that two draws of `0` then `n` make is 10^9 + n.
    const first = 1000000007;

    for (final MapEntry(key: name, value: create) in stacks.entries) {
      test('$name: a streamed write draws again when its generation is '
          'held', () async {
        final stack = create(separate: false);
        addTearDown(stack.close);
        final taken = await stack.a.coordination.holdFill('k', first);
        expect(taken, isNotNull);
        await withDrawn([0, 7, 0, 8]);

        final bytes = _bytes(100, 1);
        await stack.b.writeStream('k', Stream.value(bytes));

        expect((await stack.b.manifestFor('k'))!.generation, first + 1);
        expect(await stack.b.read('k'), bytes);
        expect(await stack.a.coordination.isFilling('k', first), isTrue);
        taken!();
      });

      test('$name: a write that finds eight generations held fails and holds '
          'nothing', () async {
        final stack = create(separate: false);
        addTearDown(stack.close);
        final taken = await stack.a.coordination.holdFill('k', first);
        await withDrawn([
          for (var i = 0; i < 8; i++) ...[0, 7],
        ]);

        await expectLater(
          stack.b.writeStream('k', Stream.value(_bytes(100, 1))),
          throwsA(
            isA<WriteError>().having(
              (e) => e.cause,
              'cause',
              contains('no free generation'),
            ),
          ),
        );

        expect(stack.b.keyStateIsEmpty, isTrue);
        expect(await stack.records(), isEmpty);
        taken!();
      });
    }
  });

  group('layers that do not see each other', () {
    for (final MapEntry(key: name, value: create) in stacks.entries) {
      test('$name: a prefix delete still fails the write it crossed', () async {
        final stack = create(separate: true);
        addTearDown(stack.close);
        final bytes = _bytes(200, 1);
        final filling = _Streamed(stack.a, 'p/k');
        filling.add(bytes.sublist(0, 64));
        filling.add(bytes.sublist(64, 128));
        await _until(
          () async => _chunkRecordsIn(await stack.records()) == 2,
          'two chunk records are stored',
        );

        await stack.b.deletePrefix('p/').timeout(_bound);
        filling.add(bytes.sublist(128));

        expect(await filling.finish(), isA<WriteError>());
        expect(await stack.a.head('p/k'), isNull);
        expect(await stack.records(), isEmpty);
      });
    }
  });
}
