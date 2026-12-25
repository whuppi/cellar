import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart';

/// A range read: from the start, across chunks, at the tail, and clamped.
void readRangeLaw(Suite s, StorageBackend Function() backend) {
  final expect = s.expect;
  // ── readRange ───────────────────────────────────────────────────────
  s.group('readRange', () {
    final full = sized(300 * 1024); // spans several chunks on chunked stores
    s.setUp(() => backend().write('r', full));

    s.check('reads from the start', () async {
      expect(
        await backend().readRange('r', start: 0, length: 10),
        equals(full.sublist(0, 10)),
      );
    });
    s.check('reads a mid-object slice crossing a chunk boundary', () async {
      expect(
        await backend().readRange('r', start: 60 * 1024, length: 128 * 1024),
        equals(full.sublist(60 * 1024, 60 * 1024 + 128 * 1024)),
      );
    });
    s.check('reads the tail', () async {
      expect(
        await backend().readRange('r', start: full.length - 5, length: 5),
        equals(full.sublist(full.length - 5)),
      );
    });
    s.check('an over-length read clamps to the available bytes', () async {
      expect(
        await backend().readRange('r', start: full.length - 5, length: 1000),
        equals(full.sublist(full.length - 5)),
      );
    });
    s.check('a start at or past the end answers no bytes', () async {
      expect(
        await backend().readRange('r', start: full.length, length: 5),
        isEmpty,
      );
      expect(
        await backend().readRange('r', start: full.length + 1000, length: 5),
        isEmpty,
      );
    });
  });
}
