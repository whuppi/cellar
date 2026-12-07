import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

import '../harness/atomic_backend.dart';
import '../harness/faulty_backend.dart';
import '../harness/fake_encryptor.dart';
import '../harness/in_memory_backend.dart';
import '../harness/slow_backend.dart';
import '../harness/timeouts.dart';

/// A stack under test: the backend, and a scope over it when the reports are
/// to be read through the scope.
typedef StoredBytesStack = ({
  StorageBackend backend,

  /// Operations, listings and reports go through this scope when it is set.
  StorageScope? scope,

  /// True when the stack's `materialize` works and may write a hidden temp.
  bool materializes,

  /// Makes the next buffered write fail at its commit, after its notice; null
  /// when the stack has no way to.
  void Function()? failNextWrite,

  /// Makes the stack's timing, where it has any (how long a slow backing
  /// takes to return), a function of [seed]; null when it has none.
  void Function(int seed)? reseed,

  /// Releases what the stack holds.
  Future<void> Function() close,
});

const _bound = Duration(seconds: 10);
const _pageBound = 10000;
final Timeout _testTimeout = t(5);

Uint8List _bytes(int length, [int salt = 1]) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) (i * 7 + salt) % 251]);

/// The key a scope's backend sees, for a scope of [stack].
StoredBytesReporter? _reporterOf(StoredBytesStack stack) => stack.scope == null
    ? stack.backend.capabilities.storedBytes
    : stack.scope!.storedBytes;

Future<void> _write(StoredBytesStack s, String key, Uint8List bytes) =>
    s.scope?.write(key, bytes) ?? s.backend.write(key, bytes);

Future<void> _writeStream(
  StoredBytesStack s,
  String key,
  Stream<List<int>> stream,
) => s.scope?.writeStream(key, stream) ?? s.backend.writeStream(key, stream);

Future<void> _delete(StoredBytesStack s, String key) =>
    s.scope?.delete(key) ?? s.backend.delete(key);

Future<void> _deletePrefix(StoredBytesStack s, String prefix) =>
    s.scope?.deletePrefix(prefix) ?? s.backend.deletePrefix(prefix);

Future<void> _copy(StoredBytesStack s, String from, String to) =>
    s.scope?.copy(from, to) ?? s.backend.copy(from, to);

Future<void> _replaceMetadata(StoredBytesStack s, String key) =>
    s.scope?.replaceMetadata(key, metadata: const {'k': 'v'}) ??
    s.backend.replaceMetadata(key, metadata: const {'k': 'v'});

/// A move through the stack's mover; null when the stack has none.
Future<void> Function(String, String)? _mover(StoredBytesStack s) {
  final scope = s.scope;
  if (scope != null) return scope.move;
  return s.backend.capabilities.mover?.move;
}

/// What a fresh walk of the stack lists: key to stored bytes, objects of
/// zero bytes left out (a report of 0 means no object).
Future<Map<String, int>> _walk(StoredBytesStack s) async {
  final sizes = <String, int>{};
  String? cursor;
  for (var i = 0; i < _pageBound; i++) {
    final page =
        await (s.scope?.listPage('', cursor: cursor, limit: 3) ??
            s.backend.listPage('', cursor: cursor, limit: 3));
    for (final entry in page.entries) {
      if (entry.storedBytes > 0) sizes[entry.key] = entry.storedBytes;
    }
    cursor = page.cursor;
    if (cursor == null) return sizes;
  }
  fail('a walk did not end in $_pageBound pages');
}

/// Collects the reports of a stack and keeps the map they imply.
final class _Recorder {
  _Recorder(StoredBytesStack stack) {
    final reporter = _reporterOf(stack);
    expect(
      reporter,
      isNotNull,
      reason: 'the stack offers stored-bytes reports',
    );
    _stop = reporter!.listen(_take);
  }

  late final void Function() _stop;
  final List<StoredBytesReport> reports = [];
  final Map<String, int> sizes = {};
  final List<String> chainErrors = [];

  /// The keys with a notice no report has closed yet, and their `before`.
  final Map<String, int> open = {};

  void _take(StoredBytesReport report) {
    reports.add(report);
    switch (report) {
      case StoredBytesChanging():
        if (open.containsKey(report.key)) {
          chainErrors.add('${report.key}: a notice while one is open');
        }
        final known = sizes[report.key] ?? 0;
        if (known != report.before) {
          chainErrors.add(
            '${report.key}: notice before ${report.before}, previous after '
            '$known',
          );
        }
        open[report.key] = report.before;
      case StoredBytesChanged():
        final noticed = open.remove(report.key);
        if (noticed == null) {
          chainErrors.add('${report.key}: a change with no notice');
        } else if (noticed != report.before) {
          chainErrors.add(
            '${report.key}: notice before $noticed, change before '
            '${report.before}',
          );
        }
        final known = sizes[report.key] ?? 0;
        if (known != report.before) {
          chainErrors.add(
            '${report.key}: before ${report.before}, previous after $known',
          );
        }
        if (report.after == 0) {
          sizes.remove(report.key);
        } else {
          sizes[report.key] = report.after;
        }
      case StoredBytesUnknown():
        open.removeWhere((key, _) => key.startsWith(report.prefix));
    }
  }

  void stop() => _stop();
}

/// Runs [action] and checks that the reports it made are exactly the keys
/// whose listed size changed (and [unknownPrefixes] when given), each with
/// the sizes the walks before and after show, and that the map the reports
/// imply equals a fresh walk.
Future<void> _step(
  StoredBytesStack s,
  _Recorder recorder,
  String label,
  Future<void> Function() action, {
  List<String> unknownPrefixes = const [],
  bool throws = false,
}) async {
  final before = await _walk(s);
  final seen = recorder.reports.length;
  Object? error;
  try {
    await action().timeout(_bound);
  } on Object catch (e) {
    error = e;
  }
  if (throws) {
    expect(error, isNotNull, reason: '$label: the operation failed');
  } else if (error != null) {
    fail('$label: $error');
  }
  final after = await _walk(s);
  final made = recorder.reports.skip(seen).toList();
  final unknowns = made.whereType<StoredBytesUnknown>().toList();
  // A change that changed nothing closes the notice of a mutation that did
  // not commit, or that wrote what was there.
  final changes =
      made
          .whereType<StoredBytesChanged>()
          .where((change) => change.before != change.after)
          .toList()
        ..sort((a, b) => a.key.compareTo(b.key));
  if (unknownPrefixes.isEmpty) {
    expect(unknowns, isEmpty, reason: '$label: no unknown report');
  } else {
    expect(
      {for (final u in unknowns) u.prefix},
      unknownPrefixes.toSet(),
      reason: '$label: the unknown reports',
    );
    expect(
      made.first,
      isA<StoredBytesUnknown>(),
      reason: '$label: unknown before the work',
    );
    expect(
      made.last,
      isA<StoredBytesUnknown>(),
      reason: '$label: unknown after the work',
    );
    expect(unknowns.length, greaterThanOrEqualTo(2), reason: label);
  }
  expect(recorder.open, isEmpty, reason: '$label: every notice is closed');
  final expected = <StoredBytesChanged>[
    for (final key in {...before.keys, ...after.keys}.toList()..sort())
      if ((before[key] ?? 0) != (after[key] ?? 0))
        StoredBytesChanged(
          key,
          before: before[key] ?? 0,
          after: after[key] ?? 0,
        ),
  ];
  if (unknownPrefixes.isEmpty) {
    expect(changes, expected, reason: '$label: the changed reports');
  } else {
    expect(changes, isEmpty, reason: '$label: no changed report');
  }
  expect(recorder.chainErrors, isEmpty, reason: '$label: each before chains');
  if (unknownPrefixes.isEmpty) {
    expect(recorder.sizes, after, reason: '$label: the reports equal a walk');
  }
}

/// Runs the stored-bytes battery over the stack [create] builds.
void runStoredBytesBattery(
  String label,
  FutureOr<StoredBytesStack> Function() create,
) {
  group('stored-bytes reports: $label', () {
    late StoredBytesStack s;
    late _Recorder rec;

    setUp(() async {
      s = await create();
      addTearDown(s.close);
    });

    Future<void> seed() async {
      await _write(s, 'a', _bytes(100));
      await _write(s, 'dir/b', _bytes(200, 2));
      await _write(s, 'dir/c', _bytes(30, 3));
      await _write(s, 'dir/sub/d', _bytes(70, 4));
    }

    test('writes, overwrites, deletes and copies report exactly', () async {
      rec = _Recorder(s);
      addTearDown(rec.stop);
      await _step(s, rec, 'first write', () => _write(s, 'a', _bytes(100)));
      await _step(
        s,
        rec,
        'larger overwrite',
        () => _write(s, 'a', _bytes(250)),
      );
      await _step(
        s,
        rec,
        'smaller overwrite',
        () => _write(s, 'a', _bytes(40)),
      );
      await _step(
        s,
        rec,
        'same-size overwrite',
        () => _write(s, 'a', _bytes(40, 9)),
      );
      final size = rec.sizes['a']!;
      expect(rec.reports.skip(rec.reports.length - 2).toList(), [
        StoredBytesChanging('a', before: size),
        StoredBytesChanged('a', before: size, after: size),
      ], reason: 'the same-size overwrite gave a notice and closed it');
      await _step(
        s,
        rec,
        'writeStream',
        () => _writeStream(
          s,
          'dir/b',
          Stream.fromIterable([_bytes(70), _bytes(130, 5)]),
        ),
      );
      await _step(
        s,
        rec,
        'writeStream over an object',
        () => _writeStream(s, 'dir/b', Stream.value(_bytes(20))),
      );
      await _step(s, rec, 'delete', () => _delete(s, 'a'));
      await _step(s, rec, 'delete of a missing key', () => _delete(s, 'zz'));
      await _step(
        s,
        rec,
        'copy to a new key',
        () => _copy(s, 'dir/b', 'dir/c'),
      );
      await _step(s, rec, 'copy over a key', () => _copy(s, 'dir/b', 'dir/c'));
      await _write(s, 'dir/e', _bytes(300, 6));
      await _step(
        s,
        rec,
        'copy over a longer key',
        () => _copy(s, 'dir/b', 'dir/e'),
      );
      await _step(
        s,
        rec,
        'replaceMetadata',
        () => _replaceMetadata(s, 'dir/b'),
      );
    }, timeout: _testTimeout);

    test('a move reports its source and its destination', () async {
      final move = _mover(s);
      if (move == null) {
        markTestSkipped('$label offers no mover');
        return;
      }
      rec = _Recorder(s);
      addTearDown(rec.stop);
      await _step(s, rec, 'seed', seed);
      await _step(s, rec, 'move to a new key', () => move('a', 'moved'));
      await _step(s, rec, 'move onto a key', () => move('moved', 'dir/c'));
    }, timeout: _testTimeout);

    test('deletePrefix reports unknown for its prefix', () async {
      rec = _Recorder(s);
      addTearDown(rec.stop);
      await _step(s, rec, 'seed', seed);
      await _step(
        s,
        rec,
        'deletePrefix',
        () => _deletePrefix(s, 'dir/'),
        unknownPrefixes: ['dir/'],
      );
      rec.sizes
        ..clear()
        ..addAll(await _walk(s));
    }, timeout: _testTimeout);

    test('a failed write reports nothing', () async {
      rec = _Recorder(s);
      addTearDown(rec.stop);
      await _step(s, rec, 'seed', seed);
      Stream<List<int>> failing() async* {
        yield _bytes(100);
        throw StateError('source failed');
      }

      await _step(
        s,
        rec,
        'a stream that throws, on a new key',
        () => _writeStream(s, 'fresh', failing()),
        throws: true,
      );
      await _step(
        s,
        rec,
        'a stream that throws, over an object',
        () => _writeStream(s, 'a', failing()),
        throws: true,
      );
      await _step(
        s,
        rec,
        'a key that is an object, as a folder',
        () => _write(s, 'a/x', _bytes(10)),
        throws: true,
      );
      await _step(
        s,
        rec,
        'a folder, as an object',
        () => _write(s, 'dir', _bytes(10)),
        throws: true,
      );
    }, timeout: _testTimeout);

    test('a failure after the notice closes it with the size it had', () async {
      final fail = s.failNextWrite;
      if (fail == null) {
        markTestSkipped('$label has no way to fail a commit');
        return;
      }
      rec = _Recorder(s);
      addTearDown(rec.stop);
      await _write(s, 'a', _bytes(100));
      final size = rec.sizes['a']!;
      final seen = rec.reports.length;
      fail();

      await _step(
        s,
        rec,
        'a write that fails at its commit',
        () => _write(s, 'a', _bytes(300)),
        throws: true,
      );

      expect(rec.reports.skip(seen).toList(), [
        StoredBytesChanging('a', before: size),
        StoredBytesChanged('a', before: size, after: size),
      ]);
    }, timeout: _testTimeout);

    test('the report is made before the mutation completes', () async {
      var seen = false;
      final stop = _reporterOf(s)!.listen((_) => seen = true);
      addTearDown(stop);
      var atCompletion = false;
      await _write(s, 'a', _bytes(10)).whenComplete(() => atCompletion = seen);
      expect(atCompletion, isTrue);
      seen = false;
      await _delete(s, 'a').whenComplete(() => atCompletion = seen);
      expect(atCompletion, isTrue);
    }, timeout: _testTimeout);

    test('two listeners both receive, a stop function stops one', () async {
      final one = <StoredBytesReport>[];
      final two = <StoredBytesReport>[];
      final reporter = _reporterOf(s)!;
      final stopOne = reporter.listen(one.add);
      addTearDown(reporter.listen(two.add));
      await _write(s, 'a', _bytes(10));
      expect(one, isNotEmpty);
      expect(two, one);
      final first = one.length;
      stopOne();
      await _write(s, 'a', _bytes(20));
      expect(one, hasLength(first));
      expect(two.length, greaterThan(first));
    }, timeout: _testTimeout);

    test('a listener that throws neither fails the write nor silences the '
        'others', () async {
      final received = <StoredBytesReport>[];
      final uncaught = <Object>[];
      final reporter = _reporterOf(s)!;
      await runZonedGuarded(() async {
        final stopThrowing = reporter.listen((_) => throw StateError('boom'));
        final stopOther = reporter.listen(received.add);
        await _write(s, 'a', _bytes(10));
        stopThrowing();
        stopOther();
      }, (error, _) => uncaught.add(error));
      expect(received, isNotEmpty);
      expect(uncaught, hasLength(received.length));
      expect(uncaught, everyElement(isA<StateError>()));
      expect(await s.scope?.read('a') ?? await s.backend.read('a'), isNotEmpty);
    }, timeout: _testTimeout);

    test('eight buffered writes of one key chain their reports', () async {
      rec = _Recorder(s);
      addTearDown(rec.stop);
      await Future.wait([
        for (var i = 0; i < 8; i++) _write(s, 'k', _bytes(20 + i * 17, i)),
      ]).timeout(_bound);
      expect(rec.chainErrors, isEmpty);
      expect(rec.reports.whereType<StoredBytesChanged>(), hasLength(8));
      expect(rec.reports.whereType<StoredBytesChanging>(), hasLength(8));
      expect(rec.open, isEmpty);
      expect(rec.sizes, await _walk(s));
    }, timeout: _testTimeout);

    test('a wrapper that does not know the capability offers none', () async {
      expect(ForwardingBackend(s.backend).capabilities.storedBytes, isNull);
    }, timeout: _testTimeout);

    test('materialize reports nothing for its temp keys', () async {
      if (!s.materializes) {
        markTestSkipped('$label does not materialize');
        return;
      }
      rec = _Recorder(s);
      addTearDown(rec.stop);
      await _write(s, 'doc', _bytes(150));
      final seen = rec.reports.length;
      final handle =
          await (s.scope?.materialize('doc') ??
              s.backend.capabilities.materializer!.materialize('doc'));
      expect(rec.reports.length, seen);
      await handle.dispose();
      expect(rec.reports.length, seen);
      expect(rec.chainErrors, isEmpty);
      expect(rec.sizes, await _walk(s));
    }, timeout: _testTimeout);
  });
}

/// The scope's three `unknown` mappings and its isolation from a sibling.
void runStoredBytesScopeBattery() {
  group('stored-bytes reports: a scope', () {
    late InMemoryBackend memory;
    late StorageScope scope;
    late List<StoredBytesReport> got;

    setUp(() {
      memory = InMemoryBackend();
      scope = StorageScope(memory, keyPrefix: 'p');
      got = [];
      addTearDown(scope.storedBytes!.listen(got.add));
    });

    test('a sibling scope is not seen', () async {
      await StorageScope(memory, keyPrefix: 'q').write('x', _bytes(10));
      await StorageScope(memory, keyPrefix: 'p2').write('x', _bytes(10));
      expect(got, isEmpty);
      await scope.write('x', _bytes(10));
      expect(got, [
        const StoredBytesChanging('x', before: 0),
        const StoredBytesChanged('x', before: 0, after: 10),
      ]);
    });

    test('unknown is stripped, widened or dropped', () async {
      await scope.deletePrefix('dir/');
      await memory.deletePrefix('p/a');
      expect(got, [
        const StoredBytesUnknown('dir/'),
        const StoredBytesUnknown('dir/'),
        const StoredBytesUnknown('a'),
        const StoredBytesUnknown('a'),
      ]);
      got.clear();
      await memory.deletePrefix('p');
      await memory.deletePrefix('');
      await memory.deletePrefix('p/');
      expect(got, everyElement(const StoredBytesUnknown('')));
      expect(got, hasLength(6));
      got.clear();
      await memory.deletePrefix('q');
      await memory.deletePrefix('p2/');
      expect(got, isEmpty);
    });

    test('a backend without a reporter gives a scope without one', () {
      expect(
        StorageScope(AtomicBackend(memory), keyPrefix: 'p').storedBytes,
        isNull,
      );
    });
  });
}

/// A scope with a key prefix over [backend].
StoredBytesStack scopedStack(StorageBackend backend) => (
  backend: backend,
  scope: StorageScope(backend, keyPrefix: 'tenant'),
  materializes: false,
  failNextWrite: null,
  reseed: null,
  close: () async {},
);

/// [backend] as it is.
StoredBytesStack plainStack(
  StorageBackend backend, {
  bool materializes = false,
  void Function()? failNextWrite,
  void Function(int seed)? reseed,
  Future<void> Function()? close,
}) => (
  backend: backend,
  scope: null,
  materializes: materializes,
  failNextWrite: failNextWrite,
  reseed: reseed,
  close: close ?? () async {},
);

/// The stacks that need no platform, each a backend as it is, and one scope.
List<(String, StoredBytesStack Function())> pureStoredBytesStacks() => [
  ...pureStoredBytesBackends(),
  (
    'a StorageScope with a key prefix over InMemoryBackend',
    () => scopedStack(InMemoryBackend()),
  ),
];

/// The backends that need no platform, each as a stack with no scope.
List<(String, StoredBytesStack Function())> pureStoredBytesBackends() {
  ChunkedBackend chunked(StorageBackend backing, {bool checksum = false}) =>
      ChunkedBackend(inner: backing, chunkSize: 64, checksum: checksum);
  EncryptedBackend encrypted(StorageBackend inner) => EncryptedBackend(
    inner: inner,
    encryptor: FakeEncryptor(streamChunkSize: 64),
    keyResolver: const FixedKeyResolver('stored-bytes'),
  );
  final inners = <(String, StoredBytesStack Function())>[
    ('InMemoryBackend', () => plainStack(InMemoryBackend())),
    (
      'ChunkedBackend over InMemory',
      () {
        final faulty = FaultyBackend(InMemoryBackend());
        return plainStack(
          chunked(faulty),
          failNextWrite: () => faulty.failNextWriteOf(
            (key) => key.endsWith(ChunkedBackend.manifestSuffix),
          ),
        );
      },
    ),
    (
      'ChunkedBackend over a chunk store',
      () {
        final atomic = AtomicBackend(InMemoryBackend());
        return plainStack(chunked(atomic), failNextWrite: atomic.failNextApply);
      },
    ),
    // The checksum in the manifest is no object's bytes: no report moves.
    (
      'ChunkedBackend over InMemory with a checksum',
      () {
        final faulty = FaultyBackend(InMemoryBackend());
        return plainStack(
          chunked(faulty, checksum: true),
          failNextWrite: () => faulty.failNextWriteOf(
            (key) => key.endsWith(ChunkedBackend.manifestSuffix),
          ),
        );
      },
    ),
    (
      'ChunkedBackend over a chunk store with a checksum',
      () {
        final atomic = AtomicBackend(InMemoryBackend());
        return plainStack(
          chunked(atomic, checksum: true),
          failNextWrite: atomic.failNextApply,
        );
      },
    ),
    (
      'ChunkedBackend over a slow backing',
      () {
        final slow = SlowBackend(InMemoryBackend());
        return plainStack(
          chunked(slow),
          reseed: (seed) {
            final random = Random(seed);
            slow.turns = () => random.nextInt(6);
          },
        );
      },
    ),
  ];
  return [
    for (final (name, make) in inners) (name, make),
    for (final (name, make) in inners)
      (
        'EncryptedBackend over $name',
        () {
          final inner = make();
          return plainStack(encrypted(inner.backend), reseed: inner.reseed);
        },
      ),
  ];
}

/// Runs the battery over every stack that needs no platform, and the scope's
/// own tests.
void runPureStoredBytesBatteries() {
  for (final (name, make) in pureStoredBytesStacks()) {
    runStoredBytesBattery(name, make);
  }
  runStoredBytesScopeBattery();
}
