import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart';

/// Copying an object: its bytes and metadata, a missing source, and its own
/// key.
void copyLaw(Suite s, StorageBackend Function() backend) {
  final expect = s.expect;
  // ── copy ────────────────────────────────────────────────────────────
  s.group('copy', () {
    s.check('copies bytes + metadata; the source survives', () async {
      await backend().write(
        'src',
        bytes('payload'),
        const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
      );
      await backend().copy('src', 'dst');
      expect(await backend().read('dst'), equals(bytes('payload')));
      expect(await backend().read('src'), equals(bytes('payload')));
      final info = (await backend().head('dst'))!;
      expect(info.contentType, 'c/t');
      expect(info.metadata['m'], '1');
    });

    s.check(
      'a missing source throws ObjectNotFoundError with the source key',
      () {
        expect(
          backend().copy('nope', 'dst'),
          throwsA(
            isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'nope'),
          ),
        );
      },
    );

    s.check('a missing source leaves the destination as it was', () async {
      await backend().write('dst', bytes('before'));
      await expectLater(
        backend().copy('nope', 'dst'),
        throwsA(isA<ObjectNotFoundError>()),
      );
      expect(await backend().read('dst'), equals(bytes('before')));
      expect(await backend().exists('nope'), isFalse);
    });

    s.check('a missing source creates no destination', () async {
      await expectLater(
        backend().copy('nope', 'dst'),
        throwsA(isA<ObjectNotFoundError>()),
      );
      expect(await backend().exists('dst'), isFalse);
    });

    s.check('onto its own key leaves the object whole', () async {
      final data = sized(150 * 1024);
      await backend().write(
        'same',
        data,
        const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
      );
      await backend().copy('same', 'same');
      expect(await backend().read('same'), equals(data));
      final info = (await backend().head('same'))!;
      expect(info.size, data.length);
      expect(info.contentType, 'c/t');
      expect(info.metadata['m'], '1');
      expect(await listAll(backend(), ''), hasLength(1));
    });
  });
}
