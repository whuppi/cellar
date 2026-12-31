/// How long one call of a cellar holds the isolate that makes it, and the law
/// that this time does not grow with the data.
///
/// The law compares a call with itself. The same bytes, or the same number of
/// objects, go through once as one large call and once as many small ones, the two
/// in turn, and every ask for a turn of the event loop is given one. So both sides
/// do the same work, make the same garbage and meet the same machine, and what
/// differs is how much one call holds at once. The large call may hold the isolate
/// for twice as long as the longest of the small ones: the 2 is room for one piece
/// of work that meets another, and a healthy call that needs more has something in
/// it that grows. The share of the event loop is added: it is the time that every
/// block of an application may have already, so a difference under it is not worth
/// a red, and without it the limit of a quick call is under one ordinary garbage
/// collection. Two steps of the clock are added too, and where the platform itself
/// hands over something as long as the body in one step, the time of that step,
/// measured with no cellar in it.
///
/// A garbage collection counts: it holds the isolate too, and a call that keeps
/// more alive for more data makes it longer.
///
/// Only a program compiled ahead of time is held to the law: the VM's own compiler
/// holds up the loop it compiles, which no released application has. A call over
/// the limit is measured again, and is red after three times in a row. `BLOCK_LAW`
/// in the Makefile says whether a compiled run is judged or only prints its ratio,
/// which the shared machines of CI do. A scenario is fit to be judged on a platform
/// when, of 30 runs of a healthy tree there, at most one is over the limit and the
/// middle one is at most 0.85 of it.
///
/// What it holds alone: a step that nobody made pause, such as a new loop over the
/// whole body. asks_battery.dart counts the asks that exist, with no clock, and
/// sees no such loop.
///
/// What it does not hold:
///
/// - A step shorter than the share and twice the small calls' block, about 1 ms on
///   an M4 Pro. The same step takes about 10 ms on a machine ten times slower. A
///   body of 16 MiB copied in one step is one: 0.9 ms there, compiled or as
///   JavaScript. WebAssembly shows it, at 3 times the limit, and so does a desktop
///   of 2017, at 1.6 times.
/// - 65,536 names gone through in one step with a string made for each, in a
///   browser. A compiled program shows it, at twice the limit.
/// - What a call keeps alive. A file read in one call instead of slices, and an
///   encrypted read that keeps every opened chunk, cost memory. No test holds
///   either today.
/// - The time of `list`, whose answer grows with the data and is copied by the
///   collector, and two scenarios more, each with its reason beside it. They are
///   printed and not judged.
///
/// Every scenario also prints how long it holds the isolate when a loop takes a
/// turn by the share of the event loop, as in an application:
/// `freeze: <scenario> <size> min <ms> median <ms> max <ms>`.
library;

import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/foundation/event_loop/loop_share.dart'
    show LoopShare, debugEveryAskTurns;
import 'package:test/test.dart';

import '../harness/longest_block.dart';
import '../harness/machine_pace.dart';
import '../harness/part_stacks.dart';
import '../harness/test_encryption.dart';
import '../harness/test_seal_ciphers.dart';
import '../harness/timeouts.dart';
import '../harness/turning_part_store.dart';

const int _mebibyte = 1024 * 1024;

/// The two bodies of the scenarios that count bytes. The smaller is one whole piece
/// of the largest loop, a slice of a file, and less than one part of a store, so
/// that a part taken in one step shows.
const int _smallBody = 256 * 1024;
const int _largeBody = 16 * _mebibyte;

/// The two stores of the scenarios that count objects.
const (int, int) _stores = (512, 8192);

/// How often each side of the law is measured, and the least of them taken.
const int _runs = 9;

/// The runs where nothing is judged: enough to see a change, and an old browser on a
/// shared machine needs minutes for each.
const int _printedRuns = 3;

/// How often a call is measured before it is said to break the law.
const int _attempts = 3;

/// The tag of the tests that hold to the law.
const String blockingTag = 'blocking';

/// A bucket that keeps a checksum with every object and checks it at every
/// read, which a store built for this battery has to do.
const BucketConfig blockingBucket = BucketConfig(
  checksum: true,
  verifyReads: true,
);

/// Builds a cellar that is not open yet: each call answers another cellar over
/// the same store. The cellars and the store end with the test.
typedef BlockingStore = Cellar Function({CellarEncryption? encryption});

/// Registers every scenario over the stores that [create] makes, one for each
/// test.
///
/// [listed] are the two numbers of objects a listing is measured over, and
/// [readSlice] the smaller body of a read, for a store whose largest slice is
/// longer than that of the other loops.
void runBlockingBattery(
  String label,
  Future<BlockingStore> Function() create, {
  (int, int) listed = _stores,
  int readSlice = _smallBody,
}) {
  Future<Cellar> opened({required bool encrypted}) async {
    final store = await create();
    final cellar = store(
      encryption: encrypted
          ? testEncryption(cipher: quickCipher, chunkSize: 64 * 1024)
          : null,
    );
    await cellar.open();
    return cellar;
  }

  Future<Cellar> filled(int count) async {
    final store = await create();
    await fillStore(store, count);
    final cellar = store();
    await cellar.open();
    return cellar;
  }

  group('a call holds the isolate no longer for more data, over $label', () {
    for (final encrypted in [false, true]) {
      final kind = encrypted ? 'encrypted ' : '';

      test('${kind}write of a buffer', () async {
        final cellar = await opened(encrypted: encrypted);
        await holdBytesLaw('$label, ${kind}write', (size) async {
          final bytes = _bytes(size);
          return () => cellar.write('$size', bytes);
        });
      }, timeout: t(60));

      test('${kind}read of a buffer', () async {
        final cellar = await opened(encrypted: encrypted);
        await holdBytesLaw(
          '$label, ${kind}read',
          (size) async {
            await cellar.write('$size', _bytes(size));
            return () => cellar.read('$size');
          },
          small: readSlice,
          platformStep: _newList,
        );
      }, timeout: t(60));

      test('${kind}writeStream of one chunk', () async {
        final cellar = await opened(encrypted: encrypted);
        await holdBytesLaw('$label, ${kind}writeStream', (size) async {
          final bytes = _bytes(size);
          return () => cellar.writeStream('$size', Stream.value(bytes));
        });
      }, timeout: t(60));
    }

    test('open of a store with many objects', () async {
      Cellar? last;
      await holdObjectsLaw('$label, open', (count) async {
        final store = await create();
        await fillStore(store, count);
        return () => (last = store()).open();
      }, before: (_) async => last?.dispose());
    }, timeout: t(60));

    test('walk of many keys', () async {
      await holdObjectsLaw('$label, walk', (count) async {
        final cellar = await filled(count);
        expect(await cellar.walk('').length, count);
        return () => cellar.walk('').drain<void>();
      }, stores: listed);
    }, timeout: t(60));

    test('a page of many keys', () async {
      await holdObjectsLaw('$label, listPage', (count) async {
        final cellar = await filled(count);
        return () => cellar.listPage('', limit: 4);
      }, stores: listed);
    }, timeout: t(60));

    test('list of many keys, printed', () async {
      final (small, large) = listed;
      for (final count in [small, large]) {
        final cellar = await filled(count);
        await _printFreeze(
          '$label, list',
          '$count objects',
          () => cellar.list(''),
          _printedRuns,
          null,
        );
      }
    }, timeout: t(60));
  }, tags: blockingTag);
}

/// The scenarios over the part store engine.
void runPartStoreBlockingBattery() => runBlockingBattery(
  'PartStoreBackend',
  () => partStoreOfTurns(handsOver: true),
);

/// A part store with parts of 1 MiB, whose every answer takes a turn. With
/// [handsOver], a copy that the store makes of a part is not measured as cellar's.
Future<BlockingStore> partStoreOfTurns({bool handsOver = false}) async {
  final parts = TurningPartStore(
    maxValueBytes: _mebibyte,
    handsOver: handsOver,
  );
  return ({CellarEncryption? encryption}) {
    final backend = partStoreBackend(
      store: parts,
      partSize: _mebibyte,
      checksum: true,
      verifyReads: true,
    );
    final cellar = Cellar.withBackends(
      {'main': backend},
      defaultBucket: 'main',
      encryption: encryption,
    );
    addTearDown(() async {
      await cellar.dispose();
      await backend.dispose();
    });
    return cellar;
  };
}

/// A list as long as the body a whole read answers. Compiled to WebAssembly, Dart
/// writes zeros over a new one in one step.
Future<void> _newList() async => Uint8List(_largeBody).length;

Uint8List _bytes(int size) {
  final bytes = Uint8List(size);
  for (var i = 0; i < size; i++) {
    bytes[i] = i * 7 + 3;
  }
  return bytes;
}

/// Writes objects until [store] holds [count].
Future<void> fillStore(BlockingStore store, int count) async {
  final cellar = store();
  await cellar.open();
  final held = (await cellar.listKeys('')).length;
  const atOnce = 32;
  for (var i = held; i < count; i += atOnce) {
    await Future.wait([
      for (var j = i; j < count && j < i + atOnce; j++)
        cellar.write('folder/${'$j'.padLeft(6, '0')}', _bytes(1)),
    ]);
  }
  await cellar.dispose();
}

/// Brings the store to one size and answers the call to measure.
typedef PrepareSize = Future<Future<void> Function()> Function(int size);

/// The law over bodies of [small] bytes and one of [large]. [before] brings the
/// store back to the size before each call, for a call that can be made only once.
/// [platformStep] is what the platform does in one step for [large] bytes.
Future<void> holdBytesLaw(
  String scenario,
  PrepareSize prepare, {
  int small = _smallBody,
  int large = _largeBody,
  Future<void> Function(int size)? before,
  Future<void> Function()? platformStep,
}) => _law(
  scenario,
  (small, large),
  (size) => '${size ~/ 1024} KiB',
  prepare,
  before,
  platformStep,
);

/// The law over two [stores] of so many objects. [before] is as in
/// [holdBytesLaw]. With [judged] off, the ratio is printed and fails nothing: for
/// a call that keeps something for each object, which the collector copies.
Future<void> holdObjectsLaw(
  String scenario,
  PrepareSize prepare, {
  (int, int) stores = _stores,
  Future<void> Function(int count)? before,
  bool judged = true,
}) => _law(
  scenario,
  stores,
  (count) => '$count objects',
  prepare,
  before,
  null,
  judged: judged,
);

Future<void> _law(
  String scenario,
  (int, int) sizes,
  String Function(int size) named,
  PrepareSize prepare,
  Future<void> Function(int size)? before,
  Future<void> Function()? platformStep, {
  bool judged = true,
}) async {
  final (small, large) = sizes;
  final times = large ~/ small;
  final smallCall = await prepare(small);
  final largeCall = await prepare(large);
  Future<void> Function()? to(int size) =>
      before == null ? null : () => before(size);

  final held = judged && isCompiledAhead && await _isJudged;
  final runs = held ? _runs : _printedRuns;
  await _printFreeze(scenario, named(small), smallCall, runs, to(small));
  await _printFreeze(scenario, named(large), largeCall, runs, to(large));
  if (!isCompiledAhead) return;

  final step = platformStep == null
      ? Duration.zero
      : (await blockSpread(platformStep, runs: runs)).min;
  for (var attempt = 1; ; attempt++) {
    final (few, many) = await _everyAskTurning(() async {
      Duration? few;
      Duration? many;
      for (var run = 0; run < runs; run++) {
        few = _least(
          few,
          await longestBlockOf(smallCall, times: times, before: to(small)),
        );
        many = _least(many, await longestBlockOf(largeCall, before: to(large)));
      }
      return (few!, many!);
    });
    final clock = clockStep();
    final limit = few * 2 + clock * 2 + step + LoopShare.share;
    final ratio = many.inMicroseconds / limit.inMicroseconds;
    print(
      'law: $scenario, ${held ? 'judged' : 'printed'}, '
      '${ratio.toStringAsFixed(2)} of the limit: ${named(large)} ${_ms(many)}, '
      '$times x ${named(small)} ${_ms(few)}, clock ${_ms(clock)}, '
      'platform ${_ms(step)}',
    );
    if (!held || many <= limit) return;
    // A busy moment of the machine is over by then, and a missing pause is not.
    if (attempt < _attempts) continue;
    fail(
      'one call of ${named(large)} held the isolate for ${_ms(many)} ms, over '
      'the limit of ${_ms(limit)} ms, $_attempts times in a row, and none of '
      '$times calls of ${named(small)} for more than ${_ms(few)} ms, so work of '
      'this call does not pause',
    );
  }
}

/// Whether a compiled run is held to the law, or only prints how near it came.
final Future<bool> _isJudged = () async {
  final asked = await spawnHybridUri('../harness/block_law_hybrid.dart')
      .stream
      .first;
  return switch (asked) {
    '' || 'judged' => true,
    'printed' => false,
    _ => throw StateError('BLOCK_LAW is judged or printed, and not $asked'),
  };
}();

/// Runs [work] while every ask for a turn of the event loop is given one.
Future<T> _everyAskTurning<T>(Future<T> Function() work) async {
  final before = debugEveryAskTurns;
  debugEveryAskTurns = () {};
  try {
    return await work();
  } finally {
    debugEveryAskTurns = before;
  }
}

Duration _least(Duration? a, Duration b) => a == null || b < a ? b : a;

/// Prints how long [call] holds the isolate as an application meets it.
Future<void> _printFreeze(
  String scenario,
  String size,
  Future<void> Function() call,
  int runs,
  Future<void> Function()? before,
) async {
  final spread = await blockSpread(call, runs: runs, before: before);
  print(
    'freeze: $scenario $size min ${_ms(spread.min)} '
    'median ${_ms(spread.median)} max ${_ms(spread.max)}',
  );
}

String _ms(Duration time) => (time.inMicroseconds / 1000).toStringAsFixed(3);
