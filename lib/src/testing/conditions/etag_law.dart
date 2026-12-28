import 'package:cellar/backend.dart';
import 'package:cellar/src/testing/conditions/conditions_conformance.dart';
import 'package:cellar/src/testing/conditions/conditions_observed.dart';
import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:cellar/src/testing/kit/suite.dart';

/// The etag: present, equal for equal states, and changed by every change.
void etagLaw(Suite s, ConditionsStack Function() built) {
  final expect = s.expect;
  StorageBackend stack() => built().backend;
  s.group('the etag', () {
    s.check('is there, and equal for two reads with nothing between', () async {
      await stack().write('a', conditionBytes('one'), conditionsMeta);

      final first = (await stack().head('a'))!.etag;
      final second = (await stack().head('a'))!.etag;

      expect(first, isNotNull);
      expect(second, first);
    });

    s.check('is equal between head and the entry list returns', () async {
      await stack().write('a', conditionBytes('one'), conditionsMeta);
      await stack().write('b', conditionBytes('two'));

      final listed = {
        for (final info in await listAll(stack(), '')) info.key: info.etag,
      };

      expect(listed['a'], await etagOf(stack(), 'a'));
      expect(listed['b'], await etagOf(stack(), 'b'));
    });

    s.check('changes with other bytes', () async {
      await stack().write('a', conditionBytes('one'), conditionsMeta);
      final before = await etagOf(stack(), 'a');

      await stack().write('a', conditionBytes('two'), conditionsMeta);

      expect(await etagOf(stack(), 'a'), isNot(before));
    });

    s.check('changes with the same bytes written again', () async {
      await stack().write('a', conditionBytes('one'), conditionsMeta);
      final before = await etagOf(stack(), 'a');

      await stack().write('a', conditionBytes('one'), conditionsMeta);

      expect(await etagOf(stack(), 'a'), isNot(before));
    });

    s.check('changes with a metadata change', () async {
      await stack().write('a', conditionBytes('one'), conditionsMeta);
      final before = await etagOf(stack(), 'a');

      await stack().replaceMetadata(
        'a',
        contentType: 'text/a',
        metadata: {'k': 'w'},
      );

      expect(await etagOf(stack(), 'a'), isNot(before));
    });

    s.check('changes with a content type change', () async {
      await stack().write('a', conditionBytes('one'), conditionsMeta);
      final before = await etagOf(stack(), 'a');

      await stack().replaceMetadata(
        'a',
        contentType: 'text/b',
        metadata: {'k': 'v'},
      );

      expect(await etagOf(stack(), 'a'), isNot(before));
    });

    s.check('differs across a delete and a write of the same bytes', () async {
      await stack().write('a', conditionBytes('one'), conditionsMeta);
      final first = await etagOf(stack(), 'a');
      await stack().write('a', conditionBytes('two'), conditionsMeta);
      final second = await etagOf(stack(), 'a');
      await stack().delete('a');
      await stack().write('a', conditionBytes('one'), conditionsMeta);
      final third = await etagOf(stack(), 'a');

      expect({first, second, third}, hasLength(3));
      final error = await failureOf(
        () => stack().write(
          'a',
          conditionBytes('four'),
          WriteOptions(ifMatch: first),
        ),
      );
      expect(error.actual, third);
      expect(String.fromCharCodes(await stack().read('a')), 'one');
    });
  });
}
