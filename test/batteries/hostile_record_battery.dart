/// A record whose field holds what no build writes, put there by a person or a
/// program that can change the store. It harms its own object and nothing
/// else: a listing goes on past it, every call on it answers or throws a
/// [StorageError], and a write over its key or a delete heals it.
/// Platform-blind: runs over the store it is given.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/contract/capabilities/stored_entries.dart';
import 'package:cellar/src/format/spec_types.dart' show FieldSpec, RecordSpec;
import 'package:cellar/src/format/specs/encryption/format_2_0.dart'
    show encryptionFamilyPrefix, encryptionHintPrefix;
import 'package:cellar/src/rules/reserved_metadata.dart';
import 'package:test/test.dart';

import '../harness/test_encryption.dart';
import '../harness/timeouts.dart';

/// A store under test, and a way past it to a stored record: `change` gets the
/// record of a key as a map and stores what it answers.
typedef HostileStore = ({
  StorageBackend backend,
  Future<void> Function(
    String key,
    Map<String, Object?> Function(Map<String, Object?> record) change,
  )
  change,
});

/// Stands for a number that a JSON text can hold and no Dart number equals: a
/// store that keeps its records as text writes `1e999`, and the others infinity.
const Object hostileInfinity = _Infinity();

final class _Infinity {
  const _Infinity();

  @override
  String toString() => 'infinity';
}

/// The field is taken out of the record.
const Object _absent = _Absent();

final class _Absent {
  const _Absent();

  @override
  String toString() => 'absent';
}

/// Stands for a list in a list, [hostileDepth] deep: a store that keeps its
/// records as text writes the brackets, and the others a shallow one.
const Object hostileDeepList = _DeepList();

/// How deep [hostileDeepList] is.
const int hostileDepth = 100000;

final class _DeepList {
  const _DeepList();

  @override
  String toString() => 'a deep list';
}

final List<Object?> _values = [
  _absent,
  null,
  true,
  0,
  -1,
  1.5,
  // Past what a DateTime holds, in microseconds and in milliseconds.
  9000000000000000000,
  -9000000000000000000,
  8640000000000001,
  -8640000000000001,
  // Its absolute value is itself.
  -9223372036854775808,
  hostileInfinity,
  '',
  'x',
  const <Object?>[],
  const <String, Object?>{},
  const {'a': 5},
  const {
    'a': ['b'],
  },
];

/// Values for the names of cellar's own in an object's metadata.
final List<String> _texts = [
  '',
  'x',
  'true',
  'false',
  '-1',
  '1.5',
  '99999999999999999999999',
  '1.',
  '1..',
  '2.x',
  '1.${'A' * 75}.${'A' * 200}',
  '\u0000',
  '\ud800',
];

const List<String> _names = [
  metaSeal,
  metaEncrypted,
  metaOriginalSize,
  metaEncryptionChunkSize,
  metaCarriedEtag,
  '${encryptionFamilyPrefix}later',
  '${encryptionHintPrefix}x',
  'cellar.later',
  'encrypted',
  'originalSize',
];

/// Runs the table over the stores [create] makes, for each field that [record],
/// the spec of the store's object record, lists.
void runHostileRecordBattery(
  String label,
  RecordSpec record,
  FutureOr<HostileStore> Function() create,
) {
  for (final encrypted in [false, true]) {
    group('hostile record: $label${encrypted ? ', encrypted' : ''}', () {
      late HostileStore store;
      late StorageBackend backend;

      setUp(() async {
        store = await create();
        addTearDown(store.backend.dispose);
        backend = encrypted ? encryptedOver(store.backend) : store.backend;
        if (encrypted) addTearDown(backend.dispose);
        for (final key in ['a', 'b', 'c']) {
          await backend.write(key, _bytes(key));
        }
      });

      /// Runs [call]; an error of it is a [StorageError] or fails the test.
      Future<void> answers(String what, Future<Object?> Function() call) async {
        try {
          await call();
        } on StorageError {
          // The damage is told: that is an answer.
        } on Object catch (error) {
          fail('$what threw ${error.runtimeType}: $error');
        }
      }

      Future<void> harmsNothingElse(String what) async {
        for (final withInfo in [false, true]) {
          final List<ObjectEntry> listed;
          try {
            listed = await backend.walk('', withInfo: withInfo).toList();
          } on Object catch (error) {
            fail('$what: a walk threw ${error.runtimeType}: $error');
          }
          expect(listed.map((e) => e.key), ['a', 'b', 'c'], reason: what);
          if (!withInfo) continue;
          expect(listed.first.info, isNotNull, reason: '$what: a is whole');
          expect(listed.last.info, isNotNull, reason: '$what: c is whole');
        }
        await answers('$what: listPage', () {
          return backend.listPage('', limit: 10, withInfo: true);
        });
        if (backend case final StoredEntries entries) {
          expect((await entries.walkStored('').toList()).map((e) => e.key), [
            'a',
            'b',
            'c',
          ], reason: '$what: the walk of a lifecycle pass');
        }
        for (final (name, call) in [
          ('head', () => backend.head('b')),
          ('read', () => backend.read('b')),
          ('readStream', () => backend.readStream('b').drain<void>()),
          ('readRange', () => backend.readRange('b', start: 1, length: 2)),
          ('exists', () => backend.exists('b')),
        ]) {
          await answers('$what: $name', call);
        }
        expect(await backend.read('a'), _bytes('a'), reason: what);
      }

      Future<void> heals(String what) async {
        await answers('$what: replaceMetadata', () {
          return backend.replaceMetadata('b', metadata: const {'n': '1'});
        });
        await answers('$what: copy', () => backend.copy('b', 'd'));
        await answers('$what: delete of the copy', () => backend.delete('d'));
        await answers('$what: write', () => backend.write('b', _bytes('new')));
        if ((await backend.walk('', withInfo: true).toList())[1].info == null) {
          // A record that says a later build wrote it is refused to a write.
          await store.change('b', (_) => const {});
          await backend.delete('b');
          await backend.write('b', _bytes('new'));
        }
        expect(await backend.read('b'), _bytes('new'), reason: what);
      }

      for (final FieldSpec(name: field) in record.fields) {
        test('the field $field', () async {
          for (final value in _values) {
            final what = '$field: $value';
            await store.change('b', (record) {
              final changed = {...record};
              if (identical(value, _absent)) {
                changed.remove(field);
              } else {
                changed[field] = value;
              }
              return changed;
            });
            await harmsNothingElse(what);
            await heals(what);
          }
        }, timeout: t(30));
      }

      // The fields that name one commit or one body, and the filesystem's entry
      // of the object that a write replaced, kept for a crash inside it.
      const ofOneCommit = {
        'rev',
        'generation',
        'writtenAt',
        'lease',
        'body',
        'previous',
      };
      final overwrites =
          <String, Future<void> Function(StorageBackend b, String key)>{
            'write': (b, key) => b.write(key, _bytes('new')),
            'writeStream': (b, key) =>
                b.writeStream(key, Stream.value(_bytes('new'))),
            'copy': (b, key) => b.copy('a', key),
            'move': (b, key) async {
              await b.write('s', _bytes('new'));
              if (b.capabilities.mover case final mover?) {
                return mover.move('s', key);
              }
              await b.copy('s', key);
              await b.delete('s');
            },
          };
      for (final MapEntry(key: how, value: overwrite) in overwrites.entries) {
        test('a $how leaves no field of the record it replaces', () async {
          Future<Map<String, Object?>> recordAt(String key) async {
            late Map<String, Object?> seen;
            await store.change(key, (record) => seen = {...record});
            return seen;
          }

          await backend.write(
            'b',
            _bytes('before'),
            WriteOptions(
              contentType: 'c/t',
              metadata: const {'n': '1'},
              agedFrom: DateTime.utc(2020),
            ),
          );
          // Fields that this build knows and one that it does not.
          await store.change('b', (record) {
            return {
              ...record,
              'laterField': 'x',
              if (record['body'] case final Map<Object?, Object?> body)
                'body': {...body, 'crc32': '00000000', 'laterField': 'x'}
              else ...{
                'crc32': '00000000',
                'shared': true,
              },
            };
          });
          final planted = await recordAt('b');
          expect(planted, contains('laterField'));
          await overwrite(backend, 'b');
          await overwrite(backend, 'fresh');
          final (over, fresh) = (await recordAt('b'), await recordAt('fresh'));
          expect(over.keys.toSet(), fresh.keys.toSet());
          for (final name in fresh.keys) {
            // The seal entry in it is made anew at every write.
            if (ofOneCommit.contains(name)) continue;
            if (encrypted && name == 'metadata') {
              expect((over[name]! as Map).keys, (fresh[name]! as Map).keys);
            } else {
              expect(over[name], fresh[name], reason: name);
            }
          }
          if (over['body'] case final Map<Object?, Object?> body) {
            expect(body.keys.toSet(), (fresh['body']! as Map).keys.toSet());
            expect(body['size'], (fresh['body']! as Map)['size']);
          }
          final info = (await backend.head('b'))!;
          expect(info.contentType, isNull);
          expect(info.metadata, isEmpty);
          expect(info.agedFrom, isNull);
        });
      }

      test('brackets inside a text are no levels of the record', () async {
        final metadata = {'t': '\\"${'[' * 1000}\\'};
        await backend.write('b', _bytes('b'), WriteOptions(metadata: metadata));
        expect((await backend.head('b'))!.metadata, metadata);
      });

      test('a value of the metadata', () async {
        for (final name in ['a', ..._names]) {
          for (final value in [
            null,
            5,
            true,
            1.5,
            const <Object?>[],
            hostileDeepList,
          ]) {
            final what = '$name: $value';
            await store.change('b', (record) {
              return {
                ...record,
                'metadata': {name: value},
              };
            });
            await harmsNothingElse(what);
            await heals(what);
          }
        }
      }, timeout: t(60));

      test("a text under a name of cellar's own", () async {
        for (final name in _names) {
          for (final text in _texts) {
            final what = '$name: ${text.length > 30 ? 'a long text' : text}';
            await store.change('b', (record) {
              return {
                ...record,
                'metadata': {name: text},
              };
            });
            await harmsNothingElse(what);
            await heals(what);
          }
        }
      }, timeout: t(60));
    });
  }
}

Uint8List _bytes(String text) =>
    Uint8List.fromList('the bytes of $text'.codeUnits);
