import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart';

/// After dispose, every operation throws StateError. One that answers a stream
/// may throw from the call or in the stream, so each is called and listened to
/// inside the closure.
void disposeLaw(Suite s, StorageBackend Function() backend) {
  final expect = s.expect;
  // ── dispose lifecycle ────────────────────────────────────────────────
  s.group('dispose', () {
    s.check('is idempotent', () async {
      await backend().dispose();
      await backend().dispose();
    });

    s.check('every operation throws StateError afterwards', () async {
      await backend().write('d', bytes('x'));
      await backend().dispose();
      expect(() => backend().write('d', bytes('y')), throwsStateError);
      expect(() => backend().read('d'), throwsStateError);
      expect(() => backend().readStream('d').toList(), throwsStateError);
      expect(() => backend().walk('').toList(), throwsStateError);
      expect(
        () => backend().readRange('d', start: 0, length: 1),
        throwsStateError,
      );
      expect(() => backend().head('d'), throwsStateError);
      expect(() => backend().exists('d'), throwsStateError);
      expect(() => backend().delete('d'), throwsStateError);
      expect(() => backend().deletePrefix(''), throwsStateError);
      expect(() => listAll(backend(), ''), throwsStateError);
      expect(() => backend().listPage('', limit: 1), throwsStateError);
      expect(() => backend().copy('d', 'e'), throwsStateError);
      expect(() => backend().replaceMetadata('d'), throwsStateError);
      final handles = backend().capabilities.materializer;
      if (handles != null) {
        expect(() => handles.materialize('d'), throwsStateError);
      }
    });
  });
}
