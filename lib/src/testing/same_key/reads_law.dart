import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/same_key/same_key_fixture.dart';
import 'package:cellar/src/testing/same_key/streamed_write.dart';

/// The reads of one key while it is overwritten, deleted or removed by a
/// prefix.
void readsLaw(Suite s, SameKeyFixture fixture) {
  final expect = s.expect;
  s.group('reads', () {
    Future<
      ({
        Future<({Uint8List bytes, Object? error})> result,
        Future<void> paused,
        void Function() resume,
      })
    >
    pausedRead() async {
      final first = Completer<void>();
      final done = Completer<void>();
      final got = BytesBuilder();
      Object? error;
      late StreamSubscription<List<int>> sub;
      sub = fixture
          .backend()
          .readStream(sameKeyKey)
          .listen(
            (chunk) {
              got.add(chunk);
              if (!first.isCompleted) {
                sub.pause();
                first.complete();
              }
            },
            onError: (Object e) => error = e,
            onDone: () {
              done.complete();
              unawaited(sub.cancel());
            },
          );
      return (
        result: done.future.then((_) => (bytes: got.takeBytes(), error: error)),
        paused: first.future,
        resume: sub.resume,
      );
    }

    s.check('a read that has started finishes on the object it started on when '
        'the key is overwritten', () async {
      await fixture.writeWhole(sameKeyOlder, 'a');
      final read = await pausedRead();
      await read.paused.timeout(sameKeyBound);
      await fixture.writeWhole(sameKeyNewer, 'b');
      read.resume();
      final result = await read.result.timeout(sameKeyBound);
      expect(result.error, isNull);
      expect(result.bytes, sameKeyOlder);
      await fixture.expectWriter(sameKeyNewer, 'b');
    });

    s.check('a read that has started finishes on the object it started on when '
        'the key is deleted', () async {
      await fixture.writeWhole(sameKeyOlder, 'a');
      final read = await pausedRead();
      await read.paused.timeout(sameKeyBound);
      await fixture.backend().delete(sameKeyKey);
      read.resume();
      final result = await read.result.timeout(sameKeyBound);
      expect(result.error, isNull);
      expect(result.bytes, sameKeyOlder);
      expect(await fixture.backend().exists(sameKeyKey), isFalse);
    });

    s.check('a read that has started never meets a missing chunk when a prefix '
        'that covers the key is deleted', () async {
      await fixture.writeWhole(sameKeyOlder, 'a');
      final read = await pausedRead();
      await read.paused.timeout(sameKeyBound);
      await fixture.backend().deletePrefix('photos/');
      read.resume();
      final result = await read.result.timeout(sameKeyBound);
      if (result.error == null) {
        expect(
          result.bytes,
          sameKeyOlder,
          reason: 'a whole object or an error',
        );
      } else {
        expect(result.error, isA<ObjectNotFoundError>());
      }
      expect(await fixture.backend().exists(sameKeyKey), isFalse);
    });

    s.check('a read and a range read issued before an overwrite completes give '
        'one whole object', () async {
      await fixture.writeWhole(sameKeyOlder, 'a');
      final whole = fixture
          .backend()
          .read(sameKeyKey)
          .then<Object>((v) => v, onError: (Object e) => e);
      final range = fixture
          .backend()
          .readRange(sameKeyKey, start: 10, length: 200)
          .then<Object>((v) => v, onError: (Object e) => e);
      await fixture.writeWhole(sameKeyNewer, 'b');
      expect(
        await whole.timeout(sameKeyBound),
        anyOf([equals(sameKeyOlder), equals(sameKeyNewer)]),
      );
      expect(
        await range.timeout(sameKeyBound),
        anyOf([
          equals(sameKeyOlder.sublist(10, 210)),
          equals(sameKeyNewer.sublist(10, 210)),
        ]),
      );
      await fixture.expectWriter(sameKeyNewer, 'b');
    });
  });
}
