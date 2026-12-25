/// The runner's eviction order against a plain model of the same rule, with
/// exact marks (two sets of keys), over seeded random traces of writes,
/// overwrites, deletes, reads, passes and shrinks.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart' show EvictionOrder, Lifecycle;
import 'package:cellar/src/cellar/lifecycle/lifecycle_runner.dart';
import 'package:cellar/src/foundation/key_hash.dart';
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/step_log.dart';
import '../harness/forwarding_part_store.dart';

const _bound = Duration(seconds: 10);

/// The limit of the bucket in the traces.
const _limit = 200;

/// The `evictTo` of the traces that have one.
const _evictTo = 150;

/// A bucket's stack, and the way to give the object at a key a write time.
typedef _Stack = ({
  StorageBackend backend,
  void Function(String key, DateTime when) restamp,
});

/// The keys of the traces: no two share a bit of a 1,024-bit mark set, which
/// is the size the runner uses for a bucket of this many objects.
final List<String> _keys = () {
  final chosen = <String>[];
  final bits = <int>{};
  for (var i = 0; chosen.length < 24; i++) {
    final key = 'p$i';
    if (bits.add(keyHash(key) & 1023)) chosen.add(key);
  }
  return chosen;
}();

/// The rule, written plainly: marks as two sets of keys.
final class _Model {
  /// The objects: key to stored bytes and the order of writing.
  final Map<String, ({int size, int time})> objects = {};
  Set<String> current = {};
  Set<String> previous = {};
  int turnBytes = 0;

  bool _marked(String key) => current.contains(key) || previous.contains(key);

  void turn() {
    previous = current;
    current = {};
    turnBytes = 0;
  }

  /// One pass over [limit], evicting down to [target], the marks turning
  /// every [turnAt] evicted bytes. Answers the keys evicted, in order.
  List<String> pass(int limit, int target, int turnAt) {
    final evicted = <String>[];
    var total = objects.values.fold(0, (sum, o) => sum + o.size);
    if (total <= limit) return evicted;
    var turns = 0;
    var ignore = false;
    while (true) {
      final order =
          [
            for (final key in objects.keys)
              if (ignore || !_marked(key)) key,
          ]..sort((a, b) {
            final byTime = objects[a]!.time.compareTo(objects[b]!.time);
            return byTime != 0 ? byTime : a.compareTo(b);
          });
      final skipped = !ignore && objects.keys.any(_marked);
      for (final key in order) {
        if (total <= target) break;
        final size = objects.remove(key)!.size;
        evicted.add(key);
        total -= size;
        turnBytes += size;
        if (turnBytes >= turnAt) turn();
      }
      if (total <= target) return evicted;
      if (skipped && turns < 2) {
        turns++;
        if (turns == 2) ignore = true;
        turn();
        continue;
      }
      return evicted;
    }
  }
}

/// Runs [seeds] seeded traces of [steps] steps over each stack that needs no
/// platform.
void runEvictionOrderModelBattery({required int seeds, int steps = 150}) {
  final stacks = <String, _Stack Function()>{
    'InMemoryBackend': () {
      final memory = InMemoryBackend();
      return (backend: memory, restamp: memory.setLastModified);
    },
    'PartStoreBackend over MemoryPartStore': () {
      final store = ForwardingPartStore.memory(maxValueBytes: 64 * 1024);
      return (
        backend: PartStoreBackend(store: store, partSize: 64),
        restamp: store.restampRecord,
      );
    },
  };
  for (final MapEntry(key: label, value: create) in stacks.entries) {
    group('eviction order model: $label', () {
      var evictions = 0;
      tearDownAll(() {
        print(
          'eviction order model: $label: $evictions evictions in $seeds '
          'seeds of $steps steps',
        );
      });
      for (var seed = 1; seed <= seeds; seed++) {
        test('seed $seed', () async {
          evictions += await _run(create(), seed, steps);
        });
      }
    });
  }
}

/// One trace; answers the objects the runner evicted.
Future<int> _run(_Stack stack, int seed, int steps) async {
  final random = Random(seed);
  final scope = StorageScope(stack.backend);
  // An even seed evicts down to a target under the limit, and the bucket's
  // turnover is that target for every pass, a shrink included.
  final evictTo = seed.isEven ? _evictTo : null;
  final turnover = evictTo ?? _limit;
  final evicted = <String>[];
  final runner = LifecycleRunner(
    onEvicted: (bucket, entry, reason) => evicted.add(entry.key),
  );
  runner.register(
    'm',
    scope,
    Lifecycle(
      maxBytes: _limit,
      evictTo: evictTo,
      order: EvictionOrder.unreadFirst,
      runInterval: const Duration(days: 30),
    ),
  );
  final model = _Model();
  final log = <String>[];
  var clock = 0;
  var evictions = 0;

  Never failWith(String what) =>
      fail('seed $seed, step ${log.length}: $what\ntrace:\n${log.join('\n')}');

  Future<int> storedSize(String key) async {
    final page = await scope.listPage(key, limit: 50);
    for (final entry in page.entries) {
      if (entry.key == key) return entry.storedBytes;
    }
    return 0;
  }

  Future<void> check(String after, List<String> modelEvicted) async {
    final left = (await scope.listKeys('')).toList()..sort();
    final expected = model.objects.keys.toList()..sort();
    if (left.join(',') != expected.join(',')) {
      failWith(
        'after $after the runner holds $left, the model $expected\n'
        'runner evicted $evicted, model evicted $modelEvicted',
      );
    }
  }

  try {
    for (var step = 0; step < steps; step++) {
      final pick = random.nextInt(100);
      final key = _keys[random.nextInt(_keys.length)];
      if (pick < 40) {
        final size = 5 + random.nextInt(36);
        await scope
            .write(key, Uint8List(size))
            .boundedStep(_bound, 'the write finishes');
        final time = ++clock;
        stack.restamp(key, DateTime.utc(2020).add(Duration(minutes: time)));
        model.objects[key] = (size: await storedSize(key), time: time);
        log.add('write $key $size');
      } else if (pick < 50) {
        await scope.delete(key).boundedStep(_bound, 'the delete finishes');
        model.objects.remove(key);
        log.add('delete $key');
      } else if (pick < 75) {
        runner.noteRead('m', key);
        model.current.add(key);
        log.add('read $key');
      } else if (pick < 92) {
        evicted.clear();
        await runner
            .evaluate('m')
            .boundedStep(_bound, 'the evaluation finishes');
        final expected = model.pass(_limit, turnover, turnover);
        evictions += evicted.length;
        log.add('pass => ${evicted.join(' ')}');
        await check('a pass', expected);
      } else {
        final bytes = random.nextInt(_limit + 1);
        evicted.clear();
        await runner
            .shrinkTo('m', bytes)
            .boundedStep(_bound, 'the shrink to the limit finishes');
        final expected = model.pass(bytes, bytes, turnover);
        evictions += evicted.length;
        log.add('shrinkTo $bytes => ${evicted.join(' ')}');
        await check('shrinkTo $bytes', expected);
      }
    }
    return evictions;
  } finally {
    await runner.dispose();
  }
}
