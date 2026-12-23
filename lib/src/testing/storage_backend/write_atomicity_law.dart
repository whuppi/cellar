import 'dart:async';

import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart';

/// A failed stream writes nothing: an old object stays whole, a new key stays
/// absent.
void writeAtomicityLaw(Suite s, StorageBackend Function() backend) {
  final expect = s.expect;
  // ── Write atomicity — a failed stream never leaves a torn object ────
  s.group('failed writeStream', () {
    Stream<List<int>> failingSource() async* {
      // Enough bytes to cross chunk boundaries on chunked stores.
      yield sized(100 * 1024);
      yield sized(60 * 1024);
      throw StateError('source died mid-stream');
    }

    s.check('leaves the previous object fully intact', () async {
      final original = sized(150 * 1024);
      await backend().write('w', original);
      await expectLater(
        backend().writeStream('w', failingSource()),
        throwsA(anything),
      );
      expect(
        await backend().read('w'),
        equals(original),
        reason:
            'a failed overwrite must serve the old object, never a '
            'torn mix of old and new bytes',
      );
      expect((await backend().head('w'))!.size, original.length);
    });

    s.check('leaves no readable object on a failed first write', () async {
      await expectLater(
        backend().writeStream('fresh', failingSource()),
        throwsA(anything),
      );
      expect(await backend().exists('fresh'), isFalse);
      expect(await backend().head('fresh'), isNull);
    });
  });
}
