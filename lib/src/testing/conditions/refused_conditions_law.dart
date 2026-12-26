import 'dart:async';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/testing/conditions/conditions_conformance.dart';
import 'package:cellar/src/testing/conditions/conditions_observed.dart';
import 'package:cellar/src/testing/kit/conformance_bucket.dart';
import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:cellar/src/testing/kit/suite.dart';

/// A stack that refuses conditions refuses every conditional call and changes
/// nothing.
void refusedConditionsLaw(Suite s, ConditionsStack Function() built) {
  final expect = s.expect;
  StorageBackend stack() => built().backend;
  s.check('has no etag', () async {
    await stack().write('a', conditionBytes('one'), conditionsMeta);

    expect((await stack().head('a'))!.etag, isNull);
    expect((await listAll(stack(), '')).single.etag, isNull);
  });

  s.check('refuses every conditional call and changes nothing', () async {
    await stack().write('held', conditionBytes('one'), conditionsMeta);
    final before = await seenOf(stack(), 'held');
    final calls = <String, Future<void> Function()>{
      'write ifAbsent': () => stack().write(
        'held',
        conditionBytes('x'),
        const WriteOptions(ifAbsent: true),
      ),
      'write ifMatch': () => stack().write(
        'held',
        conditionBytes('x'),
        const WriteOptions(ifMatch: 'x-y'),
      ),
      'write ifAbsent on an empty key': () => stack().write(
        'new',
        conditionBytes('x'),
        const WriteOptions(ifAbsent: true),
      ),
      'writeStream ifAbsent': () => stack().writeStream(
        'new',
        Stream.value(conditionBytes('x')),
        const WriteOptions(ifAbsent: true),
      ),
      'writeStream ifMatch': () => stack().writeStream(
        'held',
        Stream.value(conditionBytes('x')),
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
      await expectLater(value(), throwsA(conditionsMissing), reason: key);
    }

    expect(await seenOf(stack(), 'held'), before);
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

      expect(error, conditionsMissing);
      expect(error!.key, 'a');
    },
  );

  s.check('refuses a conditional Cellar write without announcing it', () async {
    final cellar = Cellar.withBackends({
      conformanceBucket: stack(),
    }, defaultBucket: conformanceBucket);
    await cellar.open();
    final heard = <CellarChange>[];
    final subscription = cellar.changes.listen(heard.add);
    s.addCleanup(() async {
      await subscription.cancel();
      await cellar.dispose();
    });

    await expectLater(
      cellar.write('a', conditionBytes('one'), ifAbsent: true),
      throwsA(conditionsMissing),
    );
    expect(await announcedSoFar(cellar, heard), isEmpty);
    expect(await cellar.head('a'), isNull);
  });
}
