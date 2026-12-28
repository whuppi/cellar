import 'dart:async';

import 'package:cellar/backend.dart';
import 'package:cellar/src/testing/conditions/conditions_conformance.dart';
import 'package:cellar/src/testing/conditions/conditions_observed.dart';
import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/suite.dart';

/// A failed condition changes no file of the store and names the caller's key.
void failedConditionLaw(Suite s, ConditionsStack Function() built) {
  final expect = s.expect;
  StorageBackend stack() => built().backend;
  Future<List<String>> files() async => await built().files?.call() ?? [];
  s.group('a failed condition', () {
    s.check('leaves the files of the store as they were', () async {
      await stack().write('a', conditionBytes('one'), conditionsMeta);
      final before = await files();

      await failureOf(
        () => stack().writeStream(
          'a',
          Stream.value(conditionBytes('streamed')),
          const WriteOptions(ifAbsent: true),
        ),
      );
      await failureOf(
        () => stack().writeStream(
          'a',
          Stream.value(conditionBytes('streamed')),
          const WriteOptions(ifMatch: 'x-y'),
        ),
      );
      await failureOf(
        () => stack().writeStream(
          'b',
          Stream.value(conditionBytes('streamed')),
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
        await scope.write('a', conditionBytes('one'));

        final onWrite = await failureOf(
          () => scope.write(
            'a',
            conditionBytes('two'),
            const WriteOptions(ifAbsent: true),
          ),
        );
        final onDelete = await failureOf(
          () => scope.delete('a', ifMatch: 'x-y'),
        );
        final onUpdate = await failureOf(
          () =>
              scope.replaceMetadata('a', metadata: {'k': 'v'}, ifMatch: 'x-y'),
        );
        final onMissing = await failureOf(
          () => scope.delete('absent', ifMatch: 'x-y'),
        );

        expect(onWrite.key, 'a');
        expect(onDelete.key, 'a');
        expect(onUpdate.key, 'a');
        expect(onMissing.key, 'absent');
      },
    );
  });
}
