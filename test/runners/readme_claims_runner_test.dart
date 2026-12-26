/// The README's claims on encryption, on the file system and in memory. It goes
/// when native_batteries.dart registers the battery.
@TestOn('vm')
library;

import 'dart:io';

import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../batteries/readme_encryption_claims_battery.dart';
import '../harness/temp_dir.dart';

void main() {
  runReadmeEncryptionLayerClaims();
  runReadmeEncryptionClaimsBattery('Cellar on a real folder', () async {
    final root = await makeTempDir('cellar_readme_claims');
    addTearDown(() => root.delete(recursive: true));
    return (
      open:
          (
            Map<String, BucketConfig> buckets,
            CellarEncryption? encryption,
          ) async {
            final cellar = Cellar(
              name: 'app',
              roots: StorageRoots(
                persistent: '${root.path}/data',
                purgeable: '${root.path}/cache',
              ),
              buckets: buckets,
              defaultBucket: 'main',
              encryption: encryption,
            );
            await cellar.open();
            return cellar;
          },
      loseRecord: (String bucket, String key) =>
          File('${root.path}/data/app/$bucket/$key.meta.json').delete(),
    );
  });
}
