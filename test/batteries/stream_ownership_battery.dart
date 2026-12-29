/// A list that `readStream` gives belongs to the caller: the store neither reads
/// it nor changes it afterwards. An application may wipe a chunk, or keep it.
library;

import 'dart:typed_data';

import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/test_encryption.dart';
import '../harness/test_seal_ciphers.dart';
import '../harness/timeouts.dart';
import 'blocking_battery.dart' show BlockingStore;

/// More than one part of every store, and many chunks of a sealed body.
const int _size = 5 * 1024 * 1024 + 7;

/// Holds the stores that [create] makes to it. Their bucket checks its checksum at
/// every read, which would see a chunk that is summed after it was given away.
void runStreamOwnershipBattery(
  String label,
  Future<BlockingStore> Function() create,
) {
  for (final encrypted in [false, true]) {
    test('a chunk of ${encrypted ? 'an encrypted' : 'a'} readStream is the '
        "caller's, over $label", () async {
      final cellar = (await create())(
        encryption: encrypted
            ? testEncryption(cipher: quickCipher, chunkSize: 64 * 1024)
            : null,
      );
      await cellar.open();
      final body = bytesBy(_size, (i) => i * 7 + 3);
      await cellar.write('a', body);

      final kept = <List<int>>[];
      final copies = <Uint8List>[];
      await for (final chunk in cellar.readStream('a')) {
        kept.add(chunk);
        copies.add(Uint8List.fromList(chunk));
      }
      expect(kept.length, greaterThan(1));
      for (var i = 0; i < kept.length; i++) {
        expect(kept[i], copies[i], reason: 'chunk $i changed after it came');
      }

      await for (final chunk in cellar.readStream('a')) {
        chunk.fillRange(0, chunk.length, 0);
      }
      expect(await cellar.read('a'), body, reason: 'the store kept a chunk');
    }, timeout: t(30));
  }
}
