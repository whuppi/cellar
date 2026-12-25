/// Makes a store with today's code, for 1.0.0 to write into: one encrypted
/// object, under the root and names states.dart.in uses.
library;

import 'dart:convert';

import 'package:cellar/cellar.dart';

import '../api_2/encryptor.dart';

final class _OneKey implements EncryptionKeyResolver {
  @override
  Future<Object?> resolveKey(String storageKey) async => 'key';

  @override
  void clearCache() {}
}

Future<void> main(List<String> args) async {
  final root = args.single;
  final cellar = Cellar(
    name: 'app',
    roots: StorageRoots(persistent: '$root/p', purgeable: '$root/c'),
    buckets: const {'main': BucketConfig()},
    defaultBucket: 'main',
    encryption: CellarEncryption(
      encryptor: const TestObjectEncryptorV2(),
      keyResolver: _OneKey(),
    ),
  );
  await cellar.open();
  await cellar.write('new', utf8.encode('of this build'));
  await cellar.dispose();
}
