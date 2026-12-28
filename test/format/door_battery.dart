/// The part-store and IndexedDB doors refuse a changing call whose name the spec
/// does not list, before the call reaches the part store or the browser. Each is
/// driven directly, since a backend never names a foreign name. The file-system
/// door's tests are native (test/platform/native/file_system_door_battery.dart).
library;

import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/indexed_db_door.dart';
import 'package:cellar/src/backends/part_store/spec_checked_part_store.dart';
import 'package:cellar/src/backends/part_store/store/store_mark.dart';
import 'package:cellar/src/format/record_check.dart' show FormatSpecViolation;
import 'package:test/test.dart';

import '../harness/forwarding_part_store.dart';

/// The bucket's own database, and a volume of it, as the database names look.
const String _bucketDatabase = 'photos__main';
const String _volumeDatabase = 'photos__main__volume__0123456789abcdef';

void registerDoorTests() {
  group('the IndexedDB door names a key part the same on every compiler', () {
    test('a whole number in an array key is named by its integer text', () {
      expect(indexedDbNameOf('parts', ['k', 'token', 0]), 'parts/k/token/0');
      // A double 0.0 is the same number on dart2js and dart2wasm: it names
      // `0`, not `0.0`.
      final zero = 0.0;
      expect(indexedDbNameOf('parts', ['k', 'token', zero]), 'parts/k/token/0');
    });

    test('a number that is not whole is refused, and so is one past 2^53', () {
      expect(
        () => indexedDbNameOf('parts', ['k', 'token', 1.5]),
        throwsA(isA<FormatSpecViolation>()),
      );
      expect(
        () => indexedDbNameOf('parts', ['k', 'token', double.nan]),
        throwsA(isA<FormatSpecViolation>()),
      );
      expect(
        () => indexedDbNameOf('parts', ['k', 'token', 9007199254740994.0]),
        throwsA(isA<FormatSpecViolation>()),
      );
    });
  });

  group('the part-store door', () {
    test('writeRecord of .cellar/stray through the decorator throws', () async {
      final door = SpecCheckedPartStore(ForwardingPartStore.memory());
      final leave = await StoreMark(
        store: door,
        conditional: true,
      ).mayChange(create: true);
      expect(
        () => door.writeRecord(leave, '.cellar/stray', Uint8List(1)),
        throwsA(isA<FormatSpecViolation>()),
      );
    });

    test('the format mark is still allowed through the decorator', () async {
      final door = SpecCheckedPartStore(ForwardingPartStore.memory());
      final leave = await StoreMark(
        store: door,
        conditional: true,
      ).mayChange(create: true);
      await door.writeRecord(leave, '.cellar/format', Uint8List(1));
    });
  });

  group('the IndexedDB door', () {
    test('a put whose key from the value is outside the spec throws', () {
      expect(
        () => checkIndexedDbWrite(
          _bucketDatabase,
          'reserved',
          'nope',
          call: 'put',
        ),
        throwsA(isA<FormatSpecViolation>()),
      );
    });

    test('a volume is a database the spec names, and the bucket is not', () {
      expect(isVolumeDatabase(_volumeDatabase), isTrue);
      expect(isVolumeDatabase(_bucketDatabase), isFalse);
    });

    // A createObjectStore of an unlisted store in the bucket's own database
    // throws, and the same store name inside a volume passes.
    test('a createObjectStore of an unlisted store throws in the bucket '
        'database, and the same name passes inside a volume', () {
      expect(
        () => checkIndexedDbStore(
          _bucketDatabase,
          'records',
          call: 'createObjectStore',
        ),
        throwsA(
          isA<FormatSpecViolation>().having(
            (e) => e.problems.join(),
            'problems',
            contains(
              'createObjectStore names the store records in '
              '$_bucketDatabase',
            ),
          ),
        ),
      );
      expect(
        () => checkIndexedDbStore(
          _volumeDatabase,
          'records',
          call: 'createObjectStore',
        ),
        returnsNormally,
      );
    });

    test('the listed stores of the bucket pass, and a stranger store '
        'throws', () {
      expect(
        () => checkIndexedDbStore(_bucketDatabase, 'stranger', call: 'clear'),
        throwsA(isA<FormatSpecViolation>()),
      );
      for (final store in ['objects', 'parts', 'reserved', 'files']) {
        expect(
          () => checkIndexedDbStore(
            _bucketDatabase,
            store,
            call: 'createObjectStore',
          ),
          returnsNormally,
          reason: '$store is a listed store',
        );
      }
    });

    test('an object and a part of the spec pass in the bucket database', () {
      expect(
        () => checkIndexedDbWrite(
          _bucketDatabase,
          'objects',
          'photos/a',
          call: 'put',
        ),
        returnsNormally,
      );
      expect(
        () => checkIndexedDbWrite(_bucketDatabase, 'parts', [
          'k',
          '0123456789abcdef',
          0,
        ], call: 'delete'),
        returnsNormally,
      );
    });

    test('a row written inside a volume passes under the volume name', () {
      expect(
        () => checkIndexedDbWrite(
          _volumeDatabase,
          'objects',
          'photos/a',
          call: 'put',
        ),
        returnsNormally,
      );
    });
  });
}
