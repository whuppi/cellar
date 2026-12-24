import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart';

/// A missing key gives a typed error or null, and deleting it is a no-op.
void missingKeyLaw(Suite s, StorageBackend Function() backend) {
  final expect = s.expect;
  // ── Typed errors on a missing key ───────────────────────────────────
  s.group('missing key', () {
    s.check('read throws ObjectNotFoundError', () {
      expect(backend().read('nope'), throwsA(isA<ObjectNotFoundError>()));
    });
    s.check('readStream throws ObjectNotFoundError', () {
      expect(
        drain(backend().readStream('nope')),
        throwsA(isA<ObjectNotFoundError>()),
      );
    });
    s.check('readRange throws ObjectNotFoundError', () {
      expect(
        backend().readRange('nope', start: 0, length: 1),
        throwsA(isA<ObjectNotFoundError>()),
      );
    });
    s.check('head returns null', () async {
      expect(await backend().head('nope'), isNull);
    });
    s.check('exists returns false', () async {
      expect(await backend().exists('nope'), isFalse);
    });
    s.check('delete of a missing key is a no-op', () async {
      await backend().delete('nope'); // must not throw
    });
  });
}
