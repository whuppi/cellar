/// The README's claims on encryption, over IndexedDB and in memory. It goes when
/// web_batteries.dart registers the battery.
@TestOn('browser')
library;

import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../batteries/readme_encryption_claims_battery.dart';

void main() {
  var apps = 0;
  runReadmeEncryptionLayerClaims();
  runReadmeEncryptionClaimsBattery('Cellar over IndexedDB', () async {
    final app = 'readme_claims_${apps++}';
    return (
      open:
          (
            Map<String, BucketConfig> buckets,
            CellarEncryption? encryption,
          ) async {
            final cellar = Cellar(
              name: app,
              buckets: buckets,
              defaultBucket: 'main',
              encryption: encryption,
            );
            await cellar.open();
            return cellar;
          },
      loseRecord: null,
    );
  });
}
