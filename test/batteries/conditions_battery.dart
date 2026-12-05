import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

/// A stack built for [runConditionsBattery], with what the battery cannot
/// reach through the contract.
typedef ConditionsStack = ({
  StorageBackend stack,

  /// Every file the stack keeps in its store, or null when it has no files to
  /// look at. A failed condition must leave the same files as before it.
  Future<List<String>> Function()? files,

  /// Releases what the stack constructed, or null when disposing the stack is
  /// enough.
  Future<void> Function()? close,
});

/// Conditional changes (`ifAbsent`, `ifMatch`) and the versions they rest on,
/// over a stack built by [create].
///
/// [conditions] is what the stack must answer in `capabilities.conditions`:
/// the battery then checks the cases of a stack that checks conditions, or
/// that every conditional call of a stack that cannot is refused before it
/// changes anything. Platform-blind, so every runner calls it with the stacks
/// it can build.
void runConditionsBattery(
  String label,
  ConditionsStack Function() create, {
  required bool conditions,
}) {
  group('conditions — $label', () {
    late ConditionsStack built;
    late StorageBackend stack;

    setUp(() {
      built = create();
      stack = built.stack;
    });

    tearDown(() => (built.close ?? stack.dispose)());

    test('the stack answers the capability it is expected to', () {
      expect(stack.capabilities.conditions, conditions);
    });

    if (conditions) {
      _supported(() => built);
    } else {
      _refused(() => built);
    }
  });
}

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

/// What a read of a key shows, to compare before and after a call that must
/// change nothing.
typedef _Seen = ({
  int size,
  String? contentType,
  String metadata,
  DateTime lastModified,
  String? version,
  String body,
});

Future<_Seen?> _seen(StorageBackend stack, String key) async {
  final info = await stack.head(key);
  if (info == null) return null;
  return (
    size: info.size,
    contentType: info.contentType,
    metadata: (info.metadata.keys.toList()..sort())
        .map((name) => '$name=${info.metadata[name]}')
        .join(','),
    lastModified: info.lastModified,
    version: info.version,
    body: String.fromCharCodes(await stack.read(key)),
  );
}

Future<String> _version(StorageBackend stack, String key) async =>
    (await stack.head(key))!.version!;

/// Runs [call] and returns the [PreconditionFailedError] it throws.
Future<PreconditionFailedError> _failure(Future<void> Function() call) async {
  try {
    await call();
  } on PreconditionFailedError catch (error) {
    return error;
  }
  fail('the condition held and the call went through');
}

void _supported(ConditionsStack Function() built) {
  StorageBackend stack() => built().stack;

  Future<List<String>> files() async => await built().files?.call() ?? [];

  const meta = WriteOptions(contentType: 'text/a', metadata: {'k': 'v'});

  group('ifAbsent', () {
    test('writes to an empty key', () async {
      await stack().write(
        'a',
        _bytes('one'),
        const WriteOptions(ifAbsent: true),
      );
      expect(String.fromCharCodes(await stack().read('a')), 'one');
    });

    test('fails on a held key and changes nothing', () async {
      await stack().write('a', _bytes('one'), meta);
      final before = await _seen(stack(), 'a');

      final error = await _failure(
        () => stack().write(
          'a',
          _bytes('two'),
          const WriteOptions(contentType: 'text/b', ifAbsent: true),
        ),
      );

      expect(error.key, 'a');
      expect(error.expected, isNull);
      expect(error.actual, before!.version);
      expect(await _seen(stack(), 'a'), before);
    });
  });

  group('ifMatch on write', () {
    test('writes over the version it names', () async {
      await stack().write('a', _bytes('one'), meta);
      final version = await _version(stack(), 'a');

      await stack().write(
        'a',
        _bytes('two'),
        WriteOptions(contentType: 'text/b', ifMatch: version),
      );

      expect(String.fromCharCodes(await stack().read('a')), 'two');
    });

    test('fails on an older version and on a made-up one', () async {
      await stack().write('a', _bytes('one'), meta);
      final older = await _version(stack(), 'a');
      await stack().write('a', _bytes('two'), meta);
      final current = await _version(stack(), 'a');
      final before = await _seen(stack(), 'a');

      for (final asked in [older, 'not-a-version']) {
        final error = await _failure(
          () =>
              stack().write('a', _bytes('three'), WriteOptions(ifMatch: asked)),
        );
        expect(error.key, 'a');
        expect(error.expected, asked);
        expect(error.actual, current);
      }
      expect(await _seen(stack(), 'a'), before);
    });

    test('fails on an empty key with no actual version', () async {
      final error = await _failure(
        () => stack().write(
          'a',
          _bytes('one'),
          const WriteOptions(ifMatch: 'x-y'),
        ),
      );

      expect(error.expected, 'x-y');
      expect(error.actual, isNull);
      expect(await stack().head('a'), isNull);
    });
  });

  group('ifMatch on delete', () {
    test('deletes the version it names', () async {
      await stack().write('a', _bytes('one'), meta);

      await stack().delete('a', ifMatch: await _version(stack(), 'a'));

      expect(await stack().head('a'), isNull);
    });

    test('fails on an older version and on a made-up one', () async {
      await stack().write('a', _bytes('one'), meta);
      final older = await _version(stack(), 'a');
      await stack().write('a', _bytes('two'), meta);
      final current = await _version(stack(), 'a');
      final before = await _seen(stack(), 'a');

      for (final asked in [older, 'not-a-version']) {
        final error = await _failure(() => stack().delete('a', ifMatch: asked));
        expect(error.key, 'a');
        expect(error.expected, asked);
        expect(error.actual, current);
      }
      expect(await _seen(stack(), 'a'), before);
    });

    test('fails on an empty key, where a plain delete is a no-op', () async {
      await stack().delete('a');

      final error = await _failure(() => stack().delete('a', ifMatch: 'x-y'));

      expect(error.expected, 'x-y');
      expect(error.actual, isNull);
    });
  });

  group('ifMatch on updateMetadata', () {
    test('changes the version it names', () async {
      await stack().write('a', _bytes('one'), meta);

      await stack().updateMetadata(
        'a',
        contentType: 'text/b',
        metadata: {'k': 'w'},
        ifMatch: await _version(stack(), 'a'),
      );

      final info = (await stack().head('a'))!;
      expect(info.contentType, 'text/b');
      expect(info.metadata, {'k': 'w'});
    });

    test('fails on an older version and on a made-up one', () async {
      await stack().write('a', _bytes('one'), meta);
      final older = await _version(stack(), 'a');
      await stack().write('a', _bytes('two'), meta);
      final current = await _version(stack(), 'a');
      final before = await _seen(stack(), 'a');

      for (final asked in [older, 'not-a-version']) {
        final error = await _failure(
          () => stack().updateMetadata(
            'a',
            contentType: 'text/b',
            metadata: {'k': 'w'},
            ifMatch: asked,
          ),
        );
        expect(error.key, 'a');
        expect(error.expected, asked);
        expect(error.actual, current);
      }
      expect(await _seen(stack(), 'a'), before);
    });

    test('fails on an empty key, never as a missing file', () async {
      final error = await _failure(
        () => stack().updateMetadata('a', metadata: {'k': 'v'}, ifMatch: 'x-y'),
      );

      expect(error.expected, 'x-y');
      expect(error.actual, isNull);
    });
  });

  group('the version', () {
    test('is there, and equal for two reads with nothing between', () async {
      await stack().write('a', _bytes('one'), meta);

      final first = (await stack().head('a'))!.version;
      final second = (await stack().head('a'))!.version;

      expect(first, isNotNull);
      expect(second, first);
    });

    test('is equal between head and the entry list returns', () async {
      await stack().write('a', _bytes('one'), meta);
      await stack().write('b', _bytes('two'));

      final listed = {
        for (final info in await stack().list('')) info.key: info.version,
      };

      expect(listed['a'], await _version(stack(), 'a'));
      expect(listed['b'], await _version(stack(), 'b'));
    });

    test('changes with other bytes', () async {
      await stack().write('a', _bytes('one'), meta);
      final before = await _version(stack(), 'a');

      await stack().write('a', _bytes('two'), meta);

      expect(await _version(stack(), 'a'), isNot(before));
    });

    test('changes with the same bytes written again', () async {
      await stack().write('a', _bytes('one'), meta);
      final before = await _version(stack(), 'a');

      await stack().write('a', _bytes('one'), meta);

      expect(await _version(stack(), 'a'), isNot(before));
    });

    test('changes with a metadata change', () async {
      await stack().write('a', _bytes('one'), meta);
      final before = await _version(stack(), 'a');

      await stack().updateMetadata(
        'a',
        contentType: 'text/a',
        metadata: {'k': 'w'},
      );

      expect(await _version(stack(), 'a'), isNot(before));
    });

    test('changes with a content type change', () async {
      await stack().write('a', _bytes('one'), meta);
      final before = await _version(stack(), 'a');

      await stack().updateMetadata(
        'a',
        contentType: 'text/b',
        metadata: {'k': 'v'},
      );

      expect(await _version(stack(), 'a'), isNot(before));
    });

    test('differs across a delete and a write of the same bytes', () async {
      await stack().write('a', _bytes('one'), meta);
      final first = await _version(stack(), 'a');
      await stack().write('a', _bytes('two'), meta);
      final second = await _version(stack(), 'a');
      await stack().delete('a');
      await stack().write('a', _bytes('one'), meta);
      final third = await _version(stack(), 'a');

      expect({first, second, third}, hasLength(3));
      final error = await _failure(
        () => stack().write('a', _bytes('four'), WriteOptions(ifMatch: first)),
      );
      expect(error.actual, third);
      expect(String.fromCharCodes(await stack().read('a')), 'one');
    });
  });

  group('a failed condition', () {
    test('leaves the files of the store as they were', () async {
      await stack().write('a', _bytes('one'), meta);
      final before = await files();

      await _failure(
        () => stack().writeStream(
          'a',
          Stream.value(_bytes('streamed')),
          const WriteOptions(ifAbsent: true),
        ),
      );
      await _failure(
        () => stack().writeStream(
          'a',
          Stream.value(_bytes('streamed')),
          const WriteOptions(ifMatch: 'x-y'),
        ),
      );
      await _failure(
        () => stack().writeStream(
          'b',
          Stream.value(_bytes('streamed')),
          const WriteOptions(ifMatch: 'x-y'),
        ),
      );

      expect(await files(), before);
      expect(await stack().head('b'), isNull);
    });

    test(
      'names the key the caller used through a scope with a prefix',
      () async {
        final scope = StorageScope(stack(), keyPrefix: 'user/u1');
        await scope.write('a', _bytes('one'));

        final onWrite = await _failure(
          () => scope.write(
            'a',
            _bytes('two'),
            const WriteOptions(ifAbsent: true),
          ),
        );
        final onDelete = await _failure(
          () => scope.delete('a', ifMatch: 'x-y'),
        );
        final onUpdate = await _failure(
          () => scope.updateMetadata('a', metadata: {'k': 'v'}, ifMatch: 'x-y'),
        );
        final onMissing = await _failure(
          () => scope.delete('absent', ifMatch: 'x-y'),
        );

        expect(onWrite.key, 'a');
        expect(onDelete.key, 'a');
        expect(onUpdate.key, 'a');
        expect(onMissing.key, 'absent');
      },
    );
  });

  group('Cellar', () {
    late Cellar cellar;
    late List<CellarChange> heard;
    late StreamSubscription<CellarChange> subscription;

    setUp(() async {
      cellar = Cellar.withBackends({
        'default': stack(),
      }, defaultBucket: 'default');
      await cellar.open();
      heard = [];
      subscription = cellar.changes.listen(heard.add);
    });

    tearDown(() async {
      await subscription.cancel();
      await cellar.close();
    });

    test('announces nothing for a failed condition, one event for a passed '
        'one', () async {
      await cellar.write('a', _bytes('one'));
      await pumpEventQueue();
      heard.clear();

      await expectLater(
        cellar.write('a', _bytes('two'), ifAbsent: true),
        throwsA(isA<PreconditionFailedError>()),
      );
      await expectLater(
        cellar.delete('a', ifMatch: 'x-y'),
        throwsA(isA<PreconditionFailedError>()),
      );
      await expectLater(
        cellar.updateMetadata('a', metadata: {'k': 'v'}, ifMatch: 'x-y'),
        throwsA(isA<PreconditionFailedError>()),
      );
      await pumpEventQueue();
      expect(heard, isEmpty);

      final version = (await cellar.head('a'))!.version;
      await cellar.write('a', _bytes('two'), ifMatch: version);
      await pumpEventQueue();
      expect(heard, hasLength(1));
    });

    test('refuses both conditions at once and writes nothing', () async {
      await expectLater(
        cellar.write('a', _bytes('one'), ifAbsent: true, ifMatch: 'x-y'),
        throwsArgumentError,
      );
      await expectLater(
        cellar.writeStream(
          'a',
          Stream.value(_bytes('one')),
          ifAbsent: true,
          ifMatch: 'x-y',
        ),
        throwsArgumentError,
      );
      expect(await cellar.head('a'), isNull);
    });
  });
}

void _refused(ConditionsStack Function() built) {
  StorageBackend stack() => built().stack;

  const meta = WriteOptions(contentType: 'text/a', metadata: {'k': 'v'});

  test('has no version', () async {
    await stack().write('a', _bytes('one'), meta);

    expect((await stack().head('a'))!.version, isNull);
    expect((await stack().list('')).single.version, isNull);
  });

  test('refuses every conditional call and changes nothing', () async {
    await stack().write('held', _bytes('one'), meta);
    final before = await _seen(stack(), 'held');
    final calls = <String, Future<void> Function()>{
      'write ifAbsent': () => stack().write(
        'held',
        _bytes('x'),
        const WriteOptions(ifAbsent: true),
      ),
      'write ifMatch': () => stack().write(
        'held',
        _bytes('x'),
        const WriteOptions(ifMatch: 'x-y'),
      ),
      'write ifAbsent on an empty key': () =>
          stack().write('new', _bytes('x'), const WriteOptions(ifAbsent: true)),
      'writeStream ifAbsent': () => stack().writeStream(
        'new',
        Stream.value(_bytes('x')),
        const WriteOptions(ifAbsent: true),
      ),
      'writeStream ifMatch': () => stack().writeStream(
        'held',
        Stream.value(_bytes('x')),
        const WriteOptions(ifMatch: 'x-y'),
      ),
      'delete ifMatch': () => stack().delete('held', ifMatch: 'x-y'),
      'updateMetadata ifMatch': () => stack().updateMetadata(
        'held',
        contentType: 'text/b',
        metadata: {'k': 'w'},
        ifMatch: 'x-y',
      ),
    };

    for (final MapEntry(:key, :value) in calls.entries) {
      await expectLater(
        value(),
        throwsA(isA<ConditionsUnsupportedError>()),
        reason: key,
      );
    }

    expect(await _seen(stack(), 'held'), before);
    expect(await stack().head('new'), isNull);
  });

  test(
    'refuses a conditional call of a scope, naming the caller\'s key',
    () async {
      final scope = StorageScope(stack(), keyPrefix: 'user/u1');

      final error = await scope
          .delete('a', ifMatch: 'x-y')
          .then<StorageError?>(
            (_) => null,
            onError: (Object e) => e as StorageError,
          );

      expect(error, isA<ConditionsUnsupportedError>());
      expect(error!.key, 'a');
    },
  );

  test('refuses a conditional Cellar write without announcing it', () async {
    final cellar = Cellar.withBackends({
      'default': stack(),
    }, defaultBucket: 'default');
    await cellar.open();
    final heard = <CellarChange>[];
    final subscription = cellar.changes.listen(heard.add);
    addTearDown(() async {
      await subscription.cancel();
      await cellar.close();
    });

    await expectLater(
      cellar.write('a', _bytes('one'), ifAbsent: true),
      throwsA(isA<ConditionsUnsupportedError>()),
    );
    await pumpEventQueue();

    expect(heard, isEmpty);
    expect(await cellar.head('a'), isNull);
  });
}
