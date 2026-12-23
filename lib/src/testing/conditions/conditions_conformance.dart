import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';

import '../kit/contract_check.dart';
import '../kit/expect.dart';
import '../kit/list_all.dart';
import '../kit/report.dart';
import '../kit/suite.dart';

/// A stack built for [ConditionsConformance], with what the suite cannot
/// reach through the contract.
typedef ConditionsStack = ({
  StorageBackend stack,

  /// Every file the stack keeps in its store, or null when it has no files to
  /// look at. A failed condition must leave the same files as before it.
  Future<List<String>> Function()? files,

  /// Disposes what the stack constructed, or null when disposing the stack is
  /// enough.
  Future<void> Function()? dispose,
});

/// Conditional changes (`ifAbsent`, `ifMatch`) and the etags they rest on,
/// over a stack built by [create].
///
/// The checks of a stack that checks conditions and the checks of a stack
/// that refuses every conditional call before it changes anything are both in
/// [checks]; each answers [CheckOutcome.notApplicable] on the other kind of
/// stack. Which kind a stack is, `capabilities.conditions`, is the caller's
/// to assert.
final class ConditionsConformance {
  /// A suite over the stacks [create] makes.
  const ConditionsConformance({
    required this.create,
    this.checkBound = defaultCheckBound,
    this.timeFactor = 1,
  });

  /// How long one check may run before it fails naming itself, at a desk.
  final Duration checkBound;

  /// Multiplies [checkBound], for a machine slower than a desk.
  final double timeFactor;

  /// A fresh, empty stack for each check.
  final FutureOr<ConditionsStack> Function() create;

  /// Every check, in order.
  ///
  /// Each run of a check has its own variables, cleanups and expectations, so
  /// two checks may run at the same time when `create` gives each its own
  /// stack. A check that a timeout gave up may still be using the stack
  /// `create` gave it.
  List<ContractCheck> get checks => collectChecks(
    (suite) => conditionsChecks(suite, create),
    bound: checkBound * timeFactor,
  );

  /// Runs every check and reports; asserts nothing.
  Future<ConformanceReport> run() => reportOf('conditions', checks);
}

/// The tag of the checks of a stack that checks conditions.
const String supportedTag = 'supported';

/// The tag of the checks of a stack that refuses conditions.
const String refusedTag = 'refused';

/// Declares every check of the conditions on [s].
void conditionsChecks(Suite s, FutureOr<ConditionsStack> Function() create) {
  late ConditionsStack built;
  late StorageBackend stack;

  s.setUp(() async {
    built = await create();
    stack = built.stack;
  });

  s.tearDown(() => (built.dispose ?? stack.dispose)());

  s.tagged(supportedTag, () {
    s.setUp(() {
      if (!stack.capabilities.conditions) {
        s.notApplicable('this stack checks no conditions');
      }
    });
    _supported(s, () => built);
  });
  s.tagged(refusedTag, () {
    s.setUp(() {
      if (stack.capabilities.conditions) {
        s.notApplicable('this stack checks conditions');
      }
    });
    _refused(s, () => built);
  });
}

/// Everything [cellar] announced up to now, in order.
///
/// Writes a marker key and waits for its event: a listener hears events in
/// the order their calls returned, so nothing announced earlier is missing.
Future<List<CellarChange>> _announcedSoFar(
  Cellar cellar,
  List<CellarChange> heard,
) async {
  const marker = 'barrier';
  final seen = Completer<void>();
  final sub = cellar.changes.listen((change) {
    if (change is KeyChanged && change.key == marker && !seen.isCompleted) {
      seen.complete();
    }
  });
  await cellar.write(marker, Uint8List(0));
  await seen.future;
  await sub.cancel();
  final earlier = heard.sublist(0, heard.length - 1);
  heard.clear();
  return earlier;
}

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

/// What a read of a key shows, to compare before and after a call that must
/// change nothing.
typedef _Seen = ({
  int size,
  String? contentType,
  String metadata,
  DateTime lastModified,
  String? etag,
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
    etag: info.etag,
    body: String.fromCharCodes(await stack.read(key)),
  );
}

Future<String> _etag(StorageBackend stack, String key) async =>
    (await stack.head(key))!.etag!;

/// Runs [call] and returns the [PreconditionFailedError] it throws.
Future<PreconditionFailedError> _failure(Future<void> Function() call) async {
  try {
    await call();
  } on PreconditionFailedError catch (error) {
    return error;
  }
  fail('the condition held and the call went through');
}

void _supported(Suite s, ConditionsStack Function() built) {
  final expect = s.expect;
  StorageBackend stack() => built().stack;

  Future<List<String>> files() async => await built().files?.call() ?? [];

  const meta = WriteOptions(contentType: 'text/a', metadata: {'k': 'v'});

  s.group('ifAbsent', () {
    s.check('writes to an empty key', () async {
      await stack().write(
        'a',
        _bytes('one'),
        const WriteOptions(ifAbsent: true),
      );
      expect(String.fromCharCodes(await stack().read('a')), 'one');
    });

    s.check('fails on a held key and changes nothing', () async {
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
      expect(error.actual, before!.etag);
      expect(await _seen(stack(), 'a'), before);
    });
  });

  s.group('ifMatch on write', () {
    s.check('writes over the etag it names', () async {
      await stack().write('a', _bytes('one'), meta);
      final etag = await _etag(stack(), 'a');

      await stack().write(
        'a',
        _bytes('two'),
        WriteOptions(contentType: 'text/b', ifMatch: etag),
      );

      expect(String.fromCharCodes(await stack().read('a')), 'two');
    });

    s.check('fails on an older etag and on a made-up one', () async {
      await stack().write('a', _bytes('one'), meta);
      final older = await _etag(stack(), 'a');
      await stack().write('a', _bytes('two'), meta);
      final current = await _etag(stack(), 'a');
      final before = await _seen(stack(), 'a');

      for (final asked in [older, 'not-an-etag']) {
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

    s.check('fails on an empty key with no actual etag', () async {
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

  s.group('ifMatch on delete', () {
    s.check('deletes the etag it names', () async {
      await stack().write('a', _bytes('one'), meta);

      await stack().delete('a', ifMatch: await _etag(stack(), 'a'));

      expect(await stack().head('a'), isNull);
    });

    s.check('fails on an older etag and on a made-up one', () async {
      await stack().write('a', _bytes('one'), meta);
      final older = await _etag(stack(), 'a');
      await stack().write('a', _bytes('two'), meta);
      final current = await _etag(stack(), 'a');
      final before = await _seen(stack(), 'a');

      for (final asked in [older, 'not-an-etag']) {
        final error = await _failure(() => stack().delete('a', ifMatch: asked));
        expect(error.key, 'a');
        expect(error.expected, asked);
        expect(error.actual, current);
      }
      expect(await _seen(stack(), 'a'), before);
    });

    s.check('fails on an empty key, where a plain delete is a no-op', () async {
      await stack().delete('a');

      final error = await _failure(() => stack().delete('a', ifMatch: 'x-y'));

      expect(error.expected, 'x-y');
      expect(error.actual, isNull);
    });
  });

  s.group('ifMatch on replaceMetadata', () {
    s.check('changes the etag it names', () async {
      await stack().write('a', _bytes('one'), meta);

      await stack().replaceMetadata(
        'a',
        contentType: 'text/b',
        metadata: {'k': 'w'},
        ifMatch: await _etag(stack(), 'a'),
      );

      final info = (await stack().head('a'))!;
      expect(info.contentType, 'text/b');
      expect(info.metadata, {'k': 'w'});
    });

    s.check('fails on an older etag and on a made-up one', () async {
      await stack().write('a', _bytes('one'), meta);
      final older = await _etag(stack(), 'a');
      await stack().write('a', _bytes('two'), meta);
      final current = await _etag(stack(), 'a');
      final before = await _seen(stack(), 'a');

      for (final asked in [older, 'not-an-etag']) {
        final error = await _failure(
          () => stack().replaceMetadata(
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

    s.check('fails on an empty key, never as a missing object', () async {
      final error = await _failure(
        () =>
            stack().replaceMetadata('a', metadata: {'k': 'v'}, ifMatch: 'x-y'),
      );

      expect(error.expected, 'x-y');
      expect(error.actual, isNull);
    });
  });

  s.group('the etag', () {
    s.check('is there, and equal for two reads with nothing between', () async {
      await stack().write('a', _bytes('one'), meta);

      final first = (await stack().head('a'))!.etag;
      final second = (await stack().head('a'))!.etag;

      expect(first, isNotNull);
      expect(second, first);
    });

    s.check('is equal between head and the entry list returns', () async {
      await stack().write('a', _bytes('one'), meta);
      await stack().write('b', _bytes('two'));

      final listed = {
        for (final info in await listAll(stack(), '')) info.key: info.etag,
      };

      expect(listed['a'], await _etag(stack(), 'a'));
      expect(listed['b'], await _etag(stack(), 'b'));
    });

    s.check('changes with other bytes', () async {
      await stack().write('a', _bytes('one'), meta);
      final before = await _etag(stack(), 'a');

      await stack().write('a', _bytes('two'), meta);

      expect(await _etag(stack(), 'a'), isNot(before));
    });

    s.check('changes with the same bytes written again', () async {
      await stack().write('a', _bytes('one'), meta);
      final before = await _etag(stack(), 'a');

      await stack().write('a', _bytes('one'), meta);

      expect(await _etag(stack(), 'a'), isNot(before));
    });

    s.check('changes with a metadata change', () async {
      await stack().write('a', _bytes('one'), meta);
      final before = await _etag(stack(), 'a');

      await stack().replaceMetadata(
        'a',
        contentType: 'text/a',
        metadata: {'k': 'w'},
      );

      expect(await _etag(stack(), 'a'), isNot(before));
    });

    s.check('changes with a content type change', () async {
      await stack().write('a', _bytes('one'), meta);
      final before = await _etag(stack(), 'a');

      await stack().replaceMetadata(
        'a',
        contentType: 'text/b',
        metadata: {'k': 'v'},
      );

      expect(await _etag(stack(), 'a'), isNot(before));
    });

    s.check('differs across a delete and a write of the same bytes', () async {
      await stack().write('a', _bytes('one'), meta);
      final first = await _etag(stack(), 'a');
      await stack().write('a', _bytes('two'), meta);
      final second = await _etag(stack(), 'a');
      await stack().delete('a');
      await stack().write('a', _bytes('one'), meta);
      final third = await _etag(stack(), 'a');

      expect({first, second, third}, hasLength(3));
      final error = await _failure(
        () => stack().write('a', _bytes('four'), WriteOptions(ifMatch: first)),
      );
      expect(error.actual, third);
      expect(String.fromCharCodes(await stack().read('a')), 'one');
    });
  });

  s.group('a failed condition', () {
    s.check('leaves the files of the store as they were', () async {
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

    s.check(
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
          () =>
              scope.replaceMetadata('a', metadata: {'k': 'v'}, ifMatch: 'x-y'),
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

  s.group('Cellar', () {
    late Cellar cellar;
    late List<CellarChange> heard;
    late StreamSubscription<CellarChange> subscription;

    s.setUp(() async {
      cellar = Cellar.withBackends({
        'default': stack(),
      }, defaultBucket: 'default');
      await cellar.open();
      heard = [];
      subscription = cellar.changes.listen(heard.add);
    });

    s.tearDown(() async {
      await subscription.cancel();
      await cellar.dispose();
    });

    s.check('announces nothing for a failed condition, one event for a passed '
        'one', () async {
      await cellar.write('a', _bytes('one'));
      expect(await _announcedSoFar(cellar, heard), hasLength(1));

      await expectLater(
        cellar.write('a', _bytes('two'), ifAbsent: true),
        throwsA(isA<PreconditionFailedError>()),
      );
      await expectLater(
        cellar.delete('a', ifMatch: 'x-y'),
        throwsA(isA<PreconditionFailedError>()),
      );
      await expectLater(
        cellar.replaceMetadata('a', metadata: {'k': 'v'}, ifMatch: 'x-y'),
        throwsA(isA<PreconditionFailedError>()),
      );
      expect(await _announcedSoFar(cellar, heard), isEmpty);

      final etag = (await cellar.head('a'))!.etag;
      await cellar.write('a', _bytes('two'), ifMatch: etag);
      expect(await _announcedSoFar(cellar, heard), hasLength(1));
    });
  });
}

/// What a backend with no conditions throws for a conditional call.
final Matcher _conditionsMissing = isA<CapabilityMissingError>().having(
  (e) => e.capability,
  'capability',
  'conditions',
);

void _refused(Suite s, ConditionsStack Function() built) {
  final expect = s.expect;
  StorageBackend stack() => built().stack;

  const meta = WriteOptions(contentType: 'text/a', metadata: {'k': 'v'});

  s.check('has no etag', () async {
    await stack().write('a', _bytes('one'), meta);

    expect((await stack().head('a'))!.etag, isNull);
    expect((await listAll(stack(), '')).single.etag, isNull);
  });

  s.check('refuses every conditional call and changes nothing', () async {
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
      'replaceMetadata ifMatch': () => stack().replaceMetadata(
        'held',
        contentType: 'text/b',
        metadata: {'k': 'w'},
        ifMatch: 'x-y',
      ),
    };

    for (final MapEntry(:key, :value) in calls.entries) {
      await expectLater(value(), throwsA(_conditionsMissing), reason: key);
    }

    expect(await _seen(stack(), 'held'), before);
    expect(await stack().head('new'), isNull);
  });

  s.check(
    'refuses a conditional call of a scope, naming the caller\'s key',
    () async {
      final scope = StorageScope(stack(), keyPrefix: 'user/u1');

      final error = await scope
          .delete('a', ifMatch: 'x-y')
          .then<CapabilityMissingError?>(
            (_) => null,
            onError: (Object e) => e as CapabilityMissingError,
          );

      expect(error, _conditionsMissing);
      expect(error!.key, 'a');
    },
  );

  s.check('refuses a conditional Cellar write without announcing it', () async {
    final cellar = Cellar.withBackends({
      'default': stack(),
    }, defaultBucket: 'default');
    await cellar.open();
    final heard = <CellarChange>[];
    final subscription = cellar.changes.listen(heard.add);
    s.addCleanup(() async {
      await subscription.cancel();
      await cellar.dispose();
    });

    await expectLater(
      cellar.write('a', _bytes('one'), ifAbsent: true),
      throwsA(_conditionsMissing),
    );
    expect(await _announcedSoFar(cellar, heard), isEmpty);
    expect(await cellar.head('a'), isNull);
  });
}
