import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

/// The rev law of each backend: a change of the body, the content type or the
/// metadata takes a new rev, and a stamp keeps the rev the object had. A
/// conditional change that waits for a rev depends on this: a stamp that moved
/// it would make every reader's condition fail for no change of the object.
void runRevLaw(String name, StorageBackend Function() create) {
  group('rev law: $name', () {
    test('a change of the body, the content type or the metadata takes a new '
        'rev, and a stamp keeps it', () async {
      final backend = create();
      addTearDown(backend.dispose);
      await backend.write(
        'k',
        Uint8List.fromList([1, 2, 3]),
        const WriteOptions(contentType: 'a/a', metadata: {'m': '1'}),
      );
      final first = (await backend.head('k'))!.etag!;

      await backend.write(
        'k',
        Uint8List.fromList([4, 5, 6]),
        const WriteOptions(contentType: 'a/a', metadata: {'m': '1'}),
      );
      final body = (await backend.head('k'))!.etag!;
      expect(body, isNot(first), reason: 'a new body kept the rev');

      await backend.replaceMetadata(
        'k',
        contentType: 'b/b',
        metadata: const {'m': '1'},
      );
      final type = (await backend.head('k'))!.etag!;
      expect(type, isNot(body), reason: 'a new content type kept the rev');

      await backend.replaceMetadata(
        'k',
        contentType: 'b/b',
        metadata: const {'m': '2'},
      );
      final metadata = (await backend.head('k'))!.etag!;
      expect(metadata, isNot(type), reason: 'new metadata kept the rev');

      final stamper = backend.capabilities.ageStamps;
      expect(stamper, isNotNull, reason: 'the backend offers no stamp');
      await stamper!.stamp(
        'k',
        agedFrom: DateTime.utc(2025),
        ifMatch: metadata,
      );
      expect(
        (await backend.head('k'))!.etag,
        metadata,
        reason: 'a stamp took a new rev',
      );
    });
  });
}
