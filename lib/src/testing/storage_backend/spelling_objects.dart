import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart';

/// The writes and checks of keys that differ only in letter case, or that
/// a file system treats specially, over the backend that [backend] gives.
final class SpellingObjects {
  /// The helpers of one run of a check.
  const SpellingObjects(this.backend);

  /// The backend of the running check.
  final StorageBackend Function() backend;

  /// The keys under [prefix], listed byte for byte.
  Future<Set<String>> keysUnder(String prefix) async =>
      (await listAll(backend(), prefix)).map((o) => o.key).toSet();

  /// Writes each key of [keys] with its own bytes, content type and metadata:
  /// key `i` holds `body i`, the content type `type/i` and the metadata `n`
  /// `i`.
  Future<void> writeEach(List<String> keys) async {
    for (var i = 0; i < keys.length; i++) {
      await backend().write(
        keys[i],
        bytes('body $i'),
        WriteOptions(contentType: 'type/$i', metadata: {'n': '$i'}),
      );
    }
  }

  /// Who a read of [key] answered with [got], when it is not [key]'s own: the
  /// key of [keys] whose bytes [got] holds, named in the reason.
  String answerOf(List<String> keys, String key, Uint8List got) {
    final text = utf8.decode(got, allowMalformed: true);
    final twins = [
      for (final other in keys)
        if (other != key && text == 'body ${keys.indexOf(other)}') other,
    ];
    final who = twins.isEmpty
        ? 'bytes that no key of this group holds'
        : '`${twins.first}`';
    return 'this store answers $who for `$key`: give each key a name of its '
        'own, or compare keys byte for byte';
  }

  /// Checks that the key `keys[i]` still holds what [writeEach] wrote, by its
  /// bytes, content type, metadata and size. [why] replaces the reason when
  /// it is given.
  Future<void> expectOwn(List<String> keys, int i, {String? why}) async {
    final key = keys[i];
    if (!await backend().exists(key)) {
      fail(
        why ??
            'this store lost `$key`: give each key a name of its own, or '
                'compare keys byte for byte',
      );
    }
    final got = await backend().read(key);
    expect(
      got,
      equals(bytes('body $i')),
      reason: why ?? answerOf(keys, key, got),
    );
    final info = await backend().head(key);
    final metadataReason =
        why ??
        'this store gives `$key` the content type or metadata of another key: '
            'give each key a name of its own, or compare keys byte for byte';
    expect(info?.contentType, 'type/$i', reason: metadataReason);
    expect(info?.metadata, equals({'n': '$i'}), reason: metadataReason);
    expect(info?.size, 'body $i'.length, reason: metadataReason);
  }
}
