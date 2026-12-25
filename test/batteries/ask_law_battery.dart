/// The ask law over the facade's asks that need no platform: a cellar over
/// two in-memory buckets observes what each option changes, on every runner.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/cellar/cellar.dart' show cellarOpenPassesIdle;
import 'package:cellar/src/cellar/lifecycle/lifecycle_runner.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:test/test.dart';

import '../harness/fake_encryptor.dart';
import '../harness/fake_time.dart';
import '../harness/in_memory_backend.dart';
import '../harness/part_stacks.dart';
import '../harness/timeouts.dart';
import 'ask_law.dart';

Uint8List _b(String text) => Uint8List.fromList(text.codeUnits);

Uint8List _bytes(int n, [int fill = 7]) =>
    Uint8List.fromList(List<int>.filled(n, fill));

String _text(List<int> bytes) => String.fromCharCodes(bytes);

CellarEncryption _encryption() => CellarEncryption(
  encryptor: FakeEncryptor(),
  keyResolver: const FixedKeyResolver('k'),
);

/// Registers one `ask:` test whose outcome must not be the silent one.
void _ask(
  String name,
  List<Object?> values,
  Future<AskSeen> Function(Object? value) observe, {
  String? metWithoutAction,
}) {
  test(name, () async {
    final outcome = await askLaw(
      name,
      values: values,
      observe: observe,
      metWithoutAction: metWithoutAction,
    );
    expect(
      outcome,
      anyOf(AskOutcome.kept, AskOutcome.declared, AskOutcome.argued),
      reason: '$name: the outcome was silent',
    );
  }, timeout: t(10));
}

/// A cellar over buckets `a` (the default) and `b`, both empty in memory.
Future<(Cellar, InMemoryBackend, InMemoryBackend)> _two({
  Map<String, Lifecycle>? lifecycles,
  CellarEncryption? encryption,
  String? keyPrefix,
  EvictionErrorCallback? onEvictionError,
}) async {
  final a = InMemoryBackend();
  final b = InMemoryBackend();
  final cellar = Cellar.withBackends(
    {'a': a, 'b': b},
    defaultBucket: 'a',
    lifecycles: lifecycles,
    encryption: encryption,
    keyPrefix: keyPrefix,
    onEvictionError: onEvictionError,
  );
  await cellar.open();
  await cellar.runLifecycle();
  addTearDown(cellar.dispose);
  return (cellar, a, b);
}

/// A backend whose delete always fails, so an eviction of its objects fails.
final class _NoDelete extends ForwardingBackend {
  _NoDelete(super.inner);

  @override
  Future<void> delete(String key, {String? ifMatch}) async =>
      throw StateError('delete refused');
}

final class _Answer implements PersistencePermission {
  const _Answer(this.answer);

  final StoragePersistence answer;

  @override
  Future<StoragePersistence> state() async => answer;

  @override
  Future<StoragePersistence> request() async => answer;
}

/// A backend whose storage answers one fixed state for its persistence.
final class _Permission extends ForwardingBackend {
  _Permission(super.inner, StoragePersistence answer)
    : _answer = _Answer(answer);

  final _Answer _answer;

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: null,
    conditions: inner.capabilities.conditions,
    encryption: inner.capabilities.encryption,
    otherWriters: null,
    verifier: null,
    materializer: null,
    persistence: _answer,
    leftovers: null,
    ageStamps: inner.capabilities.ageStamps,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );
}

void runAskLawBattery() {
  _registerTrustedNowAsk();
  _registerWithBackendsAsks();
  _registerCellarWriteAsks();
  _registerCellarReadAsks();
  _registerCellarMetadataAsks();
  _registerCellarListAsks();
  _registerCellarCopyMoveAsks();
  _registerCellarLifecycleAsks();
  _registerCellarPersistenceAsks();
  _registerEncryptionAsks();
  _registerLifecycleAsks();
}

/// The `trustedNow` ask on `Cellar.withBackends`.
void _registerTrustedNowAsk() {
  final today = DateTime.utc(2026, 12, 16);
  // The outcome is fixed by dates, not the runner's real system clock: the
  // source answers `today`, and the stored stamp is `today - 30 days`.
  Future<AskSeen> seen(Object? value) {
    return runFakeTime((time) async {
      final store = InMemoryBackend();
      final cellar = Cellar.withBackends(
        {'a': store},
        defaultBucket: 'a',
        lifecycles: {
          'a': const Lifecycle(
            maxAge: Duration(days: 7),
            runInterval: Duration(days: 1),
          ),
        },
        trustedNow: value as Future<DateTime?> Function()?,
      );
      await cellar.open();
      await cellarOpenPassesIdle(cellar);
      try {
        await cellar.write('old', Uint8List(10));
        store.setLastModified('old', today.subtract(const Duration(days: 30)));
        await cellar.runLifecycle();
        final exists = await cellar.exists('old');
        return AskSeen(exists ? 'kept' : 'deleted');
      } finally {
        await cellar.dispose();
        expect(time.pendingTimers, isEmpty);
      }
    });
  }

  _ask('ask: Cellar.withBackends.trustedNow', <Object?>[
    null,
    () async => today,
  ], seen);
}

void _registerWithBackendsAsks() {
  _ask(
    'ask: Cellar.withBackends.backends',
    <Object?>[
      {'a': InMemoryBackend()},
      {'a': InMemoryBackend(), 'b': InMemoryBackend()},
    ],
    (value) async {
      final cellar = Cellar.withBackends(
        value! as Map<String, StorageBackend>,
        defaultBucket: 'a',
      );
      await cellar.open();
      try {
        try {
          await cellar.write('k', _b('x'), bucket: 'b');
          return const AskSeen('wrote-b');
        } on ArgumentError {
          return const AskSeen('no-b');
        }
      } finally {
        await cellar.dispose();
      }
    },
  );

  _ask('ask: Cellar.withBackends.defaultBucket', <Object?>['a', 'b'], (
    value,
  ) async {
    final a = InMemoryBackend();
    final b = InMemoryBackend();
    final cellar = Cellar.withBackends({
      'a': a,
      'b': b,
    }, defaultBucket: value! as String);
    await cellar.open();
    try {
      await cellar.write('k', _b('x'));
      return AskSeen('${await a.exists('k')}/${await b.exists('k')}');
    } finally {
      await cellar.dispose();
    }
  });

  _ask('ask: Cellar.withBackends.encryption', <Object?>[null, _encryption()], (
    value,
  ) async {
    final store = InMemoryBackend();
    final cellar = Cellar.withBackends(
      {'a': store},
      defaultBucket: 'a',
      encryption: value as CellarEncryption?,
    );
    await cellar.open();
    try {
      final plain = _b('abc');
      await cellar.write('k', plain);
      final raw = await store.read('k');
      return AskSeen(raw.length == plain.length ? 'plain' : 'cipher');
    } finally {
      await cellar.dispose();
    }
  });

  _ask('ask: Cellar.withBackends.keyPrefix', <Object?>[null, 'p'], (
    value,
  ) async {
    final store = InMemoryBackend();
    final cellar = Cellar.withBackends(
      {'a': store},
      defaultBucket: 'a',
      keyPrefix: value as String?,
    );
    await cellar.open();
    try {
      await cellar.write('k', _b('x'));
      final bare = await store.exists('k');
      final prefixed = await store.exists('p/k');
      return AskSeen('$bare/$prefixed');
    } finally {
      await cellar.dispose();
    }
  });

  _ask(
    'ask: Cellar.withBackends.lifecycles',
    <Object?>[
      null,
      {'a': Lifecycle(maxBytes: 10, runInterval: const Duration(days: 1))},
    ],
    (value) async {
      final (cellar, _, _) = await _two(
        lifecycles: value as Map<String, Lifecycle>?,
      );
      await cellar.write('k1', _bytes(10));
      await cellar.write('k2', _bytes(10));
      if (value != null) await cellar.runLifecycle();
      return AskSeen((await cellar.listKeys('')).join(','));
    },
  );

  _ask(
    'ask: Cellar.withBackends.onEvictionError',
    <Object?>[null, (String bucket, String? key, Object error) {}],
    (value) async {
      final errors = <String>[];
      final cellar = Cellar.withBackends(
        {'a': _NoDelete(InMemoryBackend())},
        defaultBucket: 'a',
        lifecycles: {'a': const Lifecycle(maxBytes: 5)},
        onEvictionError: value == null
            ? null
            : (bucket, key, error) {
                errors.add('$bucket/$key');
              },
      );
      await cellar.open();
      try {
        await cellar.write('k', _bytes(10));
        await cellar.runLifecycle();
        return AskSeen(errors.join(','));
      } finally {
        await cellar.dispose();
      }
    },
  );
}

void _registerCellarWriteAsks() {
  _ask('ask: Cellar.write.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _b('x'), bucket: value! as String);
    return AskSeen(
      '${await cellar.exists('k', bucket: 'a')}/'
      '${await cellar.exists('k', bucket: 'b')}',
    );
  });

  _ask('ask: Cellar.write.contentType', <Object?>['text/a', 'text/b'], (
    value,
  ) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _b('x'), contentType: value as String?);
    return AskSeen((await cellar.head('k'))!.contentType);
  });

  _ask(
    'ask: Cellar.write.metadata',
    <Object?>[
      {'m': '1'},
      {'m': '2'},
    ],
    (value) async {
      final (cellar, _, _) = await _two();
      await cellar.write(
        'k',
        _b('x'),
        metadata: (value! as Map).cast<String, String>(),
      );
      return AskSeen((await cellar.head('k'))!.metadata['m']);
    },
  );

  _ask('ask: Cellar.write.ifAbsent', <Object?>[false, true], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _b('old'));
    try {
      await cellar.write('k', _b('new'), ifAbsent: value! as bool);
    } on PreconditionFailedError {
      // The refusal keeps the old bytes.
    }
    return AskSeen(_text(await cellar.read('k')));
  });

  _ask('ask: Cellar.write.ifMatch', <Object?>[null, 'stale'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _b('old'));
    try {
      await cellar.write('k', _b('new'), ifMatch: value as String?);
    } on PreconditionFailedError {
      // The refusal keeps the old bytes.
    }
    return AskSeen(_text(await cellar.read('k')));
  });

  _ask('ask: Cellar.write.encrypt', <Object?>[true, false], (value) async {
    final (cellar, store, _) = await _two(encryption: _encryption());
    final plain = _b('abc');
    await cellar.write('k', plain, encrypt: value! as bool);
    final raw = await store.read('k');
    return AskSeen(
      raw.length == plain.length && _text(raw) == _text(plain)
          ? 'plain'
          : 'cipher',
    );
  });

  _ask('ask: Cellar.writeStream.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.writeStream(
      'k',
      Stream.value(_b('x')),
      bucket: value! as String,
    );
    return AskSeen(
      '${await cellar.exists('k', bucket: 'a')}/'
      '${await cellar.exists('k', bucket: 'b')}',
    );
  });

  _ask('ask: Cellar.writeStream.contentType', <Object?>['text/a', 'text/b'], (
    value,
  ) async {
    final (cellar, _, _) = await _two();
    await cellar.writeStream(
      'k',
      Stream.value(_b('x')),
      contentType: value as String?,
    );
    return AskSeen((await cellar.head('k'))!.contentType);
  });

  _ask(
    'ask: Cellar.writeStream.metadata',
    <Object?>[
      {'m': '1'},
      {'m': '2'},
    ],
    (value) async {
      final (cellar, _, _) = await _two();
      await cellar.writeStream(
        'k',
        Stream.value(_b('x')),
        metadata: (value! as Map).cast<String, String>(),
      );
      return AskSeen((await cellar.head('k'))!.metadata['m']);
    },
  );

  _ask('ask: Cellar.writeStream.ifAbsent', <Object?>[false, true], (
    value,
  ) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _b('old'));
    try {
      await cellar.writeStream(
        'k',
        Stream.value(_b('new')),
        ifAbsent: value! as bool,
      );
    } on PreconditionFailedError {
      // The refusal keeps the old bytes.
    }
    return AskSeen(_text(await cellar.read('k')));
  });

  _ask('ask: Cellar.writeStream.ifMatch', <Object?>[null, 'stale'], (
    value,
  ) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _b('old'));
    try {
      await cellar.writeStream(
        'k',
        Stream.value(_b('new')),
        ifMatch: value as String?,
      );
    } on PreconditionFailedError {
      // The refusal keeps the old bytes.
    }
    return AskSeen(_text(await cellar.read('k')));
  });

  _ask('ask: Cellar.writeStream.encrypt', <Object?>[true, false], (
    value,
  ) async {
    final (cellar, store, _) = await _two(encryption: _encryption());
    final plain = _b('abc');
    await cellar.writeStream('k', Stream.value(plain), encrypt: value! as bool);
    final raw = await store.read('k');
    return AskSeen(
      raw.length == plain.length && _text(raw) == _text(plain)
          ? 'plain'
          : 'cipher',
    );
  });

  _ask(
    'ask: Cellar.writeStream.onProgress',
    <Object?>[null, (int written, int? total) {}],
    (value) async {
      final cellar = Cellar.withBackends({
        'a': partStoreBackend(partSize: 4),
      }, defaultBucket: 'a');
      await cellar.open();
      try {
        final progress = <int>[];
        await cellar.writeStream(
          'k',
          Stream.fromIterable([_bytes(3), _bytes(4)]),
          onProgress: value == null ? null : (w, t) => progress.add(w),
        );
        return AskSeen(progress.isEmpty ? 'none' : progress.join(','));
      } finally {
        await cellar.dispose();
      }
    },
  );
}

void _registerCellarReadAsks() {
  _ask('ask: Cellar.read.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _b('A'), bucket: 'a');
    await cellar.write('k', _b('B'), bucket: 'b');
    return AskSeen(_text(await cellar.read('k', bucket: value! as String)));
  });

  _ask('ask: Cellar.readStream.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _b('A'), bucket: 'a');
    await cellar.write('k', _b('B'), bucket: 'b');
    final out = <int>[];
    await for (final chunk in cellar.readStream(
      'k',
      bucket: value! as String,
    )) {
      out.addAll(chunk);
    }
    return AskSeen(_text(out));
  });

  _ask('ask: Cellar.readRange.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _b('AAAAAA'), bucket: 'a');
    await cellar.write('k', _b('BBBBBB'), bucket: 'b');
    return AskSeen(
      _text(
        await cellar.readRange(
          'k',
          start: 1,
          length: 2,
          bucket: value! as String,
        ),
      ),
    );
  });

  _ask('ask: Cellar.head.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _bytes(5), bucket: 'a');
    final info = await cellar.head('k', bucket: value! as String);
    return AskSeen(info == null ? 'none' : 'size:${info.size}');
  });

  _ask('ask: Cellar.exists.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _b('x'), bucket: 'a');
    return AskSeen(
      (await cellar.exists('k', bucket: value! as String)).toString(),
    );
  });

  _ask('ask: Cellar.delete.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _b('x'), bucket: 'a');
    await cellar.write('k', _b('x'), bucket: 'b');
    await cellar.delete('k', bucket: value! as String);
    return AskSeen(
      '${await cellar.exists('k', bucket: 'a')}/'
      '${await cellar.exists('k', bucket: 'b')}',
    );
  });

  _ask('ask: Cellar.delete.ifMatch', <Object?>[null, 'stale'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _b('x'));
    try {
      await cellar.delete('k', ifMatch: value as String?);
    } on PreconditionFailedError {
      // The refusal keeps the object.
    }
    return AskSeen((await cellar.exists('k')).toString());
  });

  _ask('ask: Cellar.deletePrefix.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    for (final bucket in ['a', 'b']) {
      await cellar.write('x1', _b('x'), bucket: bucket);
      await cellar.write('x2', _b('x'), bucket: bucket);
    }
    await cellar.deletePrefix('x', bucket: value! as String);
    return AskSeen(
      '${(await cellar.listKeys('', bucket: 'a')).length}/'
      '${(await cellar.listKeys('', bucket: 'b')).length}',
    );
  });
}

/// The text of [key] in [bucket], or `-` when absent.
Future<String> _textIn(Cellar cellar, String key, String bucket) async =>
    await cellar.exists(key, bucket: bucket)
    ? _text(await cellar.read(key, bucket: bucket))
    : '-';

/// A clock a test moves by hand: the monotonic reading moves only when
/// [elapse] says.
final class _AskClock implements Clock {
  _AskClock(this.wall);

  final DateTime wall;
  Duration _monotonic = Duration.zero;

  void elapse(Duration by) => _monotonic += by;

  @override
  DateTime now() => wall;

  @override
  Duration monotonic() => _monotonic;
}

/// What a pass told it came from the timer sees after one day on the injected
/// monotonic clock: `runInterval` says whether that pass is a new observation
/// of the wall, and so whether an older-than-`maxAge` object is deleted.
Future<AskSeen> _timerIntervalSeen(Lifecycle lifespan) async {
  final store = InMemoryBackend();
  final scope = StorageScope(store);
  final t0 = DateTime.utc(2026, 12, 16, 12);
  final clock = _AskClock(t0);
  final runner = LifecycleRunner(clock: clock, now: () => clock.wall);
  try {
    runner.register('a', scope, lifespan);
    await scope.write('old', _bytes(10));
    store.setLastModified('old', t0.subtract(const Duration(days: 30)));
    await runner.evaluate('a');
    final first = await store.exists('old');
    clock.elapse(const Duration(days: 1));
    await runner.evaluate('a', fromTimer: true);
    return AskSeen('$first/${await store.exists('old') ? 'kept' : 'evicted'}');
  } finally {
    await runner.dispose();
  }
}

void _registerCellarMetadataAsks() {
  _ask('ask: Cellar.replaceMetadata.bucket', <Object?>['a', 'b'], (
    value,
  ) async {
    final (cellar, _, _) = await _two();
    for (final bucket in ['a', 'b']) {
      await cellar.write('k', _b('x'), bucket: bucket, contentType: 'old');
    }
    await cellar.replaceMetadata(
      'k',
      contentType: 'new',
      bucket: value! as String,
    );
    return AskSeen(
      '${(await cellar.head('k', bucket: 'a'))!.contentType}/'
      '${(await cellar.head('k', bucket: 'b'))!.contentType}',
    );
  });

  _ask(
    'ask: Cellar.replaceMetadata.contentType',
    <Object?>['text/a', 'text/b'],
    (value) async {
      final (cellar, _, _) = await _two();
      await cellar.write('k', _b('x'), contentType: 'old');
      await cellar.replaceMetadata('k', contentType: value as String?);
      return AskSeen((await cellar.head('k'))!.contentType);
    },
  );

  _ask(
    'ask: Cellar.replaceMetadata.metadata',
    <Object?>[
      {'m': '1'},
      {'m': '2'},
    ],
    (value) async {
      final (cellar, _, _) = await _two();
      await cellar.write('k', _b('x'));
      await cellar.replaceMetadata(
        'k',
        metadata: (value! as Map).cast<String, String>(),
      );
      return AskSeen((await cellar.head('k'))!.metadata['m']);
    },
  );

  _ask('ask: Cellar.replaceMetadata.ifMatch', <Object?>[null, 'stale'], (
    value,
  ) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _b('x'), contentType: 'old');
    try {
      await cellar.replaceMetadata(
        'k',
        contentType: 'new',
        ifMatch: value as String?,
      );
    } on PreconditionFailedError {
      // The refusal keeps the old metadata.
    }
    return AskSeen((await cellar.head('k'))!.contentType);
  });

  _ask('ask: Cellar.patchMetadata.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    for (final bucket in ['a', 'b']) {
      await cellar.write('k', _b('x'), bucket: bucket);
    }
    await cellar.patchMetadata(
      'k',
      set: {'m': 'new'},
      bucket: value! as String,
    );
    return AskSeen(
      '${(await cellar.head('k', bucket: 'a'))!.metadata['m']}/'
      '${(await cellar.head('k', bucket: 'b'))!.metadata['m']}',
    );
  });

  _ask(
    'ask: Cellar.patchMetadata.set',
    <Object?>[
      {'m': '1'},
      {'m': '2'},
    ],
    (value) async {
      final (cellar, _, _) = await _two();
      await cellar.write('k', _b('x'));
      await cellar.patchMetadata(
        'k',
        set: (value! as Map).cast<String, String>(),
      );
      return AskSeen((await cellar.head('k'))!.metadata['m']);
    },
  );

  _ask(
    'ask: Cellar.patchMetadata.remove',
    <Object?>[
      <String>[],
      ['x'],
    ],
    (value) async {
      final (cellar, _, _) = await _two();
      await cellar.write('k', _b('x'), metadata: {'m': '1', 'x': '2'});
      await cellar.patchMetadata('k', remove: (value! as List).cast<String>());
      final meta = (await cellar.head('k'))!.metadata.keys.toList()..sort();
      return AskSeen(meta.join(','));
    },
  );

  _ask('ask: Cellar.patchMetadata.ifMatch', <Object?>[null, 'stale'], (
    value,
  ) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _b('x'), metadata: {'m': '1'});
    try {
      await cellar.patchMetadata(
        'k',
        set: {'m': '2'},
        ifMatch: value as String?,
      );
    } on PreconditionFailedError {
      // The refusal keeps the old metadata.
    }
    return AskSeen((await cellar.head('k'))!.metadata['m']);
  });
}

void _registerCellarListAsks() {
  _ask('ask: Cellar.list.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('a1', _b('x'), bucket: 'a');
    await cellar.write('b1', _b('x'), bucket: 'b');
    final infos = await cellar.list('', bucket: value! as String);
    return AskSeen(infos.map((i) => i.key).join(','));
  });

  _ask('ask: Cellar.listKeys.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('a1', _b('x'), bucket: 'a');
    await cellar.write('b1', _b('x'), bucket: 'b');
    return AskSeen(
      (await cellar.listKeys('', bucket: value! as String)).join(','),
    );
  });

  _ask('ask: Cellar.listPage.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('a1', _b('x'), bucket: 'a');
    await cellar.write('b1', _b('x'), bucket: 'b');
    final page = await cellar.listPage('', limit: 10, bucket: value! as String);
    return AskSeen(page.entries.map((e) => e.key).join(','));
  });

  _ask('ask: Cellar.listPage.cursor', <Object?>[null, 'resume'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k1', _b('x'));
    await cellar.write('k2', _b('x'));
    final first = await cellar.listPage('', limit: 1);
    final page = value == null
        ? first
        : await cellar.listPage('', limit: 1, cursor: first.cursor);
    return AskSeen(page.entries.map((e) => e.key).join(','));
  });

  _ask('ask: Cellar.listPage.withInfo', <Object?>[false, true], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _b('x'));
    final page = await cellar.listPage('', limit: 10, withInfo: value! as bool);
    return AskSeen(page.entries.first.info == null ? 'none' : 'info');
  });

  _ask('ask: Cellar.walk.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('a1', _b('x'), bucket: 'a');
    await cellar.write('b1', _b('x'), bucket: 'b');
    final keys = <String>[];
    await for (final entry in cellar.walk('', bucket: value! as String)) {
      keys.add(entry.key);
    }
    return AskSeen(keys.join(','));
  });

  _ask('ask: Cellar.walk.withInfo', <Object?>[false, true], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _b('x'));
    final infos = <String>[];
    await for (final entry in cellar.walk('', withInfo: value! as bool)) {
      infos.add(entry.info == null ? 'none' : 'info');
    }
    return AskSeen(infos.join(','));
  });
}

void _registerCellarCopyMoveAsks() {
  _ask('ask: Cellar.copy.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('src', _b('A'), bucket: 'a');
    await cellar.write('src', _b('B'), bucket: 'b');
    await cellar.copy('src', 'dst', bucket: value! as String);
    return AskSeen(
      '${await _textIn(cellar, 'dst', 'a')}/${await _textIn(cellar, 'dst', 'b')}',
    );
  });

  _ask('ask: Cellar.copy.toBucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('src', _b('A'), bucket: 'a');
    await cellar.copy('src', 'dst', toBucket: value! as String);
    return AskSeen(
      '${await _textIn(cellar, 'dst', 'a')}/${await _textIn(cellar, 'dst', 'b')}',
    );
  });

  _ask('ask: Cellar.move.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('src', _b('A'), bucket: 'a');
    await cellar.write('src', _b('B'), bucket: 'b');
    await cellar.move('src', 'dst', bucket: value! as String);
    final a =
        '${await cellar.exists('src', bucket: 'a') ? 's' : ''}'
        '${await _textIn(cellar, 'dst', 'a')}';
    final b =
        '${await cellar.exists('src', bucket: 'b') ? 's' : ''}'
        '${await _textIn(cellar, 'dst', 'b')}';
    return AskSeen('$a/$b');
  });

  _ask('ask: Cellar.move.toBucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('src', _b('A'), bucket: 'a');
    await cellar.move('src', 'dst', toBucket: value! as String);
    final a = await cellar.exists('src', bucket: 'a')
        ? 'src'
        : await _textIn(cellar, 'dst', 'a');
    final b = await cellar.exists('src', bucket: 'b')
        ? 'src'
        : await _textIn(cellar, 'dst', 'b');
    return AskSeen('$a/$b');
  });

  _ask('ask: Cellar.copy.ifAbsent', <Object?>[false, true], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('src', _b('S'));
    await cellar.write('dst', _b('D'));
    try {
      await cellar.copy('src', 'dst', ifAbsent: value! as bool);
    } on PreconditionFailedError {
      // The refusal keeps the destination.
    }
    return AskSeen(_text(await cellar.read('dst')));
  });

  _ask('ask: Cellar.move.ifAbsent', <Object?>[false, true], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('src', _b('S'));
    await cellar.write('dst', _b('D'));
    try {
      await cellar.move('src', 'dst', ifAbsent: value! as bool);
    } on PreconditionFailedError {
      // The refusal keeps both objects.
    }
    final src = await cellar.exists('src') ? 's' : '';
    return AskSeen('${_text(await cellar.read('dst'))}$src');
  });

  _ask('ask: Cellar.copyPrefix.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('src/k', _b('A'), bucket: 'a');
    await cellar.write('src/k', _b('B'), bucket: 'b');
    await cellar.copyPrefix('src/', 'dst/', bucket: value! as String);
    return AskSeen(
      '${await _textIn(cellar, 'dst/k', 'a')}/'
      '${await _textIn(cellar, 'dst/k', 'b')}',
    );
  });

  _ask('ask: Cellar.copyPrefix.toBucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('src/k', _b('A'), bucket: 'a');
    await cellar.copyPrefix('src/', 'dst/', toBucket: value! as String);
    return AskSeen(
      '${await _textIn(cellar, 'dst/k', 'a')}/'
      '${await _textIn(cellar, 'dst/k', 'b')}',
    );
  });

  _ask('ask: Cellar.movePrefix.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('src/k', _b('A'), bucket: 'a');
    await cellar.write('src/k', _b('B'), bucket: 'b');
    await cellar.movePrefix('src/', 'dst/', bucket: value! as String);
    final a =
        '${await cellar.exists('src/k', bucket: 'a') ? 's' : ''}'
        '${await _textIn(cellar, 'dst/k', 'a')}';
    final b =
        '${await cellar.exists('src/k', bucket: 'b') ? 's' : ''}'
        '${await _textIn(cellar, 'dst/k', 'b')}';
    return AskSeen('$a/$b');
  });

  _ask('ask: Cellar.movePrefix.toBucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('src/k', _b('A'), bucket: 'a');
    await cellar.movePrefix('src/', 'dst/', toBucket: value! as String);
    final a = await cellar.exists('src/k', bucket: 'a')
        ? 'src'
        : await _textIn(cellar, 'dst/k', 'a');
    final b = await cellar.exists('src/k', bucket: 'b')
        ? 'src'
        : await _textIn(cellar, 'dst/k', 'b');
    return AskSeen('$a/$b');
  });

  _ask(
    'ask: Cellar.moveBucket.filter',
    <Object?>[null, (String key) => key == 'keep'],
    (value) async {
      final (cellar, _, _) = await _two();
      await cellar.write('keep', _b('1'), bucket: 'a');
      await cellar.write('drop', _b('2'), bucket: 'a');
      await cellar.moveBucket(
        fromBucket: 'a',
        toBucket: 'b',
        filter: value == null
            ? null
            : (key) => (value as bool Function(String))(key),
      );
      final moved = (await cellar.listKeys('', bucket: 'b')).join(',');
      final kept = (await cellar.listKeys('', bucket: 'a')).join(',');
      return AskSeen('$moved|$kept');
    },
  );
}

void _registerCellarLifecycleAsks() {
  _ask('ask: Cellar.runLifecycle.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two(
      lifecycles: {
        'a': const Lifecycle(maxBytes: 10),
        'b': const Lifecycle(maxBytes: 10),
      },
    );
    for (final bucket in ['a', 'b']) {
      await cellar.write('k1', _bytes(10), bucket: bucket);
      await cellar.write('k2', _bytes(10), bucket: bucket);
    }
    await cellar.runLifecycle(bucket: value! as String);
    return AskSeen(
      '${(await cellar.listKeys('', bucket: 'a')).length}/'
      '${(await cellar.listKeys('', bucket: 'b')).length}',
    );
  });

  _ask('ask: Cellar.shrinkTo.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two(
      lifecycles: {
        'a': const Lifecycle(maxBytes: 100),
        'b': const Lifecycle(maxBytes: 100),
      },
    );
    for (final bucket in ['a', 'b']) {
      await cellar.write('k1', _bytes(10), bucket: bucket);
      await cellar.write('k2', _bytes(10), bucket: bucket);
    }
    await cellar.shrinkTo(0, bucket: value! as String);
    return AskSeen(
      '${(await cellar.listKeys('', bucket: 'a')).length}/'
      '${(await cellar.listKeys('', bucket: 'b')).length}',
    );
  });

  _ask('ask: Cellar.storedBytes.bucket', <Object?>['a', 'b'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('k', _bytes(10), bucket: 'a');
    await cellar.write('k', _bytes(20), bucket: 'b');
    return AskSeen(
      (await cellar.storedBytes(bucket: value! as String)).toString(),
    );
  });

  _ask('ask: Cellar.storedBytes.prefix', <Object?>[null, 'x'], (value) async {
    final (cellar, _, _) = await _two();
    await cellar.write('x/1', _bytes(10));
    await cellar.write('y/2', _bytes(20));
    return AskSeen(
      (await cellar.storedBytes(prefix: value as String?)).toString(),
    );
  });
}

void _registerCellarPersistenceAsks() {
  Future<Cellar> permissionCellar() async {
    final cellar = Cellar.withBackends({
      'a': _Permission(InMemoryBackend(), StoragePersistence.bestEffort),
      'b': _Permission(InMemoryBackend(), StoragePersistence.persistent),
    }, defaultBucket: 'a');
    await cellar.open();
    addTearDown(cellar.dispose);
    return cellar;
  }

  _ask('ask: Cellar.persistence.bucket', <Object?>['a', 'b'], (value) async {
    final cellar = await permissionCellar();
    return AskSeen((await cellar.persistence(bucket: value! as String)).name);
  });

  _ask('ask: Cellar.requestPersistence.bucket', <Object?>['a', 'b'], (
    value,
  ) async {
    final cellar = await permissionCellar();
    return AskSeen(
      (await cellar.requestPersistence(bucket: value! as String)).name,
    );
  });
}

void _registerEncryptionAsks() {
  _ask(
    'ask: CellarEncryption.encryptor',
    <Object?>[
      FakeEncryptor(streamChunkSize: 4),
      FakeEncryptor(streamChunkSize: 8),
    ],
    (value) async {
      final store = InMemoryBackend();
      final cellar = Cellar.withBackends(
        {'a': store},
        defaultBucket: 'a',
        encryption: CellarEncryption(
          encryptor: value! as ObjectEncryptor,
          keyResolver: const FixedKeyResolver('k'),
        ),
      );
      await cellar.open();
      try {
        await cellar.write('k', _bytes(8));
        final raw = await store.read('k');
        final back = await cellar.read('k');
        return AskSeen('${raw.length}/${_text(back)}');
      } finally {
        await cellar.dispose();
      }
    },
  );

  _ask(
    'ask: CellarEncryption.keyResolver',
    <Object?>[null, const FixedKeyResolver('k')],
    (value) async {
      final store = InMemoryBackend();
      final cellar = Cellar.withBackends(
        {'a': store},
        defaultBucket: 'a',
        encryption: CellarEncryption(
          encryptor: FakeEncryptor(),
          keyResolver: value as EncryptionKeyResolver?,
        ),
      );
      await cellar.open();
      try {
        try {
          await cellar.write('k', _b('abc'));
          return AskSeen('read:${_text(await cellar.read('k'))}');
        } on EncryptionKeyMissingError {
          return const AskSeen('missing-key');
        }
      } finally {
        await cellar.dispose();
      }
    },
  );

  _ask('ask: CellarEncryption.encryptByDefault', <Object?>[false, true], (
    value,
  ) async {
    final store = InMemoryBackend();
    final plain = _b('abc');
    final cellar = Cellar.withBackends(
      {'a': store},
      defaultBucket: 'a',
      encryption: CellarEncryption(
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('k'),
        encryptByDefault: value! as bool,
      ),
    );
    await cellar.open();
    try {
      await cellar.write('k', plain);
      final raw = await store.read('k');
      return AskSeen(
        raw.length == plain.length && _text(raw) == _text(plain)
            ? 'plain'
            : 'cipher',
      );
    } finally {
      await cellar.dispose();
    }
  });
}

void _registerLifecycleAsks() {
  _ask('ask: Lifecycle.maxBytes', <Object?>[null, 10], (value) async {
    final (cellar, _, _) = await _two(
      lifecycles: {'a': Lifecycle(maxBytes: value as int?)},
    );
    await cellar.write('k1', _bytes(10));
    await cellar.write('k2', _bytes(10));
    await cellar.runLifecycle();
    return AskSeen((await cellar.listKeys('')).length.toString());
  });

  _ask('ask: Lifecycle.maxAge', <Object?>[null, Duration(days: 1)], (
    value,
  ) async {
    final lifespan = Lifecycle(maxAge: value as Duration?);
    final store = InMemoryBackend();
    final now = DateTime.now().toUtc();
    final first = Cellar.withBackends(
      {'a': store},
      defaultBucket: 'a',
      lifecycles: {'a': lifespan},
    );
    await first.open();
    await first.runLifecycle();
    await first.write('old', _bytes(10));
    store.setLastModified('old', now.subtract(const Duration(days: 30)));
    await first.dispose();
    final second = Cellar.withBackends(
      {'a': store},
      defaultBucket: 'a',
      lifecycles: {'a': lifespan},
    );
    await second.open();
    await second.runLifecycle();
    await second.dispose();
    return AskSeen((await store.exists('old')).toString());
  });

  _ask(
    'ask: Lifecycle.runInterval',
    <Object?>[const Duration(hours: 1), const Duration(days: 2)],
    (value) async {
      final lifespan = Lifecycle(
        maxAge: const Duration(days: 7),
        runInterval: value! as Duration,
      );
      return _timerIntervalSeen(lifespan);
    },
  );

  _ask(
    'ask: Lifecycle.canEvict',
    <Object?>[null, (ObjectEntry entry) => false],
    (value) async {
      final (cellar, _, _) = await _two(
        lifecycles: {
          'a': Lifecycle(
            maxBytes: 10,
            canEvict: value as FutureOr<bool> Function(ObjectEntry)?,
          ),
        },
      );
      await cellar.write('k1', _bytes(10));
      await cellar.write('k2', _bytes(10));
      await cellar.runLifecycle();
      return AskSeen((await cellar.listKeys('')).length.toString());
    },
  );

  _ask(
    'ask: Lifecycle.onEvicted',
    <Object?>[
      null,
      (String bucket, ObjectEntry entry, EvictionReason reason) {},
    ],
    (value) async {
      final evicted = <String>[];
      final (cellar, _, _) = await _two(
        lifecycles: {
          'a': Lifecycle(
            maxBytes: 10,
            onEvicted: value == null
                ? null
                : (bucket, entry, reason) => evicted.add(entry.key),
          ),
        },
      );
      await cellar.write('k1', _bytes(10));
      await cellar.write('k2', _bytes(10));
      await cellar.runLifecycle();
      return AskSeen(evicted.isEmpty ? 'none' : 'heard');
    },
  );

  _ask('ask: Lifecycle.clearOnOpen', <Object?>[false, true], (value) async {
    final store = InMemoryBackend();
    final first = Cellar.withBackends({'a': store}, defaultBucket: 'a');
    await first.open();
    await first.write('k', _bytes(1));
    await first.dispose();
    final second = Cellar.withBackends(
      {'a': store},
      defaultBucket: 'a',
      lifecycles: {'a': Lifecycle(clearOnOpen: value! as bool)},
    );
    await second.open();
    await second.dispose();
    return AskSeen((await store.exists('k')).toString());
  });

  _ask('ask: Lifecycle.enforceOnWrite', <Object?>[false, true], (value) async {
    final (cellar, _, _) = await _two(
      lifecycles: {
        'a': Lifecycle(maxBytes: 10, enforceOnWrite: value! as bool),
      },
    );
    await cellar.write('k1', _bytes(10));
    await cellar.write('k2', _bytes(10));
    await cellar.storedBytes();
    return AskSeen((await cellar.listKeys('')).length.toString());
  });

  _ask('ask: Lifecycle.evictTo', <Object?>[null, 10], (value) async {
    final (cellar, store, _) = await _two(
      lifecycles: {'a': Lifecycle(maxBytes: 30, evictTo: value as int?)},
    );
    for (var i = 0; i < 4; i++) {
      await cellar.write('k$i', _bytes(10));
      store.setLastModified('k$i', DateTime.utc(2026, 1, 1, 0, 0, i));
    }
    await cellar.runLifecycle();
    return AskSeen((await cellar.listKeys('')).length.toString());
  });

  _ask(
    'ask: Lifecycle.order',
    <Object?>[EvictionOrder.oldestFirst, EvictionOrder.unreadFirst],
    (value) async {
      final (cellar, store, _) = await _two(
        lifecycles: {
          'a': Lifecycle(maxBytes: 20, order: value! as EvictionOrder),
        },
      );
      final now = DateTime.now().toUtc();
      for (var i = 0; i < 3; i++) {
        await cellar.write('k$i', _bytes(10));
        store.setLastModified('k$i', now.add(Duration(minutes: i)));
      }
      await cellar.read('k0');
      await cellar.runLifecycle();
      final keys = await cellar.listKeys('');
      return AskSeen(keys.join(','));
    },
  );

  _ask('ask: Lifecycle.cache.maxBytes', <Object?>[null, 10], (value) async {
    final (cellar, _, _) = await _two(
      lifecycles: {'a': Lifecycle.cache(maxBytes: value as int?)},
    );
    await cellar.write('k1', _bytes(10));
    await cellar.write('k2', _bytes(10));
    await cellar.runLifecycle();
    return AskSeen((await cellar.listKeys('')).length.toString());
  });

  _ask('ask: Lifecycle.cache.maxAge', <Object?>[null, Duration(days: 1)], (
    value,
  ) async {
    final lifespan = Lifecycle.cache(maxAge: value as Duration?);
    final store = InMemoryBackend();
    final now = DateTime.now().toUtc();
    final first = Cellar.withBackends(
      {'a': store},
      defaultBucket: 'a',
      lifecycles: {'a': lifespan},
    );
    await first.open();
    await first.runLifecycle();
    await first.write('old', _bytes(10));
    store.setLastModified('old', now.subtract(const Duration(days: 30)));
    await first.dispose();
    final second = Cellar.withBackends(
      {'a': store},
      defaultBucket: 'a',
      lifecycles: {'a': lifespan},
    );
    await second.open();
    await second.runLifecycle();
    await second.dispose();
    return AskSeen((await store.exists('old')).toString());
  });

  _ask(
    'ask: Lifecycle.cache.runInterval',
    <Object?>[const Duration(hours: 1), const Duration(days: 2)],
    (value) async {
      final lifespan = Lifecycle.cache(
        maxAge: const Duration(days: 7),
        runInterval: value! as Duration,
      );
      return _timerIntervalSeen(lifespan);
    },
  );

  _ask(
    'ask: Lifecycle.cache.canEvict',
    <Object?>[null, (ObjectEntry entry) => false],
    (value) async {
      final (cellar, _, _) = await _two(
        lifecycles: {
          'a': Lifecycle.cache(
            maxBytes: 10,
            canEvict: value as FutureOr<bool> Function(ObjectEntry)?,
          ),
        },
      );
      await cellar.write('k1', _bytes(10));
      await cellar.write('k2', _bytes(10));
      await cellar.runLifecycle();
      return AskSeen((await cellar.listKeys('')).length.toString());
    },
  );

  _ask(
    'ask: Lifecycle.cache.onEvicted',
    <Object?>[
      null,
      (String bucket, ObjectEntry entry, EvictionReason reason) {},
    ],
    (value) async {
      final evicted = <String>[];
      final (cellar, _, _) = await _two(
        lifecycles: {
          'a': Lifecycle.cache(
            maxBytes: 10,
            onEvicted: value == null
                ? null
                : (bucket, entry, reason) => evicted.add(entry.key),
          ),
        },
      );
      await cellar.write('k1', _bytes(10));
      await cellar.write('k2', _bytes(10));
      await cellar.runLifecycle();
      return AskSeen(evicted.isEmpty ? 'none' : 'heard');
    },
  );

  _ask('ask: Lifecycle.cache.enforceOnWrite', <Object?>[false, true], (
    value,
  ) async {
    final (cellar, _, _) = await _two(
      lifecycles: {
        'a': Lifecycle.cache(maxBytes: 10, enforceOnWrite: value! as bool),
      },
    );
    await cellar.write('k1', _bytes(10));
    await cellar.write('k2', _bytes(10));
    await cellar.storedBytes();
    return AskSeen((await cellar.listKeys('')).length.toString());
  });

  _ask('ask: Lifecycle.cache.evictTo', <Object?>[null, 10], (value) async {
    final (cellar, store, _) = await _two(
      lifecycles: {'a': Lifecycle.cache(maxBytes: 30, evictTo: value as int?)},
    );
    for (var i = 0; i < 4; i++) {
      await cellar.write('k$i', _bytes(10));
      store.setLastModified('k$i', DateTime.utc(2026, 1, 1, 0, 0, i));
    }
    await cellar.runLifecycle();
    return AskSeen((await cellar.listKeys('')).length.toString());
  });

  _ask(
    'ask: Lifecycle.cache.order',
    <Object?>[EvictionOrder.oldestFirst, EvictionOrder.unreadFirst],
    (value) async {
      final (cellar, store, _) = await _two(
        lifecycles: {
          'a': Lifecycle.cache(maxBytes: 20, order: value! as EvictionOrder),
        },
      );
      final now = DateTime.now().toUtc();
      for (var i = 0; i < 3; i++) {
        await cellar.write('k$i', _bytes(10));
        store.setLastModified('k$i', now.add(Duration(minutes: i)));
      }
      await cellar.read('k0');
      await cellar.runLifecycle();
      final keys = await cellar.listKeys('');
      return AskSeen(keys.join(','));
    },
  );
}
