/// The lifecycle runner's known total against a fresh walk, over seeded random
/// sequences of writes, deletes, copies, moves, prefix deletes and passes,
/// some of which run writes between the pages of a walk.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart' show Lifecycle;
import 'package:cellar/src/cellar/lifecycle/lifecycle_runner.dart';
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/capability_wrapper.dart';
import '../harness/step_log.dart';
import '../harness/timeouts.dart';
import 'stored_bytes_battery.dart';

const _bound = Duration(seconds: 10);

/// A backend that runs the callback filed under `n` in `afterEntry` once, after
/// the nth entry of a walk has been taken by the runner.
final class _BetweenPages extends CapabilityWrapper {
  _BetweenPages(super.inner) : super(passesOn: true);

  final Map<int, Future<void> Function()> afterEntry = {};
  int _entry = 0;

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) async* {
    _entry = 0;
    await for (final entry in super.walk(prefix, withInfo: withInfo)) {
      yield entry;
      _entry++;
      final act = afterEntry.remove(_entry);
      if (act != null) await act();
    }
  }
}

const _folders = ['a', 'b', 'c'];
final _keys = [
  for (final folder in _folders)
    for (var i = 0; i < 4; i++) '$folder/k$i',
];

Uint8List _bytes(int length, int salt) =>
    bytesBy(length, (i) => (i * 5 + salt) % 251);

/// What one run of a seed did, for the report of a failure and the counts.
final class _Counts {
  int checks = 0;
  int known = 0;
  int estimated = 0;
}

/// Runs the model test over every backend that needs no platform, with
/// [seeds] seeds each, and [slowSeeds] for the stacks over a slow backing
/// when given. A turn of the slow backing is a timer, which a browser holds
/// for milliseconds, so the web suite gives those stacks fewer seeds; the
/// native suite runs them all.
void runPureStoredTotalModelBatteries({required int seeds, int? slowSeeds}) {
  for (final (name, make) in pureStoredBytesBackends()) {
    runStoredTotalModelBattery(
      name,
      make,
      seeds: name.contains('slow backing') ? slowSeeds ?? seeds : seeds,
    );
  }
}

/// Runs [seeds] seeded sequences of [steps] steps over a fresh stack of
/// [create] each, once with a `maxTouched` of 4 and once with 1024, each
/// without and with `enforceOnWrite`.
void runStoredTotalModelBattery(
  String label,
  FutureOr<StoredBytesStack> Function() create, {
  required int seeds,
  int steps = 200,
}) {
  for (final enforce in [false, true]) {
    for (final maxTouched in [4, 1024]) {
      runStoredTotalModelMode(
        label,
        create,
        seeds: seeds,
        steps: steps,
        maxTouched: maxTouched,
        enforceOnWrite: enforce,
      );
    }
  }
}

/// One mode of [runStoredTotalModelBattery]: [seeds] seeded sequences with
/// this [maxTouched], without or with [enforceOnWrite]. A stack whose every
/// step waits on a real disk runs each mode from a test file of its own, so
/// the modes run side by side.
void runStoredTotalModelMode(
  String label,
  FutureOr<StoredBytesStack> Function() create, {
  required int seeds,
  required int maxTouched,
  required bool enforceOnWrite,
  int steps = 200,
}) {
  final mode = enforceOnWrite ? ', enforceOnWrite' : '';
  group('stored total model: $label, maxTouched $maxTouched$mode', () {
    final counts = _Counts();
    tearDownAll(() {
      print(
        'stored total model: $label, maxTouched $maxTouched$mode: known '
        'at ${counts.known} and estimated at ${counts.estimated} of '
        '${counts.checks} checks, $seeds seeds of $steps steps',
      );
    });
    for (var seed = 1; seed <= seeds; seed++) {
      test('seed $seed', () async {
        final stack = await create();
        stack.reseed?.call(seed);
        addTearDown(stack.close);
        await _run(stack, seed, steps, maxTouched, counts, enforceOnWrite);
      }, timeout: t(50));
    }
  });
}

/// The limit of the model's bucket.
const _maxBytes = 700;

Future<void> _run(
  StoredBytesStack stack,
  int seed,
  int steps,
  int maxTouched,
  _Counts counts,
  bool enforce,
) async {
  final random = Random(seed);
  final hook = _BetweenPages(stack.backend);
  final scope = StorageScope(hook, keyPrefix: 'model');
  final errors = <String?>[];
  final runner = LifecycleRunner(
    maxTouched: maxTouched,
    onLifecycleError: (failure) => errors.add(failure.key),
  );
  runner.register(
    'm',
    scope,
    Lifecycle(
      maxBytes: _maxBytes,
      enforceOnWrite: enforce,
      runInterval: const Duration(days: 30),
    ),
  );
  final log = <String>[];

  /// The stored bytes of the objects a delete or a move removed since the
  /// runner last knew the total exactly: what a walk beside them may have
  /// counted and the reports could not take off again.
  var slack = 0;

  Never failWith(String what) => fail(
    'seed $seed, maxTouched $maxTouched, enforceOnWrite $enforce, '
    'step ${log.length}: $what\nstep log:\n${log.join('\n')}',
  );

  Future<int> walk() async {
    var total = 0;
    String? cursor;
    for (var i = 0; i < 10000; i++) {
      final page = await scope.listPage('', cursor: cursor, limit: 4);
      for (final entry in page.entries) {
        total += entry.storedBytes;
      }
      cursor = page.cursor;
      if (cursor == null) return total;
    }
    return failWith('a walk did not end');
  }

  Future<void> check({required bool mustBeKnown, required String after}) async {
    await runner.idle.boundedStep(_bound, 'the runner goes idle');
    if (errors.isNotEmpty) failWith('eviction errors $errors after $after');
    final known = runner.knownBytes('m');
    final estimate = runner.estimatedBytes('m');
    counts.checks++;
    if (log.isNotEmpty) {
      log[log.length - 1] +=
          ' => known ${known ?? 'null'}, estimate '
          '${estimate ?? 'null'}';
    }
    if (known == null && mustBeKnown) failWith('not known after $after');
    if (known != null) counts.known++;
    if (estimate != null) counts.estimated++;
    if (known != null && estimate != known) {
      failWith('known $known but estimate $estimate, after $after');
    }
    if (known == null && estimate == null && !enforce) return;
    final truth = await walk();
    if (known != null) {
      slack = 0;
      if (known != truth) {
        failWith('known $known, a walk says $truth, after $after');
      }
    } else if (estimate != null && (estimate - truth).abs() > slack) {
      failWith(
        'estimate $estimate, a walk says $truth, more than the $slack bytes '
        'removed beside walks, after $after',
      );
    }
    if (enforce && truth > _maxBytes + slack) {
      failWith(
        'the bucket holds $truth bytes, over $_maxBytes by more than the '
        '$slack bytes removed beside walks, after $after',
      );
    }
  }

  String key() => _keys[random.nextInt(_keys.length)];

  /// The stored bytes of the object at [key], 0 when there is none.
  Future<int> storedSize(String key) async {
    final page = await scope.listPage(key, limit: 10);
    for (final entry in page.entries) {
      if (entry.key == key) return entry.storedBytes;
    }
    return 0;
  }

  /// One of the plain operations; returns its description.
  Future<String> operation({required bool allowPrefixDelete}) async {
    final pick = random.nextInt(allowPrefixDelete ? 100 : 97);
    final a = key();
    final b = key();
    final size = random.nextInt(401);
    try {
      if (pick < 30) {
        await scope
            .write(a, _bytes(size, seed))
            .boundedStep(_bound, 'the write finishes');
        return 'write $a $size';
      } else if (pick < 45) {
        final parts = 1 + random.nextInt(3);
        final bytes = _bytes(size, seed + 1);
        final cut = parts == 1 ? 0 : random.nextInt(size + 1);
        await scope
            .writeStream(
              a,
              Stream.fromIterable([bytes.sublist(0, cut), bytes.sublist(cut)]),
            )
            .boundedStep(_bound, 'the streamed write finishes');
        return 'writeStream $a $size';
      } else if (pick < 60) {
        slack += await storedSize(a);
        await scope.delete(a).boundedStep(_bound, 'the delete finishes');
        return 'delete $a';
      } else if (pick < 72) {
        await scope.copy(a, b).boundedStep(_bound, 'the copy finishes');
        return 'copy $a $b';
      } else if (pick < 86) {
        slack += await storedSize(a) + await storedSize(b);
        await scope.move(a, b).boundedStep(_bound, 'the move finishes');
        return 'move $a $b';
      } else if (pick < 97) {
        await scope
            .replaceMetadata(a, metadata: {'m': '$size'})
            .boundedStep(_bound, 'the metadata replace finishes');
        return 'replaceMetadata $a';
      }
      final folder = _folders[random.nextInt(_folders.length)];
      await scope
          .deletePrefix('$folder/')
          .boundedStep(_bound, 'the prefix delete finishes');
      return 'deletePrefix $folder/';
    } on ObjectNotFoundError {
      return 'refused: missing $a';
    } on KeyConflictError {
      return 'refused: key rule $a $b';
    }
  }

  var onlyWrites = true;

  Future<void> during(int count) async {
    onlyWrites = true;
    for (var i = 0; i < count; i++) {
      final entry = 1 + random.nextInt(3);
      final previous = hook.afterEntry[entry];
      hook.afterEntry[entry] = () async {
        await previous?.call();
        final pick = random.nextInt(10);
        if (pick < 4) {
          final target = key();
          final size = random.nextInt(401);
          await scope
              .write(target, _bytes(size, seed + 2))
              .boundedStep(_bound, 'the write finishes');
          log.add('  between pages: write $target $size');
        } else {
          onlyWrites = false;
          log.add(
            '  between pages: ${await operation(allowPrefixDelete: true)}',
          );
        }
      };
    }
  }

  try {
    for (var step = 0; step < steps; step++) {
      final pick = random.nextInt(100);
      if (pick < 60) {
        final done = await operation(allowPrefixDelete: random.nextInt(8) == 0);
        log.add(done);
        await check(mustBeKnown: false, after: done);
      } else if (pick < 72) {
        log.add('pass');
        await runner
            .evaluate('m')
            .boundedStep(_bound, 'the evaluation finishes');
        await check(mustBeKnown: true, after: 'a pass with nothing beside it');
      } else if (pick < 80) {
        final limit = random.nextInt(enforce ? _maxBytes : 1200);
        log.add('shrinkTo $limit');
        await runner
            .shrinkTo('m', limit)
            .boundedStep(_bound, 'the shrink to the limit finishes');
        await check(mustBeKnown: true, after: 'shrinkTo $limit');
      } else {
        final count = 1 + random.nextInt(3);
        log.add('pass with $count operations between pages');
        await during(count);
        await runner
            .evaluate('m')
            .boundedStep(_bound, 'the evaluation finishes');
        hook.afterEntry.clear();
        await check(
          mustBeKnown: onlyWrites && maxTouched == 1024,
          after: 'a pass with $count operations between pages',
        );
      }
    }
  } finally {
    hook.afterEntry.clear();
    await runner.dispose();
  }
}
