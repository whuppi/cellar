/// The lifecycle runner of one instance against a second instance on the same
/// store: its known total against a fresh walk over seeded random operations
/// of both, and two runners that both enforce a size limit on write.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/cellar.dart' show Lifecycle;
import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/cellar/lifecycle_runner.dart';
import 'package:test/test.dart';

import '../harness/capability_wrapper.dart';

const _bound = Duration(seconds: 20);

/// Two backends over one store, as two tabs or two processes are.
typedef TwoWriterStore = ({
  StorageBackend a,
  StorageBackend b,
  Future<void> Function() close,
});

/// Counts the listing pages of a walk and runs the callback filed under `n` in
/// `afterPage` once, after the nth page of a walk has been returned by the
/// store and before the runner receives it.
final class _Hooked extends CapabilityWrapper {
  _Hooked(super.inner) : super(passesOn: true);

  final Map<int, Future<void> Function()> afterPage = {};
  int pages = 0;
  int _page = 0;

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
  }) async {
    if (cursor == null) _page = 0;
    _page++;
    pages++;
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

/// The stored bytes of every object [scope] lists, by a fresh walk.
Future<int> _walk(StorageScope scope) async {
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
  fail('a walk did not end');
}

/// One random operation on [scope]; returns what it did.
Future<String> _operate(Random random, StorageScope scope, int salt) async {
  final pick = random.nextInt(100);
  final a = _keys[random.nextInt(_keys.length)];
  final b = _keys[random.nextInt(_keys.length)];
  final size = random.nextInt(401);
  try {
    if (pick < 40) {
      await scope.write(a, _bytes(size, salt)).timeout(_bound);
      return 'write $a $size';
    } else if (pick < 55) {
      await scope.delete(a).timeout(_bound);
      return 'delete $a';
    } else if (pick < 70) {
      await scope.copy(a, b).timeout(_bound);
      return 'copy $a $b';
    } else if (pick < 82) {
      await scope.move(a, b).timeout(_bound);
      return 'move $a $b';
    } else if (pick < 94) {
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

/// Runs both tests over [create], [seeds] seeds each.
void runTwoWritersBattery(
  String label,
  FutureOr<TwoWriterStore> Function() create, {
  required int seeds,
  int steps = 120,
}) {
  group('two writers: $label', () {
    final counts = _Counts();
    tearDownAll(() {
      print(
        'two writers: $label: countBytes answered from known '
        '${counts.fromKnown} times and by a walk ${counts.walked} times, '
        '$seeds seeds of $steps steps',
      );
    });
    for (var seed = 1; seed <= seeds; seed++) {
      test('seed $seed: countBytes equals a fresh walk, and is known after a '
          'quiet walk', () async {
        final store = await create();
        addTearDown(store.close);
        await _runModel(store, seed, steps, counts);
      }, timeout: const Timeout(Duration(minutes: 3)));
    }
    for (var seed = 1; seed <= seeds; seed++) {
      test('seed $seed: each of two writers enforces the limit, and a pass of '
          'either leaves the bucket within it', () async {
        final store = await create();
        addTearDown(store.close);
        await _runEnforce(store, seed);
      }, timeout: const Timeout(Duration(minutes: 3)));
    }
  });
}

final class _Counts {
  int fromKnown = 0;
  int walked = 0;
}

Future<void> _runModel(
  TwoWriterStore store,
  int seed,
  int steps,
  _Counts counts,
) async {
  final random = Random(seed);
  final hooked = _Hooked(store.a);
  final scopeA = StorageScope(hooked, keyPrefix: 'model');
  final scopeB = StorageScope(store.b, keyPrefix: 'model');
  final errors = <String?>[];
  final runner = LifecycleRunner(
    pageSize: 3,
    onEvictionError: (bucket, key, error) => errors.add(key),
  );
  runner.register(
    'm',
    scopeA,
    const Lifecycle(maxBytes: 1 << 30, runInterval: Duration(days: 30)),
  );
  final log = <String>[];
  var fromKnownHere = 0;

  Never failWith(String what) => fail(
    'seed $seed, step ${log.length}: $what\nstep log:\n${log.join('\n')}',
  );

  /// countBytes equals a fresh walk, whether it answered from known or walked.
  Future<void> check(String after) async {
    final pagesBefore = hooked.pages;
    final answer = await runner.countBytes('m').timeout(_bound);
    final fromKnown = hooked.pages == pagesBefore;
    final truth = await _walk(scopeB);
    if (errors.isNotEmpty) failWith('eviction errors $errors after $after');
    if (answer != truth) {
      failWith(
        'countBytes answered $answer ${fromKnown ? 'from known' : 'by a walk'}'
        ', a fresh walk says $truth, after $after',
      );
    }
    if (fromKnown) {
      counts.fromKnown++;
      fromKnownHere++;
    } else {
      counts.walked++;
    }
  }

  Future<void> between(int count, Future<String> Function() act) async {
    for (var i = 0; i < count; i++) {
      final page = 1 + random.nextInt(3);
      final previous = hooked.afterPage[page];
      hooked.afterPage[page] = () async {
        await previous?.call();
        log.add('  between pages: ${await act()}');
      };
    }
  }

  try {
    for (var step = 0; step < steps; step++) {
      final pick = random.nextInt(100);
      if (pick < 30) {
        final done = await _operate(random, scopeB, seed);
        log.add('B $done');
        await check('B $done');
      } else if (pick < 45) {
        final done = await _operate(random, scopeA, seed);
        log.add('A $done');
        await check('A $done');
      } else if (pick < 65) {
        log.add('quiet pass');
        await runner.evaluate('m').timeout(_bound);
        if (runner.knownBytes('m') == null) {
          failWith('not known after a quiet pass');
        }
        await check('a quiet pass');
      } else if (pick < 80) {
        log.add('pass beside A\'s own writes');
        await between(1 + random.nextInt(3), () async {
          final key = _keys[random.nextInt(_keys.length)];
          final size = random.nextInt(401);
          await scopeA.write(key, _bytes(size, seed + 2)).timeout(_bound);
          return 'A write $key $size';
        });
        await runner.evaluate('m').timeout(_bound);
        hooked.afterPage.clear();
        if (runner.knownBytes('m') == null) {
          failWith('not known after a walk beside this instance\'s writes');
        }
        await check('a pass beside A\'s own writes');
      } else {
        log.add('pass beside B');
        await between(
          1 + random.nextInt(3),
          () async => 'B ${await _operate(random, scopeB, seed + 3)}',
        );
        await runner.evaluate('m').timeout(_bound);
        hooked.afterPage.clear();
        await check('a pass beside B');
      }
    }
    if (fromKnownHere == 0) failWith('countBytes never answered from known');
  } finally {
    hooked.afterPage.clear();
    await runner.close();
  }
}

/// The limit of the bucket of the enforcement test.
const _maxBytes = 700;

/// The largest object the enforcement test writes.
const _largest = 400;

/// Two runners on one store, each with `enforceOnWrite`, take turns. A turn
/// is one instance's: a pass of its runner (which walks, so it sees what the
/// other added), then writes of it alone. The bucket is within its limit after
/// the pass, and after each of those writes once its runner is idle: each
/// instance still enforces the limit from its own view. What the other added
/// before the pass is counted by the pass, never by the writes.
Future<void> _runEnforce(TwoWriterStore store, int seed) async {
  final random = Random(seed);
  final scopeA = StorageScope(store.a, keyPrefix: 'limit');
  final scopeB = StorageScope(store.b, keyPrefix: 'limit');
  final errors = <String?>[];
  LifecycleRunner runnerOf(StorageScope scope) {
    final runner = LifecycleRunner(
      pageSize: 3,
      onEvictionError: (bucket, key, error) => errors.add(key),
    );
    runner.register(
      'm',
      scope,
      const Lifecycle(
        maxBytes: _maxBytes,
        enforceOnWrite: true,
        runInterval: Duration(days: 30),
      ),
    );
    return runner;
  }

  final runnerA = runnerOf(scopeA);
  final runnerB = runnerOf(scopeB);
  final log = <String>[];

  Future<void> within(String after) async {
    await runnerA.idle.timeout(_bound);
    await runnerB.idle.timeout(_bound);
    final total = await _walk(scopeA);
    if (errors.isNotEmpty) fail('eviction errors $errors');
    if (total > _maxBytes) {
      fail(
        'seed $seed: the bucket holds $total bytes after $after, over '
        '$_maxBytes\nstep log:\n${log.join('\n')}',
      );
    }
  }

  try {
    for (var turn = 0; turn < 20; turn++) {
      final first = random.nextBool();
      final (scope, runner, name) = first
          ? (scopeA, runnerA, 'A')
          : (scopeB, runnerB, 'B');
      // The other instance wrote since this one last walked: the pass sees it.
      await runner.evaluate('m').timeout(_bound);
      log.add('$name pass');
      await within('a pass of $name');
      for (var i = 0; i < 1 + random.nextInt(6); i++) {
        final key = _keys[random.nextInt(_keys.length)];
        final size = 1 + random.nextInt(_largest);
        await scope.write(key, _bytes(size, seed)).timeout(_bound);
        log.add('$name write $key $size');
        await within('$name write $key $size');
      }
      // The other instance adds objects without a pass of its own, as a
      // writer under its limit does: the next turn's pass finds them.
      final other = first ? scopeB : scopeA;
      final key = _keys[random.nextInt(_keys.length)];
      final size = 1 + random.nextInt(_largest);
      await other.write(key, _bytes(size, seed + 1)).timeout(_bound);
      log.add('${first ? 'B' : 'A'} write $key $size');
      await (first ? runnerB : runnerA).idle.timeout(_bound);
    }
  } finally {
    await runnerA.close();
    await runnerB.close();
  }
}
