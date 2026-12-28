import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart';

/// A write that asks for encryption is stored encrypted or refused: a caller
/// that asked for an encrypted object is never given an unencrypted one.
void encryptionAskedLaw(Suite s, StorageBackend Function() backend) {
  final expect = s.expect;
  s.group('a write that asks for encryption is never stored plain', () {
    const asked = WriteOptions(encrypt: true);
    final writes = <String, Future<void> Function()>{
      'write': () => backend().write('e', bytes('new'), asked),
      'writeStream': () =>
          backend().writeStream('e', Stream.value(bytes('new')), asked),
    };

    for (final MapEntry(key: name, value: write) in writes.entries) {
      s.check(name, () async {
        if (backend().capabilities.encryption) {
          await write();
          expect((await backend().head('e'))!.encrypted, isTrue);
          expect(await backend().read('e'), equals(bytes('new')));
          return;
        }
        final refused = throwsA(
          isA<CapabilityMissingError>().having(
            (e) => e.capability,
            'capability',
            'encryption',
          ),
        );
        await expectLater(write(), refused);
        expect(await backend().exists('e'), isFalse);

        await backend().write('e', bytes('old'));
        final etag = (await backend().head('e'))!.etag;
        await expectLater(write(), refused);
        expect(await backend().read('e'), equals(bytes('old')));
        expect((await backend().head('e'))!.etag, etag);
      });
    }
  });
}
