/// An object that is replaced while the encryption layer finds out what it is,
/// over a store that keeps no etags. Every call answers one of the two versions,
/// or an error: never the bytes or the record of the one as the other, and never
/// a record that takes the seal of the object there away. Platform-blind.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/rules/reserved_metadata.dart';
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/no_etags_backend.dart';
import '../harness/test_encryption.dart';
import '../harness/timeouts.dart';

Uint8List _bytes(int length, int seed) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) (i * 7 + seed) % 251]);

/// Hands out the bytes of [_store] as a `data:` URL, with no look at anything
/// else, as a store of an application's own may.
final class _DataUrls implements ObjectMaterializer {
  _DataUrls(this._store);

  final StorageBackend _store;

  MaterializedObject _of(String key, Uint8List bytes) => MaterializedUri(
    uri: Uri.dataFromBytes(bytes),
    key: key,
    isSnapshot: true,
    dispose: () async {},
  );

  @override
  Future<MaterializedObject> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) async => _of(key, await _store.read(key));

  @override
  Future<MaterializedObject> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) async =>
      _of(key, Uint8List.fromList([await for (final part in stream) ...part]));
}

/// What one version is to a caller.
typedef _Version = ({bool encrypted, Uint8List plain, String mark});

/// Every version here is stored in 96 bytes, so the size tells none apart.
const int _stored = 96;

/// How the first version is stored: `old` ones in the encryptor format, by what
/// their record says of their size.
enum _First { oldWithSize, oldWithNone, oldNamedByCellar, plain, claims }

enum _Second { sealed, plain }

void runEtaglessJudgmentBattery() {
  group('replaced while it is judged, over a store with no etags:', () {
    late InMemoryBackend store;
    late NoEtagsBackend bare;
    late EncryptedBackend layer;
    late EncryptedBackend writer;

    Future<_Version> plant(_First first) async {
      store = InMemoryBackend();
      final plain = switch (first) {
        _First.plain || _First.claims => _bytes(_stored, 1),
        _ => _bytes(60, 1),
      };
      final format = testEncryptorFormat();
      final record = switch (first) {
        _First.oldWithSize => {'encrypted': 'true', 'originalSize': '60'},
        _First.oldWithNone => {'encrypted': 'true'},
        _First.oldNamedByCellar => {metaEncrypted: 'true'},
        _First.plain => <String, String>{},
        _First.claims => {'encrypted': 'true', 'originalSize': '$_stored'},
      };
      final isOld = plain.length == 60;
      final key = await format.keyResolver.resolveKey('k');
      final body = isOld
          ? await format.encryptor.encryptBytes(plain, key!)
          : plain;
      expect(body, hasLength(_stored));
      await store.write(
        'k',
        body,
        WriteOptions(metadata: {...record, 't': '1'}),
      );
      store.setStoreDate('k', DateTime.utc(2024));
      bare = NoEtagsBackend(store, materializer: _DataUrls(store));
      final encryption = testEncryption(encryptorFormat: format);
      layer = encryptedOver(bare, encryption: encryption);
      // Another instance on the same store: this one's calls do not wait for
      // it. Its first call settles what the store is.
      writer = encryptedOver(store, encryption: encryption);
      await layer.exists('k');
      await writer.exists('k');
      addTearDown(layer.dispose);
      addTearDown(writer.dispose);
      return (encrypted: isOld, plain: plain, mark: '1');
    }

    Future<_Version> replace(_Second second, {required bool sameTime}) async {
      final sealed = second == _Second.sealed;
      final plain = _bytes(sealed ? 64 : _stored, 2);
      await writer.write(
        'k',
        plain,
        WriteOptions(encrypt: sealed, metadata: const {'t': '2'}),
      );
      expect((await store.head('k'))!.size, _stored);
      store.setStoreDate('k', DateTime.utc(sameTime ? 2024 : 2025));
      return (encrypted: sealed, plain: plain, mark: '2');
    }

    /// What is wrong with [info] as one of [versions], or null.
    String? wrongInfo(ObjectInfo? info, List<_Version> versions) {
      if (info == null) return 'no object';
      for (final v in versions) {
        if (info.encrypted == v.encrypted &&
            info.size == v.plain.length &&
            info.metadata['t'] == v.mark) {
          return null;
        }
      }
      return 'info of neither: encrypted ${info.encrypted}, size '
          '${info.size}, ${info.metadata}';
    }

    String? wrongBytes(Uint8List bytes, List<_Version> versions) =>
        versions.any((v) => '${v.plain}' == '$bytes')
        ? null
        : 'bytes of neither, ${bytes.length} of them';

    /// What is wrong with the object at [key] as one of [versions], read past
    /// the store with no etags.
    Future<String?> wrongAt(String key, List<_Version> versions) async {
      try {
        final info = await writer.head(key);
        final bytes = await writer.read(key);
        for (final v in versions) {
          if (wrongInfo(info, [v]) == null && wrongBytes(bytes, [v]) == null) {
            return null;
          }
        }
        return wrongInfo(info, versions) ??
            wrongBytes(bytes, versions) ??
            'the record of one version with the bytes of the other';
      } on StorageError catch (error) {
        return 'cannot be read: ${error.runtimeType}';
      }
    }

    final paths =
        <String, Future<String?> Function(List<_Version> Function() both)>{
          'head': (both) async => wrongInfo(await layer.head('k'), both()),
          'walk': (both) async {
            final entry = await layer.walk('', withInfo: true).single;
            return entry.info == null ? null : wrongInfo(entry.info, both());
          },
          'listPage': (both) async {
            final page = await layer.listPage('', limit: 5, withInfo: true);
            final info = page.entries.single.info;
            return info == null ? null : wrongInfo(info, both());
          },
          'read': (both) async => wrongBytes(await layer.read('k'), both()),
          'readStream': (both) async => wrongBytes(
            Uint8List.fromList([
              await for (final part in layer.readStream('k')) ...part,
            ]),
            both(),
          ),
          'readRange': (both) async => wrongBytes(
            await layer.readRange('k', start: 0, length: 1000),
            both(),
          ),
          'materialize': (both) async {
            final handle = await layer.capabilities.materializer!.materialize(
              'k',
            );
            final uri = (handle as MaterializedUri).uri;
            return wrongBytes(uri.data!.contentAsBytes(), both());
          },
          'copy': (both) async {
            await layer.copy('k', 'd');
            return wrongAt('d', both());
          },
          'copy onto itself': (both) async {
            await layer.copy('k', 'k');
            return wrongAt('k', both());
          },
          'move': (both) async {
            await layer.capabilities.mover!.move('k', 'd');
            // The source is gone, so the object there now must be the new one.
            return wrongAt('d', [both().last]);
          },
          'replaceMetadata': (both) async {
            await layer.replaceMetadata('k', metadata: const {'t': '2'});
            return wrongAt('k', [both().last]);
          },
        };

    for (final MapEntry(key: path, value: call) in paths.entries) {
      test(path, () async {
        final wrong = <String>[];
        var replaced = 0;
        for (final first in _First.values) {
          for (final second in _Second.values) {
            for (final sameTime in [false, true]) {
              for (final before in [true, false]) {
                final versions = [await plant(first)];
                final when = before ? 'before' : 'after';
                bare.aroundBytes = ({required bool before}) async {
                  if (versions.length == 2 || before != (when == 'before')) {
                    return;
                  }
                  versions.add(await replace(second, sameTime: sameTime));
                };
                final what =
                    '${first.name} by ${second.name} $when the first bytes, '
                    '${sameTime ? 'the same' : 'another'} time';
                String? fault;
                try {
                  fault = await call(() => versions);
                } on StorageError {
                  // The call fails closed.
                }
                if (versions.length == 1) continue;
                replaced++;
                // What the other instance wrote is there, but for a move.
                if (fault == null && await store.exists('k')) {
                  fault = await wrongAt('k', [versions.last]);
                  if (fault != null) fault = 'the object there: $fault';
                } else if (fault == null && path != 'move') {
                  fault = 'the object there is gone';
                }
                if (fault != null) wrong.add('$what: $fault');
              }
            }
          }
        }
        expect(replaced, greaterThan(0), reason: 'nothing was replaced');
        expect(wrong, isEmpty, reason: '$replaced replacements');
      }, timeout: t(30));
    }
  });
}
