import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show ChunkedBackendUpgrade, chunkedBackendUpgradeDrained;
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/memory_key_locks.dart';
import '../harness/seeded_delay_store.dart';
import '../harness/timeouts.dart';
import 'chunk_drain_race_battery.dart' show keysOf;

/// The keys every seed works on. Each starts as an old object of three chunks.
/// The last one is stuck: its writes are refused, so it can never move.
const List<String> _keys = ['a', 'b', 'c', 'd', 'z'];

/// The seeds the gate runs.
const List<int> _gateSeeds = [1, 2, 3, 4, 5, 6, 7, 8];

/// Operations per seed.
const int _rounds = 40;

/// One change the run acknowledged on a key. [start] and [end] are ticks of the
/// run's clock; [end] is -1 for the initial object. [value] is what the key held
/// after it, or null for a delete. A copy's destination has no known value, so
/// its key is marked wild.
final class _Change {
  _Change(this.start, this.end, this.value);

  final int start;
  final int end;
  final Uint8List? value;
}

/// What one seed did, and what its store may hold.
final class _Model {
  final Map<String, List<_Change>> changes = {};
  final Map<String, Set<String>> issued = {};
  final Map<String, List<int>> deletesStarted = {};
  final Set<String> wild = {};
  final List<String> trace = [];
  int clock = 0;
  int tag = 10;

  int tick() => clock++;

  void initial(String key, Uint8List bytes) {
    changes[key] = [_Change(-1, -1, bytes)];
    issued[key] = {_text(bytes)};
  }

  Uint8List payload() {
    final value = Uint8List.fromList(List.filled(12, tag++ & 0xff));
    return value;
  }

  void issue(String key, Uint8List value) => issued[key]!.add(_text(value));

  void acknowledge(String key, int start, int end, Uint8List? value) {
    changes[key]!.add(_Change(start, end, value));
  }

  void deleteStarted(String key, int start) {
    deletesStarted.putIfAbsent(key, () => []).add(start);
  }

  /// Whether an absent answer at [end] is legal: only a delete that began
  /// before the answer ended can take a key away.
  bool mayBeAbsent(String key, int end) =>
      (deletesStarted[key] ?? const []).any((start) => start < end);

  /// Whether [bytes] are one whole value some write made to [key]. A copy's
  /// destination may hold the value of any key.
  bool known(String key, Uint8List bytes) {
    final text = _text(bytes);
    if (issued[key]!.contains(text)) return true;
    return wild.contains(key) && issued.values.any((set) => set.contains(text));
  }

  String fail(String message) {
    throw StateError('$message\ntrace:\n${trace.join('\n')}');
  }

  /// Whether the final state of [key] is one a single ordered store allows: the
  /// last acknowledged change wins, or one that was not superseded; never an
  /// older value, never bytes no write made.
  bool allowsFinal(String key, Uint8List? bytes) {
    if (wild.contains(key)) {
      return bytes == null || known(key, bytes);
    }
    final list = changes[key]!;
    for (final change in list) {
      final superseded = list.any(
        (later) => later.end >= 0 && later.start > change.end,
      );
      if (superseded) continue;
      if (_same(change.value, bytes)) return true;
    }
    return false;
  }
}

String _text(Uint8List bytes) => bytes.join(',');

bool _same(Uint8List? expected, Uint8List? actual) {
  if (expected == null || actual == null) return expected == actual;
  if (expected.length != actual.length) return false;
  for (var i = 0; i < expected.length; i++) {
    if (expected[i] != actual[i]) return false;
  }
  return true;
}

/// Writes one old object of [chunks] under [key], through [store].
Future<void> _writeOld(
  StorageBackend store,
  String key,
  List<Uint8List> chunks,
) async {
  var total = 0;
  for (var i = 0; i < chunks.length; i++) {
    total += chunks[i].length;
    await store.write(
      '${key}__g0__c$i',
      chunks[i],
      const WriteOptions(contentType: 'application/octet-stream'),
    );
  }
  await store.write(
    '${key}__manifest',
    Uint8List(0),
    WriteOptions(
      contentType: 'application/octet-stream',
      metadata: {
        'generation': '0',
        'chunkCount': '${chunks.length}',
        'totalSize': '$total',
      },
    ),
  );
}

/// Runs one operation of [upgrade] on [key], records what it did, and checks
/// what it saw. Calls that fail as the contract allows are recorded and pass.
Future<void> _operate(
  _Model model,
  Random random,
  int instance,
  ChunkedBackendUpgrade upgrade,
  String key,
) async {
  final roll = random.nextInt(100);
  final start = model.tick();
  var kind = '';
  var result = 'ok';
  try {
    if (roll < 20) {
      kind = 'write';
      final value = model.payload();
      model.issue(key, value);
      WriteOptions options = const WriteOptions();
      if (random.nextInt(3) == 0) {
        final seen = await upgrade.head(key);
        options = seen == null
            ? const WriteOptions(ifAbsent: true)
            : WriteOptions(ifMatch: seen.etag);
      }
      await upgrade.write(key, value, options);
      model.acknowledge(key, start, model.tick(), value);
    } else if (roll < 30) {
      kind = 'writeStream';
      final value = model.payload();
      model.issue(key, value);
      await upgrade.writeStream(
        key,
        Stream.fromIterable([
          value.sublist(0, 4),
          value.sublist(4, 8),
          value.sublist(8, 12),
        ]),
      );
      model.acknowledge(key, start, model.tick(), value);
    } else if (roll < 42) {
      kind = 'delete';
      model.deleteStarted(key, start);
      String? ifMatch;
      if (random.nextInt(3) == 0) {
        ifMatch = (await upgrade.head(key))?.etag;
      }
      await upgrade.delete(key, ifMatch: ifMatch);
      model.acknowledge(key, start, model.tick(), null);
    } else if (roll < 50) {
      kind = 'replaceMetadata';
      await upgrade.replaceMetadata(key, metadata: {'r': '$start'});
    } else if (roll < 58) {
      kind = 'copy';
      final others = [
        for (final other in _keys)
          if (other != key) other,
      ];
      final dest = others[random.nextInt(others.length)];
      model.wild.add(dest);
      await upgrade.copy(key, dest);
      result = 'copy to $dest';
    } else if (roll < 66) {
      kind = 'read';
      final bytes = await upgrade.read(key);
      if (!model.known(key, bytes)) {
        model.fail('seed read $key: bytes no write made: $bytes');
      }
    } else if (roll < 74) {
      kind = 'readStream';
      final got = <int>[];
      var chunks = 0;
      try {
        await for (final chunk in upgrade.readStream(key)) {
          got.addAll(chunk);
          chunks++;
        }
      } on ObjectNotFoundError {
        if (chunks > 0) {
          model.fail('stream of $key ended after $chunks chunks: not found');
        }
        if (!model.mayBeAbsent(key, model.tick())) {
          model.fail('stream of $key found nothing, with no delete before');
        }
      }
      if (chunks > 0 && !model.known(key, Uint8List.fromList(got))) {
        model.fail('stream of $key returned bytes no write made: $got');
      }
    } else {
      kind = 'exists';
      final present = await upgrade.exists(key);
      if (!present && !model.mayBeAbsent(key, model.tick())) {
        model.fail('$key reported absent, with no delete before');
      }
    }
  } on ObjectNotFoundError {
    result = 'not found';
  } on PreconditionFailedError {
    result = 'precondition';
  } on KeyConflictError {
    result = 'conflict';
  }
  model.trace.add('t$start i$instance $kind $key -> $result');
}

/// Runs one seed: two instances over one store, the stuck key included, their
/// drains started with the operations, three or four operations at a time, and
/// a final drain. Throws a `StateError` that names the seed and the trace when
/// a check fails.
Future<void> runChunkRandomSeed(int seed) async {
  final random = Random(seed);
  final table = MemoryKeyLocks();
  final oldInner = InMemoryBackend(keyLocks: table);
  final curInner = InMemoryBackend();
  final old = SeededDelayStore(oldInner, random);
  final current = SeededDelayStore(curInner, random, stuck: {'z'});
  final model = _Model();
  for (var k = 0; k < _keys.length; k++) {
    final chunks = [
      for (var c = 0; c < 3; c++)
        Uint8List.fromList([for (var j = 0; j < 4; j++) 16 * k + 4 * c + j]),
    ];
    await _writeOld(oldInner, _keys[k], chunks);
    model.initial(_keys[k], Uint8List.fromList([for (final c in chunks) ...c]));
  }
  final first = ChunkedBackendUpgrade(oldStore: old, current: current);
  final second = ChunkedBackendUpgrade(oldStore: old, current: current);
  final instances = [first, second];
  try {
    for (var round = 0; round < _rounds; round++) {
      final batch = <Future<void>>[];
      final width = 3 + random.nextInt(2);
      for (var i = 0; i < width; i++) {
        final instance = random.nextInt(2);
        final key = _keys[random.nextInt(_keys.length)];
        batch.add(_operate(model, random, instance, instances[instance], key));
      }
      await Future.wait(batch);
    }
    await first.dispose();
    await second.dispose();
    final last = ChunkedBackendUpgrade(oldStore: oldInner, current: curInner);
    await chunkedBackendUpgradeDrained(last);
    await last.capabilities.leftovers!.sweep();
    for (final key in await keysOf(oldInner)) {
      if (!key.startsWith('z__')) {
        model.fail('a record of $key is left after the final drain');
      }
    }
    for (final key in _keys) {
      final present = await last.exists(key);
      final bytes = present ? await last.read(key) : null;
      if (!model.allowsFinal(key, bytes)) {
        model.fail('$key ends as $bytes, which no ordered store allows');
      }
    }
    await last.dispose();
  } catch (error, stack) {
    if (error is StateError) Error.throwWithStackTrace(error, stack);
    model.fail('seed $seed: $error\n$stack');
  }
}

/// The seeds the gate runs: each is one fixed interleaving that the checks
/// hold for. It catches the removal of the change lock and of the shared pin
/// (found by a seed search outside the gate). It does not catch a delete that
/// re-reads its etag, nor an absent answer read once: those are windows of one
/// call, covered by the point tests in chunk_window_battery.dart.
void runChunkRandomBattery() {
  group('two instances of one old store, random operations', () {
    for (final seed in _gateSeeds) {
      test('seed $seed', () => runChunkRandomSeed(seed), timeout: t(30));
    }
  });
}
