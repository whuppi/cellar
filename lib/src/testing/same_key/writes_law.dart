import 'dart:math';

import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/same_key/same_key_fixture.dart';
import 'package:cellar/src/testing/same_key/streamed_write.dart';

/// The writes of one key that run at the same time.
void writesLaw(Suite s, SameKeyFixture fixture) {
  final expect = s.expect;
  s.group('writes', () {
    s.check(
      'a streamed write that commits last wins whole over a buffered one',
      () async {
        final a = fixture.streamed(sameKeyOlder, 'a');
        await a.feedFirstHalf();
        if (fixture.serializesStreams) {
          // The buffered write asks for the key while A holds it: it
          // commits after A.
          final b = fixture.writeWhole(sameKeyNewer, 'b');
          expect(await a.finish(), isNull);
          await b.timeout(sameKeyBound);
          await fixture.expectWriter(sameKeyNewer, 'b');
        } else {
          await fixture.writeWhole(sameKeyNewer, 'b');
          expect(await a.finish(), isNull);
          await fixture.expectWriter(sameKeyOlder, 'a');
        }
      },
    );

    s.check(
      'a streamed write that commits last wins whole over a streamed one',
      () async {
        final a = fixture.streamed(sameKeyOlder, 'a');
        final b = fixture.streamed(sameKeyNewer, 'b');
        await a.feedFirstHalf();
        if (fixture.serializesStreams) {
          // B waits for A's stream to end, so B is fed only afterwards.
          expect(await a.finish(), isNull);
          await b.feedFirstHalf();
          expect(await b.finish(), isNull);
          await fixture.expectWriter(sameKeyNewer, 'b');
        } else {
          await b.feedFirstHalf();
          expect(await b.finish(), isNull);
          expect(await a.finish(), isNull);
          await fixture.expectWriter(sameKeyOlder, 'a');
        }
      },
    );

    s.check('the streamed write that commits last wins when the later start commits later', () async {
      final a = fixture.streamed(sameKeyOlder, 'a');
      final b = fixture.streamed(sameKeyNewer, 'b');
      await a.feedFirstHalf();
      if (fixture.serializesStreams) {
        expect(await a.finish(), isNull);
        expect(await b.finish(), isNull);
      } else {
        await b.feedFirstHalf();
        expect(await a.finish(), isNull);
        expect(await b.finish(), isNull);
      }
      await fixture.expectWriter(sameKeyNewer, 'b');
    });

    s.check('three writers in turn leave the one that commits last', () async {
      final a = fixture.streamed(sameKeyOlder, 'a');
      final b = fixture.streamed(sameKeyNewer, 'b');
      final c = patternBytes(200, 29);
      await a.feedFirstHalf();
      if (fixture.serializesStreams) {
        final cDone = fixture.writeWhole(c, 'c');
        expect(await a.finish(), isNull);
        expect(await b.finish(), isNull);
        await cDone.timeout(sameKeyBound);
        await fixture.expectWriter(c, 'c');
      } else {
        await b.feedFirstHalf();
        await fixture.writeWhole(c, 'c');
        expect(await b.finish(), isNull);
        expect(await a.finish(), isNull);
        await fixture.expectWriter(sameKeyOlder, 'a');
      }
    });

    s.check(
      'eight buffered writes started together leave one writer whole',
      () async {
        final random = Random(7);
        final sizes = [1, 63, 64, 65, 127, 128, 300, 410];
        for (var round = 0; round < 20; round++) {
          sizes.shuffle(random);
          final writes = [
            for (var i = 0; i < sizes.length; i++)
              (
                bytes: patternBytes(sizes[i], i * 5 + round),
                type: 'type/$i',
                metadata: {'writer': '$i', 'size': '${sizes[i]}'},
              ),
          ];
          await Future.wait([
            for (final w in writes)
              fixture.backend().write(
                sameKeyKey,
                w.bytes,
                WriteOptions(contentType: w.type, metadata: w.metadata),
              ),
          ]).timeout(sameKeyBound);
          final info = (await fixture.backend().head(sameKeyKey))!;
          final winner = writes.singleWhere((w) => w.type == info.contentType);
          await expectObject(
            fixture.backend(),
            sameKeyKey,
            winner.bytes,
            type: winner.type,
            metadata: winner.metadata,
          );
        }
      },
    );
  });
}
