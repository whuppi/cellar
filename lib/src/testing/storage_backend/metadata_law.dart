import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:cellar/src/testing/kit/real_time.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart';

/// The metadata of an object, and what replaceMetadata changes and keeps.
void metadataLaw(Suite s, StorageBackend Function() backend) {
  final expect = s.expect;
  // ── Metadata contract ───────────────────────────────────────────────
  s.group('metadata', () {
    s.check('head reports every non-null contract field', () async {
      await backend().write(
        'm',
        bytes('x'),
        const WriteOptions(contentType: 'text/plain', metadata: {'k': 'v'}),
      );
      final info = (await backend().head('m'))!;
      expect(info.key, 'm');
      expect(info.size, 1);
      expect(info.contentType, 'text/plain');
      expect(info.metadata['k'], 'v');
      // ObjectInfo.lastModified is documented as UTC on every backend.
      expect(
        info.lastModified.isUtc,
        isTrue,
        reason: 'ObjectInfo.lastModified must be UTC',
      );
    });

    s.check('contentType + metadata round-trip through list', () async {
      await backend().write(
        'p/1',
        bytes('a'),
        const WriteOptions(contentType: 'image/png', metadata: {'tag': 't'}),
      );
      final info = (await listAll(
        backend(),
        'p/',
      )).firstWhere((o) => o.key == 'p/1');
      expect(info.contentType, 'image/png');
      expect(info.metadata['tag'], 't');
    });

    s.check('exists is true after write, false after delete', () async {
      await backend().write('e', bytes('x'));
      expect(await backend().exists('e'), isTrue);
      await backend().delete('e');
      expect(await backend().exists('e'), isFalse);
      expect(await backend().head('e'), isNull);
    });
  });

  // ── replaceMetadata — replace semantics ──────────────────────────────
  s.group('replaceMetadata', () {
    s.check(
      'replaces contentType + metadata and leaves bytes intact',
      () async {
        await backend().write(
          'u',
          bytes('body'),
          const WriteOptions(contentType: 'a/a', metadata: {'old': '1'}),
        );
        await backend().replaceMetadata(
          'u',
          contentType: 'b/b',
          metadata: {'new': '2'},
        );
        final info = (await backend().head('u'))!;
        expect(info.contentType, 'b/b');
        expect(info.metadata['new'], '2');
        expect(
          info.metadata.containsKey('old'),
          isFalse,
          reason: 'replaceMetadata replaces, it does not merge',
        );
        expect(
          await backend().read('u'),
          equals(bytes('body')),
          reason: 'replaceMetadata must not touch the object bytes',
        );
        // The bytes must stay reachable through EVERY read path after a
        // metadata update — on encrypted backends this catches an internal
        // flag being cleared, which would make readStream/head see ciphertext.
        expect(
          await drain(backend().readStream('u')),
          equals(bytes('body')),
          reason: 'readStream must survive a metadata update',
        );
        expect(
          (await backend().head('u'))!.size,
          bytes('body').length,
          reason: 'head must still report the original size after update',
        );
      },
    );

    s.check(
      'does not move lastModified: age is the age of the bytes',
      () async {
        await backend().write('u', bytes('body'));
        final before = (await backend().head('u'))!.lastModified;
        // The clocks differ by backend (milliseconds, file-system ticks), so
        // the wait is real time, long enough to move every one of them.
        await clockMovesOn(
          const Duration(milliseconds: 50),
          so: 'a later time would show on a clock that stamps the date',
        );

        await backend().replaceMetadata('u', metadata: {'a': '1'});

        expect((await backend().head('u'))!.lastModified, before);
        final listed = (await listAll(
          backend(),
          '',
        )).singleWhere((i) => i.key == 'u');
        expect(listed.lastModified, before);
      },
    );

    s.check(
      'a missing key throws ObjectNotFoundError and creates nothing',
      () async {
        await expectLater(
          backend().replaceMetadata('missing', contentType: 'a/a'),
          throwsA(isA<ObjectNotFoundError>()),
        );
        expect(await backend().head('missing'), isNull);
        expect(await listAll(backend(), ''), isEmpty);
      },
    );
  });
}
