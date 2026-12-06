import 'dart:convert';

import 'package:cellar/src/backends/file_system/sidecar.dart';
import 'package:test/test.dart';

const _previousBody = BodyIdentity(size: 4, modified: 100, crc32: 0xaaaa);
const _currentBody = BodyIdentity(size: 4, modified: 100, crc32: 0xbbbb);

const _previous = SidecarEntry(
  contentType: 'a/a',
  metadata: {'who': 'previous'},
  body: _previousBody,
);
const _current = SidecarEntry(
  contentType: 'b/b',
  metadata: {'who': 'current'},
  body: _currentBody,
);

/// The content type [sidecar] gives the body of [size] bytes modified at
/// [modified], whose checksum is [crc] when it has to be computed.
Future<(String?, int)> resolved(
  Sidecar sidecar, {
  required int size,
  required int modified,
  int crc = 0,
}) async {
  var reads = 0;
  final entry = await sidecar.resolve(
    size: size,
    modified: modified,
    bodyCrc32: () async {
      reads++;
      return crc;
    },
  );
  return (entry.contentType, reads);
}

void registerSidecarTests() {
  group('Sidecar.resolve', () {
    const both = Sidecar(current: _current, previous: _previous);

    test('a body of the previous identity alone reads the previous entry', () {
      final other = BodyIdentity(size: 9, modified: 1);
      final sidecar = Sidecar(
        current: SidecarEntry(
          contentType: 'b/b',
          metadata: const {},
          body: other,
        ),
        previous: _previous,
      );
      expect(resolved(sidecar, size: 4, modified: 100), completion(('a/a', 0)));
    });

    test('a body that matches neither identity reads the current entry', () {
      expect(resolved(both, size: 7, modified: 5), completion(('b/b', 0)));
    });

    test('a sidecar from 1.0.0 has no identity and reads as current', () {
      final sidecar = Sidecar.parse(
        utf8.encode('{"contentType":"c/c","metadata":{"x":"y"}}'),
      )!;
      expect(resolved(sidecar, size: 4, modified: 100), completion(('c/c', 0)));
    });

    test('two identities that cannot be told apart are told apart by the '
        'checksum of the body', () {
      expect(
        resolved(both, size: 4, modified: 100, crc: 0xaaaa),
        completion(('a/a', 1)),
      );
      expect(
        resolved(both, size: 4, modified: 100, crc: 0xbbbb),
        completion(('b/b', 1)),
      );
      expect(
        resolved(both, size: 4, modified: 100, crc: 0xcccc),
        completion(('b/b', 1)),
      );
    });

    test('a missing checksum on either side reads the current entry '
        'without reading the body', () {
      final sidecar = Sidecar(
        current: _current,
        previous: SidecarEntry(
          contentType: 'a/a',
          metadata: const {'who': 'previous'},
          body: BodyIdentity(size: 4, modified: 100),
        ),
      );
      expect(
        resolved(sidecar, size: 4, modified: 100, crc: 0xaaaa),
        completion(('b/b', 0)),
      );
    });

    test('identical bytes under different metadata read the current entry: '
        'the new object, whole', () {
      const same = BodyIdentity(size: 4, modified: 100, crc32: 0xaaaa);
      const sidecar = Sidecar(
        current: SidecarEntry(
          contentType: 'b/b',
          metadata: {'who': 'current'},
          body: same,
        ),
        previous: SidecarEntry(
          contentType: 'a/a',
          metadata: {'who': 'previous'},
          body: same,
        ),
      );
      expect(
        resolved(sidecar, size: 4, modified: 100, crc: 0xaaaa),
        completion(('b/b', 1)),
      );
    });

    test('two identities with the same metadata read the body never', () {
      const sidecar = Sidecar(
        current: SidecarEntry(
          contentType: 'a/a',
          metadata: {'who': 'previous'},
          body: _currentBody,
        ),
        previous: _previous,
      );
      expect(resolved(sidecar, size: 4, modified: 100), completion(('a/a', 0)));
    });
  });

  group('objectVersion', () {
    test('is the two times in base 36 joined by a dash', () {
      expect(objectVersion(36, 71), '10-1z');
      expect(
        objectVersion(1780000000000000, 1780000000000001),
        '${1780000000000000.toRadixString(36)}-${1780000000000001.toRadixString(36)}',
      );
    });

    test('gives 0 for an object with no metadata file', () {
      expect(objectVersion(36, null), '10-0');
    });

    test('differs when either time differs, and when the two swap', () {
      final versions = {
        objectVersion(5, 7),
        objectVersion(6, 7),
        objectVersion(5, 8),
        objectVersion(7, 5),
        objectVersion(5, null),
      };
      expect(versions, hasLength(5));
    });

    test('is equal for equal times', () {
      expect(
        objectVersion(123456789, 987654321),
        objectVersion(123456789, 987654321),
      );
    });
  });
}
