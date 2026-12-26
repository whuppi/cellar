/// The core vocabulary: typed errors, the key grammar, ObjectInfo —
/// pure, runs on every platform.
library;

import 'package:cellar/backend.dart' show WriteOptions, fillInfo;
import 'package:cellar/cellar.dart';
import 'package:cellar/src/rules/reserved_metadata.dart';
import 'package:test/test.dart';

void runCoreBattery() {
  _errors();
  _keyValidation();
  _metadataValidation();
  _objectInfo();
  _writeOptions();
  _listingEntries();
}

void _writeOptions() {
  group('WriteOptions', () {
    test('copyWith(agedFrom:) keeps every other field', () {
      void progress(int bytesWritten, int? totalBytes) {}
      final stamp = DateTime.utc(2026, 3, 1);
      final base = WriteOptions(
        encrypt: true,
        encryptionKey: 'key',
        contentType: 'image/png',
        metadata: const {'a': 'b'},
        onProgress: progress,
        ifAbsent: true,
      );

      final copy = base.copyWith(agedFrom: stamp);

      expect(copy.encrypt, isTrue, reason: 'encrypt');
      expect(copy.encryptionKey, 'key', reason: 'encryptionKey');
      expect(copy.contentType, 'image/png', reason: 'contentType');
      expect(copy.metadata, const {'a': 'b'}, reason: 'metadata');
      expect(
        identical(copy.onProgress, progress),
        isTrue,
        reason: 'onProgress',
      );
      expect(copy.ifAbsent, isTrue, reason: 'ifAbsent');
      expect(copy.ifMatch, isNull, reason: 'ifMatch');
      expect(copy.agedFrom, stamp, reason: 'agedFrom');
    });
  });
}

/// A listing entry describes one version: when its info is read from a head
/// that answers a replacement, its fields are that replacement's.
void _listingEntries() {
  group('fillInfo', () {
    test(
      'an entry takes its fields from the head it read, not from the listing '
      'that found it',
      () async {
        final listed = DateTime.utc(2026, 1, 1);
        final replaced = DateTime.utc(2026, 1, 2);
        final page = ListPage(
          entries: [
            ObjectEntry(key: 'a', storedBytes: 10, lastModified: listed),
          ],
          cursor: null,
        );

        final filled = await fillInfo(
          page,
          (key) async => ObjectInfo(
            key: key,
            size: 20,
            storedBytes: 20,
            lastModified: replaced,
            encrypted: false,
            etag: 'r2',
          ),
        );

        final entry = filled.entries.single;
        expect(entry.info!.lastModified, replaced);
        expect(
          entry.lastModified,
          entry.info!.lastModified,
          reason: 'the time',
        );
        expect(entry.storedBytes, entry.info!.storedBytes, reason: 'the bytes');
      },
    );
  });
}

void _metadataValidation() {
  group('reserved metadata names', () {
    test('the stored names the layer writes are the frozen strings', () {
      expect(encryptedMetadataNames, {
        'cellar.encrypted',
        'cellar.originalSize',
        'cellar.encryptionChunkSize',
      });
    });

    test('the bare names of 1.0.0 are the caller\'s, in every store', () {
      validateMetadata({'encrypted': 'true', 'originalSize': '3'});
    });

    test('the three names the part-store kit freed are the caller\'s', () {
      for (final name in ['generation', 'chunkCount', 'totalSize']) {
        validateMetadata({name: 'x'});
      }
    });
  });

  group('validateMetadata', () {
    test('accepts ordinary names, and the empty map', () {
      validateMetadata(const {});
      validateMetadata(const {'tag': '1', 'a.b': '2', 'my.cellar.x': '3'});
    });

    for (final name in ['cellar.x', 'cellar.', 'cellar.a.b']) {
      test('refuses the name $name, which begins cellar.', () {
        expect(
          () => validateMetadata({name: 'x'}),
          throwsA(isA<ArgumentError>()),
        );
      });
    }
  });
}

void _errors() {
  group('StorageError hierarchy', () {
    test('ObjectNotFoundError carries the key', () {
      const e = ObjectNotFoundError('photos/missing');
      expect(e.key, 'photos/missing');
      expect(e.toString(), contains('photos/missing'));
      expect(e, isA<StorageError>());
    });

    test('CorruptedObjectError carries key + cause', () {
      final e = CorruptedObjectError('a/b', cause: 'bad header');
      expect(e.key, 'a/b');
      expect(e.cause, 'bad header');
      expect(e.toString(), contains('bad header'));
    });

    test('ChunkVerificationError carries key + chunkIndex', () {
      const e = ChunkVerificationError('models/llama', 7);
      expect(e.key, 'models/llama');
      expect(e.chunkIndex, 7);
      expect(e.toString(), contains('chunk 7'));
    });

    test('InvalidHeaderError carries key + cause', () {
      final e = InvalidHeaderError('vault/x', cause: 'bad magic');
      expect(e.key, 'vault/x');
      expect(e.cause, 'bad magic');
    });

    test('InvalidKeyError uses reason as message', () {
      const e = InvalidKeyError('bad key!', 'spaces not allowed');
      expect(e.key, 'bad key!');
      expect(e.message, 'spaces not allowed');
      expect(e.toString(), contains('spaces not allowed'));
    });

    test('EncryptionKeyMissingError carries key', () {
      const e = EncryptionKeyMissingError('vault/secret');
      expect(e.key, 'vault/secret');
    });

    test('WriteError carries key + cause', () {
      final e = WriteError('photos/x', cause: 'disk full');
      expect(e.key, 'photos/x');
      expect(e.cause, 'disk full');
    });

    test('StorageFullError is a WriteError carrying key + cause', () {
      const e = StorageFullError('photos/x', cause: 'quota');
      expect(e, isA<WriteError>());
      expect(e.key, 'photos/x');
      expect(e.cause, 'quota');
      expect(e.toString(), 'StorageFullError(photos/x, cause: quota)');
    });

    test('WriteBusyError is a WriteError carrying key + cause', () {
      const e = WriteBusyError('photos/x', cause: 'another write');
      expect(e, isA<WriteError>());
      expect(e, isNot(isA<StorageFullError>()));
      expect(e.key, 'photos/x');
      expect(e.cause, 'another write');
      expect(e.toString(), 'WriteBusyError(photos/x, cause: another write)');
      expect(const WriteBusyError('k').toString(), 'WriteBusyError(k)');
    });

    test('ReadError is a StorageError carrying key + cause', () {
      const e = ReadError('photos/x', cause: 'device error');
      expect(e, isA<StorageError>());
      expect(e, isNot(isA<WriteError>()));
      expect(e, isNot(isA<ObjectNotFoundError>()));
      expect(e.key, 'photos/x');
      expect(e.cause, 'device error');
      expect(e.toString(), 'ReadError(photos/x, cause: device error)');
      expect(const ReadError('k').toString(), 'ReadError(k)');
    });

    test('CorruptedMetadataError carries key + cause', () {
      final e = CorruptedMetadataError('a/b', cause: 'bad json');
      expect(e.key, 'a/b');
      expect(e.cause, 'bad json');
    });

    test('every concrete subclass extends StorageError (sealed)', () {
      const errs = <StorageError>[
        ObjectNotFoundError('a'),
        EncryptionKeyMissingError('a'),
        CorruptedObjectError('a'),
        CorruptedMetadataError('a'),
        ChunkVerificationError('a', 0),
        InvalidHeaderError('a'),
        InvalidKeyError('a', 'reason'),
        WriteError('a'),
        StorageFullError('a'),
        WriteBusyError('a'),
        ReadError('a'),
      ];
      for (final e in errs) {
        expect(e, isA<StorageError>());
        expect(e, isA<Exception>());
      }
    });

    test('pattern-matchable in catch chain', () {
      Object? caught;
      try {
        throw const ObjectNotFoundError('x');
      } on ObjectNotFoundError catch (e) {
        caught = e;
      } on StorageError catch (_) {
        fail('ObjectNotFoundError should match before StorageError');
      }
      expect(caught, isA<ObjectNotFoundError>());
    });
  });
}

void _keyValidation() {
  group('validateKey', () {
    group('accepts valid keys', () {
      for (final k in [
        'a',
        'photos',
        'photos/sunset',
        'user/u1/photos/sunset.png',
        'a-b_c.d',
        '123/456',
        'a' * 200,
      ]) {
        test('"$k"', () {
          expect(() => validateKey(k), returnsNormally);
        });
      }
    });

    test('accepts a long multi-segment key', () {
      // No arbitrary length cap at the validation layer — segment
      // grammar is the contract; backends own their own path limits.
      final longKey = List.generate(40, (i) => 'segment$i').join('/');
      expect(() => validateKey(longKey), returnsNormally);
    });

    group('rejects invalid keys', () {
      final cases = <String, String>{
        '': 'empty',
        '/photos': 'leading slash',
        'photos/': 'trailing slash',
        'photos//sunset': 'consecutive slashes',
        '../secrets': 'path traversal (..)',
        './secrets': 'path traversal (.)',
        'a/../b': 'embedded ..',
        'a/./b': 'embedded .',
        'my file.txt': 'space',
        'a:b': 'colon (Windows)',
        'a*b': 'asterisk',
        'a?b': 'question mark',
        'a"b': 'double quote',
        'a<b': 'angle bracket',
        'a|b': 'pipe',
        '\u0000': 'null byte',
        '_starts_with_underscore': 'underscore start',
        '-starts-with-dash': 'dash start',
        '.starts.with.dot': 'dot start',
        '写真/夕日': 'non-ASCII (CJK)',
        'photos/café': 'non-ASCII (diacritic)',
        'pix/🌅': 'non-ASCII (emoji)',
      };
      for (final entry in cases.entries) {
        test('"${entry.key}" (${entry.value})', () {
          expect(() => validateKey(entry.key), throwsA(isA<InvalidKeyError>()));
        });
      }
    });
  });

  group('validatePrefix', () {
    test('accepts empty (list-everything)', () {
      expect(() => validatePrefix(''), returnsNormally);
    });

    test('accepts trailing slash', () {
      expect(() => validatePrefix('photos/'), returnsNormally);
      expect(() => validatePrefix('user/u1/'), returnsNormally);
    });

    test('accepts no trailing slash (treated as a key prefix)', () {
      expect(() => validatePrefix('photos'), returnsNormally);
    });

    test('rejects path traversal', () {
      expect(() => validatePrefix('../foo'), throwsA(isA<InvalidKeyError>()));
    });

    test('rejects null bytes', () {
      expect(
        () => validatePrefix('foo\u0000bar'),
        throwsA(isA<InvalidKeyError>()),
      );
    });
  });
}

void _objectInfo() {
  group('ObjectInfo', () {
    final now = DateTime.utc(2026, 1, 1, 12, 0, 0);

    test('constructs with all fields', () {
      final info = ObjectInfo(
        key: 'photos/sunset',
        size: 1024,
        storedBytes: 1024,
        contentType: 'image/png',
        metadata: const {'photographer': 'alice'},
        lastModified: now,
        encrypted: true,
      );
      expect(info.key, 'photos/sunset');
      expect(info.size, 1024);
      expect(info.contentType, 'image/png');
      expect(info.metadata['photographer'], 'alice');
      expect(info.lastModified, now);
      expect(info.encrypted, isTrue);
    });

    test('lastModified is required (non-null contract)', () {
      // The constructor requires it; passing null is a compile error.
      // This test just documents the invariant.
      final info = ObjectInfo(
        key: 'k',
        size: 0,
        storedBytes: 0,
        lastModified: now,
        encrypted: false,
      );
      expect(info.lastModified, isNotNull);
    });

    test('copyWith replaces fields', () {
      final original = ObjectInfo(
        key: 'a',
        size: 10,
        storedBytes: 10,
        contentType: 'text/plain',
        metadata: const {'k': 'v'},
        lastModified: now,
        encrypted: false,
      );
      final later = now.add(const Duration(hours: 1));
      final updated = original.copyWith(
        size: 20,
        lastModified: later,
        encrypted: true,
      );
      expect(updated.key, 'a');
      expect(updated.size, 20);
      expect(updated.contentType, 'text/plain');
      expect(updated.metadata['k'], 'v');
      expect(updated.lastModified, later);
      expect(updated.encrypted, isTrue);
    });

    test('copyWith with no args returns equivalent object', () {
      final original = ObjectInfo(
        key: 'a',
        size: 10,
        storedBytes: 10,
        lastModified: now,
        encrypted: true,
      );
      final copy = original.copyWith();
      expect(copy.key, original.key);
      expect(copy.size, original.size);
      expect(copy.lastModified, original.lastModified);
      expect(copy.encrypted, isTrue);
    });

    test('equality compares every field and the metadata entries', () {
      final a = ObjectInfo(
        key: 'k',
        size: 1,
        storedBytes: 1,
        contentType: 'text/plain',
        metadata: const {'m': '1'},
        lastModified: now,
        encrypted: false,
        etag: 'v1',
        agedFrom: now,
      );
      final same = a.copyWith();
      expect(a, equals(same));
      expect(a.hashCode, equals(same.hashCode));
      expect(a, isNot(equals(a.copyWith(metadata: const {'m': '2'}))));
      expect(
        a,
        isNot(
          equals(a.copyWith(lastModified: now.add(const Duration(hours: 1)))),
        ),
      );
      expect(
        a,
        isNot(equals(a.copyWith(agedFrom: now.add(const Duration(hours: 1))))),
      );
      expect(a, isNot(equals(a.copyWith(storedBytes: 2))));
    });

    test('two versions of one key and size with two etags are not equal', () {
      final first = ObjectInfo(
        key: 'k',
        size: 1,
        storedBytes: 1,
        lastModified: now,
        encrypted: false,
        etag: 'v1',
      );
      final second = first.copyWith(etag: 'v2');
      expect(first, isNot(equals(second)));
    });

    test('equality fails on different key', () {
      final a = ObjectInfo(
        key: 'a',
        size: 1,
        storedBytes: 1,
        lastModified: now,
        encrypted: false,
      );
      final b = ObjectInfo(
        key: 'b',
        size: 1,
        storedBytes: 1,
        lastModified: now,
        encrypted: false,
      );
      expect(a, isNot(equals(b)));
    });

    test('equality fails on a different encrypted flag', () {
      final plain = ObjectInfo(
        key: 'k',
        size: 1,
        storedBytes: 1,
        lastModified: now,
        encrypted: false,
      );
      final sealed = plain.copyWith(encrypted: true);
      expect(plain, isNot(equals(sealed)));
    });

    test('toString includes key and size', () {
      final info = ObjectInfo(
        key: 'photos/sunset',
        size: 1024,
        storedBytes: 1024,
        contentType: 'image/png',
        lastModified: now,
        encrypted: false,
      );
      final s = info.toString();
      expect(s, contains('photos/sunset'));
      expect(s, contains('1024'));
      expect(s, contains('image/png'));
      expect(s, isNot(contains('encrypted')));
    });

    test('toString says when the object is encrypted', () {
      final info = ObjectInfo(
        key: 'k',
        size: 1,
        storedBytes: 1,
        lastModified: now,
        encrypted: true,
      );
      expect(info.toString(), contains('encrypted'));
    });

    test('metadata defaults to empty map', () {
      final info = ObjectInfo(
        key: 'k',
        size: 0,
        storedBytes: 0,
        lastModified: now,
        encrypted: false,
      );
      expect(info.metadata, isEmpty);
    });
  });
}
