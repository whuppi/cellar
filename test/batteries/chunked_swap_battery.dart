import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/decorators/chunked/chunk_coordination.dart';
import 'package:test/test.dart';

import '../harness/atomic_backend.dart';
import '../harness/faulty_backend.dart';
import '../harness/hold.dart';
import '../harness/in_memory_backend.dart';
import '../harness/timeouts.dart';

/// Two chunk layers on one store, and the hooks the battery needs on the first
/// of them.
typedef SwapStack = ({
  ChunkedBackend a,
  ChunkedBackend b,

  /// The record keys the store holds.
  Future<Set<String>> Function() records,

  /// Disposes both layers and what they were built over.
  Future<void> Function() close,

  /// Holds the next write of layer [a] just before its commit step (over a
  /// store with no chunk step, just before its manifest is written).
  Hold Function() holdNextWrite,

  /// Puts a chunk record straight into the store, as a writer that died left
  /// it.
  Future<void> Function(String recordKey) plant,

  /// Holds the next delete of layer [a] just before its commit step.
  Hold Function() holdNextDelete,

  /// Holds the next metadata change of layer [a] just before its change, or
  /// null when a metadata change is one step that no hold can split.
  Hold Function()? holdNextMetadata,

  /// Makes every check of the commit steps of layer [a] fail.
  void Function() failEveryCheck,

  /// How many checks failed since [failEveryCheck].
  int Function() failedChecks,

  /// Runs [action] once, after the next read of a manifest by layer [a],
  /// before the read returns, or null when the stack has no such hook.
  void Function(Future<void> Function() action)? afterNextManifestRead,

  /// Whether layer [a] offers a move.
  bool moves,
});

const int _chunkSize = 64;

Future<void> Function(String) _planter(InMemoryBackend memory) =>
    (recordKey) => memory.write(recordKey, _bytes(8, 5));

/// Two layers on one `AtomicBackend`: the chunk layer over a chunk store. The
/// layers see each other's readers and writers through one coordination, as
/// two tabs do; with [separate] each has its own, as two that do not see each
/// other.
SwapStack atomicSwapStack({bool separate = false}) {
  final memory = InMemoryBackend();
  final atomic = AtomicBackend(memory);
  final shared = MemoryChunkCoordination();
  final a = ChunkedBackend(
    backing: atomic,
    chunkSize: _chunkSize,
    coordination: shared,
  );
  final b = ChunkedBackend(
    backing: atomic,
    chunkSize: _chunkSize,
    coordination: separate ? MemoryChunkCoordination() : shared,
  );
  return (
    a: a,
    b: b,
    records: () async => {for (final info in await memory.list('')) info.key},
    close: () async {
      await a.dispose();
      await b.dispose();
    },
    holdNextWrite: atomic.holdNextApply,
    plant: _planter(memory),
    holdNextDelete: atomic.holdNextApply,
    holdNextMetadata: null,
    failEveryCheck: () => atomic.failEveryCheck = true,
    failedChecks: () => atomic.failedChecks,
    afterNextManifestRead: (action) => atomic.afterManifestHead = action,
    moves: true,
  );
}

/// Two layers on one in-memory store that has conditions and no chunk store;
/// [separate] as for [atomicSwapStack].
SwapStack conditionalSwapStack({bool separate = false}) {
  final memory = InMemoryBackend();
  final faulty = FaultyBackend(memory);
  final shared = MemoryChunkCoordination();
  final a = ChunkedBackend(
    backing: faulty,
    chunkSize: _chunkSize,
    coordination: shared,
  );
  final b = ChunkedBackend(
    backing: memory,
    chunkSize: _chunkSize,
    coordination: separate ? MemoryChunkCoordination() : shared,
  );
  return (
    a: a,
    b: b,
    records: () async => {for (final info in await memory.list('')) info.key},
    close: () async {
      await a.dispose();
      await b.dispose();
    },
    holdNextWrite: () => faulty.holdNextWrite(
      (key) => key.endsWith(ChunkedBackend.manifestSuffix),
    ),
    plant: _planter(memory),
    holdNextDelete: () => faulty.holdNextDelete(
      (key) => key.endsWith(ChunkedBackend.manifestSuffix),
    ),
    holdNextMetadata: () => faulty.holdNextUpdateMetadata().hold,
    failEveryCheck: () => faulty.failConditionalWrites = true,
    failedChecks: () => faulty.failedConditionalWrites,
    afterNextManifestRead: null,
    moves: false,
  );
}

Uint8List _bytes(int length, int salt) =>
    Uint8List.fromList(List.generate(length, (i) => (i * 7 + salt) % 256));

Future<PreconditionFailedError> _failure(Future<void> Function() call) async {
  try {
    await call();
  } on PreconditionFailedError catch (error) {
    return error;
  }
  fail('the condition held and the call went through');
}

/// Two chunk layers over one store: what each does when the other changes the
/// object between its read and its commit.
void runChunkedSwapBattery() => runChunkedSwapStacks({
  'over a chunk store': atomicSwapStack,
  'over a store with conditions and no chunk store': conditionalSwapStack,
});

/// [runChunkedSwapBattery] over the stacks of [stacks], by name.
void runChunkedSwapStacks(Map<String, SwapStack Function()> stacks) {
  group('chunked swap', () {
    for (final MapEntry(key: name, value: create) in stacks.entries) {
      group(name, () {
        late SwapStack stack;
        late ChunkedBackend a;
        late ChunkedBackend b;

        setUp(() {
          stack = create();
          a = stack.a;
          b = stack.b;
        });

        tearDown(() => stack.close());

        Future<Set<String>> records() => stack.records();

        /// The objects' records are all there, and once the garbage that the
        /// hold of the other layer kept is swept, they are all there is.
        Future<void> expectRecordsAfterSweep(Set<String> named) async {
          expect(await records(), containsAll(named));
          await b.sweep();
          expect(await records(), named);
        }

        /// The manifest and the [chunkCount] chunk records the manifest of
        /// [key] names now: generations are random, so they are read.
        Future<Set<String>> recordsOf(String key, int chunkCount) async {
          final generation = (await a.manifestFor(key))!.generation;
          return {
            '$key${ChunkedBackend.manifestSuffix}',
            for (var i = 0; i < chunkCount; i++)
              a.chunkKeyFor(key, generation, i),
          };
        }

        test('a conditional write held before its step fails when the other '
            'layer overwrites, and the object reads whole', () async {
          await a.write('k', _bytes(200, 1));
          final version = (await a.head('k'))!.version;
          final held = stack.holdNextWrite();
          final write = _failure(
            () => a.write('k', _bytes(130, 2), WriteOptions(ifMatch: version)),
          );
          await held.reached;

          await b.write('k', _bytes(70, 3));
          final theirs = (await b.head('k'))!.version;
          held.release();
          final error = await write;

          expect(error.key, 'k');
          expect(error.expected, version);
          expect(error.actual, theirs);
          expect(await b.read('k'), _bytes(70, 3));
          await expectRecordsAfterSweep(await recordsOf('k', 2));
        });

        test('an ifAbsent write held before its step fails when the other '
            'layer creates the key', () async {
          final held = stack.holdNextWrite();
          final write = _failure(
            () => a.write(
              'k',
              _bytes(130, 2),
              const WriteOptions(ifAbsent: true),
            ),
          );
          await held.reached;

          await b.write('k', _bytes(70, 3));
          final theirs = (await b.head('k'))!.version;
          held.release();
          final error = await write;

          expect(error.key, 'k');
          expect(error.expected, isNull);
          expect(error.actual, theirs);
          expect(await b.read('k'), _bytes(70, 3));
          await expectRecordsAfterSweep(await recordsOf('k', 2));
        });

        test('an unconditional write held before its step lands after one '
            'more round, and reports the size it replaced', () async {
          await a.write('k', _bytes(200, 1));
          final reports = <StoredBytesReport>[];
          final stop = a.capabilities.storedBytes!.listen(reports.add);
          final held = stack.holdNextWrite();
          final write = a.write('k', _bytes(130, 2));
          await held.reached;

          await b.write('k', _bytes(70, 3));
          held.release();
          await write;
          stop();

          expect(await a.read('k'), _bytes(130, 2));
          expect(
            [
              for (final report in reports)
                switch (report) {
                  StoredBytesChanging(:final before) => 'changing $before',
                  StoredBytesChanged(:final before, :final after) =>
                    'changed $before $after',
                  StoredBytesUnknown() => 'unknown',
                },
            ],
            [
              'changing 200',
              'changed 200 200',
              'changing 70',
              'changed 70 130',
            ],
          );
        });

        test('a delete with ifMatch held before its step fails when the other '
            'layer overwrites', () async {
          await a.write('k', _bytes(200, 1));
          final version = (await a.head('k'))!.version!;
          final held = stack.holdNextDelete();
          final delete = _failure(() => a.delete('k', ifMatch: version));
          await held.reached;

          await b.write('k', _bytes(70, 3));
          held.release();
          final error = await delete;

          expect(error.key, 'k');
          expect(error.expected, version);
          expect(error.actual, (await b.head('k'))!.version);
          expect(await b.read('k'), _bytes(70, 3));
          await expectRecordsAfterSweep(await recordsOf('k', 2));
        });

        test('a store that always fails the check gives a WriteError after '
            '32 rounds and leaves no chunk record', () async {
          stack.failEveryCheck();

          await expectLater(
            a.write('k', _bytes(200, 1)),
            throwsA(isA<WriteError>().having((e) => e.key, 'key', 'k')),
          );

          expect(stack.failedChecks(), 32);
          expect(await records(), isEmpty);
        });

        test('two layers that each add one to a counter 500 times make '
            '1,000', () async {
          Uint8List text(int value) => Uint8List.fromList('$value'.codeUnits);
          WriteOptions holding(int value, {String? ifMatch}) =>
              WriteOptions(metadata: {'n': '$value'}, ifMatch: ifMatch);
          await a.write('n', text(0), holding(0));

          // The count is read from the metadata of the head, which comes
          // with the version it is conditional on.
          Future<void> count(ChunkedBackend layer) async {
            for (var i = 0; i < 500; i++) {
              for (var attempt = 0; attempt < 10000; attempt++) {
                final info = (await layer.head('n'))!;
                final value = int.parse(info.metadata['n']!);
                try {
                  await layer.write(
                    'n',
                    text(value + 1),
                    holding(value + 1, ifMatch: info.version),
                  );
                  break;
                } on PreconditionFailedError {
                  continue;
                }
              }
            }
          }

          await Future.wait([count(a), count(b)]);

          expect(String.fromCharCodes(await a.read('n')), '1000');
          expect((await a.head('n'))!.metadata, {'n': '1000'});
        }, timeout: t(20));

        test('two layers that each add one to a counter they read as bytes '
            '500 times make 1,000', () async {
          Uint8List text(int value) => Uint8List.fromList('$value'.codeUnits);
          await a.write('n', text(0));

          // The version comes first and the bytes after: when the other
          // layer overwrote in between, the bytes are newer than the
          // version, the condition fails and the layer reads again. The
          // read itself finishes on the object it started on while the
          // other layer overwrites.
          Future<void> count(ChunkedBackend layer) async {
            for (var i = 0; i < 500; i++) {
              for (var attempt = 0; attempt < 10000; attempt++) {
                final version = (await layer.head('n'))!.version;
                final value = int.parse(
                  String.fromCharCodes(await layer.read('n')),
                );
                try {
                  await layer.write(
                    'n',
                    text(value + 1),
                    WriteOptions(ifMatch: version),
                  );
                  break;
                } on PreconditionFailedError {
                  continue;
                }
              }
            }
          }

          await Future.wait([count(a), count(b)]);

          expect(String.fromCharCodes(await a.read('n')), '1000');
          await expectRecordsAfterSweep(await recordsOf('n', 1));
        }, timeout: t(9));

        test('patchMetadata of different names from two layers at once keeps '
            'both', () async {
          final cellarA = Cellar.withBackends({
            'default': a,
          }, defaultBucket: 'default');
          final cellarB = Cellar.withBackends({
            'default': b,
          }, defaultBucket: 'default');
          await cellarA.open();
          await cellarB.open();
          addTearDown(cellarA.close);
          addTearDown(cellarB.close);

          for (var round = 0; round < 200; round++) {
            await a.write(
              'k',
              _bytes(100, round),
              const WriteOptions(metadata: {'keep': 'me'}),
            );
            await Future.wait([
              cellarA.patchMetadata('k', set: {'a': '$round'}),
              cellarB.patchMetadata('k', set: {'b': '$round'}),
            ]);

            expect((await a.head('k'))!.metadata, {
              'keep': 'me',
              'a': '$round',
              'b': '$round',
            }, reason: 'round $round');
          }
          expect(await a.read('k'), _bytes(100, 199));
        }, timeout: t(20));

        if (stack0(create).holdNextMetadata != null) {
          test('a metadata change held before its write reads again when the '
              'other layer overwrites, and the object reads whole', () async {
            await a.write('k', _bytes(200, 1));
            final held = stack.holdNextMetadata!();
            final change = a.updateMetadata('k', metadata: {'x': '1'});
            await held.reached;

            await b.write('k', _bytes(70, 3));
            held.release();
            await change;

            expect(await a.read('k'), _bytes(70, 3));
            expect((await a.head('k'))!.metadata, {'x': '1'});
            expect(await records(), await recordsOf('k', 2));
          });
        }

        if (stack0(create).moves) {
          test(
            'a move held before its step carries the new metadata of its '
            'source, and fails when the other layer deletes the source',
            () async {
              await a.write('src', _bytes(200, 1));
              final held = stack.holdNextWrite();
              final move = a.capabilities.move!.move('src', 'dst');
              await held.reached;

              await b.updateMetadata('src', metadata: {'m': '2'});
              held.release();
              await move;

              expect(await a.read('dst'), _bytes(200, 1));
              expect((await a.head('dst'))!.metadata, {'m': '2'});
              expect(await a.head('src'), isNull);
              final dst = await recordsOf('dst', 4);
              expect(await records(), dst);

              await a.write('src2', _bytes(200, 4));
              final held2 = stack.holdNextWrite();
              final move2 = a.capabilities.move!.move('src2', 'dst2');
              await held2.reached;

              await b.delete('src2');
              held2.release();
              await expectLater(move2, throwsA(isA<FileNotFoundError>()));

              expect(await a.head('dst2'), isNull);
              await expectRecordsAfterSweep(dst);
            },
          );
        }

        if (stack0(create).afterNextManifestRead != null) {
          test('an owed cleanup that read a stale manifest removes nothing of '
              'the current generation', () async {
            await a.write('k', _bytes(200, 1));
            final reading = StreamIterator(a.readStream('k'));
            await reading.moveNext();
            await a.write('k', _bytes(130, 2));
            stack.afterNextManifestRead!(() => b.write('k', _bytes(150, 3)));

            await reading.cancel();
            await a.settled();

            expect(await b.read('k'), _bytes(150, 3));
            await expectRecordsAfterSweep(await recordsOf('k', 3));
          });

          test('an owed cleanup removes the garbage it found although the '
              'other layer overwrites while it works', () async {
            await a.write('k', _bytes(200, 1));
            final reading = StreamIterator(a.readStream('k'));
            await reading.moveNext();
            for (var salt = 2; salt < 7; salt++) {
              await a.write('k', _bytes(130, salt));
            }
            final replaced = await recordsOf('k', 3);
            stack.afterNextManifestRead!(() => b.write('k', _bytes(150, 9)));

            await reading.cancel();
            await a.settled();

            expect(await b.read('k'), _bytes(150, 9));
            // The cleanup read the manifest just before the other layer
            // replaced it: the chunks that manifest named stay, and are the
            // other layer's to remove.
            expect(await records(), {...replaced, ...await recordsOf('k', 3)});
          });
        }
      });
    }
  });
}

/// A stack built only to read what it offers.
SwapStack stack0(SwapStack Function() create) => create();
