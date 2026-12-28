import 'package:cellar/backend.dart';
import 'package:cellar/src/testing/conditions/conditions_conformance.dart';
import 'package:cellar/src/testing/conditions/conditions_observed.dart';
import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/suite.dart';

/// Writing only when the key is absent.
void ifAbsentLaw(Suite s, ConditionsStack Function() built) {
  final expect = s.expect;
  StorageBackend stack() => built().backend;
  s.group('ifAbsent', () {
    s.check('writes to an empty key', () async {
      await stack().write(
        'a',
        conditionBytes('one'),
        const WriteOptions(ifAbsent: true),
      );
      expect(String.fromCharCodes(await stack().read('a')), 'one');
    });

    s.check('fails on a held key and changes nothing', () async {
      await stack().write('a', conditionBytes('one'), conditionsMeta);
      final before = await seenOf(stack(), 'a');

      final error = await failureOf(
        () => stack().write(
          'a',
          conditionBytes('two'),
          const WriteOptions(contentType: 'text/b', ifAbsent: true),
        ),
      );

      expect(error.key, 'a');
      expect(error.expected, isNull);
      expect(error.actual, before!.etag);
      expect(await seenOf(stack(), 'a'), before);
    });
  });
}
