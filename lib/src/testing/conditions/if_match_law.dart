import 'package:cellar/backend.dart';
import 'package:cellar/src/testing/conditions/conditions_conformance.dart';
import 'package:cellar/src/testing/conditions/conditions_observed.dart';
import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/suite.dart';

/// Writing, deleting and changing metadata only over the etag a caller names.
void ifMatchLaw(Suite s, ConditionsStack Function() built) {
  final expect = s.expect;
  StorageBackend stack() => built().backend;
  s.group('ifMatch on write', () {
    s.check('writes over the etag it names', () async {
      await stack().write('a', conditionBytes('one'), conditionsMeta);
      final etag = await etagOf(stack(), 'a');

      await stack().write(
        'a',
        conditionBytes('two'),
        WriteOptions(contentType: 'text/b', ifMatch: etag),
      );

      expect(String.fromCharCodes(await stack().read('a')), 'two');
    });

    s.check('fails on an older etag and on a made-up one', () async {
      await stack().write('a', conditionBytes('one'), conditionsMeta);
      final older = await etagOf(stack(), 'a');
      await stack().write('a', conditionBytes('two'), conditionsMeta);
      final current = await etagOf(stack(), 'a');
      final before = await seenOf(stack(), 'a');

      for (final asked in [older, 'not-an-etag']) {
        final error = await failureOf(
          () => stack().write(
            'a',
            conditionBytes('three'),
            WriteOptions(ifMatch: asked),
          ),
        );
        expect(error.key, 'a');
        expect(error.expected, asked);
        expect(error.actual, current);
      }
      expect(await seenOf(stack(), 'a'), before);
    });

    s.check('fails on an empty key with no actual etag', () async {
      final error = await failureOf(
        () => stack().write(
          'a',
          conditionBytes('one'),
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
      await stack().write('a', conditionBytes('one'), conditionsMeta);

      await stack().delete('a', ifMatch: await etagOf(stack(), 'a'));

      expect(await stack().head('a'), isNull);
    });

    s.check('fails on an older etag and on a made-up one', () async {
      await stack().write('a', conditionBytes('one'), conditionsMeta);
      final older = await etagOf(stack(), 'a');
      await stack().write('a', conditionBytes('two'), conditionsMeta);
      final current = await etagOf(stack(), 'a');
      final before = await seenOf(stack(), 'a');

      for (final asked in [older, 'not-an-etag']) {
        final error = await failureOf(
          () => stack().delete('a', ifMatch: asked),
        );
        expect(error.key, 'a');
        expect(error.expected, asked);
        expect(error.actual, current);
      }
      expect(await seenOf(stack(), 'a'), before);
    });

    s.check('fails on an empty key, where a plain delete is a no-op', () async {
      await stack().delete('a');

      final error = await failureOf(() => stack().delete('a', ifMatch: 'x-y'));

      expect(error.expected, 'x-y');
      expect(error.actual, isNull);
    });
  });

  s.group('ifMatch on replaceMetadata', () {
    s.check('changes the etag it names', () async {
      await stack().write('a', conditionBytes('one'), conditionsMeta);

      await stack().replaceMetadata(
        'a',
        contentType: 'text/b',
        metadata: {'k': 'w'},
        ifMatch: await etagOf(stack(), 'a'),
      );

      final info = (await stack().head('a'))!;
      expect(info.contentType, 'text/b');
      expect(info.metadata, {'k': 'w'});
    });

    s.check('fails on an older etag and on a made-up one', () async {
      await stack().write('a', conditionBytes('one'), conditionsMeta);
      final older = await etagOf(stack(), 'a');
      await stack().write('a', conditionBytes('two'), conditionsMeta);
      final current = await etagOf(stack(), 'a');
      final before = await seenOf(stack(), 'a');

      for (final asked in [older, 'not-an-etag']) {
        final error = await failureOf(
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
      expect(await seenOf(stack(), 'a'), before);
    });

    s.check('fails on an empty key, never as a missing object', () async {
      final error = await failureOf(
        () =>
            stack().replaceMetadata('a', metadata: {'k': 'v'}, ifMatch: 'x-y'),
      );

      expect(error.expected, 'x-y');
      expect(error.actual, isNull);
    });
  });
}
