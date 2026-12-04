/// The lifecycle runner's known total against a fresh walk, over seeded random
/// sequences of writes, deletes, copies, moves, prefix deletes and passes,
/// some of which run writes between the pages of a walk.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/cellar.dart' show Lifecycle;
import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/cellar/lifecycle_runner.dart';
import 'package:test/test.dart';

import '../harness/capability_wrapper.dart';
import 'stored_bytes_battery.dart';

const _bound = Duration(seconds: 10);

/// A backend that runs the callback filed under `n` in `afterPage` once, after
/// the nth page of a walk has been returned by the store and before the runner
/// receives it.
final class _BetweenPages extends CapabilityWrapper {
  _BetweenPages(super.inner) : super(passesOn: true);

  final Map<int, Future<void> Function()> afterPage = {};
  int _page = 0;

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
  }) async {
    if (cursor == null) _page = 0;
    _page++;
    final page = await super.listPage(prefix, cursor: cursor, limit: limit);
    final act = afterPage.remove(_page);
    if (act != null) await act();
    return page;
  }
}

const _folders = ['a', 'b', 'c'];
final _keys = [
  for (final folder in _folders)
    for (var i = 0; i < 4; i++) '$folder/k$i',
];

Uint8List _bytes(int length, int salt) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) (i * 5 + salt) % 251]);

/// What one run of a seed did, for the report of a failure and the counts.
final class _Counts {
  int checks = 0;
  int known = 0;
}

/// Runs the model test over every backend that needs no platform, with
/// [seeds] seeds each.
void runPureStoredTotalModelBatteries({required int seeds}) {
  for (final (name, make) in pureStoredBytesBackends()) {
    runStoredTotalModelBattery(name, make, seeds: seeds);
  }
}

/// Runs [seeds] seeded sequences of [steps] steps over a fresh stack of
/// [create] each, once with a `maxTouched` of 4 and once with 1024.
void runStoredTotalModelBattery(
  String label,
  FutureOr<StoredBytesStack> Function() create, {
  required int seeds,
  int steps = 200,
}) {
  for (final maxTouched in [4, 1024]) {
    group('stored total model: $label, maxTouched $maxTouched', () {
      final counts = _Counts();
      tearDownAll(() {
        print(
          'stored total model: $label, maxTouched $maxTouched: known at '
          '${counts.known} of ${counts.checks} checks, $seeds seeds of '
          '$steps steps',
        );
      });
      for (var seed = 1; seed <= seeds; seed++) {
        test('seed $seed', () async {
          final stack = await create();
          addTearDown(stack.close);
          await _run(stack, seed, steps, maxTouched, counts);
        }, timeout: const Timeout(Duration(minutes: 3)));
      }
    });
  }
}

Future<void> _run(
  StoredBytesStack stack,
  int seed,
  int steps,
  int maxTouched,
  _Counts counts,
) async {
  final random = Random(seed);
  final hook = _BetweenPages(stack.backend);
  final scope = StorageScope(hook, keyPrefix: 'model');
  final runner = LifecycleRunner(pageSize: 3, maxTouched: maxTouched);
  runner.register(
    'm',
    scope,
    // Below 2^31 ms, the longest delay a browser's timer keeps: a longer one
    // fires at once and a pass would run beside every step.
    const Lifecycle(maxBytes: 700, runInterval: Duration(days: 20)),
  );
  final log = <String>[];

  Never failWith(String what) => fail(
    'seed $seed, maxTouched $maxTouched, step ${log.length}: $what\n'
    'step log:\n${log.join('\n')}',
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
    final known = runner.knownBytes('m');
    counts.checks++;
    if (log.isNotEmpty) log[log.length - 1] += ' => known ${known ?? 'null'}';
    if (known == null) {
      if (mustBeKnown) failWith('not known after $after');
      return;
    }
    counts.known++;
    final truth = await walk();
    if (known != truth) {
      failWith('known $known, a walk says $truth, after $after');
    }
  }

  String key() => _keys[random.nextInt(_keys.length)];

  /// One of the plain operations; returns its description.
  Future<String> operation({required bool allowPrefixDelete}) async {
    final pick = random.nextInt(allowPrefixDelete ? 100 : 97);
    final a = key();
    final b = key();
    final size = random.nextInt(401);
    try {
      if (pick < 30) {
        await scope.write(a, _bytes(size, seed)).timeout(_bound);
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
            .timeout(_bound);
        return 'writeStream $a $size';
      } else if (pick < 60) {
        await scope.delete(a).timeout(_bound);
        return 'delete $a';
      } else if (pick < 72) {
        await scope.copy(a, b).timeout(_bound);
        return 'copy $a $b';
      } else if (pick < 86) {
        await scope.move(a, b).timeout(_bound);
        return 'move $a $b';
      } else if (pick < 97) {
        await scope.updateMetadata(a, metadata: {'m': '$size'}).timeout(_bound);
        return 'updateMetadata $a';
      }
      final folder = _folders[random.nextInt(_folders.length)];
      await scope.deletePrefix('$folder/').timeout(_bound);
      return 'deletePrefix $folder/';
    } on FileNotFoundError {
      return 'refused: missing $a';
    } on KeyConflictError {
      return 'refused: key rule $a $b';
    }
  }

  var onlyWrites = true;

  Future<void> during(int count) async {
    onlyWrites = true;
    for (var i = 0; i < count; i++) {
      final page = 1 + random.nextInt(3);
      final previous = hook.afterPage[page];
      hook.afterPage[page] = () async {
        await previous?.call();
        final pick = random.nextInt(10);
        if (pick < 4) {
          final target = key();
          final size = random.nextInt(401);
          await scope.write(target, _bytes(size, seed + 2)).timeout(_bound);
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
        await runner.evaluate('m').timeout(_bound);
        await check(mustBeKnown: true, after: 'a pass with nothing beside it');
      } else if (pick < 80) {
        final limit = random.nextInt(1200);
        log.add('shrinkTo $limit');
        await runner.shrinkTo('m', limit).timeout(_bound);
        await check(mustBeKnown: true, after: 'shrinkTo $limit');
      } else {
        final count = 1 + random.nextInt(3);
        log.add('pass with $count operations between pages');
        await during(count);
        await runner.evaluate('m').timeout(_bound);
        hook.afterPage.clear();
        await check(
          mustBeKnown: onlyWrites && maxTouched == 1024,
          after: 'a pass with $count operations between pages',
        );
      }
    }
  } finally {
    hook.afterPage.clear();
    await runner.close();
  }
}
