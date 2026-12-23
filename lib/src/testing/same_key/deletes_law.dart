import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/same_key/same_key_fixture.dart';
import 'package:cellar/src/testing/same_key/streamed_write.dart';

/// The deletes of one key while a write fills it.
void deletesLaw(Suite s, SameKeyFixture fixture) {
  final expect = s.expect;
  s.group('deletes while a write is filling', () {
    s.check(
      'a delete that completes while a write fills leaves the write whole',
      () async {
        await fixture.writeWhole(sameKeyOlder, 'a');
        final w = fixture.streamed(sameKeyNewer, 'b');
        await w.feedFirstHalf();
        if (fixture.serialisesStreams) {
          // The delete asks for the key while the write holds it: it runs
          // after the write.
          final deleted = fixture.backend().delete(sameKeyKey);
          expect(await w.finish(), isNull);
          await deleted.timeout(sameKeyBound);
          expect(await fixture.backend().exists(sameKeyKey), isFalse);
        } else {
          await fixture.backend().delete(sameKeyKey);
          expect(await w.finish(), isNull);
          await fixture.expectWriter(sameKeyNewer, 'b');
        }
      },
    );

    s.check('a prefix delete that completes while a write fills leaves no '
        'object or a whole one', () async {
      final w = fixture.streamed(sameKeyNewer, 'b');
      await w.feedFirstHalf();
      await fixture.backend().deletePrefix('photos/');
      final error = await w.finish();
      expect(error, anyOf([isNull, isA<WriteError>()]));
      if (await fixture.backend().head(sameKeyKey) == null) {
        await expectLater(
          fixture.backend().read(sameKeyKey),
          throwsA(isA<ObjectNotFoundError>()),
        );
      } else {
        await fixture.expectWriter(sameKeyNewer, 'b');
      }
      await fixture.backend().write(
        sameKeyKey,
        sameKeyOlder,
        const WriteOptions(),
      );
      expect(await fixture.backend().read(sameKeyKey), sameKeyOlder);
    });
  });
}
